/*
 * Copyright (C) 2026 hexchora-firmware project contributors.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * version 2 as published by the Free Software Foundation.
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
 */

FILE_LICENCE ( GPL2_ONLY );

/** @file
 *
 * Realtek register access self-tests
 *
 */

/* Forcibly enable assertions */
#undef NDEBUG

/* Identify errors as coming from this file */
#define ERRFILE_realtek_test ( ERRFILE_OTHER | 0x00780000 )
#undef ERRFILE
#define ERRFILE ERRFILE_realtek_test

#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <ipxe/io.h>
#include <ipxe/timer.h>
#include <ipxe/netdevice.h>
#include <ipxe/ethernet.h>
#include <ipxe/if_ether.h>
#include <ipxe/iobuf.h>
#include <ipxe/malloc.h>
#include <ipxe/pci.h>
#include <ipxe/dma.h>
#include <ipxe/nvs.h>
#include <ipxe/threewire.h>
#include <ipxe/bitbash.h>
#include <ipxe/mii.h>
#include <ipxe/test.h>
#include "drivers/net/realtek.h"

/** Mock MMIO register space */
static uint32_t mock_mmio[ 0x6000 / 4 ];

/** Mock EPHY registers */
static uint16_t mock_ephy[32];
/** Mock EPHY timeout */
static int mock_ephy_timeout;

/** Mock CSI registers */
static uint32_t mock_csi[0x1000];
/** Mock CSI timeout */
static int mock_csi_timeout;
/** Mock CSI write count */
static unsigned int mock_csi_writes;

/** Extract mock register offset */
static size_t mock_offset ( volatile void *addr ) {
	return ( ( uint8_t * ) addr - ( uint8_t * ) mock_mmio );
}

/** Mock EPHY register access */
static void mock_ephy_access ( uint32_t data ) {
	unsigned int reg = ( ( data >> RTL_EPHYAR_REG_SHIFT ) &
			     RTL_EPHYAR_REG_MASK );

	if ( data & RTL_EPHYAR_FLAG ) {
		if ( ! mock_ephy_timeout ) {
			mock_ephy[reg] = ( data & RTL_EPHYAR_DATA_MASK );
			mock_mmio[RTL_EPHYAR / 4] =
				( reg << RTL_EPHYAR_REG_SHIFT );
		} else {
			mock_mmio[RTL_EPHYAR / 4] = data;
		}
		return;
	}

	if ( ! mock_ephy_timeout ) {
		mock_mmio[RTL_EPHYAR / 4] =
			( RTL_EPHYAR_FLAG |
			  ( reg << RTL_EPHYAR_REG_SHIFT ) |
			  mock_ephy[reg] );
	} else {
		mock_mmio[RTL_EPHYAR / 4] = ( reg << RTL_EPHYAR_REG_SHIFT );
	}
}

/** Mock CSI register access */
static void mock_csi_access ( uint32_t data ) {
	unsigned int addr = ( data & RTL_CSIAR_ADDR_MASK );

	if ( data & RTL_CSIAR_FLAG ) {
		mock_csi_writes++;
		if ( ! mock_csi_timeout ) {
			mock_csi[addr] = mock_mmio[RTL_CSIDR / 4];
			mock_mmio[RTL_CSIAR / 4] =
				( data & ~RTL_CSIAR_FLAG );
		} else {
			mock_mmio[RTL_CSIAR / 4] = data;
		}
		return;
	}

	if ( ! mock_csi_timeout ) {
		mock_mmio[RTL_CSIDR / 4] = mock_csi[addr];
		mock_mmio[RTL_CSIAR / 4] = ( data | RTL_CSIAR_FLAG );
	} else {
		mock_mmio[RTL_CSIAR / 4] = data;
	}
}

static uint8_t mock_readb ( volatile uint8_t *addr ) {
	return *addr;
}

static uint16_t mock_readw ( volatile uint16_t *addr ) {
	return *addr;
}

static uint32_t mock_readl ( volatile uint32_t *addr ) {
	return *addr;
}

static void mock_writeb ( uint8_t data, volatile uint8_t *addr ) {
	*addr = data;
}

static void mock_writew ( uint16_t data, volatile uint16_t *addr ) {
	*addr = data;
}

