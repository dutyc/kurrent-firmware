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

/* Identify errors as coming from this file */
#undef ERRFILE
#define ERRFILE ERRFILE_dhcpv6_test

/** @file
 *
 * DHCPv6 bootfile host parsing tests
 *
 */

/* Forcibly enable assertions */
#undef NDEBUG

#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <ipxe/dhcpv6.h>
#include <ipxe/settings.h>
#include <ipxe/test.h>

/**
 * Report a bootfile host parse success test result
 *
 * @v data		Option 59 data
 * @v len		Length of option 59 data
 * @v expected_host	Expected normalized bare host literal
 * @v expected_uri	Expected normalized URI host literal
 * @v file		Test code file
 * @v line		Test code line
 */
static void bootfile_host_okx ( const void *data, size_t len,
				const char *expected_host,
				const char *expected_uri,
				const char *file, unsigned int line ) {
	char host[64];
	char uri_host[68];
	int rc;

	rc = dhcpv6_bootfile_host ( data, len, host, sizeof ( host ),
				    uri_host, sizeof ( uri_host ) );
	okx ( rc == 0, file, line );
	if ( rc == 0 ) {
		okx ( strcmp ( host, expected_host ) == 0, file, line );
		okx ( strcmp ( uri_host, expected_uri ) == 0, file, line );
	}
}
#define bootfile_host_ok( data, len, host, uri ) \
	bootfile_host_okx ( data, len, host, uri, __FILE__, __LINE__ )

/**
 * Report a bootfile host parse failure test result
 *
 * @v data		Option 59 data
 * @v len		Length of option 59 data
 * @v file		Test code file
 * @v line		Test code line
 */
static void bootfile_host_fail_okx ( const void *data, size_t len,
				     const char *file, unsigned int line ) {
	char host[64];
	char uri_host[68];
	int rc;

	rc = dhcpv6_bootfile_host ( data, len, host, sizeof ( host ),
				    uri_host, sizeof ( uri_host ) );
	okx ( ( rc < 0 ) &&
	      ( ( ( -rc ) >> 24 ) == __einfo_posix ( EINFO_EINVAL ) ),
	      file, line );
}
#define bootfile_host_fail( data, len ) \
	bootfile_host_fail_okx ( data, len, __FILE__, __LINE__ )

/**
 * Report a bootfile host string parse success test result
 *
 * @v url			Option 59 URL
 * @v expected_host		Expected normalized bare host literal
 * @v expected_uri		Expected normalized URI host literal
 * @v file			Test code file
 * @v line			Test code line
 */
static void bootfile_url_okx ( const char *url, const char *expected_host,
			       const char *expected_uri, const char *file,
			       unsigned int line ) {
	bootfile_host_okx ( url, strlen ( url ), expected_host, expected_uri,
			    file, line );
}
#define bootfile_url_ok( url, host, uri ) \
	bootfile_url_okx ( url, host, uri, __FILE__, __LINE__ )

/**
 * Report a bootfile host string parse failure test result
 *
 * @v url		Option 59 URL
 * @v file		Test code file
 * @v line		Test code line
 */
static void bootfile_url_fail_okx ( const char *url, const char *file,
				    unsigned int line ) {
	bootfile_host_fail_okx ( url, strlen ( url ), file, line );
}
#define bootfile_url_fail( url ) \
	bootfile_url_fail_okx ( url, __FILE__, __LINE__ )

/**
 * Check derived setting registration
 *
 * @v name		Setting name
 * @v file		Test code file
 * @v line		Test code line
 */
static void bootfile_setting_okx ( const char *name, const char *file,
				   unsigned int line ) {
	char name_buf[32];
	struct settings *settings;
	struct setting setting;
	int rc;

	snprintf ( name_buf, sizeof ( name_buf ), "%s", name );
	rc = parse_setting_name ( name_buf, find_child_settings, &settings,
				  &setting );
	okx ( rc == 0, file, line );
	if ( rc == 0 ) {
		okx ( setting.scope == &dhcpv6_scope, file, line );
		okx ( setting.tag == 0, file, line );
		okx ( setting.type == &setting_type_string, file, line );
		okx ( setting.name && ( strcmp ( setting.name, name ) == 0 ),
		      file, line );
	}
}
#define bootfile_setting_ok( name ) \
	bootfile_setting_okx ( name, __FILE__, __LINE__ )

/**
 * Perform DHCPv6 bootfile host parsing self-tests
 *
 */
