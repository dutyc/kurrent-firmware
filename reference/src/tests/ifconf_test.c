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
 * Concurrent network configuration self-tests
 *
 */

/* Forcibly enable assertions */
#undef NDEBUG

/* Identify errors as coming from this file */
#undef ERRFILE
#define ERRFILE ERRFILE_ifconf_test

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <ipxe/iobuf.h>
#include <ipxe/interface.h>
#include <ipxe/netdevice.h>
#include <ipxe/test.h>
#include <ipxe/timer.h>
#include <usr/ifmgmt.h>

/** Extract the portable POSIX code from an iPXE error status */
static int ifconf_test_posix ( int rc ) {
	return ( rc < 0 ) ? ( ( -rc ) >> 24 ) : 0;
}

/** A fake configurator session */
struct fake_config {
	/** Job control interface */
	struct interface job;
	/** Number of times start() was called */
	unsigned int started;
	/** Number of completions or cancellations */
	unsigned int finished;
	/** Last completion/cancellation status */
	int last_rc;
	/** Complete immediately during start() */
	int complete;
	/** Status passed to an immediate completion */
	int complete_rc;
	/** Configurator is applicable */
	int enabled;
};

static void fake_config_job_close ( struct fake_config *fake, int rc ) {
	fake->finished++;
	fake->last_rc = rc;
	intf_shutdown ( &fake->job, rc );
}

static struct interface_operation fake_config_job_op[] = {
	INTF_OP ( intf_close, struct fake_config *, fake_config_job_close ),
};

static struct interface_descriptor fake_config_job_desc =
	INTF_DESC ( struct fake_config, job, fake_config_job_op );

static void fake_config_finish ( struct fake_config *fake, int rc ) {
	fake->finished++;
	fake->last_rc = rc;
	intf_shutdown ( &fake->job, rc );
}

static int fake_config_start ( struct fake_config *fake, struct interface *job ) {
	fake->started++;
	intf_init ( &fake->job, &fake_config_job_desc, NULL );
	intf_plug_plug ( &fake->job, job );
	if ( fake->complete )
		fake_config_finish ( fake, fake->complete_rc );
	return 0;
}

static struct fake_config fake_success;
static struct fake_config fake_pending;
static struct fake_config fake_fail;
static struct fake_config fake_partial[2];
static unsigned int fake_partial_started;
static int fake_partial_enabled;

static int fake_success_applies ( struct net_device *netdev __unused ) {
	return fake_success.enabled;
}

static int fake_success_start ( struct interface *job,
				struct net_device *netdev __unused ) {
	return fake_config_start ( &fake_success, job );
}

static int fake_pending_applies ( struct net_device *netdev __unused ) {
	return fake_pending.enabled;
}

static int fake_pending_start ( struct interface *job,
				struct net_device *netdev __unused ) {
	return fake_config_start ( &fake_pending, job );
}

static int fake_fail_applies ( struct net_device *netdev __unused ) {
	return fake_fail.enabled;
}

static int fake_fail_start ( struct interface *job,
			     struct net_device *netdev __unused ) {
	return fake_config_start ( &fake_fail, job );
}

static struct net_device_configurator fake_success_configurator
	__net_device_configurator = {
	.name = "test-success",
	.applies = fake_success_applies,
	.start = fake_success_start,
};

static struct net_device_configurator fake_pending_configurator
	__net_device_configurator = {
	.name = "test-pending",
	.applies = fake_pending_applies,
	.start = fake_pending_start,
};

static struct net_device_configurator fake_fail_configurator
	__net_device_configurator = {
	.name = "test-fail",
	.applies = fake_fail_applies,
	.start = fake_fail_start,
};

static int fake_partial_applies ( struct net_device *netdev __unused ) {
	return fake_partial_enabled;
}

static int fake_partial_start ( struct interface *job,
				struct net_device *netdev __unused ) {
	unsigned int index = fake_partial_started++;

	if ( index == 0 )
		return fake_config_start ( &fake_partial[0], job );
	return -EIO;
}

static struct net_device_configurator fake_partial_a_configurator
	__net_device_configurator = {
	.name = "test-partial-a",
	.applies = fake_partial_applies,
	.start = fake_partial_start,
};

static struct net_device_configurator fake_partial_b_configurator
	__net_device_configurator = {
	.name = "test-partial-b",
	.applies = fake_partial_applies,
	.start = fake_partial_start,
};

