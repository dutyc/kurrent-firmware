/*
 * Copyright (C) 2026 hexchora-firmware project contributors.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; version 2 of the
 * License.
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
 * NVMe-over-TCP protocol self-tests: PDU structure layout and
 * Identify Namespace data parsing.
 */

FILE_LICENCE ( GPL2_ONLY );

/* Forcibly enable assertions */
#undef NDEBUG

/* Identify errors as coming from this file */
#undef ERRFILE
#define ERRFILE ERRFILE_nvmetcp_test

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <errno.h>
#include <ipxe/test.h>
#include <byteswap.h>
#include <ipxe/iobuf.h>
#include <ipxe/list.h>
#include <ipxe/nbct.h>
#include <ipxe/nvmetcp.h>
#include <ipxe/uri.h>

#include <ipxe/base64.h>
#include <ipxe/crc32.h>
#include <ipxe/hmac.h>
#include <ipxe/sha256.h>
#include <ipxe/sha512.h>
#include <ipxe/xfer.h>
#include <ipxe/settings.h>

/* Test-only forwarders onto the driver's static receive path */
struct xfer_metadata;
extern int nvmetcp_test_rx_header ( struct nvmetcp_session *nvmetcp,
				    struct nvmetcp_rx *rx );
extern int nvmetcp_test_socket_deliver ( struct nvmetcp_session *nvmetcp,
					 struct io_buffer *iobuf,
					 struct nvmetcp_rx *rx,
					 struct xfer_metadata *meta );
extern int nvmetcp_test_parse_root_path ( struct nvmetcp_session *nvmetcp,
					  struct uri *uri );
extern int nvmetcp_test_set_host_nqn ( struct nvmetcp_session *nvmetcp );
extern int nvmetcp_test_tx_connect ( struct nvmetcp_session *nvmetcp,
				     struct interface *socket,
				     unsigned int qid );
extern size_t nvmetcp_test_device_uri ( const struct nvmetcp_session *nvmetcp,
					char *buf, size_t len );
extern void nvmetcp_test_tx_resume ( struct nvmetcp_session *nvmetcp );
extern int sbenroll_esl_contains ( const void *data, size_t data_len,
				   const void *esl, size_t len );
extern int sbenroll_esls_all_present ( const void *data, size_t data_len,
				       const void *const *esls,
				       const size_t *lens,
				       unsigned int count );

/* Forward declaration */
struct self_test nvmetcp_test __self_test;

/**
 * Report a valid Identify Namespace data parsing test
 *
 * @v nsze		Namespace size (logical blocks)
 * @v flbas		FLBAS value
 * @v lbads		LBA data size exponent (LBAF[fmt].ds)
 * @v blksize		Expected block size
 * @v max_count		Expected maximum transfer count
 */
static void identify_ns_ok ( uint64_t nsze, uint8_t flbas, uint8_t lbads,
			     size_t blksize, unsigned int max_count ) {
	static uint8_t data[NVME_IDENTIFY_DATA_SIZE];
	struct block_device_capacity capacity;
	unsigned int i;

	/* Construct Identify Namespace data */
	memset ( data, 0, sizeof ( data ) );
	/* NSZE (little-endian u64 at offset 0) */
	for ( i = 0; i < sizeof ( nsze ); i++ )
		data[i] = ( nsze >> ( 8 * i ) );
	/* FLBAS (format index in low nibble, at offset 26) */
	data[26] = flbas;
	/* LBAF[fmt].ds (at offset 128 + fmt*4 + 2) */
	data[128 + ( ( flbas & 0x0f ) * 4 ) + 2] = lbads;

	/* Parse and validate */
	ok ( nvmetcp_identify_ns ( data, &capacity ) == 0 );
	ok ( capacity.blocks == nsze );
	ok ( capacity.blksize == blksize );
	ok ( capacity.max_count == max_count );
}

/**
 * Report an invalid Identify Namespace data parsing test
 *
 * @v nsze		Namespace size (logical blocks)
 * @v flbas		FLBAS value
 * @v lbads		LBA data size exponent (LBAF[fmt].ds)
 */
static void identify_ns_fail ( uint64_t nsze, uint8_t flbas, uint8_t lbads ) {
	static uint8_t data[NVME_IDENTIFY_DATA_SIZE];
	struct block_device_capacity capacity;
	unsigned int i;

	/* Construct Identify Namespace data */
	memset ( data, 0, sizeof ( data ) );
	for ( i = 0; i < sizeof ( nsze ); i++ )
		data[i] = ( nsze >> ( 8 * i ) );
	data[26] = flbas;
	data[128 + ( ( flbas & 0x0f ) * 4 ) + 2] = lbads;

	/* Parsing should fail */
	ok ( nvmetcp_identify_ns ( data, &capacity ) != 0 );
}

/**
 * Report an NVMe/TCP structure layout test
 */
static void nvmetcp_layout_test ( void ) {

	/* PDU common header */
	ok ( sizeof ( struct nvmetcp_pdu_header ) == 8 );

	/* ICReq and ICResp PDUs (128 bytes on the wire) */
	ok ( sizeof ( struct nvmetcp_icreq ) == 128 );
	ok ( sizeof ( struct nvmetcp_icresp ) == 128 );
	ok ( offsetof ( struct nvmetcp_icreq, pfv ) == 8 );

	/* Command and response PDUs */
	ok ( sizeof ( struct nvmetcp_cmd_pdu ) == 72 );
	ok ( offsetof ( struct nvmetcp_cmd_pdu, cmd ) == 8 );
	ok ( sizeof ( struct nvmetcp_rsp_pdu ) == 24 );
	ok ( offsetof ( struct nvmetcp_rsp_pdu, cqe ) == 8 );

	/* Data and R2T PDUs */
	ok ( sizeof ( struct nvmetcp_data_pdu ) == 24 );
	ok ( offsetof ( struct nvmetcp_data_pdu, data_offset ) == 12 );
	ok ( offsetof ( struct nvmetcp_data_pdu, data_length ) == 16 );
	ok ( sizeof ( struct nvmetcp_r2t_pdu ) == 24 );
	ok ( offsetof ( struct nvmetcp_r2t_pdu, r2t_offset ) == 12 );
	ok ( offsetof ( struct nvmetcp_r2t_pdu, r2t_length ) == 16 );

	/* NVMe commands are all 64 bytes */
	ok ( sizeof ( struct nvme_common_command ) == 64 );
	ok ( sizeof ( struct nvme_identify ) == 64 );
	ok ( offsetof ( struct nvme_identify, cns ) == 40 );
	ok ( sizeof ( struct nvme_rw_command ) == 64 );
	ok ( sizeof ( struct nvmf_connect_command ) == 64 );
	ok ( offsetof ( struct nvmf_connect_command, fctype ) == 4 );
	ok ( offsetof ( struct nvmf_connect_command, qid ) == 42 );
	ok ( offsetof ( struct nvmf_connect_command, kato ) == 48 );
	ok ( sizeof ( struct nvmf_auth_common_command ) == 64 );
	ok ( sizeof ( struct nvme_sgl_desc ) == 16 );
	ok ( sizeof ( struct nvme_completion ) == 16 );

	/* Connect data (1024 bytes) */
	ok ( sizeof ( struct nvmf_connect_data ) == 1024 );
	ok ( offsetof ( struct nvmf_connect_data, subsysnqn ) == 256 );
	ok ( offsetof ( struct nvmf_connect_data, hostnqn ) == 512 );

	/* Authentication data structures */
	ok ( sizeof ( union nvmf_auth_protocol ) == 64 );
	ok ( sizeof ( struct nvmf_auth_dhchap_negotiate_data ) == 8 );
	ok ( sizeof ( struct nvmf_auth_dhchap_challenge_data ) == 16 );
	ok ( offsetof ( struct nvmf_auth_dhchap_challenge_data, cval ) == 16 );
	ok ( sizeof ( struct nvmf_auth_dhchap_reply_data ) == 16 );
	ok ( offsetof ( struct nvmf_auth_dhchap_reply_data, rval ) == 16 );
	ok ( sizeof ( struct nvmf_auth_dhchap_success1_data ) == 16 );
	ok ( sizeof ( struct nvmf_auth_dhchap_success2_data ) == 16 );
	ok ( sizeof ( struct nvmf_auth_dhchap_failure_data ) == 8 );
}

