/*
 * Copyright (C) 2026 hexchora-firmware project contributors.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License as
 * published by the Free Software Foundation; either version 2 of the
 * License, or any later version.
 *
 * This program is distributed in the hope that it will be useful, but
 * WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
 * 02110-1301, USA.
 *
 * You can also choose to distribute this program under the terms of
 * the Unmodified Binary Distribution Licence (as given in the file
 * COPYING.UBDL), provided that you have satisfied its requirements.
 */

FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL );
FILE_SECBOOT ( PERMITTED );

/** @file
 *
 * TPM 2.0 attestation key, endorsement key and quote support (UEFI)
 *
 * The attestation key (AK) is a restricted signing key that is
 * generated inside the TPM (TPM2_CreatePrimary), made persistent with
 * TPM2_EvictControl and thereafter reused.  Its private half never
 * leaves the TPM.
 *
 * The endorsement key (EK) public key is read from the standard
 * persistent EK handles (0x81010001 / 0x81010002) when present and
 * valid; otherwise it is derived from a TCG standard EK template with
 * TPM2_CreatePrimary under TPM_RH_ENDORSEMENT, read from outPublic and
 * the transient handle is flushed immediately.  The EK is never made
 * persistent.  The Optional EK certificate is read from the standard
 * NV indices (RSA 0x01c00002 / ECC 0x01c0000a) and hashed in chunks;
 * a missing certificate never fails the EK operation.
 *
 * TPM 2.0 commands are marshalled by hand and submitted through the
 * EFI_TCG2_PROTOCOL SubmitCommand() service, which is the only
 * standard EFI route to the TPM that does not pre-empt the platform
 * firmware's own use of the device.  The protocol exposes no Quote
 * operation, so TPM2_Quote is issued directly: the PCR digest and the
 * signature are then produced in a single TPM call, and no PCR can
 * change between reading and quoting.
 *
 * Everything here needs a TPM.  Without one (or without the TCG2
 * protocol) every operation fails with -ENODEV; there is no software
 * fallback.
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <ipxe/efi/efi.h>
#include <ipxe/efi/Protocol/Tcg2Protocol.h>
#include <ipxe/efi/efi_tpm2.h>
#include <ipxe/crypto.h>
#undef SHA256_DIGEST_SIZE
#undef SHA256_BLOCK_SIZE
#include <ipxe/sha256.h>

/** Persistent handle used for the attestation key */
#define EFI_TPM2_AK_HANDLE 0x81000001UL

/** Standard persistent endorsement key handles (RSA-2048, ECC P-256) */
#define EFI_TPM2_EK_HANDLE_RSA 0x81010001UL
#define EFI_TPM2_EK_HANDLE_ECC 0x81010002UL

/** Attestation key object attributes
 *
 * fixedTPM | fixedParent | sensitiveDataOrigin | userWithAuth |
 * restricted | sign
 */
#define EFI_TPM2_AK_ATTRIBUTES 0x00050072UL

/** Standard endorsement key object attributes
 *
 * fixedTPM | fixedParent | sensitiveDataOrigin | adminWithPolicy |
 * restricted | decrypt
 */
#define EFI_TPM2_EK_ATTRIBUTES 0x000300b2UL

/** userWithAuth bit (set by the high-range endorsement key template) */
#define EFI_TPM2_USER_WITH_AUTH 0x00000040UL

/** Standard endorsement key authPolicy (PolicySecret of endorsement) */
static const uint8_t efi_tpm2_ek_policy[] = {
	0x83, 0x71, 0x97, 0x67, 0x44, 0x84, 0xb3, 0xf8,
	0x1a, 0x90, 0xcc, 0x8d, 0x46, 0xa5, 0xd7, 0x24,
	0xfd, 0x52, 0xd7, 0x6e, 0x06, 0x52, 0x0b, 0x64,
	0xf2, 0xa1, 0xda, 0x1b, 0x33, 0x14, 0x69, 0xaa,
};

/** Standard endorsement key certificate NV indices */
#define EFI_TPM2_EK_CERT_RSA 0x01c00002UL
#define EFI_TPM2_EK_CERT_ECC 0x01c0000aUL

/** Maximum endorsement key certificate length */
#define EFI_TPM2_EK_CERT_MAX 4096

/** NV read chunk size */
#define EFI_TPM2_NV_READ_CHUNK 512

/** TPM_ALG_RSA (not defined by the bundled Tpm20.h) */
#define EFI_TPM2_ALG_RSA 0x0001

/** TPM2B_NAME prefix for a SHA-256 name (TPM_ALG_SHA256) */
#define EFI_TPM2_NAME_SHA256 0x000b

/** PCR selection bitmap: PCR 0, 2, 4 and 7 */
static const uint8_t efi_tpm2_pcr_select[] = { 0x95, 0x00, 0x00 };

/** Maximum TPM2 command length */
#define EFI_TPM2_CMD_MAX 512

/** Maximum TPM2 response length */
#define EFI_TPM2_RESPONSE_MAX 4096

/** A TPM2 command under construction */
struct efi_tpm2_writer {
	/** Buffer */
	uint8_t *data;
	/** Buffer capacity */
	size_t cap;
	/** Current length */
	size_t len;
	/** Status code */
	int rc;
};

/** A TPM2 structure being parsed */
struct efi_tpm2_reader {
	/** Buffer */
	const uint8_t *data;
	/** Buffer length */
	size_t len;
	/** Current offset */
	size_t pos;
	/** Status code */
	int rc;
};

/** Parsed TPM2B_PUBLIC public area */
struct efi_tpm2_public {
	/** TPM object type */
	uint16_t type;
	/** Object attributes */
	uint32_t attributes;
	/** ECC public point (0x04 || X || Y) */
	uint8_t point[65];
	/** RSA modulus */
	uint8_t modulus[256];
};

/** TCG2 protocol, or NULL if not located */
static EFI_TCG2_PROTOCOL *efi_tpm2_protocol;

/**
 * Locate the TCG2 protocol
 *
 * @ret rc		Return status code
 */
static int efi_tpm2_locate ( void ) {
	EFI_BOOT_SERVICES *bs = efi_systab->BootServices;
	EFI_TCG2_PROTOCOL *protocol;
	EFI_STATUS efirc;

	/* Reuse a previous successful lookup */
	if ( efi_tpm2_protocol )
		return 0;

	/* Locate protocol */
	if ( ( efirc = bs->LocateProtocol ( &efi_tcg2_protocol_guid, NULL,
					    ( ( void ** ) &protocol ) ) ) != 0 ){
		DBGC ( efi_tpm2_protocol, "TPM2 no TCG2 protocol: %s\n",
		       strerror ( -EEFI ( efirc ) ) );
		return -ENODEV;
	}
	efi_tpm2_protocol = protocol;
	DBGC ( efi_tpm2_protocol, "TPM2 found TCG2 protocol %p\n",
	       efi_tpm2_protocol );

	return 0;
}

