#!/bin/bash
# test-nvmeof-dhcp-iface.sh - stub test for DHCP interface selection in hooks/nvmeof
# (no VM)
#
# Usage: bash test/archlinux/test-nvmeof-dhcp-iface.sh [dash|bash]
#
# Method: rewrite the absolute paths in the hook to a temporary directory, mock
# /sys/class/net, ip, dhcpcd and nvmeof-connect, and assert candidate order and
# per-interface attempts: first NBFT iface -> carrier=1 -> remaining non-lo
# interfaces, tried one by one until the target address family is obtained.
# The target family comes from nvmeof-connect --target-adrfam; IPv6 must use
# dhcpcd -6 and wait for a global IPv6 address, IPv4 keeps dhcpcd -4.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK_SRC=$ROOT/golden/archlinux/mkinitcpio-nvmeof/hooks/nvmeof
RUN_SHELL=${1:-dash}
fail=0

new_env() {
    local tmp iface
    tmp=$(mktemp -d)
    mkdir -p "$tmp/sys/net" "$tmp/usr/bin" "$tmp/usr/sbin" "$tmp/bin" \
        "$tmp/var-lib-dhcpcd" "$tmp/usr/local/sbin" "$tmp/run" "$tmp/tables" \
        "$tmp/etc/tlshd"
    : > "$tmp/keyctl.log"; : > "$tmp/etc/tlshd/config"
    : > "$tmp/tty"; : > "$tmp/kmsg"; : > "$tmp/leases4"; : > "$tmp/leases6"
    : > "$tmp/dhcpcd.log"; : > "$tmp/dhcpcd.args"; : > "$tmp/ip.log"
    for iface in "$@"; do mkdir -p "$tmp/sys/net/$iface"; done
    cat > "$tmp/bin/ip" <<EOF
#!/bin/bash
echo "\$*" >> "$tmp/ip.log"
if [ "\$1" = "-4" ] && [ "\$2" = "addr" ] && [ "\$3" = "show" ]; then
    dev=\${@: -1}
    grep -qx "\$dev" "$tmp/leases4" && echo "    inet 10.0.0.2/24 scope global \$dev"
    exit 0
fi
if [ "\$1" = "-6" ] && [ "\$2" = "addr" ] && [ "\$3" = "show" ]; then
    dev=\${@: -1}
    grep -qx "\$dev" "$tmp/leases6" && echo "    inet6 2001:db8::2/64 scope global \$dev"
    exit 0
fi
if [ "\$1" = "-4" ] && [ "\$3" = "addr" ]; then
    while read -r l; do echo "\$l UP 10.0.0.2/24"; done < "$tmp/leases4"
fi
if [ "\$1" = "-6" ] && [ "\$3" = "addr" ]; then
    while read -r l; do echo "\$l UP 2001:db8::2/64"; done < "$tmp/leases6"
fi
exit 0
EOF
    cat > "$tmp/usr/bin/dhcpcd" <<EOF
#!/bin/bash
dev=\${@: -1}
echo "\$*" >> "$tmp/dhcpcd.args"
echo "\$dev" >> "$tmp/dhcpcd.log"
if [ "\${1:-}" = "-6" ]; then
    [ "\$dev" = "\${STUB_LEASE6_ON:-}" ] && echo "\$dev" >> "$tmp/leases6"
else
    [ "\$dev" = "\${STUB_LEASE_ON:-}" ] && echo "\$dev" >> "$tmp/leases4"
fi
exit 0
EOF
    cat > "$tmp/usr/local/sbin/nvmeof-connect" <<'EOF'
#!/bin/sh
case "$1" in
--target-adrfam) printf '%s\n' "${STUB_TARGET_FAMILY:-ipv4}" ;;
esac
EOF
    cat > "$tmp/usr/sbin/tlshd" <<'EOF'
#!/bin/sh
exec /bin/sleep 300
EOF
    cat > "$tmp/bin/keyctl" <<EOF
#!/bin/sh
echo "\$*" >> "$tmp/keyctl.log"
if [ "\$1" = "session" ]; then
    shift 2
    exec "\$@"