/**
 * Report an NVMe/TCP protocol constant test
 */
static void nvmetcp_constant_test ( void ) {

	/* PDU types (TP 8000) */
	ok ( NVMETCP_PDU_ICREQ == 0x00 );
	ok ( NVMETCP_PDU_ICRESP == 0x01 );
	ok ( NVMETCP_PDU_H2CTERM == 0x02 );
	ok ( NVMETCP_PDU_C2HTERM == 0x03 );
	ok ( NVMETCP_PDU_COMMAND == 0x04 );
	ok ( NVMETCP_PDU_RESPONSE == 0x05 );
	ok ( NVMETCP_PDU_H2CDATA == 0x06 );
	ok ( NVMETCP_PDU_C2HDATA == 0x07 );
	ok ( NVMETCP_PDU_R2T == 0x09 );

	/* Protocol parameters */
	ok ( NVMETCP_PFV == 0x0000 );
	ok ( NVMETCP_DEFAULT_PORT == 4420 );
	ok ( NVMETCP_MAX_CMD_DATA == 4096 );

	/* NVMe over Fabrics commands */
	ok ( NVMF_OPCODE == 0x7f );
	ok ( NVMF_FCTYPE_CONNECT == 0x01 );
	ok ( NVMF_FCTYPE_AUTH_SEND == 0x05 );
	ok ( NVMF_FCTYPE_AUTH_RECEIVE == 0x06 );
	ok ( NVMF_NQN_FIELD_LEN == 256 );

	/* NVMe command opcodes */
	ok ( NVME_OPCODE_WRITE == 0x01 );
	ok ( NVME_OPCODE_READ == 0x02 );
	ok ( NVME_OPCODE_IDENTIFY == 0x06 );
	ok ( NVME_IDENTIFY_NS == 0x00 );
	ok ( NVME_IDENTIFY_CTRL == 0x01 );
	ok ( NVME_IDENTIFY_DATA_SIZE == 4096 );
	ok ( NVME_CMD_SGL_METABUF == ( 1 << 6 ) );

	/* DH-HMAC-CHAP authentication */
	ok ( NVME_AUTH_DHCHAP_AUTH_ID == 0x01 );
	ok ( NVME_AUTH_HASH_SHA256 == 0x01 );
	ok ( NVME_AUTH_HASH_SHA384 == 0x02 );
	ok ( NVME_AUTH_HASH_SHA512 == 0x03 );
	ok ( NVME_AUTH_DHGROUP_2048 == 0x01 );
	ok ( NVME_AUTH_DHGROUP_8192 == 0x05 );
	ok ( NVME_AUTH_MAX_DIGEST_SIZE == 64 );
	ok ( NVME_AUTH_MAX_DH_SIZE == 512 );
}

/**
 * Report an Identify Namespace data parsing test
 */
static void nvmetcp_identify_ns_test ( void ) {

	/* 512-byte blocks (LBAF[3].ds = 9): 4096 / 512 = 8 blocks/command */
	identify_ns_ok ( 1234, 0x03, 9, 512, 8 );
	/* 4096-byte blocks (LBAF[0].ds = 12): 4096 / 4096 = 1 block/command */
	identify_ns_ok ( 4096, 0x00, 12, 4096, 1 );
	/* 16-byte blocks (LBAF[0].ds = 4): 4096 / 16 = 256 blocks/command */
	identify_ns_ok ( 0x1000000000000000ULL, 0x0f, 4, 16, 256 );
	/* 2^31-byte blocks: max_count rounds down to zero */
	identify_ns_ok ( 2, 0x01, 31, ( 1U << 31 ), 0 );

	/* Zero block size (LBAF[0].ds = 0) is invalid */
	identify_ns_fail ( 100, 0x00, 0 );
	/* Block size exponent above 31 is invalid */
	identify_ns_fail ( 100, 0x00, 32 );
	identify_ns_fail ( 100, 0x01, 255 );
}

/**
 * Report an authentication phase completion test
 */
static void nvmetcp_auth_try_complete_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_auth *auth = &nvmetcp.auth;

	/* Neither the success1 data nor the AuthReceive completion
	 * received: no phase advancement */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	auth->completed = 0;
	auth->rx_complete = 0;
	nvmetcp_auth_try_complete ( &nvmetcp );
	ok ( nvmetcp.phase == NVMETCP_PHASE_AUTH );

	/* Success1 data validated but the AuthReceive completion still
	 * pending: must not advance (the Property Set phase would be
	 * skipped, and the subsequent Identify would be rejected) */
	auth->completed = 1;
	nvmetcp_auth_try_complete ( &nvmetcp );
	ok ( nvmetcp.phase == NVMETCP_PHASE_AUTH );

	/* AuthReceive completion received but success1 data still
	 * pending: likewise */
	auth->completed = 0;
	auth->rx_complete = 1;
	nvmetcp_auth_try_complete ( &nvmetcp );
	ok ( nvmetcp.phase == NVMETCP_PHASE_AUTH );

	/* Both received (in either order): advance to the Property Set
	 * phase */
	auth->completed = 1;
	nvmetcp_auth_try_complete ( &nvmetcp );
	ok ( nvmetcp.phase == NVMETCP_PHASE_PROP_SET );

	/* Idempotent: repeated calls keep the advanced phase */
	nvmetcp_auth_try_complete ( &nvmetcp );
	ok ( nvmetcp.phase == NVMETCP_PHASE_PROP_SET );
}

/**
 * Report an AuthReceive completion identification test
 */
static void nvmetcp_auth_rx_complete_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_auth *auth = &nvmetcp.auth;

	/* A Reply completion (different command id) processed after the
	 * AuthReceive has been sent must not be mistaken for the final
	 * AuthReceive completion */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	auth->step = NVMETCP_AUTH_STEP_SUCCESS1;
	auth->rx_cid = 6;
	nvmetcp.cqe.command_id = cpu_to_le16 ( 4 );
	ok ( nvmetcp_auth_rx_complete ( &nvmetcp ) == 0 );
	ok ( auth->rx_complete == 0 );

	/* The matching command id completes the phase */
	nvmetcp.cqe.command_id = cpu_to_le16 ( auth->rx_cid );
	ok ( nvmetcp_auth_rx_complete ( &nvmetcp ) == 0 );
	ok ( auth->rx_complete == 1 );

	/* Data-first ordering: a completion processed in the START step
	 * with the matching id still completes the phase */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	auth->step = NVMETCP_AUTH_STEP_START;
	auth->rx_cid = 6;
	nvmetcp.cqe.command_id = cpu_to_le16 ( 6 );
	ok ( nvmetcp_auth_rx_complete ( &nvmetcp ) == 0 );
	ok ( auth->rx_complete == 1 );
}

/**
 * Report an authentication step guard test
 */
static void nvmetcp_auth_step_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_auth *auth = &nvmetcp.auth;

	/* Once the success1 data has been validated, the START step must
	 * not re-send the Negotiate: the session is only awaiting the
	 * final AuthReceive completion */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	auth->step = NVMETCP_AUTH_STEP_START;
	auth->completed = 1;
	ok ( nvmetcp_auth_step ( &nvmetcp ) == 0 );
	ok ( auth->step == NVMETCP_AUTH_STEP_START );
}

/**
 * Construct a COMMAND PDU header for receive-path tests
 *
 * @v rx		PDU receive state
 * @v hlen		PDU header length
 * @v plen		PDU wire byte length
 */