/*****************************************************************************
 *
 * TPM2 command marshalling
 *
 *****************************************************************************
 */

/**
 * Append bytes to a command
 *
 * @v w			Command
 * @v data		Data
 * @v len		Length
 */
static void efi_tpm2_put ( struct efi_tpm2_writer *w, const void *data,
			   size_t len ) {

	/* Refuse to overflow the command buffer */
	if ( w->rc )
		return;
	if ( len > ( w->cap - w->len ) ) {
		w->rc = -ENOSPC;
		return;
	}
	memcpy ( ( w->data + w->len ), data, len );
	w->len += len;
}

/**
 * Append a single byte to a command
 *
 * @v w			Command
 * @v value		Value
 */
static void efi_tpm2_put_u8 ( struct efi_tpm2_writer *w, uint8_t value ) {

	efi_tpm2_put ( w, &value, sizeof ( value ) );
}

/**
 * Append a 16-bit big-endian value to a command
 *
 * @v w			Command
 * @v value		Value
 */
static void efi_tpm2_put_u16 ( struct efi_tpm2_writer *w, uint16_t value ) {
	uint8_t bytes[2];

	bytes[0] = ( value >> 8 );
	bytes[1] = value;
	efi_tpm2_put ( w, bytes, sizeof ( bytes ) );
}

/**
 * Append a 32-bit big-endian value to a command
 *
 * @v w			Command
 * @v value		Value
 */
static void efi_tpm2_put_u32 ( struct efi_tpm2_writer *w, uint32_t value ) {
	uint8_t bytes[4];

	bytes[0] = ( value >> 24 );
	bytes[1] = ( value >> 16 );
	bytes[2] = ( value >> 8 );
	bytes[3] = value;
	efi_tpm2_put ( w, bytes, sizeof ( bytes ) );
}

/**
 * Append an empty TPM2B to a command
 *
 * @v w			Command
 */
static void efi_tpm2_put_empty ( struct efi_tpm2_writer *w ) {

	efi_tpm2_put_u16 ( w, 0 );
}

/**
 * Append a password authorization session to a command
 *
 * @v w			Command
 */
static void efi_tpm2_put_password ( struct efi_tpm2_writer *w ) {

	/* The authorization area is prefixed with its own size, which
	 * counts the session handle and its three variable fields.
	 */
	efi_tpm2_put_u32 ( w, ( 4 /* session handle */ +
				2 /* nonceCaller */ +
				1 /* sessionAttributes */ +
				2 /* hmac */ ) );
	efi_tpm2_put_u32 ( w, TPM_RS_PW );	/* Session handle */
	efi_tpm2_put_empty ( w );		/* nonceCaller */
	efi_tpm2_put_u8 ( w, 0 );		/* sessionAttributes */
	efi_tpm2_put_empty ( w );		/* hmac */
}

/**
 * Open a command
 *
 * @v w			Command
 * @v tag		Command tag
 * @v code		Command code
 */
static void efi_tpm2_put_header ( struct efi_tpm2_writer *w, uint16_t tag,
				  uint32_t code ) {

	efi_tpm2_put_u16 ( w, tag );
	efi_tpm2_put_u32 ( w, 0 );	/* commandSize, patched below */
	efi_tpm2_put_u32 ( w, code );
}

/**
 * Close a command, filling in the commandSize
 *
 * @v w			Command
 */
static void efi_tpm2_put_trailer ( struct efi_tpm2_writer *w ) {
	size_t len = w->len;

	if ( w->rc )
		return;

	w->data[2] = ( len >> 24 );
	w->data[3] = ( len >> 16 );
	w->data[4] = ( len >> 8 );
	w->data[5] = len;
}

/*****************************************************************************
 *
 * TPM2 response parsing
 *
 *****************************************************************************
 */

/**
 * Extract bytes from a structure
 *
 * @v r			Reader
 * @v len		Length
 * @ret data		Data, or NULL on error
 */
static const void * efi_tpm2_get ( struct efi_tpm2_reader *r, size_t len ) {
	const void *data;

	if ( r->rc )
		return NULL;
	if ( len > ( r->len - r->pos ) ) {
		r->rc = -EIO;
		return NULL;
	}
	data = ( r->data + r->pos );
	r->pos += len;

	return data;
}

/**
 * Extract a 16-bit big-endian value from a structure
 *
 * @v r			Reader
 * @ret value		Value
 */
static uint16_t efi_tpm2_get_u16 ( struct efi_tpm2_reader *r ) {
	const uint8_t *bytes = efi_tpm2_get ( r, 2 );

	if ( ! bytes )
		return 0;

	return ( ( bytes[0] << 8 ) | bytes[1] );
}

/**
 * Extract a 32-bit big-endian value from a structure
 *
 * @v r			Reader
 * @ret value		Value
 */
static uint32_t efi_tpm2_get_u32 ( struct efi_tpm2_reader *r ) {
	const uint8_t *bytes = efi_tpm2_get ( r, 4 );

	if ( ! bytes )
		return 0;

	return ( ( bytes[0] << 24 ) | ( bytes[1] << 16 ) |
		 ( bytes[2] << 8 ) | bytes[3] );
}

/**
 * Extract a TPM2B from a structure
 *
 * @v r			Reader
 * @v len		Length to fill in
 * @ret data		Data, or NULL on error
 */
static const void * efi_tpm2_get_2b ( struct efi_tpm2_reader *r, size_t *len ) {
	const void *data;

	*len = efi_tpm2_get_u16 ( r );
	data = efi_tpm2_get ( r, *len );

	return data;
}

/**
 * Extract a 32-bit big-endian value from a response header
 *
 * @v data		Response buffer
 * @v offset		Offset
 * @ret value		Value
 */
static uint32_t efi_tpm2_header_u32 ( const uint8_t *data, size_t offset ) {

	return ( ( data[offset] << 24 ) | ( data[offset + 1] << 16 ) |
		 ( data[offset + 2] << 8 ) | data[offset + 3] );
}

/**
 * Submit a command to the TPM
 *
 * @v cmd		Command
 * @v handles_len	Length of the handles in the response
 * @v response		Response buffer to fill in (caller must free)
 * @v params		Response parameters
 * @ret rc		Return status code
 *
 * The response header is always tag, responseSize and responseCode.
 * For TPM_ST_SESSIONS responses the parameter area is described in one
 * of two ways in the field: EDK2's TCG2 SubmitCommand() places a
 * UINT32 parameterSize after the (leading) handles and before the
 * parameters, whereas the TPM 2.0 specification puts the parameters
 * straight after the handles and the authorization area at the end.
 * A size field is only accepted if it fits within the response, so
 * both layouts parse correctly.
 */
