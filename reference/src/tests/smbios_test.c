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

/** @file
 *
 * SMBIOS memory device self-tests
 *
 */

/* Forcibly enable assertions */
#undef NDEBUG

/* Identify errors as coming from this file */
#define ERRFILE_smbios_test ( ERRFILE_OTHER | 0x00790000 )
#undef ERRFILE
#define ERRFILE ERRFILE_smbios_test

#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <ipxe/smbios.h>
#include <ipxe/test.h>

/** Extract the portable POSIX code from an iPXE error status */
static int smbios_test_posix ( int rc ) {
	return ( rc < 0 ) ? ( ( -rc ) >> 24 ) : 0;
}

/** Expected memory device size */
static void smbios_size_ok ( const struct smbios_memory_device *memdev,
			     uint64_t expected_kb,
			     const char *file, unsigned int line ) {
	uint64_t size_kb = 0;
	int rc;

	rc = smbios_memory_device_size_kb ( memdev, &size_kb );
	okx ( rc == 0, file, line );
	if ( rc == 0 )
		okx ( size_kb == expected_kb, file, line );
}
#define smbios_size_ok( memdev, kb ) \
	smbios_size_ok ( memdev, kb, __FILE__, __LINE__ )

/** Expected memory device size error */
static void smbios_size_fail ( const struct smbios_memory_device *memdev,
			       int expected_posix,
			       const char *file, unsigned int line ) {
	uint64_t size_kb = 0;
	int rc;

	rc = smbios_memory_device_size_kb ( memdev, &size_kb );
	okx ( smbios_test_posix ( rc ) == expected_posix, file, line );
}
#define smbios_size_fail( memdev, posix ) \
	smbios_size_fail ( memdev, posix, __FILE__, __LINE__ )

/** Perform SMBIOS memory device self-tests */
static void smbios_test_exec ( void ) {
	struct smbios_memory_device memdev;

	memset ( &memdev, 0, sizeof ( memdev ) );
	memdev.header.len = 0x20;

	/* Empty slot is not installed and has no size */
	memdev.size = 0;
	ok ( smbios_memory_device_installed ( &memdev ) == 0 );
	smbios_size_fail ( &memdev, __einfo_posix ( EINFO_ENOENT ) );

	/* Truncated structure is treated as not installed */
	memdev.size = 0x0200;
	memdev.header.len = 0x0D;
	ok ( smbios_memory_device_installed ( &memdev ) == 0 );
	smbios_size_fail ( &memdev, __einfo_posix ( EINFO_ENOENT ) );

	/* Size in MB */
	memset ( &memdev, 0, sizeof ( memdev ) );
	memdev.header.len = 0x20;
	memdev.size = 0x0200;
	ok ( smbios_memory_device_installed ( &memdev ) == 1 );
	smbios_size_ok ( &memdev, ( 512ULL * 1024 ) );

	/* Size in KB when bit 15 is set */
	memdev.size = 0x8400;
	smbios_size_ok ( &memdev, 1024 );

	/* Extended size in MB */
	memdev.size = 0x7FFF;
	memdev.extended_size = 2048;
	smbios_size_ok ( &memdev, ( 2048ULL * 1024 ) );
	memdev.header.len = 0x1F;
	smbios_size_fail ( &memdev, __einfo_posix ( EINFO_ENODATA ) );

	/* Unknown size */
	memdev.header.len = 0x20;
	memdev.size = 0xFFFF;
	ok ( smbios_memory_device_installed ( &memdev ) == 1 );
	smbios_size_fail ( &memdev, __einfo_posix ( EINFO_ENODATA ) );
}

/** SMBIOS memory device self-test */
struct self_test smbios_test __self_test = {
	.name = "smbios",
	.exec = smbios_test_exec,
};