static void nvmetcp_rx_command_header ( struct nvmetcp_rx *rx, uint8_t hlen,
					uint32_t plen ) {
	struct nvmetcp_pdu_header *hdr = ( ( void * ) rx->hdr );

	memset ( rx, 0, sizeof ( *rx ) );
	hdr->type = NVMETCP_PDU_COMMAND;
	hdr->hlen = hlen;
	hdr->plen = cpu_to_le32 ( plen );
	rx->hdr_len = sizeof ( *hdr );
	rx->hdr_expect = sizeof ( *hdr );
}

/**
 * Report host NQN construction tests
 */
static void nvmetcp_host_nqn_test ( void ) {
	static const uint8_t uuid_raw[] = {
		0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
		0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff
	};
	static const uint8_t uuid_bad[] = { 0x00 };
	static const char configured[] =
		"nqn.2026-12.com.hexchora:host.test";
	static const char uuid_expected[] =
		"nqn.2026-12.com.hexchora:host."
		"00112233-4455-6677-8899-aabbccddeeff";
	static const char fallback_expected[] =
		"nqn.2026-12.com.hexchora:host.default";
	static struct setting configured_hostnqn = {
		.name = "hostnqn",
		.type = &setting_type_string,
	};
	struct nvmetcp_session nvmetcp;

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );

	/* UUID-derived default under the project namespace */
	ok ( store_setting ( NULL, &configured_hostnqn, NULL, 0 ) == 0 );
	ok ( store_setting ( NULL, &uuid_setting, uuid_raw,
			     sizeof ( uuid_raw ) ) == 0 );
	ok ( nvmetcp_test_set_host_nqn ( &nvmetcp ) == 0 );
	ok ( nvmetcp.host_nqn != NULL );
	ok ( strcmp ( nvmetcp.host_nqn, uuid_expected ) == 0 );
	free ( nvmetcp.host_nqn );
	nvmetcp.host_nqn = NULL;

	/* UUID fetch failure (missing or malformed): fixed default suffix */
	ok ( store_setting ( NULL, &uuid_setting, uuid_bad,
			     sizeof ( uuid_bad ) ) == 0 );
	ok ( nvmetcp_test_set_host_nqn ( &nvmetcp ) == 0 );
	ok ( nvmetcp.host_nqn != NULL );
	ok ( strcmp ( nvmetcp.host_nqn, fallback_expected ) == 0 );
	free ( nvmetcp.host_nqn );
	nvmetcp.host_nqn = NULL;

	/* Explicit hostnqn setting overrides the generated default */
	ok ( store_setting ( NULL, &configured_hostnqn, configured,
			     strlen ( configured ) ) == 0 );
	ok ( nvmetcp_test_set_host_nqn ( &nvmetcp ) == 0 );
	ok ( nvmetcp.host_nqn != NULL );
	ok ( strcmp ( nvmetcp.host_nqn, configured ) == 0 );
	free ( nvmetcp.host_nqn );
	nvmetcp.host_nqn = NULL;

	ok ( store_setting ( NULL, &configured_hostnqn, NULL, 0 ) == 0 );
	ok ( store_setting ( NULL, &uuid_setting, NULL, 0 ) == 0 );
}

/**
 * Report a target host parsing test
 */
static void nvmetcp_parse_host_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct uri uri;
	int rc;

	/* Bare IPv4 address is retained as-is */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "192.0.2.1";
	uri.port = "4421";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	rc = nvmetcp_test_parse_root_path ( &nvmetcp, &uri );
	ok ( rc == 0 );
	ok ( nvmetcp.target_host != NULL );
	if ( nvmetcp.target_host )
		ok ( strcmp ( nvmetcp.target_host, "192.0.2.1" ) == 0 );
	ok ( nvmetcp.target_port == 4421 );
	free ( nvmetcp.target_host );
	free ( nvmetcp.subsystem_nqn );

	/* Bracketed IPv6 literal is stored without brackets */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "[2001:db8::1]";
	uri.port = "4421";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	rc = nvmetcp_test_parse_root_path ( &nvmetcp, &uri );
	ok ( rc == 0 );
	ok ( nvmetcp.target_host != NULL );
	if ( nvmetcp.target_host )
		ok ( strcmp ( nvmetcp.target_host, "2001:db8::1" ) == 0 );
	free ( nvmetcp.target_host );
	free ( nvmetcp.subsystem_nqn );

	/* Bare IPv6 literal is retained as-is */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "2001:db8::2";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	rc = nvmetcp_test_parse_root_path ( &nvmetcp, &uri );
	ok ( rc == 0 );
	ok ( nvmetcp.target_host != NULL );
	if ( nvmetcp.target_host )
		ok ( strcmp ( nvmetcp.target_host, "2001:db8::2" ) == 0 );
	free ( nvmetcp.target_host );
	free ( nvmetcp.subsystem_nqn );

	/* Malformed brackets are rejected without allocating a host */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "[2001:db8::3";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	ok ( nvmetcp_test_parse_root_path ( &nvmetcp, &uri ) != 0 );
	ok ( nvmetcp.target_host == NULL );

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "[]";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	ok ( nvmetcp_test_parse_root_path ( &nvmetcp, &uri ) != 0 );
	ok ( nvmetcp.target_host == NULL );

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( &uri, 0, sizeof ( uri ) );
	uri.host = "[192.0.2.4]";
	uri.path = "/nqn.2026-12.com.hexchora:disk0";
	ok ( nvmetcp_test_parse_root_path ( &nvmetcp, &uri ) != 0 );
	ok ( nvmetcp.target_host == NULL );
}

/**
 * Report a device-path URI sanitization test
 */
static void nvmetcp_device_uri_test ( void ) {
	struct nvmetcp_session nvmetcp;
	char buf[256];
	size_t len;

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp.uri = parse_uri ( "nvme://192.0.2.1:4421/"
				  "nqn.2026-12.com.hexchora:disk0"
				  "?secret=fake-secret&tls_psk=deadbeef"
				  "&tls_trsvcid=4421" );
	ok ( nvmetcp.uri != NULL );
	if ( nvmetcp.uri ) {
		len = nvmetcp_test_device_uri ( &nvmetcp, buf, sizeof ( buf ) );
		ok ( len == strlen ( buf ) );
		ok ( strncmp ( buf, "nvme://192.0.2.1:4421/", 22 ) == 0 );
		ok ( strchr ( buf, '?' ) == NULL );
		ok ( strstr ( buf, "fake-secret" ) == NULL );
		ok ( strstr ( buf, "deadbeef" ) == NULL );
		ok ( strstr ( buf, "secret" ) == NULL );
		ok ( strstr ( buf, "tls_psk" ) == NULL );
		ok ( strstr ( buf, "tls_trsvcid" ) == NULL );
		uri_put ( nvmetcp.uri );
	}
}

/** Captured NBCT installation result */
static unsigned int nbct_test_calls;
static uint8_t nbct_test_table[2048];
static size_t nbct_test_len;

/**
 * Capture an installed NBCT table
 *
 * @v acpi		Installed ACPI table
 * @ret rc		Return status code
 */
static int nbct_test_install_cb ( struct acpi_header *acpi ) {
	uint32_t len = le32_to_cpu ( acpi->length );

	nbct_test_calls++;
	if ( len > sizeof ( nbct_test_table ) )
		return -ENOSPC;
	memcpy ( nbct_test_table, acpi, len );
	nbct_test_len = len;
	return 0;
}

/**
 * Report an NBCT field-size and truncation test
 */