static void fake_reset ( struct fake_config *fake, int complete,
			 int complete_rc ) {
	memset ( fake, 0, sizeof ( *fake ) );
	fake->complete = complete;
	fake->complete_rc = complete_rc;
	fake->enabled = 1;
}

static void fake_disable_all ( void ) {
	fake_success.enabled = 0;
	fake_pending.enabled = 0;
	fake_fail.enabled = 0;
	fake_partial_enabled = 0;
}

static const char * fake_ntoa ( const void *ll_addr __unused ) {
	return "00:00:00:00:00:00";
}

static int fake_push ( struct net_device *netdev __unused,
		       struct io_buffer *iobuf __unused,
		       const void *ll_dest __unused,
		       const void *ll_source __unused,
		       uint16_t net_proto __unused ) {
	return -ENOTSUP;
}

static void fake_init_addr ( const void *hw_addr __unused,
			     void *ll_addr ) {
	memset ( ll_addr, 0, 6 );
}

static int fake_mc_hash ( unsigned int af __unused,
			  const void *net_addr __unused, void *ll_addr ) {
	memset ( ll_addr, 0, 6 );
	return 0;
}

static int fake_eth_addr ( const void *ll_addr, void *eth_addr ) {
	memcpy ( eth_addr, ll_addr, 6 );
	return 0;
}

static int fake_eui64 ( const void *ll_addr, void *eui64 ) {
	uint8_t *eui = eui64;
	const uint8_t *ll = ll_addr;

	memset ( eui, 0, 8 );
	eui[0] = ( ll[0] ^ 0x02 );
	eui[1] = ll[1];
	eui[2] = ll[2];
	eui[3] = 0xff;
	eui[4] = 0xfe;
	eui[5] = ll[3];
	eui[6] = ll[4];
	eui[7] = ll[5];
	return 0;
}

static struct ll_protocol fake_ll_protocol = {
	.name = "fake",
	.push = fake_push,
	.init_addr = fake_init_addr,
	.ntoa = fake_ntoa,
	.mc_hash = fake_mc_hash,
	.eth_addr = fake_eth_addr,
	.eui64 = fake_eui64,
	.hw_addr_len = 6,
	.ll_addr_len = 6,
	.ll_header_len = 14,
};

static void fake_netdev_close ( struct net_device *netdev __unused ) {
}

static int fake_netdev_transmit ( struct net_device *netdev __unused,
				  struct io_buffer *iobuf __unused ) {
	return -ENOTSUP;
}

static void fake_netdev_poll ( struct net_device *netdev __unused ) {
}

static int fake_netdev_open ( struct net_device *netdev __unused ) {
	return 0;
}

static struct net_device_operations fake_netdev_ops = {
	.open = fake_netdev_open,
	.close = fake_netdev_close,
	.transmit = fake_netdev_transmit,
	.poll = fake_netdev_poll,
};

static struct net_device * fake_netdev_new ( void ) {
	struct net_device *netdev;

	netdev = alloc_netdev ( 0 );
	if ( ! netdev )
		return NULL;
	netdev->ll_protocol = &fake_ll_protocol;
	netdev_init ( netdev, &fake_netdev_ops );
	snprintf ( netdev->name, sizeof ( netdev->name ), "testnet" );
	/* Pre-open the device so the test does not invoke driver
	 * notification callbacks registered by unrelated subsystems.
	 */
	netdev->state = NETDEV_OPEN;
	netdev->link_rc = 0;
	return netdev;
}

/**
 * Perform concurrent configuration self-tests
 *
 */
