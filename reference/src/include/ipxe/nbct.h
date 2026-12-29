#ifndef _IPXE_NBCT_H
#define _IPXE_NBCT_H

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

/** @file
 *
 * NVMe boot credentials table (NBCT)
 *
 * Session-scoped NVMe-oF credentials (DH-HMAC-CHAP secret, host NQN)
 * written by the firmware into a custom ACPI table for handoff to the
 * kernel/initramfs, avoiding a second network fetch of credentials.
 */

#include <ipxe/acpi.h>

/** NBCT ACPI table model */
extern struct acpi_model nbct_model __acpi_model;

/** Test-only entry point for the table builder */
extern int nbct_test_install ( int ( * install ) ( struct acpi_header *acpi ) );

#endif /* _IPXE_NBCT_H */