static void nvmetcp_nbct_test ( void ) {
	struct nvmetcp_session nvmetcp;
	char psk[129];
	char long_nqn[257];
	size_t psk_offset;

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	memset ( psk, 'a', ( sizeof ( psk ) - 1 ) );
	psk[ sizeof ( psk ) - 1 ] = '\0';
	nvmetcp.target_host = "192.0.2.1";
	nvmetcp.target_port = 4421;
	nvmetcp.subsystem_nqn = "nqn.2026-12.com.hexchora:disk0";
	nvmetcp.host_nqn = "nqn.2026-12.com.hexchora:host0";
	nvmetcp.tls_trsvcid = "4421";
	nvmetcp.tls_psk = psk;
	list_add_tail ( &nvmetcp.desc.list, &nbct_model.descs );

	nbct_test_calls = 0;
	nbct_test_len = 0;
	ok ( nbct_test_install ( nbct_test_install_cb ) == 0 );
	ok ( nbct_test_calls == 1 );
	psk_offset = ( sizeof ( struct acpi_header ) + 4 + 996 );
	ok ( nbct_test_len == ( sizeof ( struct acpi_header ) + 4 + 1152 ) );
	ok ( memcmp ( &nbct_test_table[ psk_offset ], psk, 128 ) == 0 );
	ok ( nbct_test_table[ psk_offset + 128 ] == '\0' );

	memset ( long_nqn, 'x', ( sizeof ( long_nqn ) - 1 ) );
	long_nqn[ sizeof ( long_nqn ) - 1 ] = '\0';
	nvmetcp.host_nqn = long_nqn;
	nbct_test_calls = 0;
	ok ( nbct_test_install ( nbct_test_install_cb ) != 0 );
	ok ( nbct_test_calls == 0 );
	list_del ( &nvmetcp.desc.list );
}

/**
 * Report a COMMAND PDU header validation test
 */
static void nvmetcp_rx_command_hlen_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_rx rx;
	uint8_t before[sizeof ( rx.hdr )];

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );

	/* Oversized header length: rejected without touching the state */
	nvmetcp_rx_command_header ( &rx, 255, 255 );
	memcpy ( before, rx.hdr, sizeof ( before ) );
	ok ( nvmetcp_test_rx_header ( &nvmetcp, &rx ) != 0 );
	ok ( memcmp ( rx.hdr, before, sizeof ( before ) ) == 0 );
	ok ( rx.hdr_len == 8 );
	ok ( rx.hdr_expect == 8 );

	/* Short header length: rejected instead of stalling the receive
	 * loop at a zero-length data phase */
	nvmetcp_rx_command_header ( &rx, 0, 0 );
	memcpy ( before, rx.hdr, sizeof ( before ) );
	ok ( nvmetcp_test_rx_header ( &nvmetcp, &rx ) != 0 );
	ok ( memcmp ( rx.hdr, before, sizeof ( before ) ) == 0 );
	ok ( rx.hdr_len == 8 );
	ok ( rx.hdr_expect == 8 );

	/* One byte longer than the fixed command PDU header */
	nvmetcp_rx_command_header ( &rx,
				    sizeof ( struct nvmetcp_cmd_pdu ) + 1,
				    sizeof ( struct nvmetcp_cmd_pdu ) + 1 );
	memcpy ( before, rx.hdr, sizeof ( before ) );
	ok ( nvmetcp_test_rx_header ( &nvmetcp, &rx ) != 0 );
	ok ( memcmp ( rx.hdr, before, sizeof ( before ) ) == 0 );
	ok ( rx.hdr_expect == 8 );

	/* PDU length shorter than the header length */
	nvmetcp_rx_command_header ( &rx, sizeof ( struct nvmetcp_cmd_pdu ),
				    sizeof ( struct nvmetcp_cmd_pdu ) - 1 );
	memcpy ( before, rx.hdr, sizeof ( before ) );
	ok ( nvmetcp_test_rx_header ( &nvmetcp, &rx ) != 0 );
	ok ( memcmp ( rx.hdr, before, sizeof ( before ) ) == 0 );
	ok ( rx.hdr_expect == 8 );

	/* Valid header length */
	nvmetcp_rx_command_header ( &rx, sizeof ( struct nvmetcp_cmd_pdu ),
				    sizeof ( struct nvmetcp_cmd_pdu ) );
	ok ( nvmetcp_test_rx_header ( &nvmetcp, &rx ) == 0 );
	ok ( rx.hdr_expect == sizeof ( struct nvmetcp_cmd_pdu ) );
}

/**
 * Report a COMMAND PDU receive overflow test
 */
static void nvmetcp_rx_command_deliver_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_rx rx;
	struct nvmetcp_pdu_header *hdr;
	struct io_buffer *iobuf;
	uint8_t pdu[ 8 + 247 ];
	uint8_t before[sizeof ( rx.hdr ) - 8];

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );

	/* Fill the receive state with a sentinel, then set the fields
	 * that a fresh receive expects */
	memset ( &rx, 0xa5, sizeof ( rx ) );
	rx.hdr_len = 0;
	rx.hdr_expect = 8;
	rx.data_expect = 0;
	rx.data_len = 0;
	memcpy ( before, ( ( uint8_t * ) rx.hdr ) + 8, sizeof ( before ) );

	/* A COMMAND PDU claiming a 255-byte header, with enough bytes
	 * queued to reach the end of that claimed header */
	memset ( pdu, 0xee, sizeof ( pdu ) );
	hdr = ( ( void * ) pdu );
	hdr->type = NVMETCP_PDU_COMMAND;
	hdr->hlen = 255;
	hdr->plen = cpu_to_le32 ( sizeof ( pdu ) );
	iobuf = alloc_iob ( sizeof ( pdu ) );
	ok ( iobuf != NULL );
	memcpy ( iob_put ( iobuf, sizeof ( pdu ) ), pdu, sizeof ( pdu ) );

	ok ( nvmetcp_test_socket_deliver ( &nvmetcp, iobuf, &rx, NULL ) != 0 );
	ok ( rx.hdr_len == 8 );
	ok ( rx.hdr_expect == 8 );
	ok ( rx.data_expect == 0 );
	ok ( rx.data_len == 0 );

	/* Nothing beyond the first 8 bytes of the header buffer may have
	 * changed: an overflow would overwrite hdr[8..] and the adjacent
	 * length fields */
	ok ( memcmp ( ( ( uint8_t * ) rx.hdr ) + 8, before,
		      sizeof ( before ) ) == 0 );

	/* A zero-length header must also be rejected by the receive path
	 * rather than leaving the loop with nothing to consume */
	memset ( &rx, 0xa5, sizeof ( rx ) );
	rx.hdr_len = 0;
	rx.hdr_expect = 8;
	rx.data_expect = 0;
	rx.data_len = 0;
	memset ( pdu, 0, sizeof ( pdu ) );
	hdr->type = NVMETCP_PDU_COMMAND;
	hdr->hlen = 0;
	hdr->plen = 0;
	iobuf = alloc_iob ( 8 );
	ok ( iobuf != NULL );
	memcpy ( iob_put ( iobuf, 8 ), pdu, 8 );
	ok ( nvmetcp_test_socket_deliver ( &nvmetcp, iobuf, &rx, NULL ) != 0 );
	ok ( rx.hdr_len == 8 );

}

/**
 * Deliver a synthetic R2T PDU to the receive path
 *
 * @v nvmetcp		NVMe/TCP session
 * @v offset		R2T offset
 * @v length		R2T length
 * @ret rc		Return status code
 */
static int nvmetcp_test_r2t_deliver ( struct nvmetcp_session *nvmetcp,
				      uint32_t offset, uint32_t length ) {
	struct nvmetcp_r2t_pdu pdu;
	struct nvmetcp_rx rx;
	struct io_buffer *iobuf;

	memset ( &pdu, 0, sizeof ( pdu ) );
	pdu.hdr.type = NVMETCP_PDU_R2T;
	pdu.hdr.hlen = sizeof ( pdu );
	pdu.hdr.pdo = sizeof ( pdu );
	pdu.hdr.plen = cpu_to_le32 ( sizeof ( pdu ) );
	pdu.r2t_offset = cpu_to_le32 ( offset );
	pdu.r2t_length = cpu_to_le32 ( length );

	memset ( &rx, 0, sizeof ( rx ) );
	rx.hdr_expect = sizeof ( struct nvmetcp_pdu_header );

	iobuf = alloc_iob ( sizeof ( pdu ) );
	ok ( iobuf != NULL );
	if ( ! iobuf )
		return -ENOMEM;
	memcpy ( iob_put ( iobuf, sizeof ( pdu ) ), &pdu, sizeof ( pdu ) );
	return nvmetcp_test_socket_deliver ( nvmetcp, iobuf, &rx, NULL );
}