static void ifconf_test_exec ( void ) {
	struct net_device *netdev;
	struct net_device_configuration *config;
	int rc;

	/* Cancel preserves a completed success and stops the pending job */
	fake_reset ( &fake_success, 1, 0 );
	fake_reset ( &fake_pending, 0, 0 );
	netdev = fake_netdev_new ();
	ok ( netdev != NULL );
	if ( ! netdev )
		return;
	rc = netdev_configure ( netdev, &fake_success_configurator );
	ok ( rc == 0 );
	ok ( fake_success.started == 1 );
	ok ( fake_success.finished == 1 );
	ok ( netdev_configuration_ok ( netdev ) == 1 );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	rc = netdev_configure ( netdev, &fake_pending_configurator );
	ok ( rc == 0 );
	ok ( fake_pending.started == 1 );
	ok ( fake_pending.finished == 0 );
	ok ( netdev_configuration_in_progress ( netdev ) == 1 );
	netdev_configure_cancel ( netdev );
	ok ( fake_pending.finished == 1 );
	ok ( ifconf_test_posix ( fake_pending.last_rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	config = netdev_configuration ( netdev, &fake_pending_configurator );
	ok ( ifconf_test_posix ( config->rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	ok ( netdev_configuration_ok ( netdev ) == 1 );
	config = netdev_configuration ( netdev, &fake_success_configurator );
	ok ( config->rc == 0 );
	netdev_put ( netdev );

	/* A completed failure leaves no success and no ongoing job */
	fake_reset ( &fake_fail, 1, -EIO );
	netdev = fake_netdev_new ();
	ok ( netdev != NULL );
	if ( ! netdev )
		return;
	rc = netdev_configure ( netdev, &fake_fail_configurator );
	ok ( rc == 0 );
	ok ( fake_fail.started == 1 );
	ok ( fake_fail.finished == 1 );
	config = netdev_configuration ( netdev, &fake_fail_configurator );
	ok ( ifconf_test_posix ( config->rc ) ==
	      __einfo_posix ( EINFO_EIO ) );
	ok ( netdev_configuration_ok ( netdev ) == 0 );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	netdev_put ( netdev );

	/* ifconf --any returns on the first success and cancels the rest */
	fake_reset ( &fake_success, 1, 0 );
	fake_reset ( &fake_pending, 0, 0 );
	fake_reset ( &fake_fail, 0, 0 );
	fake_disable_all ();
	fake_success.enabled = 1;
	fake_pending.enabled = 1;
	netdev = fake_netdev_new ();
	ok ( netdev != NULL );
	if ( ! netdev )
		return;
	rc = ifconf_any ( netdev, TICKS_PER_SEC );
	ok ( rc == 0 );
	ok ( fake_success.started == 1 );
	ok ( fake_success.finished == 1 );
	ok ( fake_pending.started == 1 );
	ok ( fake_pending.finished == 1 );
	ok ( ifconf_test_posix ( fake_pending.last_rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	config = netdev_configuration ( netdev, &fake_success_configurator );
	ok ( config->rc == 0 );
	ok ( netdev_configuration_ok ( netdev ) == 1 );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	netdev_put ( netdev );

	/* ifconf --any cancels started jobs when a later start fails */
	fake_reset ( &fake_partial[0], 0, 0 );
	fake_reset ( &fake_partial[1], 0, 0 );
	fake_partial_started = 0;
	fake_disable_all ();
	fake_partial_enabled = 1;
	netdev = fake_netdev_new ();
	ok ( netdev != NULL );
	if ( ! netdev )
		return;
	rc = ifconf_any ( netdev, TICKS_PER_SEC );
	ok ( ifconf_test_posix ( rc ) == __einfo_posix ( EINFO_EIO ) );
	ok ( fake_partial_started == 2 );
	ok ( fake_partial[0].started == 1 );
	ok ( fake_partial[0].finished == 1 );
	ok ( ifconf_test_posix ( fake_partial[0].last_rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	config = netdev_configuration ( netdev, &fake_partial_a_configurator );
	rc = ifconf_test_posix ( config->rc );
	ok ( ( rc == __einfo_posix ( EINFO_ECANCELED ) ) ||
	      ( rc == __einfo_posix ( EINFO_EIO ) ) );
	config = netdev_configuration ( netdev, &fake_partial_b_configurator );
	ok ( ifconf_test_posix ( config->rc ) != rc );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	netdev_put ( netdev );

	/* ifconf --any cancels pending jobs on timeout */
	fake_reset ( &fake_pending, 0, 0 );
	fake_disable_all ();
	fake_pending.enabled = 1;
	netdev = fake_netdev_new ();
	ok ( netdev != NULL );
	if ( ! netdev )
		return;
	rc = ifconf_any ( netdev, 1 );
	ok ( ifconf_test_posix ( rc ) == __einfo_posix ( EINFO_ETIMEDOUT ) );
	ok ( fake_pending.started == 1 );
	ok ( fake_pending.finished == 1 );
	ok ( ifconf_test_posix ( fake_pending.last_rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	config = netdev_configuration ( netdev, &fake_pending_configurator );
	ok ( ifconf_test_posix ( config->rc ) ==
	      __einfo_posix ( EINFO_ECANCELED ) );
	ok ( netdev_configuration_in_progress ( netdev ) == 0 );
	netdev_put ( netdev );
}

/** Concurrent configuration self-test */
struct self_test ifconf_test __self_test = {
	.name = "ifconf",
	.exec = ifconf_test_exec,
};
