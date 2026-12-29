/*
 * Copyright (C) 2026 hexchora-firmware project contributors.
 *
 * Permission is hereby granted, free of charge, to any person
 * obtaining a copy of this software and associated documentation
 * files (the "Software"), to deal in the Software without
 * restriction, including without limitation the rights to use, copy,
 * modify, merge, publish, distribute, sublicense, and/or sell copies
 * of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be
 * included in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
 * EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
 * MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
 * NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
 * BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
 * ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
 * CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

FILE_LICENCE ( BSD2 );
FILE_SECBOOT ( PERMITTED );

#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <assert.h>
#include <byteswap.h>
#include <ipxe/acpi.h>
#include <ipxe/nvmetcp.h>
#include <ipxe/nbct.h>

/** @file
 *
 * NVMe boot credentials table (NBCT)
 *
 * After sanboot mounts an NVMe-oF disk, the firmware writes session
 * authentication credentials (DH-HMAC-CHAP secret, host NQN) to the
 * custom ACPI table NBCT so the kernel/initramfs handoff stage can
 * read them and attach each connection with `nvme connect`
 * (--nkey/--hostnqn), avoiding a second network fetch of credentials
 * on the kernel side.
 *
 * The table holds session-scoped assets: it exists only in memory (the
 * ACPI table), is never persisted to NVRAM, and disappears with the
 * boot session, matching the stateless-disk principle. The design
 * follows iBFT's acpi_model registration pattern (iSCSI sessions are
 * registered via acpi_describe, and efi_block_describe triggers
 * acpi_install reinstallation); records use fixed-width structures so
 * initramfs can parse fixed offsets with POSIX sh + dd.
 */

/** NBCT table signature */
#define NBCT_SIGNATURE ACPI_SIGNATURE ( 'N', 'B', 'C', 'T' )

/** Length of each NBCT entry (fixed, for initramfs dd parsing) */
#define NBCT_ENTRY_LEN 1152

/** NBCT entry field lengths (including NUL terminator) */
#define NBCT_TRADDR_LEN 128
#define NBCT_TRSVCID_LEN 16
#define NBCT_NQN_LEN 256
#define NBCT_HOSTNQN_LEN 256
#define NBCT_SECRET_LEN 320
#define NBCT_TLS_TRSVCID_LEN 16
#define NBCT_TLS_PSK_LEN 132

/** NBCT table body header */
struct nbct_header {
	/** Number of entries */
	uint8_t count;
	/** Reserved */
	uint8_t reserved[3];
} __attribute__ (( packed ));

/** NBCT entry (one per NVMe/TCP session) */
struct nbct_entry {
	/** Entry index */
	uint16_t index;
	/** Reserved */
	uint16_t reserved;
	/** Transport address (target host or IP) */
	char traddr[NBCT_TRADDR_LEN];
	/** Transport service id (port) */
	char trsvcid[NBCT_TRSVCID_LEN];
	/** Subsystem NQN */
	char nqn[NBCT_NQN_LEN];
	/** Host NQN */
	char hostnqn[NBCT_HOSTNQN_LEN];
	/** DH-HMAC-CHAP secret (empty if unauthenticated) */
	char secret[NBCT_SECRET_LEN];
	/** Kernel-side TLS port (empty if TLS not requested) */
	char tls_trsvcid[NBCT_TLS_TRSVCID_LEN];
	/** TLS pre-shared key, hex (empty if TLS not requested) */
	char tls_psk[NBCT_TLS_PSK_LEN];
} __attribute__ (( packed ));

/**
 * Check whether a NBCT descriptor is complete
 *
 * @v desc		ACPI descriptor
 * @ret rc		Return status code
 */
static int nbct_complete ( struct acpi_descriptor *desc ) {
	struct nvmetcp_session *nvmetcp =
		container_of ( desc, struct nvmetcp_session, desc );

	/* Fail if the session has no subsystem NQN yet */
	if ( ! nvmetcp->subsystem_nqn )
		return -EAGAIN;

	return 0;
}

/**
 * Copy one NBCT string field
 *
 * @v field		Destination field
 * @v field_len		Destination field size including NUL
 * @v value		Source string, or NULL
 * @v name		Field name for diagnostics
 * @ret rc		Return status code
 */