/**
 * Report an R2T range validation test
 */
static void nvmetcp_rx_r2t_bounds_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_rx hdr_rx;
	uint8_t buffer[4096];
	int eproto;
	int rc;

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_rx_command_header ( &hdr_rx, 255, 255 );
	eproto = nvmetcp_test_rx_header ( &nvmetcp, &hdr_rx );
	ok ( eproto != 0 );
	intf_init ( &nvmetcp.io_socket, &null_intf_desc, NULL );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.block_data = &nvmetcp.data;
	nvmetcp.block_writing = 1;
	nvmetcp.block_buffer = buffer;
	nvmetcp.block_len = sizeof ( buffer );

	/* The range end wraps in 32 bits: rejected before any send */
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, 1, 0xffffffffU );
	ok ( rc == eproto );
	ok ( nvmetcp.tx_in_flight == 0 );

	/* Zero-length write: the same wrapped range is rejected */
	nvmetcp.block_len = 0;
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, 1, 0xffffffffU );
	ok ( rc == eproto );
	ok ( nvmetcp.tx_in_flight == 0 );
	nvmetcp.block_len = sizeof ( buffer );

	/* Offset past the end of the write buffer */
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, sizeof ( buffer ) + 1, 0 );
	ok ( rc == eproto );
	ok ( nvmetcp.tx_in_flight == 0 );

	/* Length past the end of the write buffer */
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, 0, sizeof ( buffer ) + 1 );
	ok ( rc == eproto );
	ok ( nvmetcp.tx_in_flight == 0 );

	/* No write command in flight */
	nvmetcp.block_data = NULL;
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, 0, sizeof ( buffer ) );
	ok ( rc == eproto );
	ok ( nvmetcp.tx_in_flight == 0 );

	/* Full-buffer range with a write in flight is accepted */
	nvmetcp.block_data = &nvmetcp.data;
	rc = nvmetcp_test_r2t_deliver ( &nvmetcp, 0, sizeof ( buffer ) );
	ok ( rc == 0 );
	ok ( nvmetcp.tx_in_flight == 1 );
}

/** A mock socket used to capture transmitted PDUs */
struct nvmetcp_mock_socket {
	/** Reference count */
	struct refcnt refcnt;
	/** Data transfer interface */
	struct interface xfer;
	/** Transmit window size */
	size_t window;
	/** Number of delivered buffers */
	unsigned int deliveries;
	/** Captured data */
	uint8_t data[8192];
	/** Length of captured data */
	size_t len;
	/** Close reason, or 0 if never closed */
	int close_rc;
};

/** Mock socket */
static struct nvmetcp_mock_socket nvmetcp_mock_socket;

/**
 * Handle delivery to the mock socket
 *
 * @v sock		Mock socket
 * @v iobuf		I/O buffer
 * @v meta		Data transfer metadata
 * @ret rc		Return status code
 */
static int nvmetcp_mock_deliver ( struct nvmetcp_mock_socket *sock,
				  struct io_buffer *iobuf,
				  struct xfer_metadata *meta __unused ) {
	size_t len = iob_len ( iobuf );

	if ( ( sock->len + len ) <= sizeof ( sock->data ) ) {
		memcpy ( ( sock->data + sock->len ), iobuf->data, len );
		sock->len += len;
	}
	sock->deliveries++;
	free_iob ( iobuf );
	return 0;
}

/**
 * Get mock socket window
 *
 * @v sock		Mock socket
 * @ret len		Length of window
 */
static size_t nvmetcp_mock_window ( struct nvmetcp_mock_socket *sock ) {

	return sock->window;
}

/**
 * Handle mock socket close
 *
 * @v sock		Mock socket
 * @v rc		Reason for close
 */
static void nvmetcp_mock_close ( struct nvmetcp_mock_socket *sock, int rc ) {

	sock->close_rc = rc;
}

/** Mock socket interface operations */
static struct interface_operation nvmetcp_mock_ops[] = {
	INTF_OP ( xfer_deliver, struct nvmetcp_mock_socket *,
		  nvmetcp_mock_deliver ),
	INTF_OP ( xfer_window, struct nvmetcp_mock_socket *,
		  nvmetcp_mock_window ),
	INTF_OP ( intf_close, struct nvmetcp_mock_socket *, nvmetcp_mock_close ),
};

/** Mock socket interface descriptor */
static struct interface_descriptor nvmetcp_mock_desc =
	INTF_DESC ( struct nvmetcp_mock_socket, xfer, nvmetcp_mock_ops );

/**
 * Reset the mock socket
 */
static void nvmetcp_mock_reset ( void ) {

	memset ( &nvmetcp_mock_socket, 0, sizeof ( nvmetcp_mock_socket ) );
	ref_init ( &nvmetcp_mock_socket.refcnt, ref_no_free );
	intf_init ( &nvmetcp_mock_socket.xfer, &nvmetcp_mock_desc,
		    &nvmetcp_mock_socket.refcnt );
	nvmetcp_mock_socket.window = ~( ( size_t ) 0 );
}

/**
 * Attach a session interface to the mock socket
 *
 * @v intf		Session interface
 */
static void nvmetcp_mock_attach ( struct interface *intf ) {

	intf_init ( intf, &null_intf_desc, NULL );
	intf_plug ( intf, &nvmetcp_mock_socket.xfer );
}

/**
 * Report Connect host identifier transmission test
 */
static void nvmetcp_connect_hostid_test ( void ) {
	static const uint8_t uuid_raw[] = {
		0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
		0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff
	};
	static char subsystem[] = "nqn.2026-12.com.hexchora:disk0";
	static char hostnqn[] = "nqn.2026-12.com.hexchora:host.test";
	struct nvmetcp_session nvmetcp;
	struct nvmf_connect_data *data;

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_mock_reset ();
	nvmetcp_mock_attach ( &nvmetcp.socket );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.cid = 1;
	nvmetcp.subsystem_nqn = subsystem;
	nvmetcp.host_nqn = hostnqn;

	ok ( store_setting ( NULL, &uuid_setting, uuid_raw,
			     sizeof ( uuid_raw ) ) == 0 );
	ok ( nvmetcp_test_tx_connect ( &nvmetcp, &nvmetcp.socket, 0 ) == 0 );
	ok ( nvmetcp_mock_socket.deliveries == 1 );
	ok ( nvmetcp_mock_socket.len ==
	     ( sizeof ( struct nvmetcp_cmd_pdu ) +
	       sizeof ( struct nvmf_connect_data ) ) );
	data = ( ( void * ) ( nvmetcp_mock_socket.data +
			      sizeof ( struct nvmetcp_cmd_pdu ) ) );
	ok ( memcmp ( data->hostid, uuid_raw, sizeof ( uuid_raw ) ) == 0 );
	ok ( strcmp ( data->subsysnqn, subsystem ) == 0 );
	ok ( strcmp ( data->hostnqn, hostnqn ) == 0 );
	ok ( store_setting ( NULL, &uuid_setting, NULL, 0 ) == 0 );
}

/**
 * Deliver a synthetic C2HData PDU
 *
 * @v nvmetcp		NVMe/TCP session
 * @v rx		PDU receive state
 * @v offset		Data offset
 * @v data		Data payload
 * @v len		Length of data payload
 * @v flags		PDU flags
 * @ret rc		Return status code
 */