static int efi_tpm2_submit ( const struct efi_tpm2_writer *cmd,
			     size_t handles_len, uint8_t **response,
			     struct efi_tpm2_reader *params ) {
	uint32_t response_size;
	uint32_t response_code;
	uint32_t parameter_size;
	size_t offset;
	EFI_STATUS efirc;
	uint8_t *data;
	int rc;

	/* Locate TCG2 protocol */
	if ( ( rc = efi_tpm2_locate() ) != 0 )
		return rc;

	/* Allocate response buffer */
	data = malloc ( EFI_TPM2_RESPONSE_MAX );
	if ( ! data )
		return -ENOMEM;
	memset ( data, 0, 10 );

	/* Submit command */
	if ( ( efirc = efi_tpm2_protocol->SubmitCommand ( efi_tpm2_protocol,
							  cmd->len, cmd->data,
							  EFI_TPM2_RESPONSE_MAX,
							  data ) ) != 0 ) {
		rc = -EEFI ( efirc );
		DBGC ( efi_tpm2_protocol, "TPM2 SubmitCommand failed: %s\n",
		       strerror ( rc ) );
		free ( data );
		return rc;
	}

	/* Parse response header */
	response_size = efi_tpm2_header_u32 ( data, 2 );
	response_code = efi_tpm2_header_u32 ( data, 6 );
	if ( response_code != 0 ) {
		DBGC ( efi_tpm2_protocol, "TPM2 command code %#08x failed: "
		       "%#08x\n",
		       efi_tpm2_header_u32 ( cmd->data, 6 ), response_code );
		free ( data );

		/* A handle error means that the persistent object is
		 * absent (TPM_RC_HANDLE plus the handle index).
		 */
		if ( ( response_code & 0xbf ) == 0x8b )
			return -ENOENT;
		return -EIO;
	}
	if ( ( response_size < 10 ) ||
	     ( response_size > EFI_TPM2_RESPONSE_MAX ) ) {
		DBGC ( efi_tpm2_protocol, "TPM2 bad response size %d\n",
		       response_size );
		free ( data );
		return -EIO;
	}

	/* Locate parameter area */
	offset = ( 10 + handles_len );
	if ( ( data[0] == ( TPM_ST_SESSIONS >> 8 ) ) &&
	     ( data[1] == ( TPM_ST_SESSIONS & 0xff ) ) &&
	     ( ( offset + 4 ) <= response_size ) ) {
		parameter_size = efi_tpm2_header_u32 ( data, offset );
		if ( ( parameter_size <= ( response_size - offset - 4 ) ) ) {
			offset += 4;
		} else {
			parameter_size = ( response_size - offset );
		}
	} else {
		parameter_size = ( response_size - offset );
	}
	if ( parameter_size > ( EFI_TPM2_RESPONSE_MAX - offset ) ) {
		free ( data );
		return -EIO;
	}

	/* Return response */
	params->data = ( data + offset );
	params->len = parameter_size;
	params->pos = 0;
	params->rc = 0;
	*response = data;

	return 0;
}

/*****************************************************************************
 *
 * Public key templates
 *
 *****************************************************************************
 */

/** Zero padding for template unique fields */
static const uint8_t efi_tpm2_zeros[256];

/**
 * Build an attestation key inPublic template
 *
 * @v w			Command
 * @v rsa		Use RSA-2048 instead of ECC P-256
 */
static void efi_tpm2_put_public_ak ( struct efi_tpm2_writer *w, int rsa ) {

	if ( rsa ) {
		efi_tpm2_put_u16 ( w, 24 );
		efi_tpm2_put_u16 ( w, EFI_TPM2_ALG_RSA );
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u32 ( w, EFI_TPM2_AK_ATTRIBUTES );
		efi_tpm2_put_empty ( w );	/* authPolicy */
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* symmetric */
		efi_tpm2_put_u16 ( w, TPM_ALG_RSASSA );	/* scheme */
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u16 ( w, 2048 );	/* keyBits */
		efi_tpm2_put_u32 ( w, 0 );	/* exponent (default) */
		efi_tpm2_put_empty ( w );	/* unique */
	} else {
		efi_tpm2_put_u16 ( w, 24 );
		efi_tpm2_put_u16 ( w, TPM_ALG_ECC );
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u32 ( w, EFI_TPM2_AK_ATTRIBUTES );
		efi_tpm2_put_empty ( w );	/* authPolicy */
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* symmetric */
		efi_tpm2_put_u16 ( w, TPM_ALG_ECDSA );	/* scheme */
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u16 ( w, TPM_ECC_NIST_P256 );
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* kdf */
		efi_tpm2_put_empty ( w );	/* unique.x */
		efi_tpm2_put_empty ( w );	/* unique.y */
	}
}

/**
 * Build a standard endorsement key inPublic template
 *
 * @v w			Command
 * @v rsa		Use RSA-2048 instead of ECC P-256
 */
static void efi_tpm2_put_public_ek ( struct efi_tpm2_writer *w, int rsa ) {

	if ( rsa ) {
		efi_tpm2_put_u16 ( w, 314 );
		efi_tpm2_put_u16 ( w, EFI_TPM2_ALG_RSA );
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u32 ( w, EFI_TPM2_EK_ATTRIBUTES );
		efi_tpm2_put_u16 ( w, sizeof ( efi_tpm2_ek_policy ) );
		efi_tpm2_put ( w, efi_tpm2_ek_policy,
			       sizeof ( efi_tpm2_ek_policy ) );
		efi_tpm2_put_u16 ( w, TPM_ALG_AES );	/* symmetric */
		efi_tpm2_put_u16 ( w, 128 );	/* keyBits */
		efi_tpm2_put_u16 ( w, TPM_ALG_CFB );	/* mode */
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* scheme */
		efi_tpm2_put_u16 ( w, 2048 );	/* keyBits */
		efi_tpm2_put_u32 ( w, 0 );	/* exponent (default) */
		efi_tpm2_put_u16 ( w, 256 );	/* unique.rsa.size */
		efi_tpm2_put ( w, efi_tpm2_zeros, 256 );
	} else {
		efi_tpm2_put_u16 ( w, 122 );
		efi_tpm2_put_u16 ( w, TPM_ALG_ECC );
		efi_tpm2_put_u16 ( w, TPM_ALG_SHA256 );
		efi_tpm2_put_u32 ( w, EFI_TPM2_EK_ATTRIBUTES );
		efi_tpm2_put_u16 ( w, sizeof ( efi_tpm2_ek_policy ) );
		efi_tpm2_put ( w, efi_tpm2_ek_policy,
			       sizeof ( efi_tpm2_ek_policy ) );
		efi_tpm2_put_u16 ( w, TPM_ALG_AES );	/* symmetric */
		efi_tpm2_put_u16 ( w, 128 );	/* keyBits */
		efi_tpm2_put_u16 ( w, TPM_ALG_CFB );	/* mode */
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* scheme */
		efi_tpm2_put_u16 ( w, TPM_ECC_NIST_P256 );
		efi_tpm2_put_u16 ( w, TPM_ALG_NULL );	/* kdf */
		efi_tpm2_put_u16 ( w, 32 );	/* unique.x.size */
		efi_tpm2_put ( w, efi_tpm2_zeros, 32 );
		efi_tpm2_put_u16 ( w, 32 );	/* unique.y.size */
		efi_tpm2_put ( w, efi_tpm2_zeros, 32 );
	}
}