fi
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"
    chmod 755 "$tmp/bin/ip" "$tmp/usr/bin/dhcpcd" \
        "$tmp/usr/local/sbin/nvmeof-connect" "$tmp/usr/sbin/tlshd" \
        "$tmp/bin/keyctl" "$tmp/bin/sleep"
    sed -e "s|/sys/class/net|$tmp/sys/net|g" \
        -e "s|/etc/tlshd|$tmp/etc/tlshd|g" \
        -e "s|/dev/kmsg|$tmp/kmsg|g" \
        -e "s|/var/lib/dhcpcd|$tmp/var-lib-dhcpcd|g" \
        -e "s|/usr/sbin/tlshd|$tmp/usr/sbin/tlshd|g" \
        -e "s|/run/|$tmp/run/|g" \
        "$ROOT/initramfs-nvmeof/nvmeof-runtime" > "$tmp/nvmeof-runtime"
    sed -e "s|/sys/class/net|$tmp/sys/net|g" \
        -e "s|/usr/bin/dhcpcd|$tmp/usr/bin/dhcpcd|g" \
        -e "s|/usr/local/sbin/nvmeof-connect|$tmp/usr/local/sbin/nvmeof-connect|g" \
        -e "s|/usr/libexec/nvmeof-runtime|$tmp/nvmeof-runtime|g" \
        -e "s|/sys/firmware/acpi/tables|$tmp/tables|g" \
        -e "s|/proc/cmdline|$tmp/cmdline|g" \
        -e "s|/usr/sbin/tlshd|$tmp/usr/sbin/tlshd|g" \
        -e "s|/dev/kmsg|$tmp/kmsg|g" \
        -e "s|/var/lib/dhcpcd|$tmp/var-lib-dhcpcd|g" \
        -e "s|/run/|$tmp/run/|g" \
        -e "s|/dev/ttyS0|$tmp/tty|g" \
        "$HOOK_SRC" > "$tmp/nvmeof"
    printf '%s\n' "$tmp"
}