static int nvmetcp_test_c2hdata_deliver ( struct nvmetcp_session *nvmetcp,
					  struct nvmetcp_rx *rx,
					  uint32_t offset, const void *data,
					  size_t len, uint8_t flags ) {
	struct nvmetcp_data_pdu pdu;
	struct io_buffer *iobuf;

	memset ( &pdu, 0, sizeof ( pdu ) );
	pdu.hdr.type = NVMETCP_PDU_C2HDATA;
	pdu.hdr.flags = flags;
	pdu.hdr.hlen = sizeof ( pdu );
	pdu.hdr.pdo = sizeof ( pdu );
	pdu.hdr.plen = cpu_to_le32 ( sizeof ( pdu ) + len );
	pdu.data_offset = cpu_to_le32 ( offset );
	pdu.data_length = cpu_to_le32 ( len );

	iobuf = alloc_iob ( sizeof ( pdu ) + len );
	ok ( iobuf != NULL );
	if ( ! iobuf )
		return -ENOMEM;
	memcpy ( iob_put ( iobuf, sizeof ( pdu ) ), &pdu, sizeof ( pdu ) );
	if ( len )
		memcpy ( iob_put ( iobuf, len ), data, len );
	return nvmetcp_test_socket_deliver ( nvmetcp, iobuf, rx, NULL );
}

/**
 * Reset session state for a C2HData receive test
 *
 * @v nvmetcp		NVMe/TCP session
 * @v rx		PDU receive state
 * @v dst		Block read buffer
 * @v len		Block length
 */
static void nvmetcp_test_c2hdata_init ( struct nvmetcp_session *nvmetcp,
					struct nvmetcp_rx *rx,
					void *dst, size_t len ) {

	memset ( nvmetcp, 0, sizeof ( *nvmetcp ) );
	memset ( rx, 0, sizeof ( *rx ) );
	rx->hdr_expect = sizeof ( struct nvmetcp_pdu_header );
	intf_init ( &nvmetcp->data, &null_intf_desc, NULL );
	nvmetcp->phase = NVMETCP_PHASE_READY;
	nvmetcp->cmd_data_len = len;
	nvmetcp->cmd_data_offset = 0;
	nvmetcp->block_data = &nvmetcp->data;
	nvmetcp->block_buffer = dst;
	nvmetcp->block_len = len;
}

/**
 * Report a multi-PDU C2HData receive test
 */
static void nvmetcp_rx_c2hdata_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_rx rx;
	uint8_t src[64];
	uint8_t dst[64];
	unsigned int i;

	for ( i = 0 ; i < sizeof ( src ) ; i++ )
		src[i] = i;

	/* Two C2HData PDUs: the first does not complete the transfer,
	 * and the second must append at the cumulative offset */
	memset ( dst, 0, sizeof ( dst ) );
	nvmetcp_test_c2hdata_init ( &nvmetcp, &rx, dst, sizeof ( src ) );
	ok ( nvmetcp_test_c2hdata_deliver ( &nvmetcp, &rx, 0, src, 32,
					    0 ) == 0 );
	ok ( nvmetcp.cmd_data_offset == 32 );
	ok ( nvmetcp.cmd_data_len == sizeof ( src ) );
	ok ( nvmetcp.block_data != NULL );
	ok ( nvmetcp_test_c2hdata_deliver ( &nvmetcp, &rx, 32, src + 32, 32,
					    NVMETCP_F_DATA_LAST ) == 0 );
	ok ( nvmetcp.cmd_data_offset == sizeof ( src ) );
	ok ( nvmetcp.block_data == NULL );
	ok ( memcmp ( dst, src, sizeof ( src ) ) == 0 );

	/* Single-PDU behaviour is unchanged */
	memset ( dst, 0, sizeof ( dst ) );
	nvmetcp_test_c2hdata_init ( &nvmetcp, &rx, dst, sizeof ( src ) );
	ok ( nvmetcp_test_c2hdata_deliver ( &nvmetcp, &rx, 0, src,
					    sizeof ( src ),
					    NVMETCP_F_DATA_LAST ) == 0 );
	ok ( nvmetcp.block_data == NULL );
	ok ( memcmp ( dst, src, sizeof ( src ) ) == 0 );

	/* A discontinuous offset is rejected and does not complete */
	memset ( dst, 0, sizeof ( dst ) );
	nvmetcp_test_c2hdata_init ( &nvmetcp, &rx, dst, sizeof ( src ) );
	ok ( nvmetcp_test_c2hdata_deliver ( &nvmetcp, &rx, 0, src, 32,
					    0 ) == 0 );
	ok ( nvmetcp_test_c2hdata_deliver ( &nvmetcp, &rx, 16, src + 16, 16,
					    NVMETCP_F_DATA_LAST ) != 0 );
	ok ( nvmetcp.cmd_data_offset == 32 );
	ok ( nvmetcp.block_data != NULL );
}

/**
 * Report a deferred R2T retry test
 */
static void nvmetcp_rx_r2t_retry_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_data_pdu *pdu;
	uint8_t buffer[4096];
	unsigned int i;

	for ( i = 0 ; i < sizeof ( buffer ) ; i++ )
		buffer[i] = ( i & 0xff );

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_mock_reset ();
	nvmetcp_mock_attach ( &nvmetcp.io_socket );
	intf_init ( &nvmetcp.data, &null_intf_desc, NULL );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.block_data = &nvmetcp.data;
	nvmetcp.block_writing = 1;
	nvmetcp.block_buffer = buffer;
	nvmetcp.block_len = sizeof ( buffer );

	/* R2T arrives while the transmit window is closed: it is queued
	 * rather than dropping the PDU */
	nvmetcp_mock_socket.window = 0;
	ok ( nvmetcp_test_r2t_deliver ( &nvmetcp, 0,
					sizeof ( buffer ) ) == 0 );
	ok ( nvmetcp.r2t_pending == 1 );
	ok ( nvmetcp_mock_socket.deliveries == 0 );
	ok ( nvmetcp.tx_in_flight == 0 );

	/* A second R2T while one is pending is rejected */
	ok ( nvmetcp_test_r2t_deliver ( &nvmetcp, 0,
					sizeof ( buffer ) ) != 0 );
	ok ( nvmetcp.r2t_pending == 1 );
	ok ( nvmetcp_mock_socket.deliveries == 0 );

	/* Opening the window resumes the deferred H2CData */
	nvmetcp_mock_socket.window = ( sizeof ( buffer ) + 24 );
	nvmetcp_test_tx_resume ( &nvmetcp );
	ok ( nvmetcp.r2t_pending == 0 );
	ok ( nvmetcp_mock_socket.deliveries == 1 );
	ok ( nvmetcp_mock_socket.len ==
	     ( sizeof ( struct nvmetcp_data_pdu ) + sizeof ( buffer ) ) );
	pdu = ( ( void * ) nvmetcp_mock_socket.data );
	ok ( pdu->hdr.type == NVMETCP_PDU_H2CDATA );
	ok ( le32_to_cpu ( pdu->hdr.plen ) ==
	     ( sizeof ( struct nvmetcp_data_pdu ) + sizeof ( buffer ) ) );
	ok ( le32_to_cpu ( pdu->data_offset ) == 0 );
	ok ( le32_to_cpu ( pdu->data_length ) == sizeof ( buffer ) );
	ok ( memcmp ( ( nvmetcp_mock_socket.data +
			sizeof ( struct nvmetcp_data_pdu ) ),
		      buffer, sizeof ( buffer ) ) == 0 );
	ok ( nvmetcp.tx_in_flight == 1 );
}

/**
 * Build an authentication secret string
 *
 * @v hash_id		Hash algorithm identifier
 * @v key		Secret key
 * @v key_len		Length of secret key
 * @v buf		Output buffer
 * @v size		Size of output buffer
 */
static void nvmetcp_auth_test_secret ( uint8_t hash_id, const uint8_t *key,
				       size_t key_len, char *buf,
				       size_t size ) {
	uint8_t raw[NVME_AUTH_MAX_DIGEST_SIZE + 4];
	uint32_t crc;

	memcpy ( raw, key, key_len );
	crc = ~crc32_le ( 0xffffffff, key, key_len );
	raw[key_len] = ( crc & 0xff );
	raw[key_len + 1] = ( ( crc >> 8 ) & 0xff );
	raw[key_len + 2] = ( ( crc >> 16 ) & 0xff );
	raw[key_len + 3] = ( ( crc >> 24 ) & 0xff );
	memcpy ( buf, "DHHC-1:", 7 );
	buf[7] = ( '0' + hash_id );
	buf[8] = ':';
	base64_encode ( raw, ( key_len + 4 ), ( buf + 9 ),
			( size - 9 ) );
}