/**
 * Build a CreatePrimary command
 *
 * @v w			Command
 * @v hierarchy		Hierarchy handle
 * @v ek		Use the standard EK template instead of the AK template
 * @v rsa		Use RSA-2048 instead of ECC P-256
 */
static void efi_tpm2_put_create_primary ( struct efi_tpm2_writer *w,
					  uint32_t hierarchy, int ek,
					  int rsa ) {

	efi_tpm2_put_header ( w, TPM_ST_SESSIONS, TPM_CC_CreatePrimary );
	efi_tpm2_put_u32 ( w, hierarchy );
	efi_tpm2_put_password ( w );

	/* inSensitive: empty authValue and seedValue */
	efi_tpm2_put_u16 ( w, 4 );
	efi_tpm2_put_empty ( w );
	efi_tpm2_put_empty ( w );

	/* inPublic */
	if ( ek )
		efi_tpm2_put_public_ek ( w, rsa );
	else
		efi_tpm2_put_public_ak ( w, rsa );

	/* outsideInfo and creationPCR */
	efi_tpm2_put_empty ( w );
	efi_tpm2_put_u32 ( w, 0 );
}

/**
 * Create a primary attestation key
 *
 * @v rsa		Use RSA-2048 instead of ECC P-256
 * @ret handle		Transient object handle to fill in
 * @ret rc		Return status code
 */
static int efi_tpm2_create_primary ( int rsa, uint32_t *handle ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	uint8_t *response;
	int rc;

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_create_primary ( &w, TPM_RH_OWNER, 0, rsa );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );

	/* Submit command */
	if ( ( rc = efi_tpm2_submit ( &w, 4, &response, &params ) ) != 0 )
		return rc;

	/* Parse response */
	*handle = efi_tpm2_header_u32 ( response, 10 );
	rc = params.rc;
	free ( response );

	return rc;
}

/**
 * Make a transient object persistent
 *
 * @v handle		Transient object handle
 * @ret rc		Return status code
 */
static int efi_tpm2_evict ( uint32_t handle ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	uint8_t *response;
	int rc;

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_header ( &w, TPM_ST_SESSIONS, TPM_CC_EvictControl );
	efi_tpm2_put_u32 ( &w, TPM_RH_OWNER );
	efi_tpm2_put_u32 ( &w, handle );
	efi_tpm2_put_password ( &w );
	efi_tpm2_put_u32 ( &w, EFI_TPM2_AK_HANDLE );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );

	/* Submit command */
	if ( ( rc = efi_tpm2_submit ( &w, 0, &response, &params ) ) != 0 )
		return rc;

	/* Discard response */
	rc = params.rc;
	free ( response );

	return rc;
}

/**
 * Flush a transient object
 *
 * @v handle		Transient object handle
 */
static void efi_tpm2_flush ( uint32_t handle ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	uint8_t *response;
	int rc;

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_header ( &w, TPM_ST_NO_SESSIONS, TPM_CC_FlushContext );
	efi_tpm2_put_u32 ( &w, handle );
	if ( w.rc != 0 )
		return;
	efi_tpm2_put_trailer ( &w );

	/* Submit command, discarding any error */
	if ( ( rc = efi_tpm2_submit ( &w, 0, &response, &params ) ) != 0 )
		return;
	free ( response );
}

/*****************************************************************************
 *
 * TPM2B_PUBLIC parsing and SubjectPublicKeyInfo encoding
 *
 *****************************************************************************
 */

/**
 * Parse a TPM2B_PUBLIC public area
 *
 * @v data		Public area (TPMT_PUBLIC, without the TPM2B size)
 * @v len		Length of public area
 * @v pub		Parsed public area to fill in
 * @ret rc		Return status code
 */
static int efi_tpm2_parse_public ( const void *data, size_t len,
				   struct efi_tpm2_public *pub ) {
	struct efi_tpm2_reader public;
	const void *unique;
	const void *x;
	const void *y;
	size_t unique_len;
	size_t xlen;
	size_t ylen;
	uint16_t symmetric;
	uint16_t scheme;
	uint16_t curve;
	int rc;

	memset ( pub, 0, sizeof ( *pub ) );
	public.data = data;
	public.len = len;
	public.pos = 0;
	public.rc = 0;

	/* Fixed fields */
	pub->type = efi_tpm2_get_u16 ( &public );
	if ( efi_tpm2_get_u16 ( &public ) != TPM_ALG_SHA256 ) {
		rc = -ENOTSUP;
		goto err;
	}
	pub->attributes = efi_tpm2_get_u32 ( &public );
	efi_tpm2_get_2b ( &public, &unique_len );	/* authPolicy */
	if ( public.rc != 0 ) {
		rc = public.rc;
		goto err;
	}

	/* Parse type-specific parameters and unique area */
	if ( pub->type == TPM_ALG_ECC ) {
		symmetric = efi_tpm2_get_u16 ( &public );
		if ( symmetric != TPM_ALG_NULL ) {
			efi_tpm2_get_u16 ( &public );	/* keyBits */
			efi_tpm2_get_u16 ( &public );	/* mode */
		}
		scheme = efi_tpm2_get_u16 ( &public );
		if ( scheme != TPM_ALG_NULL )
			efi_tpm2_get_u16 ( &public );	/* hashAlg */
		curve = efi_tpm2_get_u16 ( &public );
		scheme = efi_tpm2_get_u16 ( &public );	/* kdf */
		if ( scheme != TPM_ALG_NULL )
			efi_tpm2_get_u16 ( &public );	/* hashAlg */
		x = efi_tpm2_get_2b ( &public, &xlen );
		y = efi_tpm2_get_2b ( &public, &ylen );
		if ( public.rc != 0 ) {
			rc = public.rc;
			goto err;
		}
		if ( ( curve != TPM_ECC_NIST_P256 ) ||
		     ( xlen != 32 ) || ( ylen != 32 ) ) {
			rc = -ENOTSUP;
			goto err;
		}
		pub->point[0] = 0x04;
		memcpy ( &pub->point[1], x, 32 );
		memcpy ( &pub->point[33], y, 32 );
	} else if ( pub->type == EFI_TPM2_ALG_RSA ) {
		symmetric = efi_tpm2_get_u16 ( &public );
		if ( symmetric != TPM_ALG_NULL ) {
			efi_tpm2_get_u16 ( &public );	/* keyBits */
			efi_tpm2_get_u16 ( &public );	/* mode */
		}
		scheme = efi_tpm2_get_u16 ( &public );
		if ( scheme != TPM_ALG_NULL )
			efi_tpm2_get_u16 ( &public );	/* hashAlg */
		efi_tpm2_get_u16 ( &public );	/* keyBits */
		efi_tpm2_get_u32 ( &public );	/* exponent */
		unique = efi_tpm2_get_2b ( &public, &unique_len );
		if ( public.rc != 0 ) {
			rc = public.rc;
			goto err;
		}
		if ( unique_len != 256 ) {
			rc = -ENOTSUP;
			goto err;
		}
		memcpy ( pub->modulus, unique, unique_len );
	} else {
		rc = -ENOTSUP;
		goto err;
	}

	return 0;

 err:
	return rc;
}