run_case() { # name family expected_candidates expected_attempts lease_on first_nbft_iface iface...
    local name=$1 family=$2 want_cand=$3 want_try=$4 lease=$5 nbft0=$6
    local tmp iface n carrier got_line got_family got_cand got_try want_arg got_arg
    shift 6
    local -a ifaces
    ifaces=()
    local item
    while IFS= read -r item; do
        ifaces+=("$item")
    done < <(printf '%s\n' "$@" | cut -d: -f1)
    tmp=$(new_env "${ifaces[@]}")
    for iface in "$@"; do
        n=${iface%%:*}; carrier=${iface#*:}
        [ "$carrier" = "$iface" ] && carrier=
        [ -n "$carrier" ] && echo "$carrier" > "$tmp/sys/net/$n/carrier"
    done
    if [ "$family" = "detect-ipv6" ] || [ "$family" = "detect-ipv4" ]; then
        local stub_family=${family#detect-}
        PATH="$tmp/bin:$PATH" STUB_LEASE_ON="$lease" STUB_LEASE6_ON="$lease" \
            STUB_TARGET_FAMILY="$stub_family" NVMEOF_RECORDS="$nbft0" \
            "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; run_dhcp" \
            </dev/null >/dev/null 2>&1
    else
        local arg=$family
        [ "$arg" = any ] && arg=ipv4
        PATH="$tmp/bin:$PATH" STUB_LEASE_ON="$lease" STUB_LEASE6_ON="$lease" \
            NVMEOF_RECORDS="$nbft0" \
            "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; run_dhcp '$arg'" \
            </dev/null >/dev/null 2>&1
    fi
    got_line=$(sed -n 's/^nvmeof: DHCP family: //p' "$tmp/tty" | tail -1)
    got_family=${got_line%%;*}
    got_cand=${got_line#*candidates: }
    got_cand=$(printf '%s' "$got_cand" | sed 's/ *$//')
    got_try=$(tr '\n' ' ' < "$tmp/dhcpcd.log" | sed 's/ *$//')
    want_arg=-4
    [ "$got_family" = "ipv6" ] && want_arg=-6
    got_arg=$(awk '{print $1}' "$tmp/dhcpcd.args" | sort -u | tr '\n' ' ' | sed 's/ *$//')
    local want_family
    want_family=${family#detect-}
    [ "$want_family" = any ] && want_family=$got_family
    if [ "$got_family" = "$want_family" ] && [ "$got_cand" = "$want_cand" ] && \
       [ "$got_try" = "$want_try" ]; then
        if [ -z "$want_try" ] || [ "$got_arg" = "$want_arg" ]; then
            echo "PASS: $name (family $got_family, candidates [$got_cand], attempts [$got_try], dhcpcd [$got_arg])"
        else
            echo "FAIL: $name" >&2
            echo "  expected dhcpcd [$want_arg], got [$got_arg]" >&2
            fail=1
        fi
    else
        echo "FAIL: $name" >&2
        echo "  expected family $want_family, got [$got_family]" >&2
        echo "  expected candidates [$want_cand], got [$got_cand]" >&2
        echo "  expected attempts [$want_try], got [$got_try]" >&2
        fail=1
    fi
    rm -rf "$tmp"
}

run_static_case() { # name family ipaddr prefix netmask gateway iface want_log...
    local name=$1 family=$2 ipaddr=$3 prefix=$4 netmask=$5 gateway=$6 iface=$7
    local tmp log
    shift 7
    tmp=$(new_env "$iface")
    local record
    record="$iface|52:54:00:aa:bb:01|static|$family||$ipaddr|$prefix|$netmask|$gateway||"
    PATH="$tmp/bin:$PATH" NVMEOF_ENTRY_COUNT=1 NVMEOF_RECORDS="$record" \
        "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; apply_static_nbft" \
        </dev/null >/dev/null 2>&1
    log=$(cat "$tmp/ip.log")
    if [ -z "$log" ]; then
        echo "FAIL: $name (no ip commands)" >&2
        fail=1
        rm -rf "$tmp"
        return
    fi
    for pattern in "$@"; do
        if ! printf '%s\n' "$log" | grep -Fq -- "$pattern"; then
            echo "FAIL: $name (missing ip pattern: $pattern)" >&2
            echo "  log: $log" >&2
            fail=1
            rm -rf "$tmp"
            return
        fi
    done
    echo "PASS: $name"
    rm -rf "$tmp"
}

"$RUN_SHELL" -n "$HOOK_SRC" || { echo "FAIL: $HOOK_SRC fails the syntax check" >&2; exit 1; }
echo "== syntax check passed ($RUN_SHELL, -n)"

# lo always has carrier=1, confirming it is never a candidate.
run_case "carrier=1 before enumeration order" ipv4 "eth1 eth0 eth2" "eth1 eth0" eth0 "" lo:1 eth0:0 eth1:1 eth2
run_case "first NBFT iface has top priority" ipv4 "eth2 eth1 eth0" "eth2" eth2 eth2 lo:1 eth0:0 eth1:1 eth2:0
run_case "single NIC keeps the original behaviour" ipv4 "eth0" "eth0" eth0 "" lo:1 eth0:1
run_case "no carrier data: enumeration order, try each" ipv4 "eth0 eth1 eth2" "eth0 eth1 eth2" eth2 "" lo:1 eth0:0 eth1:0 eth2:0
run_case "no lease anywhere: do not guess success" ipv4 "eth0 eth1" "eth0 eth1" "" "" lo:1 eth0:0 eth1:0
run_case "lo only: no DHCP attempt" any "" "" eth0 "" lo:1

# IPv6 target: dhcpcd -6, wait for a global IPv6 address; IPv4 leases do not
# satisfy the wait and an IPv6 lease is required for success.
run_case "IPv6 target uses dhcpcd -6 and waits for global IPv6" ipv6 "eth0" "eth0" eth0 "" lo:1 eth0:1
run_case "IPv6 target tries next NIC when first has no IPv6 lease" ipv6 "eth0 eth1" "eth0 eth1" eth1 eth0 lo:1 eth0:0 eth1:1
run_case "IPv6 target no lease: do not guess success" ipv6 "eth0 eth1" "eth0 eth1" "" "" lo:1 eth0:0 eth1:0
run_case "IPv6 family is detected from nvmeof-connect" detect-ipv6 "eth0" "eth0" eth0 "" lo:1 eth0:1
run_case "IPv4 family is detected from nvmeof-connect" detect-ipv4 "eth0" "eth0" eth0 "" lo:1 eth0:1

# A tentative IPv6 address (DAD in progress) is not usable yet.
tmp=$(new_env lo eth0)
cat > "$tmp/bin/ip" <<'EOF'
#!/bin/sh
if [ "$1" = "-6" ] && [ "$2" = "addr" ] && [ "$3" = "show" ]; then
    echo "    inet6 2001:db8::2/64 scope global tentative eth0"
fi
exit 0
EOF
chmod 755 "$tmp/bin/ip"
tentative_rc=0
PATH="$tmp/bin:$PATH" "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; have_ipv6" \
    </dev/null >/dev/null 2>&1 || tentative_rc=$?
if [ "$tentative_rc" -ne 0 ]; then
    echo "PASS: tentative IPv6 address is not treated as ready"
else
    echo "FAIL: tentative IPv6 address is treated as ready" >&2
    fail=1
fi
rm -rf "$tmp"

# Mixed target families make --target-adrfam fail; run_dhcp must not fall
# back to IPv4 or attempt DHCP.
tmp=$(new_env lo eth0)
cat > "$tmp/usr/local/sbin/nvmeof-connect" <<'EOF'
#!/bin/sh
case "$1" in
--target-adrfam) echo 'nvmeof-connect: ERROR: mixed targets' >&2; exit 2 ;;
esac
EOF
chmod 755 "$tmp/usr/local/sbin/nvmeof-connect"
mixed_rc=0
PATH="$tmp/bin:$PATH" NVMEOF_RECORDS='' NVMEOF_ENTRY_COUNT=0 "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; run_dhcp" \
    </dev/null >/dev/null 2>&1 || mixed_rc=$?
if [ "$mixed_rc" -ne 0 ] && [ ! -s "$tmp/dhcpcd.log" ] && [ ! -s "$tmp/ip.log" ]; then
    echo "PASS: mixed target families fail closed before DHCP"
else
    echo "FAIL: mixed target families fell back to DHCP (rc=$mixed_rc)" >&2
    fail=1
fi
rm -rf "$tmp"

# A failing nvmeof-connect --connect must make connect_session return non-zero.
tmp=$(new_env lo eth0)
cat > "$tmp/usr/local/sbin/nvmeof-connect" <<'EOF'
#!/bin/sh
exit 3
EOF
chmod 755 "$tmp/usr/local/sbin/nvmeof-connect"
connect_rc=0
PATH="$tmp/bin:$PATH" "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; connect_session" \
    </dev/null >/dev/null 2>&1 || connect_rc=$?
if [ "$connect_rc" -ne 0 ] && [ "$(cat "$tmp/run/nvmeof-connect.rc" 2>/dev/null)" = 3 ] && \
   grep -Fq 'session -' "$tmp/keyctl.log"; then
    echo "PASS: Arch connect_session propagates nvmeof-connect failure under a shared session"
else
    echo "FAIL: Arch connect_session hides nvmeof-connect failure (rc=$connect_rc)" >&2
    fail=1
fi
pid=$(cat "$tmp/run/tlshd.pid" 2>/dev/null || true)
case "$pid" in ''|*[!0-9]*) ;; *) kill "$pid" 2>/dev/null || true ;; esac
rm -rf "$tmp"

# Static NBFT records: IPv6 must apply the prefix length and an IPv6 default
# route without any IPv4 netmask; IPv4 keeps the netmask path.
run_static_case "static IPv6 applies prefix length and IPv6 route" ipv6 \
    2001:db8::20 64 "" 2001:db8::1 eth0 \
    "link set dev eth0 up" \
    "-6 addr replace 2001:db8::20/64 dev eth0 nodad" \
    "-6 route replace default via 2001:db8::1 dev eth0"
run_static_case "static IPv4 keeps netmask configuration and IPv4 route" ipv4 \
    192.0.2.20 24 255.255.255.0 192.0.2.1 eth0 \
    "link set dev eth0 up" \
    "addr replace 192.0.2.20/24 dev eth0" \
    "route replace default via 192.0.2.1 dev eth0"

# Without a serial console (/dev/ttyS0 absent or not openable) dhcpcd must
# still run and obtain the lease instead of failing on the log redirection.
tmp=$(new_env lo eth0)
rm -f "$tmp/tty"
sed -i "s|$tmp/tty|$tmp/no-serial/ttyS0|g" "$tmp/nvmeof"
notty_rc=0
PATH="$tmp/bin:$PATH" STUB_LEASE_ON=eth0 \
    "$RUN_SHELL" -c "sleep() { :; }; . '$tmp/nvmeof'; run_dhcp ipv4" \
    </dev/null >/dev/null 2>&1 || notty_rc=$?
if [ "$notty_rc" -eq 0 ] && grep -qx eth0 "$tmp/dhcpcd.log" && \
   [ -s "$tmp/kmsg" ] && [ ! -e "$tmp/no-serial" ]; then
    echo "PASS: DHCP runs when no serial console is available"
else
    echo "FAIL: DHCP fails or skips dhcpcd without /dev/ttyS0 (rc=$notty_rc)" >&2
    fail=1
fi
rm -rf "$tmp"

[ "$fail" = 0 ] && echo "test-nvmeof-dhcp-iface: OK" || echo "test-nvmeof-dhcp-iface: FAILED" >&2
exit "$fail"