/**
 * Calculate an HMAC using iPXE primitives
 *
 * @v digest		Digest algorithm
 * @v key		Key
 * @v key_len		Length of key
 * @v data		Data
 * @v data_len		Length of data
 * @v out		Output buffer
 */
static void nvmetcp_auth_test_hmac ( struct digest_algorithm *digest,
				     const void *key, size_t key_len,
				     const void *data, size_t data_len,
				     void *out ) {
	void *ctx;

	ctx = malloc ( hmac_ctxsize ( digest ) );
	ok ( ctx != NULL );
	if ( ! ctx )
		return;
	hmac_init ( digest, ctx, key, key_len );
	hmac_update ( digest, ctx, data, data_len );
	hmac_final ( digest, ctx, out );
	free ( ctx );
}

/** Test host NQN */
#define NVMETCP_TEST_HOST_NQN "nqn.2026-12.com.hexchora:host.test"
/** Test subsystem NQN */
#define NVMETCP_TEST_SUBSYS_NQN "nqn.2026-12.com.hexchora:test"

/**
 * Fill a challenge message in the session command buffer
 *
 * @v nvmetcp		NVMe/TCP session
 * @v hash_id		Controller hash algorithm identifier
 * @v hl		Controller hash length
 * @v cval		Challenge value
 * @ret len		Frame length
 */
static size_t nvmetcp_auth_test_challenge ( struct nvmetcp_session *nvmetcp,
					    uint8_t hash_id, uint8_t hl,
					    const uint8_t *cval ) {
	struct nvmf_auth_dhchap_challenge_data *challenge =
		( ( void * ) nvmetcp->cmd_buf );

	memset ( nvmetcp->cmd_buf, 0, sizeof ( nvmetcp->cmd_buf ) );
	challenge->auth_type = NVME_AUTH_DHCHAP_MESSAGES;
	challenge->auth_id = NVME_AUTH_DHCHAP_MESSAGE_CHALLENGE;
	challenge->t_id = cpu_to_le16 ( nvmetcp->auth.transaction );
	challenge->hl = hl;
	challenge->hashid = hash_id;
	challenge->dhgid = NVME_AUTH_DHGROUP_NULL;
	challenge->dhvlen = cpu_to_le16 ( 0 );
	challenge->seqnum = cpu_to_le32 ( 0x01020304 );
	memcpy ( challenge->cval, cval, hl );
	return ( sizeof ( *challenge ) + hl );
}

/**
 * Report an authentication digest mismatch test
 */
static void nvmetcp_auth_digest_mismatch_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmetcp_cmd_pdu *cmd;
	struct nvmf_auth_dhchap_reply_data *reply;
	uint8_t key[NVME_AUTH_MAX_DIGEST_SIZE];
	uint8_t cval[NVME_AUTH_MAX_DIGEST_SIZE];
	uint8_t transformed_key[NVME_AUTH_MAX_DIGEST_SIZE];
	uint8_t expected[NVME_AUTH_MAX_DIGEST_SIZE];
	uint8_t transcript[512];
	char secret[160];
	size_t transcript_len;
	size_t host_len;
	size_t subsys_len;
	uint32_t seqnum;
	uint16_t tid;
	uint8_t nul;
	unsigned int i;

	for ( i = 0 ; i < sizeof ( key ) ; i++ )
		key[i] = i;
	for ( i = 0 ; i < sizeof ( cval ) ; i++ )
		cval[i] = ( 0x40 + i );

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_mock_reset ();
	nvmetcp_mock_attach ( &nvmetcp.socket );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	nvmetcp.auth.step = NVMETCP_AUTH_STEP_CHALLENGE;
	nvmetcp.auth.transaction = 0x1234;
	nvmetcp.host_nqn = NVMETCP_TEST_HOST_NQN;
	nvmetcp.subsystem_nqn = NVMETCP_TEST_SUBSYS_NQN;
	nvmetcp_auth_test_secret ( NVME_AUTH_HASH_SHA512, key, sizeof ( key ),
				   secret, sizeof ( secret ) );
	nvmetcp.secret = secret;

	/* Controller selects SHA-256 while the secret is a SHA-512 secret */
	nvmetcp.cmd_data_offset = nvmetcp_auth_test_challenge (
		&nvmetcp, NVME_AUTH_HASH_SHA256, 32, cval );
	ok ( nvmetcp_auth_rx_data ( &nvmetcp ) == 0 );

	/* Validate the transmitted Reply */
	ok ( nvmetcp_mock_socket.deliveries == 1 );
	ok ( nvmetcp_mock_socket.len > sizeof ( struct nvmetcp_cmd_pdu ) );
	cmd = ( ( void * ) nvmetcp_mock_socket.data );
	ok ( cmd->hdr.type == NVMETCP_PDU_COMMAND );
	ok ( cmd->cmd.auth.fctype == NVMF_FCTYPE_AUTH_SEND );
	reply = ( ( void * ) ( nvmetcp_mock_socket.data +
			       sizeof ( struct nvmetcp_cmd_pdu ) ) );
	ok ( reply->auth_type == NVME_AUTH_DHCHAP_MESSAGES );
	ok ( reply->auth_id == NVME_AUTH_DHCHAP_MESSAGE_REPLY );
	ok ( reply->hl == 32 );

	/* Expected transformed key: HMAC-SHA512(secret, NQNh ||
	 * "NVMe-over-Fabrics") */
	host_len = strlen ( nvmetcp.host_nqn );
	subsys_len = strlen ( nvmetcp.subsystem_nqn );
	memcpy ( transcript, nvmetcp.host_nqn, host_len );
	memcpy ( ( transcript + host_len ), "NVMe-over-Fabrics", 17 );
	nvmetcp_auth_test_hmac ( &sha512_algorithm, key, sizeof ( key ),
				 transcript, ( host_len + 17 ),
				 transformed_key );

	/* Expected response: HMAC-SHA256(transformed key, Ca || seqnum ||
	 * t_id || sc_c || "HostHost" || NQNh || NUL || NQNc) */
	memcpy ( transcript, cval, 32 );
	transcript_len = 32;
	seqnum = cpu_to_le32 ( 0x01020304 );
	memcpy ( ( transcript + transcript_len ), &seqnum, sizeof ( seqnum ) );
	transcript_len += sizeof ( seqnum );
	tid = cpu_to_le16 ( 0x1234 );
	memcpy ( ( transcript + transcript_len ), &tid, sizeof ( tid ) );
	transcript_len += sizeof ( tid );
	transcript[transcript_len++] = NVME_AUTH_SECP_NOSC;
	memcpy ( ( transcript + transcript_len ), "HostHost", 8 );
	transcript_len += 8;
	memcpy ( ( transcript + transcript_len ), nvmetcp.host_nqn, host_len );
	transcript_len += host_len;
	nul = 0;
	transcript[transcript_len++] = nul;
	memcpy ( ( transcript + transcript_len ), nvmetcp.subsystem_nqn,
		 subsys_len );
	transcript_len += subsys_len;
	nvmetcp_auth_test_hmac ( &sha256_algorithm, transformed_key,
				 NVME_AUTH_MAX_DIGEST_SIZE, transcript,
				 transcript_len, expected );

	ok ( memcmp ( reply->rval, expected, 32 ) == 0 );
}

/**
 * Report an authentication short-packet test
 */