static int nbct_set_string ( char *field, size_t field_len, const char *value,
			     const char *name ) {

	if ( ! value )
		return 0;
	if ( strlen ( value ) >= field_len ) {
		DBG ( "NBCT %s too long\n", name );
		return -ENOSPC;
	}
	snprintf ( field, field_len, "%s", value );
	return 0;
}

/**
 * Install NBCT table
 *
 * @v install		Table installation method
 * @ret rc		Return status code
 */
static int nbct_install ( int ( * install ) ( struct acpi_header *acpi ) ) {
	struct nvmetcp_session *nvmetcp;
	struct acpi_header *acpi;
	struct nbct_header *hdr;
	struct nbct_entry *entry;
	unsigned int count = 0;
	unsigned int i;
	size_t len;
	int rc;

	/* The initramfs parses entries by fixed offset, so the packed body
	 * must stay within the fixed per-entry stride. */
	build_assert ( sizeof ( struct nbct_entry ) <= NBCT_ENTRY_LEN );

	/* Count sessions */
	list_for_each_entry ( nvmetcp, &nbct_model.descs, desc.list )
		count++;
	if ( ! count )
		return 0;

	/* Allocate table */
	len = ( sizeof ( *acpi ) + sizeof ( *hdr ) +
		( count * NBCT_ENTRY_LEN ) );
	acpi = zalloc ( len );
	if ( ! acpi )
		return -ENOMEM;

	/* Fill in ACPI header */
	acpi->signature = cpu_to_le32 ( NBCT_SIGNATURE );
	acpi->length = cpu_to_le32 ( len );
	acpi->revision = 1;
	memcpy ( acpi->oem_id, "NBCT", 4 );
	memcpy ( acpi->oem_table_id, "iPXE", 4 );

	/* Fill in entries */
	hdr = ( ( void * ) acpi ) + sizeof ( *acpi );
	hdr->count = count;
	i = 0;
	list_for_each_entry ( nvmetcp, &nbct_model.descs, desc.list ) {
		entry = ( ( void * ) ( hdr + 1 ) + ( i * NBCT_ENTRY_LEN ) );
		entry->index = cpu_to_le16 ( i );
		snprintf ( entry->trsvcid, sizeof ( entry->trsvcid ), "%d",
			   nvmetcp->target_port );
		if ( ( rc = nbct_set_string ( entry->traddr,
					      sizeof ( entry->traddr ),
					      nvmetcp->target_host,
					      "traddr" ) ) != 0 )
			goto err_fill;
		if ( ( rc = nbct_set_string ( entry->nqn, sizeof ( entry->nqn ),
					      nvmetcp->subsystem_nqn,
					      "nqn" ) ) != 0 )
			goto err_fill;
		if ( ( rc = nbct_set_string ( entry->hostnqn,
					      sizeof ( entry->hostnqn ),
					      nvmetcp->host_nqn,
					      "hostnqn" ) ) != 0 )
			goto err_fill;
		if ( ( rc = nbct_set_string ( entry->secret,
					      sizeof ( entry->secret ),
					      nvmetcp->secret,
					      "secret" ) ) != 0 )
			goto err_fill;
		if ( ( rc = nbct_set_string ( entry->tls_trsvcid,
					      sizeof ( entry->tls_trsvcid ),
					      nvmetcp->tls_trsvcid,
					      "tls_trsvcid" ) ) != 0 )
			goto err_fill;
		if ( ( rc = nbct_set_string ( entry->tls_psk,
					      sizeof ( entry->tls_psk ),
					      nvmetcp->tls_psk,
					      "tls_psk" ) ) != 0 )
			goto err_fill;
		i++;
	}

	/* Install ACPI table */
	if ( ( rc = install ( acpi ) ) != 0 ) {
		DBG ( "NBCT could not install: %s\n", strerror ( rc ) );
		free ( acpi );
		return rc;
	}

	free ( acpi );
	return 0;

 err_fill:
	free ( acpi );
	return rc;
}

/* Test-only entry point for the table builder */
int nbct_test_install ( int ( * install ) ( struct acpi_header *acpi ) ) {

	return nbct_install ( install );
}

/** NBCT model */
struct acpi_model nbct_model __acpi_model = {
	.descs = LIST_HEAD_INIT ( nbct_model.descs ),
	.complete = nbct_complete,
	.install = nbct_install,
};