static void dhcpv6_test_exec ( void ) {
	static const char embedded_nul[] = {
		'h', 't', 't', 'p', 's', ':', '/', '/',
		'1', '9', '2', '.', '0', '.', '2', '.', '1', '0',
		'\0', '/', 'b', 'o', 'o', 't'
	};

	/* Valid IPv4 hosts */
	bootfile_url_ok ( "https://192.0.2.10/boot/ipxe",
			  "192.0.2.10", "192.0.2.10" );
	bootfile_url_ok ( "https://192.0.2.10",
			  "192.0.2.10", "192.0.2.10" );
	bootfile_url_ok ( "https://192.0.2.10:8443/boot/ipxe?x=1#frag",
			  "192.0.2.10", "192.0.2.10" );
	bootfile_url_ok ( "HTTPS://192.0.2.10/boot/ipxe",
			  "192.0.2.10", "192.0.2.10" );

	/* Valid IPv6 and ULA hosts */
	bootfile_url_ok ( "https://[2001:0db8:0:0:0:0:0:1]/boot/ipxe",
			  "2001:db8::1", "[2001:db8::1]" );
	bootfile_url_ok ( "https://[2001:db8::1]:8443/boot/ipxe?x=1",
			  "2001:db8::1", "[2001:db8::1]" );
	bootfile_url_ok ( "https://[FD00:0080::0002]/boot/ipxe",
			  "fd00:80::2", "[fd00:80::2]" );
	bootfile_url_ok ( "https://[fd00:80::2]:9999/boot/ipxe#frag",
			  "fd00:80::2", "[fd00:80::2]" );
	bootfile_url_ok ( "https://[fd00:80::2]",
			  "fd00:80::2", "[fd00:80::2]" );

	/* Invalid schemes and malformed URLs */
	bootfile_host_fail ( "", 0 );
	bootfile_url_fail ( "https://" );
	bootfile_url_fail ( "https:/192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "http://192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "tftp://192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "ftp://192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "192.0.2.0/24" );
	bootfile_url_fail ( " https://192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "https:// 192.0.2.10/boot/ipxe" );
	bootfile_host_fail ( embedded_nul, sizeof ( embedded_nul ) );

	/* Invalid hostnames and IPv4 literals */
	bootfile_url_fail ( "https://controller.example/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10.example/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.256/boot/ipxe" );
	bootfile_url_fail ( "https://192.168.01.1/boot/ipxe" );
	bootfile_url_fail ( "https://192.168.1.1.2/boot/ipxe" );
	bootfile_url_fail ( "https://.1.2.3/boot/ipxe" );
	bootfile_url_fail ( "https://1.2.3./boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10%25eth0/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10 /boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10:abc/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10:/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10:0/boot/ipxe" );
	bootfile_url_fail ( "https://192.0.2.10:65536/boot/ipxe" );
	bootfile_url_fail ( "https://0.0.0.0/boot/ipxe" );
	bootfile_url_fail ( "https://255.255.255.255/boot/ipxe" );
	bootfile_url_fail ( "https://127.0.0.1/boot/ipxe" );
	bootfile_url_fail ( "https://127.255.255.254/boot/ipxe" );
	bootfile_url_fail ( "https://169.254.1.1/boot/ipxe" );
	bootfile_url_fail ( "https://224.0.0.1/boot/ipxe" );
	bootfile_url_fail ( "https://239.255.255.255/boot/ipxe" );

	/* Invalid IPv6 literals and addresses */
	bootfile_url_fail ( "https://fd00:80::2/boot/ipxe" );
	bootfile_url_fail ( "https://2001:db8::1/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8::1/boot/ipxe" );
	bootfile_url_fail ( "https://2001:db8::1]/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8::1]x/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8::1]:/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8::1]:70000/boot/ipxe" );
	bootfile_url_fail ( "https://[192.0.2.10]/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8::1::2]/boot/ipxe" );
	bootfile_url_fail ( "https://[2001:db8:::1]/boot/ipxe" );
	bootfile_url_fail ( "https://[fe80::1%25eth0]/boot/ipxe" );
	bootfile_url_fail ( "https://[fd00:80::2%eth0]/boot/ipxe" );
	bootfile_url_fail ( "https://[::ffff:192.0.2.1]/boot/ipxe" );
	bootfile_url_fail ( "https://[::ffff:c000:201]/boot/ipxe" );
	bootfile_url_fail ( "https://[::1]/boot/ipxe" );
	bootfile_url_fail ( "https://[::]/boot/ipxe" );
	bootfile_url_fail ( "https://[fe80::1]/boot/ipxe" );
	bootfile_url_fail ( "https://[ff02::1]/boot/ipxe" );

	/* Invalid userinfo */
	bootfile_url_fail ( "https://user@192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "https://user:pass@192.0.2.10/boot/ipxe" );
	bootfile_url_fail ( "https://user@[fd00:80::2]/boot/ipxe" );

	/* Derived settings are registered in the DHCPv6 scope */
	bootfile_setting_ok ( "bootfile-host" );
	bootfile_setting_ok ( "bootfile-uri-host" );
}

/** DHCPv6 bootfile host parsing self-test */
struct self_test dhcpv6_test __self_test = {
	.name = "dhcpv6",
	.exec = dhcpv6_test_exec,
};