/**
 * Encode a public area as SubjectPublicKeyInfo DER
 *
 * @v pub		Parsed public area
 * @v spki		SubjectPublicKeyInfo buffer to fill in
 * @v spki_len		Length of SubjectPublicKeyInfo
 * @v type		Algorithm type to fill in
 * @ret rc		Return status code
 */
static int efi_tpm2_public_to_spki ( const struct efi_tpm2_public *pub,
				     uint8_t *spki, size_t *spki_len,
				     enum efi_tpm2_ak_type *type ) {
	static const uint8_t ecc_prefix[] = {
		0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48,
		0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
		0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
	};
	static const uint8_t rsa_prefix[] = {
		0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a,
		0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
		0x00, 0x03, 0x82, 0x01, 0x0f, 0x00, 0x30, 0x82, 0x01,
		0x0a, 0x02, 0x82, 0x01, 0x01, 0x00,
	};
	static const uint8_t rsa_suffix[] = {
		0x02, 0x03, 0x01, 0x00, 0x01,
	};
	size_t len;

	if ( pub->type == TPM_ALG_ECC ) {
		len = ( sizeof ( ecc_prefix ) + sizeof ( pub->point ) );
		if ( len > *spki_len )
			return -ENOSPC;
		memcpy ( spki, ecc_prefix, sizeof ( ecc_prefix ) );
		memcpy ( &spki[sizeof ( ecc_prefix )], pub->point,
			 sizeof ( pub->point ) );
		*type = EFI_TPM2_AK_ECC_P256;
	} else if ( pub->type == EFI_TPM2_ALG_RSA ) {
		len = ( sizeof ( rsa_prefix ) + sizeof ( pub->modulus ) +
			sizeof ( rsa_suffix ) );
		if ( len > *spki_len )
			return -ENOSPC;
		memcpy ( spki, rsa_prefix, sizeof ( rsa_prefix ) );
		memcpy ( &spki[sizeof ( rsa_prefix )], pub->modulus,
			 sizeof ( pub->modulus ) );
		memcpy ( &spki[ sizeof ( rsa_prefix ) +
				sizeof ( pub->modulus ) ], rsa_suffix,
			 sizeof ( rsa_suffix ) );
		*type = EFI_TPM2_AK_RSA2048;
	} else {
		return -ENOTSUP;
	}
	*spki_len = len;

	return 0;
}

/**
 * Read and parse a public area
 *
 * @v handle		Object handle
 * @v pub		Parsed public area to fill in
 * @v params		Response parameters to fill in (positioned after outPublic)
 * @v response		Response buffer to fill in (caller must free)
 * @ret rc		Return status code
 */
static int efi_tpm2_read_public ( uint32_t handle,
				  struct efi_tpm2_public *pub,
				  struct efi_tpm2_reader *params,
				  uint8_t **response ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	const void *data;
	size_t len;
	int rc;

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_header ( &w, TPM_ST_NO_SESSIONS, TPM_CC_ReadPublic );
	efi_tpm2_put_u32 ( &w, handle );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );

	/* Submit command */
	if ( ( rc = efi_tpm2_submit ( &w, 0, response, params ) ) != 0 )
		return rc;

	/* Parse outPublic */
	data = efi_tpm2_get_2b ( params, &len );
	if ( ! data ) {
		rc = params->rc;
		goto err;
	}
	if ( ( rc = efi_tpm2_parse_public ( data, len, pub ) ) != 0 )
		goto err;

	return 0;

 err:
	free ( *response );
	*response = NULL;
	return rc;
}

/*****************************************************************************
 *
 * Endorsement key acquisition
 *
 *****************************************************************************
 */

/**
 * Check that a public key has standard endorsement key attributes
 *
 * @v pub		Parsed public area
 * @ret rc		Return status code
 */
static int efi_tpm2_ek_check_attributes ( const struct efi_tpm2_public *pub ) {

	if ( ( pub->attributes & ~EFI_TPM2_USER_WITH_AUTH ) !=
	     EFI_TPM2_EK_ATTRIBUTES ) {
		DBGC ( efi_tpm2_protocol, "TPM2 object attributes %#08x are "
		       "not standard EK attributes\n", pub->attributes );
		return -ENOTSUP;
	}

	return 0;
}

/**
 * Create a transient standard endorsement key and read its public area
 *
 * @v rsa		Use RSA-2048 instead of ECC P-256
 * @v pub		Parsed public area to fill in
 * @ret rc		Return status code
 */
static int efi_tpm2_create_ek ( int rsa, struct efi_tpm2_public *pub ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	const void *data;
	size_t len;
	uint8_t *response;
	uint32_t handle;
	int rc;

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_create_primary ( &w, TPM_RH_ENDORSEMENT, 1, rsa );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );

	/* Submit command */
	if ( ( rc = efi_tpm2_submit ( &w, 4, &response, &params ) ) != 0 )
		return rc;

	/* Read outPublic, then flush the transient handle immediately */
	handle = efi_tpm2_header_u32 ( response, 10 );
	data = efi_tpm2_get_2b ( &params, &len );
	rc = ( data ? 0 : params.rc );
	efi_tpm2_flush ( handle );
	if ( rc == 0 )
		rc = efi_tpm2_parse_public ( data, len, pub );
	free ( response );

	return rc;
}