static void nvmetcp_auth_short_packet_test ( void ) {
	struct nvmetcp_session nvmetcp;
	struct nvmf_auth_dhchap_success1_data *success1;
	uint8_t key[NVME_AUTH_MAX_DIGEST_SIZE];
	uint8_t cval[NVME_AUTH_MAX_DIGEST_SIZE];
	char secret[160];
	unsigned int i;
	size_t len;

	for ( i = 0 ; i < sizeof ( key ) ; i++ )
		key[i] = i;
	for ( i = 0 ; i < sizeof ( cval ) ; i++ )
		cval[i] = ( 0x80 + i );

	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_mock_reset ();
	nvmetcp_mock_attach ( &nvmetcp.socket );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	nvmetcp.auth.step = NVMETCP_AUTH_STEP_CHALLENGE;
	nvmetcp.auth.transaction = 0x4321;
	nvmetcp.host_nqn = NVMETCP_TEST_HOST_NQN;
	nvmetcp.subsystem_nqn = NVMETCP_TEST_SUBSYS_NQN;
	nvmetcp_auth_test_secret ( NVME_AUTH_HASH_SHA256, key, 32,
				   secret, sizeof ( secret ) );
	nvmetcp.secret = secret;

	/* Short message: the command buffer holds a complete challenge,
	 * but only the common header was actually received */
	len = nvmetcp_auth_test_challenge ( &nvmetcp,
					    NVME_AUTH_HASH_SHA256, 32, cval );
	nvmetcp.cmd_data_offset = sizeof ( struct nvmf_auth_dhchap_failure_data );
	ok ( nvmetcp_auth_rx_data ( &nvmetcp ) != 0 );
	ok ( nvmetcp_mock_socket.deliveries == 0 );

	/* Header present but the challenge value is truncated */
	nvmetcp.auth.step = NVMETCP_AUTH_STEP_CHALLENGE;
	nvmetcp.auth.transaction = 0x4321;
	nvmetcp.cmd_data_offset = ( len - 1 );
	ok ( nvmetcp_auth_rx_data ( &nvmetcp ) != 0 );
	ok ( nvmetcp_mock_socket.deliveries == 0 );

	/* Short success1 message */
	memset ( &nvmetcp, 0, sizeof ( nvmetcp ) );
	nvmetcp_mock_reset ();
	nvmetcp_mock_attach ( &nvmetcp.socket );
	INIT_LIST_HEAD ( &nvmetcp.process.list );
	nvmetcp.phase = NVMETCP_PHASE_AUTH;
	nvmetcp.auth.step = NVMETCP_AUTH_STEP_SUCCESS1;
	nvmetcp.auth.hl = 32;
	nvmetcp.auth.transaction = 0x4321;
	success1 = ( ( void * ) nvmetcp.cmd_buf );
	memset ( nvmetcp.cmd_buf, 0, sizeof ( nvmetcp.cmd_buf ) );
	success1->auth_type = NVME_AUTH_DHCHAP_MESSAGES;
	success1->auth_id = NVME_AUTH_DHCHAP_MESSAGE_SUCCESS1;
	success1->t_id = cpu_to_le16 ( 0x4321 );
	success1->hl = 32;
	success1->rvalid = 0;
	nvmetcp.cmd_data_offset = ( sizeof ( *success1 ) - 1 );
	ok ( nvmetcp_auth_rx_data ( &nvmetcp ) != 0 );
	ok ( nvmetcp.auth.completed == 0 );
}

/**
 * Report a Secure Boot descriptor containment test
 */
static void sbenroll_contains_test ( void ) {
	static const uint8_t descriptor[] = { 0xde, 0xad, 0xbe, 0xef };
	static const uint8_t mixed[] = {
		0x11, 0x22, 0x33, 0x44, 0xde, 0xad, 0xbe, 0xef, 0x55, 0x66
	};
	static const uint8_t exact[] = { 0xde, 0xad, 0xbe, 0xef };
	static const uint8_t absent[] = {
		0x11, 0x22, 0xde, 0xad, 0xbe, 0x00
	};
	static const uint8_t truncated[] = { 0xde, 0xad, 0xbe };
	static const uint8_t descriptor_b[] = { 0xca, 0xfe, 0xba, 0xbe };
	static const uint8_t combined[] = {
		0xde, 0xad, 0xbe, 0xef, 0xca, 0xfe, 0xba, 0xbe
	};
	static const uint8_t separated[] = {
		0x11, 0x22, 0x33, 0x44, 0xde, 0xad, 0xbe, 0xef,
		0x55, 0x66, 0x77, 0x88, 0xca, 0xfe, 0xba, 0xbe, 0x99
	};
	static const uint8_t only_a[] = {
		0x11, 0xde, 0xad, 0xbe, 0xef, 0x22
	};
	const void *esls[] = { descriptor, descriptor_b };
	const size_t lens[] = { sizeof ( descriptor ), sizeof ( descriptor_b ) };

	/* A variable holding our descriptor plus other entries (e.g. a KEK
	 * with additional certificates) must be treated as present */
	ok ( sbenroll_esl_contains ( mixed, sizeof ( mixed ), descriptor,
				     sizeof ( descriptor ) ) == 1 );
	ok ( sbenroll_esl_contains ( exact, sizeof ( exact ), descriptor,
				     sizeof ( descriptor ) ) == 1 );
	ok ( sbenroll_esl_contains ( absent, sizeof ( absent ), descriptor,
				     sizeof ( descriptor ) ) == 0 );
	ok ( sbenroll_esl_contains ( truncated, sizeof ( truncated ),
				     descriptor, sizeof ( descriptor ) ) == 0 );
	ok ( sbenroll_esl_contains ( NULL, 0, descriptor,
				     sizeof ( descriptor ) ) == 0 );
	ok ( sbenroll_esl_contains ( mixed, sizeof ( mixed ), descriptor,
				     0 ) == 0 );

	/* db may contain other descriptors between ours or reorder them.
	 * Checking both descriptors separately must succeed even though the
	 * concatenated generated payload is not contiguous. */
	ok ( sbenroll_esl_contains ( separated, sizeof ( separated ), combined,
				     sizeof ( combined ) ) == 0 );
	ok ( sbenroll_esls_all_present ( separated, sizeof ( separated ),
					 esls, lens, 2 ) == 1 );
	ok ( sbenroll_esls_all_present ( only_a, sizeof ( only_a ),
					 esls, lens, 2 ) == 0 );
	ok ( sbenroll_esls_all_present ( NULL, 0, esls, lens, 2 ) == 0 );
	ok ( sbenroll_esls_all_present ( separated, sizeof ( separated ),
					 esls, lens, 0 ) == 0 );
}

/**
 * Report an NVMe/TCP self-test result
 */
static void nvmetcp_test_exec ( void ) {

	/* PDU structure layout */
	nvmetcp_layout_test ();

	/* Protocol constants */
	nvmetcp_constant_test ();

	/* Host NQN construction */
	nvmetcp_host_nqn_test ();
	nvmetcp_connect_hostid_test ();

	/* Identify Namespace data parsing */
	nvmetcp_identify_ns_test ();

	/* Target host parsing and device-path URI sanitization */
	nvmetcp_parse_host_test ();
	nvmetcp_device_uri_test ();

	/* NBCT entry formatting and field bounds */
	nvmetcp_nbct_test ();

	/* Command PDU header validation and receive bounds */
	nvmetcp_rx_command_hlen_test ();
	nvmetcp_rx_command_deliver_test ();

	/* R2T range validation and in-flight write gating */
	nvmetcp_rx_r2t_bounds_test ();
	nvmetcp_rx_r2t_retry_test ();

	/* Multi-PDU C2HData receive and completion */
	nvmetcp_rx_c2hdata_test ();

	/* Authentication state machine */
	nvmetcp_auth_try_complete_test ();
	nvmetcp_auth_rx_complete_test ();
	nvmetcp_auth_step_test ();
	nvmetcp_auth_digest_mismatch_test ();
	nvmetcp_auth_short_packet_test ();

	/* Secure Boot descriptor containment */
	sbenroll_contains_test ();
}

/** NVMe/TCP self-test */
struct self_test nvmetcp_test __self_test = {
	.name = "nvmetcp",
	.exec = nvmetcp_test_exec,
};