static void mock_writel ( uint32_t data, volatile uint32_t *addr ) {
	size_t off = mock_offset ( addr );

	if ( off == RTL_EPHYAR ) {
		mock_ephy_access ( data );
	} else if ( off == RTL_CSIAR ) {
		mock_csi_access ( data );
	} else {
		*addr = data;
	}
}

#undef readb
#define readb( addr ) mock_readb ( addr )
#undef readw
#define readw( addr ) mock_readw ( addr )
#undef readl
#define readl( addr ) mock_readl ( addr )
#undef writeb
#define writeb( data, addr ) mock_writeb ( ( data ), ( addr ) )
#undef writew
#define writew( data, addr ) mock_writew ( ( data ), ( addr ) )
#undef writel
#define writel( data, addr ) mock_writel ( ( data ), ( addr ) )
#undef udelay
#define udelay( usecs ) do { ( void ) ( usecs ); } while ( 0 )
#undef mdelay
#define mdelay( msecs ) do { ( void ) ( msecs ); } while ( 0 )

#include "drivers/net/realtek.c"

/** Reset mock hardware */
static void mock_reset ( void ) {
	memset ( mock_mmio, 0, sizeof ( mock_mmio ) );
	memset ( mock_ephy, 0, sizeof ( mock_ephy ) );
	memset ( mock_csi, 0, sizeof ( mock_csi ) );
	mock_ephy_timeout = 0;
	mock_csi_timeout = 0;
	mock_csi_writes = 0;
}

/** Perform Realtek register access self-tests */
static void realtek_test_exec ( void ) {
	struct realtek_nic rtl;
	struct pci_device pci;

	memset ( &rtl, 0, sizeof ( rtl ) );
	memset ( &pci, 0, sizeof ( pci ) );
	rtl.regs = mock_mmio;
	rtl.pci = &pci;

	/* CSI modify preserves unmodified bits */
	mock_reset ();
	mock_csi[0x0890] = 0x00000003;
	realtek_csi_modify ( &rtl, 0x0890, 0x00000001, 0 );
	ok ( mock_csi[0x0890] == 0x00000002 );
	ok ( mock_csi_writes == 1 );
	mock_csi[0x070c] = 0x12000000;
	realtek_csi_modify ( &rtl, 0x070c, 0xff000000, 0x27000000 );
	ok ( mock_csi[0x070c] == 0x27000000 );

	/* CSI modify does not write back after a read timeout */
	mock_reset ();
	mock_csi_timeout = 1;
	mock_csi[0x0890] = 0x00001234;
	realtek_csi_modify ( &rtl, 0x0890, 0x00000001, 0 );
	ok ( mock_csi_writes == 0 );
	ok ( mock_csi[0x0890] == 0x00001234 );

	/* EPHY init applies masks while preserving other bits */
	mock_reset ();
	rtl.mac_ver = 63;
	mock_ephy[0x22 & RTL_EPHYAR_REG_MASK] = 0xffff;
	mock_ephy[0x62 & RTL_EPHYAR_REG_MASK] = 0xffff;
	realtek_hw_start_8125 ( &rtl );
	ok ( mock_ephy[0x22 & RTL_EPHYAR_REG_MASK] == 0xffef );
	ok ( mock_ephy[0x62 & RTL_EPHYAR_REG_MASK] == 0xffef );
	ok ( mock_ephy[0x0b & RTL_EPHYAR_REG_MASK] == 0xa908 );
	ok ( mock_ephy[0x1e & RTL_EPHYAR_REG_MASK] == 0x20eb );
	ok ( mock_ephy[0x4b & RTL_EPHYAR_REG_MASK] == 0xa908 );
	ok ( mock_ephy[0x5e & RTL_EPHYAR_REG_MASK] == 0x20eb );

	/* Full-mask EPHY entries are written directly */
	mock_reset ();
	rtl.mac_ver = 61;
	realtek_hw_start_8125 ( &rtl );
	ok ( mock_ephy[0x04 & RTL_EPHYAR_REG_MASK] == 0xd000 );
	ok ( mock_ephy[0x69 & RTL_EPHYAR_REG_MASK] == 0xfe04 );
}

/** Realtek register access self-test */
struct self_test realtek_test __self_test = {
	.name = "realtek",
	.exec = realtek_test_exec,
};