/**
 * Read the endorsement key public key
 *
 * @v spki		SubjectPublicKeyInfo buffer to fill in
 * @v spki_len		Length of SubjectPublicKeyInfo
 * @v type		Algorithm type to fill in
 * @ret rc		Return status code
 *
 * Uses the standard persistent EK handles when a valid EK is stored
 * there, otherwise derives a standard EK in the endorsement hierarchy
 * and discards the transient object.
 */
int efi_tpm2_ek_public ( uint8_t *spki, size_t *spki_len,
			 enum efi_tpm2_ak_type *type ) {
	static const uint32_t handles[] = {
		EFI_TPM2_EK_HANDLE_RSA,
		EFI_TPM2_EK_HANDLE_ECC,
	};
	struct efi_tpm2_public pub;
	struct efi_tpm2_reader params;
	uint8_t *response;
	unsigned int i;
	int last_rc = -ENOENT;
	int rc;

	/* Prefer a standard persistent endorsement key */
	for ( i = 0 ; i < ( sizeof ( handles ) / sizeof ( handles[0] ) ) ; i++ ) {
		rc = efi_tpm2_read_public ( handles[i], &pub, &params,
					    &response );
		if ( rc != 0 ) {
			DBGC ( efi_tpm2_protocol, "TPM2 EK handle %#08x: %s\n",
			       ( unsigned int ) handles[i], strerror ( rc ) );
			last_rc = rc;
			continue;
		}
		free ( response );
		if ( ( rc = efi_tpm2_ek_check_attributes ( &pub ) ) != 0 ) {
			last_rc = rc;
			continue;
		}
		if ( ( rc = efi_tpm2_public_to_spki ( &pub, spki, spki_len,
						     type ) ) != 0 ) {
			last_rc = rc;
			continue;
		}
		return 0;
	}

	/* Otherwise derive a temporary standard EK, ECC first */
	for ( i = 0 ; i < 2 ; i++ ) {
		if ( ( rc = efi_tpm2_create_ek ( i, &pub ) ) != 0 ) {
			DBGC ( efi_tpm2_protocol, "TPM2 could not create %s "
			       "EK: %s\n", ( i ? "RSA" : "ECC" ),
			       strerror ( rc ) );
			last_rc = rc;
			continue;
		}
		if ( ( rc = efi_tpm2_public_to_spki ( &pub, spki, spki_len,
						     type ) ) != 0 ) {
			last_rc = rc;
			continue;
		}
		return 0;
	}

	return last_rc;
}

/**
 * Compute the SHA-256 fingerprint of the endorsement key certificate
 *
 * @v type		Endorsement key algorithm type
 * @v digest		SHA-256 digest to fill in (32 bytes)
 * @ret rc		Return status code
 *
 * The certificate is read from the standard NV index in chunks and
 * hashed incrementally.  A missing or unreadable certificate returns
 * an error so the caller can omit the optional fingerprint.
 */
int efi_tpm2_ek_cert_fingerprint ( enum efi_tpm2_ak_type type,
				   uint8_t *digest ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	struct efi_tpm2_reader public;
	const void *data;
	uint8_t *response;
	void *ctx;
	size_t len;
	size_t policy_len;
	uint32_t index;
	uint16_t data_size;
	uint16_t offset;
	uint16_t chunk;
	int rc;

	/* Select the certificate NV index */
	index = ( ( type == EFI_TPM2_AK_ECC_P256 ) ?
		  EFI_TPM2_EK_CERT_ECC : EFI_TPM2_EK_CERT_RSA );

	/* Query the NV index public area */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_header ( &w, TPM_ST_NO_SESSIONS, TPM_CC_NV_ReadPublic );
	efi_tpm2_put_u32 ( &w, index );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );
	if ( ( rc = efi_tpm2_submit ( &w, 0, &response, &params ) ) != 0 )
		return rc;

	/* Parse TPMS_NV_PUBLIC */
	data = efi_tpm2_get_2b ( &params, &len );
	if ( ! data ) {
		rc = params.rc;
		goto err_response;
	}
	public.data = data;
	public.len = len;
	public.pos = 0;
	public.rc = 0;
	if ( efi_tpm2_get_u32 ( &public ) != index ) {
		rc = -ENOENT;
		goto err_response;
	}
	efi_tpm2_get_u16 ( &public );	/* nameAlg */
	efi_tpm2_get_u32 ( &public );	/* attributes */
	efi_tpm2_get_2b ( &public, &policy_len );	/* authPolicy */
	data_size = efi_tpm2_get_u16 ( &public );
	if ( public.rc != 0 ) {
		rc = public.rc;
		goto err_response;
	}
	if ( ( data_size == 0 ) || ( data_size > EFI_TPM2_EK_CERT_MAX ) ) {
		rc = -ENOSPC;
		goto err_response;
	}
	free ( response );
	response = NULL;

	/* Hash the DER certificate in NV read chunks */
	ctx = malloc ( sha256_algorithm.ctxsize );
	if ( ! ctx )
		return -ENOMEM;
	digest_init ( &sha256_algorithm, ctx );
	offset = 0;
	while ( offset < data_size ) {
		chunk = ( data_size - offset );
		if ( chunk > EFI_TPM2_NV_READ_CHUNK )
			chunk = EFI_TPM2_NV_READ_CHUNK;
		memset ( &w, 0, sizeof ( w ) );
		w.data = cmd;
		w.cap = sizeof ( cmd );
		efi_tpm2_put_header ( &w, TPM_ST_SESSIONS, TPM_CC_NV_Read );
		efi_tpm2_put_u32 ( &w, index );	/* authHandle */
		efi_tpm2_put_u32 ( &w, index );	/* nvIndex */
		efi_tpm2_put_password ( &w );
		efi_tpm2_put_u16 ( &w, chunk );	/* size */
		efi_tpm2_put_u16 ( &w, offset );	/* offset */
		if ( w.rc != 0 ) {
			rc = w.rc;
			goto err_ctx;
		}
		efi_tpm2_put_trailer ( &w );
		if ( ( rc = efi_tpm2_submit ( &w, 0, &response,
					       &params ) ) != 0 )
			goto err_ctx;
		data = efi_tpm2_get_2b ( &params, &len );
		if ( ! data ) {
			rc = params.rc;
			free ( response );
			goto err_ctx;
		}
		if ( ( len == 0 ) || ( len > chunk ) ) {
			free ( response );
			rc = -EIO;
			goto err_ctx;
		}
		digest_update ( &sha256_algorithm, ctx, data, len );
		free ( response );
		response = NULL;
		offset += ( uint16_t ) len;
	}
	digest_final ( &sha256_algorithm, ctx, digest );
	free ( ctx );

	return 0;

 err_ctx:
	free ( ctx );
	return rc;

 err_response:
	free ( response );
	return rc;
}

/*****************************************************************************
 *
 * Attestation key creation
 *
 *****************************************************************************
 */

/**
 * Create the persistent attestation key
 *
 * @v created		Set to 1 if a key was created, 0 if one existed
 * @ret rc		Return status code
 *
 * Idempotent: an existing attestation key is left untouched.  ECC
 * P-256 is preferred; RSA-2048 is used only if the TPM refuses ECC.
 */
int efi_tpm2_ak_create ( int *created ) {
	struct efi_tpm2_public pub;
	struct efi_tpm2_reader params;
	uint8_t *response;
	uint32_t handle;
	int rc;

	/* Leave an existing key untouched */
	*created = 0;
	rc = efi_tpm2_read_public ( EFI_TPM2_AK_HANDLE, &pub, &params,
				    &response );
	if ( rc == 0 ) {
		free ( response );
		DBGC ( efi_tpm2_protocol, "TPM2 attestation key already "
		       "present\n" );
		return 0;
	}
	if ( rc != -ENOENT )
		return rc;

	/* Create an ECC P-256 key in the TPM, falling back to RSA */
	if ( ( rc = efi_tpm2_create_primary ( 0, &handle ) ) != 0 ) {
		DBGC ( efi_tpm2_protocol, "TPM2 could not create ECC key: "
		       "%s\n", strerror ( rc ) );
		if ( ( rc = efi_tpm2_create_primary ( 1, &handle ) ) != 0 ) {
			DBGC ( efi_tpm2_protocol, "TPM2 could not create RSA "
			       "key: %s\n", strerror ( rc ) );
			return rc;
		}
	}

	/* Make the key persistent, then release the transient handle */
	rc = efi_tpm2_evict ( handle );
	efi_tpm2_flush ( handle );
	if ( rc != 0 ) {
		DBGC ( efi_tpm2_protocol, "TPM2 could not persist key: %s\n",
		       strerror ( rc ) );
		return rc;
	}
	*created = 1;
	DBGC ( efi_tpm2_protocol, "TPM2 attestation key created and "
	       "persisted\n" );

	return 0;
}

/**
 * Export the attestation key public key
 *
 * @v spki		SubjectPublicKeyInfo buffer to fill in
 * @v spki_len		Length of SubjectPublicKeyInfo
 * @v name		TPM2B_NAME buffer to fill in
 * @v name_len		Length of TPM2B_NAME
 * @v type		Algorithm type to fill in
 * @ret rc		Return status code
 */
int efi_tpm2_ak_public ( uint8_t *spki, size_t *spki_len,
			 uint8_t *name, size_t *name_len,
			 enum efi_tpm2_ak_type *type ) {
	struct efi_tpm2_public pub;
	struct efi_tpm2_reader params;
	uint8_t *response;
	const void *obj_name;
	size_t obj_name_len;
	int rc;

	/* Read public area */
	if ( ( rc = efi_tpm2_read_public ( EFI_TPM2_AK_HANDLE, &pub, &params,
					   &response ) ) != 0 )
		return rc;

	/* Parse name */
	obj_name = efi_tpm2_get_2b ( &params, &obj_name_len );
	if ( ! obj_name ) {
		rc = params.rc;
		goto done;
	}
	if ( ( obj_name_len != ( 2 + 32 ) ) ||
	     ( ( ( const uint8_t * ) obj_name )[0] != 0x00 ) ||
	     ( ( ( const uint8_t * ) obj_name )[1] !=
	       EFI_TPM2_NAME_SHA256 ) ) {
		rc = -ENOTSUP;
		goto done;
	}

	/* Construct SubjectPublicKeyInfo */
	if ( ( rc = efi_tpm2_public_to_spki ( &pub, spki, spki_len,
					      type ) ) != 0 )
		goto done;

	/* Copy TPM2B_NAME */
	if ( obj_name_len > *name_len ) {
		rc = -ENOSPC;
		goto done;
	}
	memcpy ( name, obj_name, obj_name_len );
	*name_len = obj_name_len;

	rc = 0;

 done:
	free ( response );
	return rc;
}

/*****************************************************************************
 *
 * Quote
 *
 *****************************************************************************
 */

/**
 * Encode an ECDSA signature integer (DER)
 *
 * @v out		Output buffer
 * @v value		Integer value
 * @v len		Length of integer value
 * @ret len		Length of DER encoding
 */
static size_t efi_tpm2_put_der_integer ( uint8_t *out, const uint8_t *value,
					 size_t len ) {

	/* Strip leading zeroes, keeping at least one octet */
	while ( ( len > 1 ) && ( value[0] == 0 ) ) {
		value++;
		len--;
	}

	/* Prefix an extra zero octet if the value is negative */
	out[0] = 0x02;
	if ( value[0] & 0x80 ) {
		out[1] = ( len + 1 );
		out[2] = 0x00;
		memcpy ( &out[3], value, len );
		return ( 3 + len );
	}
	out[1] = len;
	memcpy ( &out[2], value, len );

	return ( 2 + len );
}

/**
 * Encode an ECDSA signature (DER)
 *
 * @v out		Output buffer
 * @v out_len		Length of output buffer to fill in
 * @v r			Signature r value
 * @v r_len		Length of r
 * @v s			Signature s value
 * @v s_len		Length of s
 * @ret rc		Return status code
 */
static int efi_tpm2_put_der_signature ( uint8_t *out, size_t *out_len,
					const uint8_t *r, size_t r_len,
					const uint8_t *s, size_t s_len ) {
	uint8_t body[80];
	size_t r_encoded;
	size_t s_encoded;
	size_t content;

	/* Sanity check */
	if ( ( r_len < 1 ) || ( r_len > 33 ) ||
	     ( s_len < 1 ) || ( s_len > 33 ) )
		return -EIO;

	/* Encode integers */
	r_encoded = efi_tpm2_put_der_integer ( body, r, r_len );
	s_encoded = efi_tpm2_put_der_integer ( ( body + r_encoded ), s, s_len );
	content = ( r_encoded + s_encoded );
	if ( content > 0x7f )
		return -EIO;

	/* Encode sequence */
	if ( ( 2 + content ) > *out_len )
		return -ENOSPC;
	out[0] = 0x30;
	out[1] = content;
	memcpy ( &out[2], body, content );
	*out_len = ( 2 + content );

	return 0;
}


/**
 * Validate a quotation
 *
 * @v quote		TPMS_ATTEST
 * @v len		Length of TPMS_ATTEST
 * @ret rc		Return status code
 *
 * Confirms that the TPM quoted this platform's requested PCR bank and
 * selection, rather than merely trusting that it did.
 */
static int efi_tpm2_validate_quote ( const void *quote, size_t len ) {
	struct efi_tpm2_reader r;
	const uint8_t *size;
	const void *select;
	const void *digest;
	size_t select_size;
	size_t digest_len;

	/* Initialise reader */
	r.data = quote;
	r.len = len;
	r.pos = 0;
	r.rc = 0;

	/* Check magic and attestation type */
	if ( efi_tpm2_get_u32 ( &r ) != 0xff544347 )
		return -EIO;
	if ( efi_tpm2_get_u16 ( &r ) != 0x8018 )
		return -EIO;

	/* Skip qualifiedSigner, extraData, clockInfo and firmwareVersion */
	efi_tpm2_get_2b ( &r, &digest_len );
	efi_tpm2_get_2b ( &r, &digest_len );
	efi_tpm2_get ( &r, 17 );
	efi_tpm2_get ( &r, 8 );

	/* Check PCR selection */
	if ( efi_tpm2_get_u32 ( &r ) != 1 )
		return -EIO;
	if ( efi_tpm2_get_u16 ( &r ) != TPM_ALG_SHA256 )
		return -EIO;
	size = efi_tpm2_get ( &r, 1 );
	if ( ! size )
		return -EIO;
	select_size = *size;
	select = efi_tpm2_get ( &r, select_size );
	if ( ! select )
		return -EIO;
	if ( ( select_size != sizeof ( efi_tpm2_pcr_select ) ) ||
	     ( memcmp ( select, efi_tpm2_pcr_select, select_size ) != 0 ) )
		return -EIO;

	/* Check PCR digest */
	digest = efi_tpm2_get_2b ( &r, &digest_len );
	if ( ! digest || ( digest_len != 32 ) )
		return -EIO;

	return 0;
}

/**
 * Quote PCR 0, 2, 4 and 7 with the attestation key
 *
 * @v nonce		Qualifying data
 * @v nonce_len		Length of qualifying data
 * @v quote		TPMS_ATTEST buffer to fill in
 * @v quote_len		Length of TPMS_ATTEST
 * @v signature		Signature buffer to fill in
 * @v signature_len	Length of signature
 * @ret rc		Return status code
 *
 * The PCR digest and the signature are produced by a single TPM call,
 * so no PCR can change in between.  The qualifying data is placed in
 * extraData verbatim.
 */
int efi_tpm2_quote ( const void *nonce, size_t nonce_len,
		     void *quote, size_t *quote_len,
		     void *signature, size_t *signature_len ) {
	uint8_t cmd[EFI_TPM2_CMD_MAX];
	struct efi_tpm2_writer w;
	struct efi_tpm2_reader params;
	struct efi_tpm2_public pub;
	uint8_t *response;
	const uint8_t *attest;
	const void *r;
	const void *s;
	size_t attest_len;
	size_t r_len;
	size_t s_len;
	size_t len;
	uint16_t algorithm;
	int rc;

	/* Sanity check */
	if ( ( nonce_len < 1 ) || ( nonce_len > 64 ) )
		return -EINVAL;

	/* Determine the signature algorithm from the AK */
	if ( ( rc = efi_tpm2_read_public ( EFI_TPM2_AK_HANDLE, &pub,
					   &params, &response ) ) != 0 )
		return rc;
	free ( response );

	/* Build command */
	memset ( &w, 0, sizeof ( w ) );
	w.data = cmd;
	w.cap = sizeof ( cmd );
	efi_tpm2_put_header ( &w, TPM_ST_SESSIONS, TPM_CC_Quote );
	efi_tpm2_put_u32 ( &w, EFI_TPM2_AK_HANDLE );
	efi_tpm2_put_password ( &w );
	efi_tpm2_put_u16 ( &w, nonce_len );
	efi_tpm2_put ( &w, nonce, nonce_len );
	efi_tpm2_put_u16 ( &w, ( ( pub.type == TPM_ALG_ECC ) ?
				 TPM_ALG_ECDSA : TPM_ALG_RSASSA ) );
	efi_tpm2_put_u16 ( &w, TPM_ALG_SHA256 );
	efi_tpm2_put_u32 ( &w, 1 );		/* Selection count */
	efi_tpm2_put_u16 ( &w, TPM_ALG_SHA256 );
	efi_tpm2_put_u8 ( &w, sizeof ( efi_tpm2_pcr_select ) );
	efi_tpm2_put ( &w, efi_tpm2_pcr_select,
		       sizeof ( efi_tpm2_pcr_select ) );
	if ( w.rc != 0 )
		return w.rc;
	efi_tpm2_put_trailer ( &w );

	/* Submit command */
	if ( ( rc = efi_tpm2_submit ( &w, 0, &response, &params ) ) != 0 )
		return rc;

	/* Parse quotation */
	attest = efi_tpm2_get_2b ( &params, &attest_len );
	algorithm = efi_tpm2_get_u16 ( &params );
	efi_tpm2_get_u16 ( &params );		/* hash algorithm */
	if ( params.rc != 0 ) {
		rc = params.rc;
		goto done;
	}
	if ( ( algorithm != ( ( pub.type == TPM_ALG_ECC ) ?
			       TPM_ALG_ECDSA : TPM_ALG_RSASSA ) ) ) {
		rc = -EIO;
		goto done;
	}
	if ( attest_len > *quote_len ) {
		rc = -ENOSPC;
		goto done;
	}
	if ( ( rc = efi_tpm2_validate_quote ( attest, attest_len ) ) != 0 ) {
		DBGC ( efi_tpm2_protocol, "TPM2 invalid quotation\n" );
		goto done;
	}
	memcpy ( quote, attest, attest_len );
	*quote_len = attest_len;

	/* Encode signature */
	if ( pub.type == TPM_ALG_ECC ) {

		/* Convert (r, s) to an ASN.1 DER sequence */
		r = efi_tpm2_get_2b ( &params, &r_len );
		s = efi_tpm2_get_2b ( &params, &s_len );
		if ( params.rc != 0 ) {
			rc = params.rc;
			goto done;
		}
		if ( ( rc = efi_tpm2_put_der_signature ( signature,
							 signature_len,
							 r, r_len,
							 s, s_len ) ) != 0 )
			goto done;
	} else {

		/* Raw PKCS#1 v1.5 signature */
		r = efi_tpm2_get_2b ( &params, &len );
		if ( params.rc != 0 ) {
			rc = params.rc;
			goto done;
		}
		if ( len > *signature_len ) {
			rc = -ENOSPC;
			goto done;
		}
		memcpy ( signature, r, len );
		*signature_len = len;
	}

	rc = 0;

 done:
	free ( response );
	return rc;
}
