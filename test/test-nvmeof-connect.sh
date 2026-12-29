#!/usr/bin/env bash
# Unit test for nvmeof-connect --connect: the NBCT credentials path and the
# NBFT fallback, driven by a mock nvme binary that records its argv.
#
# Usage: bash test/test-nvmeof-connect.sh
#
# Scenarios:
#   A. NBCT table present: one connect per entry, authenticated entries
#      use host NQN plus a temporary 0600 JSON config for the DH-HMAC-CHAP
#      secret, unauthenticated ones without them
#   B. No NBCT, NBFT present: falls back to `nvme connect-all --nbft`
#   C. Neither table: no-op, exit 0
#   D. NBCT entry missing traddr/nqn: warned, skipped, later entries still
#      attempted, overall exit code non-zero
#   E. NBCT entry with tls_trsvcid/tls_psk (kernel-segment TLS handoff):
#      PSK injected into the .nvme keyring, connect moved to the TLS port
#      with --tls and without a DH-HMAC-CHAP config or secret, including the maximum
#      128-hex-character PSK without truncation
#   H. IPv6 NBCT entries: bare address passed to nvme connect, bracketed URI
#      form normalized, bare IPv6 pinned in /etc/hosts for tlshd
#   I. --target-adrfam reports ipv4/ipv6 from the NBCT target address and
#      fails closed on mixed IPv4/IPv6 targets
#   J. NBFT entries are emitted as validated pipe-delimited records and keep
#      IPv6 static netmask empty (prefix length only; IPv4 netmask generation
#      stays intact); mixed NBFT targets fail closed as well
#   K. Invalid NBCT traddr values (regex metacharacters, zone id, newline,
#      whitespace) are rejected before connect or /etc/hosts pinning; hosts
#      matching uses fixed strings and is idempotent
#   L. Malformed NBFT fields are sanitized and never emitted as eval-able
#      shell assignments
#   M. Invalid NBCT port, TLS port and TLS PSK fields are rejected before
#      connect or keyring injection
#   N. Malformed, truncated and inconsistent NBCT tables fail closed; multiple
#      NBCT* tables are all enumerated for connect and --target-adrfam
#   O. NBCT fields stop at the first NUL; NQN/hostnqn/secret validation and
#      leading-zero port/prefix rejection prevent bad connect arguments
#   P. Fatal keyring link failure, invalid VLAN record skip, per-entry jq
#      failure, --quiet, and --target-adrfam failing without a target family
set -e

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/initramfs-nvmeof/nvmeof-connect
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # $1 = description, stdin = assertion (must be true)
	local desc=$1
	if eval "$(cat)"; then
		echo "PASS: $desc"
	else
		echo "FAIL: $desc" >&2
		fail=1
	fi
}

# --- mock nvme --------------------------------------------------------------
MOCK_LOG=$WORK/mock.log
cat > "$WORK/mock-nvme" <<'EOF'
#!/bin/sh
echo "$*" >> "$MOCK_LOG"
if [ -n "${MOCK_ARGV_LOG:-}" ]; then
	for arg in "$@"; do
		printf '<%s>\n' "$arg"
	done >> "$MOCK_ARGV_LOG"
fi
if [ -n "${MOCK_CONFIG_COPY:-}" ]; then
	prev=
	for arg in "$@"; do
		if [ "$prev" = "--config" ] || [ "$prev" = "-J" ]; then
			if [ -f "$arg" ]; then
				cp "$arg" "$MOCK_CONFIG_COPY"
				stat -c '%a' "$arg" > "${MOCK_CONFIG_COPY}.mode"
				printf '%s\n' "$arg" > "${MOCK_CONFIG_COPY}.path"
			fi
		fi
		prev=$arg
	done
fi
# A modern nvme-cli advertises --nbft in connect-all help; the version
# gate in nvmeof-connect keys on that.
if [ "$1" = "connect-all" ] && [ "$2" = "--help" ]; then
	echo "  --nbft                use the ACPI NBFT table"
fi
exit 0
EOF
chmod +x "$WORK/mock-nvme"

# Shell used to run the consumer.  Override to exercise portability, e.g.
#   SHELL_UNDER_TEST=bash bash test/test-nvmeof-connect.sh
SHELL_UNDER_TEST=${SHELL_UNDER_TEST:-dash}

run_connect() { # $1 = sysfs dir
	local dir=$1
	set -- --connect
	[ "${VERBOSE:-0}" -eq 1 ] && set -- "$@" --verbose
	MOCK_LOG="$MOCK_LOG" MOCK_ARGV_LOG="${MOCK_ARGV_LOG:-}" \
		MOCK_CONFIG_COPY="${MOCK_CONFIG_COPY:-}" TMPDIR="$WORK" \
		NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$dir" \
		"$SHELL_UNDER_TEST" "$SCRIPT" "$@" \
		>"$WORK/stdout.log" 2>"$WORK/stderr.log"
}

parse_entries() { # $1 = --entries output file
	local iface mac proto family vlan ip prefix netmask gateway dns0 dns1
	E_IFACE=(); E_MAC=(); E_PROTO=(); E_FAMILY=(); E_VLAN=()
	E_IP=(); E_PREFIX=(); E_NETMASK=(); E_GATEWAY=(); E_DNS0=(); E_DNS1=()
	ENTRY_COUNT=0
	while IFS='|' read -r iface mac proto family vlan ip prefix netmask gateway dns0 dns1; do
		[ -n "$iface$mac$proto$family$vlan$ip$prefix$netmask$gateway$dns0$dns1" ] || continue
		E_IFACE[$ENTRY_COUNT]=$iface
		E_MAC[$ENTRY_COUNT]=$mac
		E_PROTO[$ENTRY_COUNT]=$proto
		E_FAMILY[$ENTRY_COUNT]=$family
		E_VLAN[$ENTRY_COUNT]=$vlan
		E_IP[$ENTRY_COUNT]=$ip
		E_PREFIX[$ENTRY_COUNT]=$prefix
		E_NETMASK[$ENTRY_COUNT]=$netmask
		E_GATEWAY[$ENTRY_COUNT]=$gateway
		E_DNS0[$ENTRY_COUNT]=$dns0
		E_DNS1[$ENTRY_COUNT]=$dns1
		ENTRY_COUNT=$((ENTRY_COUNT + 1))
	done < "$1"
	: "${E_IFACE[*]:-}" "${E_MAC[*]:-}" "${E_PROTO[*]:-}" "${E_FAMILY[*]:-}" \
	  "${E_VLAN[*]:-}" "${E_IP[*]:-}" "${E_PREFIX[*]:-}" \
	  "${E_NETMASK[*]:-}" "${E_GATEWAY[*]:-}" "${E_DNS0[*]:-}" "${E_DNS1[*]:-}"
}

# --- synthetic NBCT table builder -------------------------------------------
# Entry stride is NBCT_ENTRY_LEN (1152): packed body 1128 + 24 pad.
# Args: $1=tbl $2=traddr $3=trsvcid $4=nqn $5=hostnqn $6=secret \
#       $7=tls_trsvcid $8=tls_psk
build_entry() {
	printf '\000\000\000\000' >> "$1"
	printf '%s' "$2" >> "$1"; head -c $((128 - ${#2})) /dev/zero >> "$1"
	printf '%s' "$3" >> "$1"; head -c $((16 - ${#3})) /dev/zero >> "$1"
	printf '%s' "$4" >> "$1"; head -c $((256 - ${#4})) /dev/zero >> "$1"
	printf '%s' "$5" >> "$1"; head -c $((256 - ${#5})) /dev/zero >> "$1"
	printf '%s' "$6" >> "$1"; head -c $((320 - ${#6})) /dev/zero >> "$1"
	printf '%s' "$7" >> "$1"; head -c $((16 - ${#7})) /dev/zero >> "$1"
	printf '%s' "$8" >> "$1"; head -c $((132 - ${#8})) /dev/zero >> "$1"
	# packed entry body is 1128 bytes; the firmware strides by 1152
	head -c $((1152 - 1128)) /dev/zero >> "$1"
}

# Echo a byte value as its printf octal escape (e.g. 40 -> \050).
oct_byte() { printf "$(printf '\\%03o' "$1")"; }

# Standard 36-byte ACPI header + 4-byte nbct_header for a table of $2 entries.
build_nbct_header() { # $1=tbl $2=count
	local len=$(( 40 + $2 * 1152 ))
	{
		printf 'NBCT'
		oct_byte $((len & 0xff)); oct_byte $(((len >> 8) & 0xff))
		oct_byte $(((len >> 16) & 0xff)); oct_byte $(((len >> 24) & 0xff))
		printf '\001\000'                   # revision 1, checksum 0
		printf 'IPXE00'                     # oem_id
		printf 'NBCTTEST'                   # oem_table_id
		printf '\001\000\000\000'           # oem_revision
		printf 'IPXE'                       # creator_id
		printf '\001\000\000\000'           # creator_revision
		oct_byte "$2"; printf '\000\000\000'  # nbct_header: count + reserved
	} > "$1"
}

build_nbct() { # $1=dir  ->  $1/NBCT with two entries (auth + plain)
	local t="$1/NBCT"
	build_nbct_header "$t" 2
	build_entry "$t" '192.0.2.10' '4420' 'nqn.2026-12.com.hexchora:disk0' \
		'nqn.2026-12.com.hexchora:host.test' '00112233445566778899aabbccddeeff' '' ''
	build_entry "$t" '192.0.2.11' '' 'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
}

# --- scenario A: NBCT path --------------------------------------------------
mkdir -p "$WORK/a"
build_nbct "$WORK/a"
: > "$MOCK_LOG"
MOCK_CONFIG_COPY="$WORK/a/config.json"
run_connect "$WORK/a" || true   # rc checked via mock log assertions below
MOCK_CONFIG_COPY=

check "entry0 connects with host NQN and secret via temporary config" <<'EOF'
grep -Fq "connect -t tcp -a 192.0.2.10 -s 4420 -n nqn.2026-12.com.hexchora:disk0 -q nqn.2026-12.com.hexchora:host.test --hostid 11111111-2222-3333-4444-555555555555 --config " "$MOCK_LOG" \
	&& ! grep -Fq -- "--dhchap-secret" "$MOCK_LOG" \
	&& [ -f "$WORK/a/config.json" ] \
	&& [ "$(cat "$WORK/a/config.json.mode")" = 600 ] \
	&& jq -e --arg key 00112233445566778899aabbccddeeff '.hosts[0].dhchap_key == $key and .hosts[0].hostnqn == "nqn.2026-12.com.hexchora:host.test" and .hosts[0].hostid == "11111111-2222-3333-4444-555555555555" and .hosts[0].subsystems[0].nqn == "nqn.2026-12.com.hexchora:disk0" and .hosts[0].subsystems[0].ports[0].transport == "tcp" and .hosts[0].subsystems[0].ports[0].traddr == "192.0.2.10" and .hosts[0].subsystems[0].ports[0].trsvcid == "4420"' \
		"$WORK/a/config.json" >/dev/null \
	&& [ ! -e "$(cat "$WORK/a/config.json.path")" ]
EOF

check "entry1 (unauthenticated) connects without secret options" <<'EOF'
grep -Fq "connect -t tcp -a 192.0.2.11 -s 4420 -n nqn.2026-12.com.hexchora:disk1" "$MOCK_LOG" \
	&& ! grep -Fq -- "--dhchap-secret" <(grep "disk1" "$MOCK_LOG") \
	&& ! grep -Fq -- "--config" <(grep "disk1" "$MOCK_LOG")
EOF

check "no connect-all --nbft fallback when NBCT present" <<'EOF'
! grep -Fq "connect-all" "$MOCK_LOG"
EOF

# --- scenario B: NBFT fallback ----------------------------------------------
mkdir -p "$WORK/b"
: > "$WORK/b/NBFT"
: > "$MOCK_LOG"
run_connect "$WORK/b" || true

check "falls back to connect-all --nbft without NBCT" <<'EOF'
grep -Fq "connect-all --nbft" "$MOCK_LOG"
EOF

# --- scenario C: no tables --------------------------------------------------
mkdir -p "$WORK/c"
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/c" || rc=$?

check "no tables: exit 0 and no nvme invocation" <<'EOF'
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ]
EOF

# --- scenario D: incomplete entry skipped -----------------------------------
mkdir -p "$WORK/d"
build_nbct "$WORK/d"
# Corrupt entry0's traddr (all-NUL) to make it incomplete.
dd if=/dev/zero of="$WORK/d/NBCT" bs=1 seek=44 count=128 conv=notrunc \
	2>/dev/null
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/d" || rc=$?

check "incomplete entry skipped, later entry still connected" <<'EOF'
grep -Fq "connect -t tcp -a 192.0.2.11" "$MOCK_LOG" && ! grep -Fq "192.0.2.10" "$MOCK_LOG"
EOF

check "incomplete entry yields non-zero exit" <<'EOF'
[ "$rc" -ne 0 ]
EOF

check "incomplete entry is warned about" <<'EOF'
grep -Fq "NBCT entry 0 incomplete" "$WORK/stderr.log"
EOF

# --- scenario E: TLS entry (kernel-segment handoff) -------------------------
mkdir -p "$WORK/e"
TLS_PSK_HEX='000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'
# build_nbct_header truncates/creates the table; build_entry appends to it.
build_nbct_header "$WORK/e/NBCT" 1
build_entry "$WORK/e/NBCT" '192.0.2.20' '4420' 'nqn.2026-12.com.hexchora:disk0' \
	'nqn.2026-12.com.hexchora:host.test' '' '4421' "$TLS_PSK_HEX"

# Fake /proc/keys listing carrying the .nvme keyring (hex serial 1a2b3c4d).
printf '1a2b3c4d I--Q---   1 perm 3f010000  1000 keyring  .nvme: 2\n' \
	> "$WORK/e/keys"
# Fake keyctl records its argv and captures the raw stdin payload of padd.
cat > "$WORK/e/keyctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$KEYCTL_LOG"
case "$1" in
padd) cat > "$KEYCTL_STDIN" ;;
esac
EOF
chmod +x "$WORK/e/keyctl"

: > "$MOCK_LOG"; : > "$WORK/e/keyctl.log"; : > "$WORK/e/hosts"
MOCK_LOG="$MOCK_LOG" NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/e" \
	KEYCTL="$WORK/e/keyctl" KEYS_FILE="$WORK/e/keys" HOSTS_FILE="$WORK/e/hosts" \
	KEYCTL_LOG="$WORK/e/keyctl.log" KEYCTL_STDIN="$WORK/e/stdin.bin" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/stderr.log" || true

check "TLS entry connects on the TLS port with --tls and no DH-HMAC-CHAP" <<'EOF'
grep -Fq "connect -t tcp -a 192.0.2.20 -s 4421 -n nqn.2026-12.com.hexchora:disk0 -q nqn.2026-12.com.hexchora:host.test --hostid 11111111-2222-3333-4444-555555555555 --tls" "$MOCK_LOG" \
	&& ! grep -Fq -- "--dhchap-secret" "$MOCK_LOG" \
	&& ! grep -Fq -- "--config" "$MOCK_LOG"
EOF

check "TLS entry injects the PSK under the NVMe0R01 identity into .nvme" <<'EOF'
grep -Fq "padd psk NVMe0R01 nqn.2026-12.com.hexchora:host.test nqn.2026-12.com.hexchora:disk0 0x1a2b3c4d" "$WORK/e/keyctl.log"
EOF

check "TLS entry links .nvme into the session so the PSK is possessed" <<'EOF'
grep -Fq "link 0x1a2b3c4d @s" "$WORK/e/keyctl.log"
EOF

check "TLS entry pins the target address for tlshd's reverse lookup" <<'EOF'
grep -Eq '^192\.0\.2\.20 nvmeof-target$' "$WORK/e/hosts"
EOF

check "injected PSK payload is the raw bytes decoded from the hex field" <<'EOF'
printf '%s' "$TLS_PSK_HEX" | xxd -r -p > "$WORK/e/expected.bin" \
	&& cmp -s "$WORK/e/expected.bin" "$WORK/e/stdin.bin"
EOF

# --- scenario E2: maximum-length TLS PSK (64 bytes / 128 hex chars) ---------
mkdir -p "$WORK/e2"
TLS_PSK_MAX_HEX="${TLS_PSK_HEX}${TLS_PSK_HEX}"
build_nbct_header "$WORK/e2/NBCT" 1
build_entry "$WORK/e2/NBCT" '192.0.2.21' '4420' 'nqn.2026-12.com.hexchora:disk0' \
	'nqn.2026-12.com.hexchora:host.test' '' '4421' "$TLS_PSK_MAX_HEX"
cp "$WORK/e/keys" "$WORK/e2/keys"
: > "$MOCK_LOG"; : > "$WORK/e2/keyctl.log"; : > "$WORK/e2/hosts"
rc=0
MOCK_LOG="$MOCK_LOG" NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/e2" \
	KEYCTL="$WORK/e/keyctl" KEYS_FILE="$WORK/e2/keys" HOSTS_FILE="$WORK/e2/hosts" \
	KEYCTL_LOG="$WORK/e2/keyctl.log" KEYCTL_STDIN="$WORK/e2/stdin.bin" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/e2/stderr.log" || rc=$?

check "128-char TLS PSK is accepted and injected without truncation" <<'EOF'
[ "$rc" -eq 0 ] && [ "$(wc -c < "$WORK/e2/stdin.bin")" -eq 64 ] \
	&& printf '%s' "$TLS_PSK_MAX_HEX" | xxd -r -p > "$WORK/e2/expected.bin" \
	&& cmp -s "$WORK/e2/expected.bin" "$WORK/e2/stdin.bin" \
	&& grep -Fq "connect -t tcp -a 192.0.2.21 -s 4421 -n nqn.2026-12.com.hexchora:disk0 -q nqn.2026-12.com.hexchora:host.test --hostid 11111111-2222-3333-4444-555555555555 --tls" "$MOCK_LOG" \
	&& ! grep -Fq 'invalid tls_psk' "$WORK/e2/stderr.log"
EOF

# --- scenario F: metacharacter secret, verbose log ---------------------------
mkdir -p "$WORK/f"
dq='"'
bs='\'
BAD_SECRET="abc${dq}def${bs}';echo pwned;'"
build_nbct_header "$WORK/f/NBCT" 1
build_entry "$WORK/f/NBCT" '192.0.2.30' '4420' 'nqn.2026-12.com.hexchora:disk0' \
	'nqn.2026-12.com.hexchora:host.test' "$BAD_SECRET" '' ''
: > "$MOCK_LOG"; : > "$WORK/f/argv.log"
VERBOSE=1 MOCK_ARGV_LOG="$WORK/f/argv.log" MOCK_CONFIG_COPY="$WORK/f/config.json" \
	run_connect "$WORK/f" || true
VERBOSE=0; MOCK_ARGV_LOG=; MOCK_CONFIG_COPY=

check "verbose log does not contain the DH-HMAC-CHAP secret" <<'EOF'
! grep -Fq "$BAD_SECRET" "$WORK/stderr.log"
EOF

check "verbose log marks the secret as redacted" <<'EOF'
grep -Fq -- "DH-HMAC-CHAP secret <redacted>" "$WORK/stderr.log"
EOF

check "DH-HMAC-CHAP secret is absent from nvme argv" <<'EOF'
! grep -Fq "$BAD_SECRET" "$WORK/f/argv.log" \
	&& ! grep -Fq pwned "$WORK/f/argv.log" \
	&& ! grep -Fq -- "--dhchap-secret" "$WORK/f/argv.log"
EOF

check "secret config preserves JSON metacharacters and is removed" <<'EOF'
[ -f "$WORK/f/config.json" ] && [ "$(cat "$WORK/f/config.json.mode")" = 600 ] \
	&& jq -e --arg key "$BAD_SECRET" '.hosts[0].dhchap_key == $key' \
		"$WORK/f/config.json" >/dev/null \
	&& [ ! -e "$(cat "$WORK/f/config.json.path")" ]
EOF

check "secret metacharacters are not evaluated" <<'EOF'
! grep -Fq pwned "$WORK/stdout.log" && ! grep -Fq pwned "$WORK/stderr.log"
EOF

check "entry with a literal metacharacter secret still connects" <<'EOF'
grep -Fq "connect -t tcp -a 192.0.2.30 -s 4420 -n nqn.2026-12.com.hexchora:disk0 -q nqn.2026-12.com.hexchora:host.test --hostid 11111111-2222-3333-4444-555555555555" "$MOCK_LOG"
EOF

# --- scenario G: NBCT record counts ------------------------------------------
build_nbct_count() { # $1=dir $2=count
	mkdir -p "$1"
	build_nbct_header "$1/NBCT" "$2"
	local i=0
	while [ "$i" -lt "$2" ]; do
		build_entry "$1/NBCT" "192.0.2.$((i + 1))" '4420' \
			"nqn.2026-12.com.hexchora:disk$i" '' '' '' ''
		i=$((i + 1))
	done
}

for n in 0 1 10 255; do
	build_nbct_count "$WORK/count-$n" "$n"
	: > "$MOCK_LOG"
	rc=0
	run_connect "$WORK/count-$n" || rc=$?
	check "NBCT count $n is honoured" <<'EOF'
[ "$rc" -eq 0 ] && [ "$(grep -c '^connect ' "$MOCK_LOG")" -eq "$n" ]
EOF
done

# --- scenario H: IPv6 NBCT entries --------------------------------------------
mkdir -p "$WORK/h"
build_nbct_header "$WORK/h/NBCT" 2
build_entry "$WORK/h/NBCT" '2001:db8::20' '4420' 'nqn.2026-12.com.hexchora:disk6' \
	'nqn.2026-12.com.hexchora:host6' '' '4421' ''
build_entry "$WORK/h/NBCT" '[2001:db8::21]' '4420' 'nqn.2026-12.com.hexchora:disk7' \
	'nqn.2026-12.com.hexchora:host7' '' '4421' ''
: > "$WORK/h/hosts"
: > "$MOCK_LOG"
MOCK_LOG="$MOCK_LOG" NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/h" \
	HOSTS_FILE="$WORK/h/hosts" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/stderr.log" || true

check "IPv6 NBCT entry connects with the bare address and --tls" <<'EOF'
grep -Fq "connect -t tcp -a 2001:db8::20 -s 4421 -n nqn.2026-12.com.hexchora:disk6 -q nqn.2026-12.com.hexchora:host6 --hostid 11111111-2222-3333-4444-555555555555 --tls" "$MOCK_LOG"
EOF

check "bracketed IPv6 NBCT traddr is normalized to bare before connect" <<'EOF'
grep -Fq "connect -t tcp -a 2001:db8::21 -s 4421 -n nqn.2026-12.com.hexchora:disk7 -q nqn.2026-12.com.hexchora:host7 --hostid 11111111-2222-3333-4444-555555555555 --tls" "$MOCK_LOG" \
	&& ! grep -Fq '[' "$MOCK_LOG"
EOF

check "IPv6 targets are pinned bare in /etc/hosts" <<'EOF'
grep -Fxq '2001:db8::20 nvmeof-target' "$WORK/h/hosts" \
	&& grep -Fxq '2001:db8::21 nvmeof-target' "$WORK/h/hosts" \
	&& ! grep -Fq '[' "$WORK/h/hosts"
EOF

# --- scenario I: target address family from NBCT -----------------------------
mkdir -p "$WORK/i4" "$WORK/i6"
build_nbct_header "$WORK/i4/NBCT" 1
build_entry "$WORK/i4/NBCT" '192.0.2.50' '4420' 'nqn.2026-12.com.hexchora:disk0' \
	'' '' '' ''
build_nbct_header "$WORK/i6/NBCT" 1
build_entry "$WORK/i6/NBCT" '2001:db8::50' '4420' 'nqn.2026-12.com.hexchora:disk0' \
	'' '' '' ''
got4=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/i4" "$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam)
got6=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/i6" "$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam)
check "--target-adrfam reports ipv4 for an IPv4 target" <<EOF
[ "$got4" = "ipv4" ]
EOF
check "--target-adrfam reports ipv6 for an IPv6 target" <<EOF
[ "$got6" = "ipv6" ]
EOF

# Mixed target families in NBCT must fail closed instead of picking one.
mkdir -p "$WORK/i-mixed" "$WORK/i-same-v4"
build_nbct_header "$WORK/i-mixed/NBCT" 2
build_entry "$WORK/i-mixed/NBCT" '192.0.2.51' '4420' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_entry "$WORK/i-mixed/NBCT" '2001:db8::51' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
build_nbct_header "$WORK/i-same-v4/NBCT" 2
build_entry "$WORK/i-same-v4/NBCT" '192.0.2.52' '4420' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_entry "$WORK/i-same-v4/NBCT" '192.0.2.53' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
rc=0
got_mixed=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/i-mixed" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/i-mixed/err") || rc=$?
check "--target-adrfam fails closed on mixed IPv4/IPv6 NBCT targets" <<EOF
[ "$rc" -ne 0 ] && [ -z "$got_mixed" ] \
	&& grep -Fq 'single boot supports only one address family' "$WORK/i-mixed/err"
EOF
got_same=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/i-same-v4" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam)
check "--target-adrfam reports the common family for same-family NBCT targets" <<EOF
[ "$got_same" = "ipv4" ]
EOF
got_h=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/h" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam)
check "--target-adrfam accepts an all-IPv6 NBCT table" <<EOF
[ "$got_h" = "ipv6" ]
EOF

# --- scenario J: NBFT family and IPv6 static netmask -------------------------
mkdir -p "$WORK/j"
cat > "$WORK/j/mock-nvme" <<'EOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:01", "ipaddr": "2001:db8::10", "subnet_mask_prefix": 24, "gateway_ipaddr": "2001:db8::1", "primary_dns_ipaddr": "2001:db8::53", "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]},
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:02", "ipaddr": "192.0.2.60", "subnet_mask_prefix": 24, "gateway_ipaddr": "192.0.2.1", "primary_dns_ipaddr": "192.0.2.53", "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]}
]
JSON
	exit 0
fi
exit 1
EOF
chmod +x "$WORK/j/mock-nvme"
: > "$WORK/j/NBFT"
NVMEOF_SYSFS_PATH="$WORK/j" NVME="$WORK/j/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --entries > "$WORK/j/out"
parse_entries "$WORK/j/out"

check "NBFT IPv6 static record reports family ipv6 and no IPv4 netmask" <<EOF
[ "$ENTRY_COUNT" -eq 2 ] && [ "\${E_FAMILY[0]-}" = "ipv6" ] \
	&& [ "\${E_IP[0]-}" = "2001:db8::10" ] \
	&& [ "\${E_PREFIX[0]-}" = "24" ] && [ -z "\${E_NETMASK[0]-}" ]
EOF

check "NBFT IPv4 static record keeps family ipv4 and its netmask" <<EOF
[ "\${E_FAMILY[1]-}" = "ipv4" ] && [ "\${E_IP[1]-}" = "192.0.2.60" ] \
	&& [ "\${E_NETMASK[1]-}" = "255.255.255.0" ]
EOF

# The same NBFT fixture carries one IPv6 and one IPv4 HFI: target family
# selection must fail closed instead of taking the first HFI.
rc=0
got_nbft_mixed=$(NVMEOF_SYSFS_PATH="$WORK/j" NVME="$WORK/j/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/j/err") || rc=$?
check "--target-adrfam fails closed on mixed IPv4/IPv6 NBFT targets" <<EOF
[ "$rc" -ne 0 ] && [ -z "$got_nbft_mixed" ] \
	&& grep -Fq 'single boot supports only one address family' "$WORK/j/err"
EOF

# A single-family NBFT fixture still reports its family.
mkdir -p "$WORK/j6"
cat > "$WORK/j6/mock-nvme" <<'EOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:03", "ipaddr": "2001:db8::11", "subnet_mask_prefix": 64, "gateway_ipaddr": "2001:db8::1", "primary_dns_ipaddr": null, "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]}
]
JSON
	exit 0
fi
exit 1
EOF
chmod +x "$WORK/j6/mock-nvme"
: > "$WORK/j6/NBFT"
got_nbft_v6=$(NVMEOF_SYSFS_PATH="$WORK/j6" NVME="$WORK/j6/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam)
check "--target-adrfam reports ipv6 for a single-family NBFT target" <<EOF
[ "$got_nbft_v6" = "ipv6" ]
EOF

# libnvme renders an unset 16-byte address as "::" (including for IPv4
# fields).  A DHCP HFI must be recognized from dhcp_override/ip_origin, not
# from the zero placeholder, and zero gateway/DNS fields must not leak.
mkdir -p "$WORK/j-real4"
cat > "$WORK/j-real4/mock-nvme" <<'EOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:04", "ipaddr": "10.0.2.15", "subnet_mask_prefix": 0, "gateway_ipaddr": "::", "primary_dns_ipaddr": "::", "secondary_dns_ipaddr": "::", "vlan": 0, "dhcp_server_ipaddr": "::", "ip_origin": 3, "dhcp_override": 1}]},
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:07", "ipaddr": "::", "subnet_mask_prefix": 0, "gateway_ipaddr": "::", "primary_dns_ipaddr": "::", "secondary_dns_ipaddr": "::", "vlan": 0, "dhcp_server_ipaddr": "::", "ip_origin": 3, "dhcp_override": 1}]}
]
JSON
	exit 0
fi
exit 1
EOF
chmod +x "$WORK/j-real4/mock-nvme"
: > "$WORK/j-real4/NBFT"
NVMEOF_SYSFS_PATH="$WORK/j-real4" NVME="$WORK/j-real4/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --entries > "$WORK/j-real4/out"
parse_entries "$WORK/j-real4/out"
check "NBFT IPv4 DHCP record handles libnvme :: placeholders" <<EOF
[ "\${E_PROTO[0]-}" = "dhcp" ] && [ "\${E_FAMILY[0]-}" = "ipv4" ] \
	&& [ -z "\${E_GATEWAY[0]-}" ] && [ -z "\${E_DNS0[0]-}" ] \
	&& [ -z "\${E_DNS1[0]-}" ] && [ -z "\${E_NETMASK[0]-}" ]
EOF
rc=0
got_real4=$(NVMEOF_SYSFS_PATH="$WORK/j-real4" NVME="$WORK/j-real4/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/j-real4/err") || rc=$?
check "--target-adrfam ignores :: dhcp_server_ipaddr for an IPv4 target" <<EOF
[ "$rc" -eq 0 ] && [ "$got_real4" = "ipv4" ]
EOF

mkdir -p "$WORK/j-real6"
cat > "$WORK/j-real6/mock-nvme" <<'EOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:05", "ipaddr": "2001:db8::15", "subnet_mask_prefix": 64, "gateway_ipaddr": "::", "primary_dns_ipaddr": "::", "secondary_dns_ipaddr": "::", "vlan": 0, "dhcp_server_ipaddr": "::", "ip_origin": 3, "dhcp_override": 1}]},
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:06", "ipaddr": "2001:db8::16", "subnet_mask_prefix": 64, "gateway_ipaddr": "::", "primary_dns_ipaddr": "::", "secondary_dns_ipaddr": "::", "vlan": 0, "dhcp_server_ipaddr": "::", "ip_origin": 1, "dhcp_override": 0}]}
]
JSON
	exit 0
fi
exit 1
EOF
chmod +x "$WORK/j-real6/mock-nvme"
: > "$WORK/j-real6/NBFT"
NVMEOF_SYSFS_PATH="$WORK/j-real6" NVME="$WORK/j-real6/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --entries > "$WORK/j-real6/out"
parse_entries "$WORK/j-real6/out"
check "NBFT IPv6 DHCP record clears :: placeholders" <<EOF
[ "\${E_PROTO[0]-}" = "dhcp6" ] && [ "\${E_FAMILY[0]-}" = "ipv6" ] \
	&& [ -z "\${E_GATEWAY[0]-}" ] && [ -z "\${E_DNS0[0]-}" ] \
	&& [ "\${E_PROTO[1]-}" = "static" ] && [ "\${E_FAMILY[1]-}" = "ipv6" ] \
	&& [ -z "\${E_GATEWAY[1]-}" ] && [ -z "\${E_DNS0[1]-}" ]
EOF
rc=0
got_real6=$(NVMEOF_SYSFS_PATH="$WORK/j-real6" NVME="$WORK/j-real6/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/j-real6/err") || rc=$?
check "--target-adrfam reports ipv6 for DHCPv6 and static IPv6 NBFT" <<EOF
[ "$rc" -eq 0 ] && [ "$got_real6" = "ipv6" ]
EOF

# An incomplete NBCT entry (missing nqn, or TLS without hostnqn) is skipped
# by nbct_connect and must not contribute a target family.
mkdir -p "$WORK/i-incomplete"
build_nbct_header "$WORK/i-incomplete/NBCT" 3
build_entry "$WORK/i-incomplete/NBCT" '192.0.2.54' '4420' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_entry "$WORK/i-incomplete/NBCT" '2001:db8::54' '4420' \
	'' '' '' '' ''
build_entry "$WORK/i-incomplete/NBCT" '2001:db8::55' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '4421' ''
rc=0
got_incomplete=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/i-incomplete" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/i-incomplete/err") || rc=$?
check "--target-adrfam ignores NBCT entries nbct_connect would skip" <<EOF
[ "$rc" -eq 0 ] && [ "$got_incomplete" = "ipv4" ]
EOF

# --- scenario K: invalid traddr and fixed-string hosts matching --------------
mkdir -p "$WORK/k"
build_nbct_header "$WORK/k/NBCT" 4
build_entry "$WORK/k/NBCT" '192.0.2.70.*' '4420' \
	'nqn.2026-12.com.hexchora:disk0' 'nqn.2026-12.com.hexchora:host0' '' '4421' ''
build_entry "$WORK/k/NBCT" 'fe80::1%eth0' '4420' \
	'nqn.2026-12.com.hexchora:disk1' 'nqn.2026-12.com.hexchora:host1' '' '4421' ''
build_entry "$WORK/k/NBCT" "$(printf '127.0.0.1\n10.0.0.1')" '4420' \
	'nqn.2026-12.com.hexchora:disk2' 'nqn.2026-12.com.hexchora:host2' '' '4421' ''
build_entry "$WORK/k/NBCT" '192.0.2.71 ' '4420' \
	'nqn.2026-12.com.hexchora:disk3' 'nqn.2026-12.com.hexchora:host3' '' '4421' ''
: > "$WORK/k/hosts"
: > "$WORK/k/mock.log"
rc=0
MOCK_LOG="$WORK/k/mock.log" NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/k" \
	HOSTS_FILE="$WORK/k/hosts" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/k/err" || rc=$?
check "invalid NBCT traddr entries are rejected before connect" <<EOF
[ "$rc" -ne 0 ] && [ ! -s "$WORK/k/mock.log" ] \
	&& [ "$(grep -Fc 'invalid traddr' "$WORK/k/err")" -eq 3 ] \
	&& grep -Fq 'non-printable field' "$WORK/k/err"
EOF
check "invalid NBCT traddr entries are not pinned in /etc/hosts" <<EOF
[ ! -s "$WORK/k/hosts" ]
EOF

# A hosts line whose address would match only via regex dot wildcards must
# not suppress the real fixed-string pin; a second connect stays idempotent.
mkdir -p "$WORK/k2"
build_nbct_header "$WORK/k2/NBCT" 1
build_entry "$WORK/k2/NBCT" '192.0.2.20' '4420' \
	'nqn.2026-12.com.hexchora:disk0' 'nqn.2026-12.com.hexchora:host0' '' '4421' ''
printf '127.0.0.1 foo 192x0y2z20\n' > "$WORK/k2/hosts"
: > "$WORK/k2/mock.log"
rc=0
for _ in 1 2; do
	MOCK_LOG="$WORK/k2/mock.log" NVME="$WORK/mock-nvme" \
		NVMEOF_SYSFS_PATH="$WORK/k2" HOSTS_FILE="$WORK/k2/hosts" \
		"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/k2/err" || rc=$?
done
check "hosts pin uses fixed-string matching and is idempotent" <<EOF
[ "$rc" -eq 0 ] \
	&& grep -Fqx '127.0.0.1 foo 192x0y2z20' "$WORK/k2/hosts" \
	&& [ "$(grep -Fxc '192.0.2.20 nvmeof-target' "$WORK/k2/hosts")" -eq 1 ] \
	&& grep -Fq 'connect -t tcp -a 192.0.2.20 -s 4421' "$WORK/k2/mock.log"
EOF

# --- scenario L: malformed NBFT fields are sanitized ------------------------
mkdir -p "$WORK/l"
cat > "$WORK/l/mock-nvme" <<EOF
#!/bin/sh
if [ "\$1" = "nbft" ] && [ "\$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:cc';touch $WORK/l/pwned;'", "ipaddr": "192.0.2.80", "subnet_mask_prefix": 24, "gateway_ipaddr": "192.0.2.1;touch $WORK/l/pwned", "primary_dns_ipaddr": "\$(touch $WORK/l/pwned)", "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]}
]
JSON
	exit 0
fi
exit 1
EOF
chmod +x "$WORK/l/mock-nvme"
: > "$WORK/l/NBFT"
NVMEOF_SYSFS_PATH="$WORK/l" NVME="$WORK/l/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --entries > "$WORK/l/out" 2> "$WORK/l/err"
parse_entries "$WORK/l/out"
check "malformed NBFT fields are sanitized into a safe record" <<'EOF'
[ "$ENTRY_COUNT" -eq 1 ] && [ -z "${E_IFACE[0]-}" ] && [ -z "${E_MAC[0]-}" ] \
	&& [ "${E_PROTO[0]-}" = "static" ] && [ "${E_FAMILY[0]-}" = "ipv4" ] \
	&& [ -z "${E_VLAN[0]-}" ] && [ "${E_IP[0]-}" = "192.0.2.80" ] \
	&& [ "${E_PREFIX[0]-}" = "24" ] && [ "${E_NETMASK[0]-}" = "255.255.255.0" ] \
	&& [ -z "${E_GATEWAY[0]-}" ] && [ -z "${E_DNS0[0]-}" ]
EOF
check "--entries emits no shell assignments or evaluated payload" <<EOF
[ ! -e "$WORK/l/pwned" ] \
	&& ! grep -Fq 'NBFT_' "$WORK/l/out" \
	&& ! grep -Fq "touch" "$WORK/l/out"
EOF

# --- scenario M: invalid NBCT port and TLS field validation ------------------
mkdir -p "$WORK/m"
build_nbct_header "$WORK/m/NBCT" 4
build_entry "$WORK/m/NBCT" '192.0.2.81' '4420;id' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_entry "$WORK/m/NBCT" '192.0.2.82' '4420' \
	'nqn.2026-12.com.hexchora:disk1' 'nqn.2026-12.com.hexchora:host1' '' '4421x' ''
build_entry "$WORK/m/NBCT" '192.0.2.83' '4420' \
	'nqn.2026-12.com.hexchora:disk2' 'nqn.2026-12.com.hexchora:host2' '' '4421' 'zz'
build_entry "$WORK/m/NBCT" '192.0.2.84' '4420' \
	'nqn.2026-12.com.hexchora:disk3' '' '' '' ''
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/m" || rc=$?
check "invalid NBCT port/TLS fields are rejected before connect" <<EOF
[ "$rc" -ne 0 ] && [ "\$(grep -c '^connect ' "$MOCK_LOG")" -eq 1 ] \\
	&& grep -Fq 'connect -t tcp -a 192.0.2.84' "$MOCK_LOG" \\
	&& [ "\$(grep -Fc 'invalid trsvcid' "$WORK/stderr.log")" -eq 1 ] \\
	&& [ "\$(grep -Fc 'invalid tls_trsvcid' "$WORK/stderr.log")" -eq 1 ] \\
	&& [ "\$(grep -Fc 'invalid tls_psk' "$WORK/stderr.log")" -eq 1 ]
EOF


# --- scenario N: NBCT table structure and multiple tables --------------------
mkdir -p "$WORK/n-sig"
build_nbct_count "$WORK/n-sig" 1
printf 'X' | dd of="$WORK/n-sig/NBCT" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-sig" || rc=$?
check "NBCT bad signature fails closed" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'invalid signature' "$WORK/stderr.log"
EOF

mkdir -p "$WORK/n-trunc"
build_nbct_header "$WORK/n-trunc/NBCT" 1
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-trunc" || rc=$?
check "NBCT truncated before its declared entries fails closed" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'truncated' "$WORK/stderr.log"
EOF

mkdir -p "$WORK/n-short"
build_nbct_header "$WORK/n-short/NBCT" 1
dd if="$WORK/n-short/NBCT" of="$WORK/n-short/short" bs=1 count=36 2>/dev/null
mv "$WORK/n-short/short" "$WORK/n-short/NBCT"
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-short" || rc=$?
check "NBCT missing its count byte fails closed" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'missing entry count' "$WORK/stderr.log"
EOF

mkdir -p "$WORK/n-len"
build_nbct_count "$WORK/n-len" 1
printf '\050\000\000\000' | dd of="$WORK/n-len/NBCT" bs=1 seek=4 count=4 conv=notrunc 2>/dev/null
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-len" || rc=$?
check "NBCT inconsistent ACPI length fails closed" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'inconsistent ACPI length' "$WORK/stderr.log"
EOF

mkdir -p "$WORK/n-empty-short"
build_nbct_header "$WORK/n-empty-short/NBCT" 0
dd if="$WORK/n-empty-short/NBCT" of="$WORK/n-empty-short/short" bs=1 count=39 2>/dev/null
mv "$WORK/n-empty-short/short" "$WORK/n-empty-short/NBCT"
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-empty-short" || rc=$?
check "NBCT count 0 truncated before the declared length fails closed" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'truncated' "$WORK/stderr.log"
EOF

mkdir -p "$WORK/n-multi"
build_nbct_header "$WORK/n-multi/NBCT" 1
build_entry "$WORK/n-multi/NBCT" '192.0.2.110' '4420' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_nbct_header "$WORK/n-multi/NBCT1" 1
build_entry "$WORK/n-multi/NBCT1" '192.0.2.111' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-multi" || rc=$?
check "all NBCT tables are enumerated and connected" <<'EOF'
[ "$rc" -eq 0 ] && [ "$(grep -c '^connect ' "$MOCK_LOG")" -eq 2 ] \
	&& grep -Fq '192.0.2.110' "$MOCK_LOG" && grep -Fq '192.0.2.111' "$MOCK_LOG"
EOF

mkdir -p "$WORK/n-multi-mixed"
build_nbct_header "$WORK/n-multi-mixed/NBCT" 1
build_entry "$WORK/n-multi-mixed/NBCT" '192.0.2.112' '4420' \
	'nqn.2026-12.com.hexchora:disk0' '' '' '' ''
build_nbct_header "$WORK/n-multi-mixed/NBCT1" 1
build_entry "$WORK/n-multi-mixed/NBCT1" '2001:db8::112' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
rc=0
got_multi=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/n-multi-mixed" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/n-multi-mixed/err") || rc=$?
: "$got_multi"
check "--target-adrfam sees families across all NBCT tables" <<'EOF'
[ "$rc" -ne 0 ] && [ -z "$got_multi" ] \
	&& grep -Fq 'single boot supports only one address family' "$WORK/n-multi-mixed/err"
EOF

mkdir -p "$WORK/n-multi-bad"
build_nbct_header "$WORK/n-multi-bad/NBCT" 1
dd if="$WORK/n-multi-bad/NBCT" of="$WORK/n-multi-bad/trunc" bs=1 count=36 2>/dev/null
mv "$WORK/n-multi-bad/trunc" "$WORK/n-multi-bad/NBCT"
build_nbct_header "$WORK/n-multi-bad/NBCT1" 1
build_entry "$WORK/n-multi-bad/NBCT1" '192.0.2.113' '4420' \
	'nqn.2026-12.com.hexchora:disk1' '' '' '' ''
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/n-multi-bad" || rc=$?
check "malformed NBCT table fails overall while valid tables still connect" <<'EOF'
[ "$rc" -ne 0 ] && [ "$(grep -c '^connect ' "$MOCK_LOG")" -eq 1 ] \
	&& grep -Fq '192.0.2.113' "$MOCK_LOG"
EOF

# --- scenario O: field truncation and validation -----------------------------
mkdir -p "$WORK/o-nul"
build_nbct_header "$WORK/o-nul/NBCT" 1
build_entry "$WORK/o-nul/NBCT" '192.0.2.120' '4420' \
	'nqn.2026-08.test:disk0' '' '' '' ''
# Put printable garbage after the traddr NUL terminator (offset 40+4+11+1).
printf 'evil' | dd of="$WORK/o-nul/NBCT" bs=1 seek=$((40 + 4 + 11 + 1)) \
	count=4 conv=notrunc 2>/dev/null
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/o-nul" || rc=$?
check "NBCT field stops at the first NUL and ignores trailing bytes" <<'EOF'
[ "$rc" -eq 0 ] && grep -Fq 'connect -t tcp -a 192.0.2.120 -s 4420 -n nqn.2026-08.test:disk0' "$MOCK_LOG" \
	&& ! grep -Fq 'evil' "$MOCK_LOG"
EOF

mkdir -p "$WORK/o-badnqn"
build_nbct_header "$WORK/o-badnqn/NBCT" 4
build_entry "$WORK/o-badnqn/NBCT" '192.0.2.121' '4420' \
	'nqn.2026-12.com.hexchora:disk 0' 'nqn.2026-12.com.hexchora:host0' '' '' ''
build_entry "$WORK/o-badnqn/NBCT" '192.0.2.122' '4420' \
	'nqn.2026-12.com.hexchora:disk1;id' 'nqn.2026-12.com.hexchora:host1' '' '' ''
build_entry "$WORK/o-badnqn/NBCT" '192.0.2.123' '4420' \
	'nqn.2026-12.com.hexchora:disk2' 'nqn.2026-12.com.hexchora:host 2' '' '' ''
build_entry "$WORK/o-badnqn/NBCT" '192.0.2.124' '04420' \
	'nqn.2026-12.com.hexchora:disk3' '' '' '' ''
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/o-badnqn" || rc=$?
check "invalid NQN/hostnqn and leading-zero port are rejected before connect" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& [ "$(grep -Fc 'invalid nqn' "$WORK/stderr.log")" -eq 2 ] \
	&& [ "$(grep -Fc 'invalid hostnqn' "$WORK/stderr.log")" -eq 1 ] \
	&& [ "$(grep -Fc 'invalid trsvcid' "$WORK/stderr.log")" -eq 1 ]
EOF

mkdir -p "$WORK/o-ctrl"
build_nbct_header "$WORK/o-ctrl/NBCT" 1
build_entry "$WORK/o-ctrl/NBCT" '192.0.2.125' '4420' \
	'nqn.2026-08.test:disk0' '' "$(printf 'bad\tsecret')" '' ''
: > "$MOCK_LOG"
rc=0
run_connect "$WORK/o-ctrl" || rc=$?
check "control characters in NBCT fields are rejected" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'non-printable field' "$WORK/stderr.log"
EOF

# --- scenario P: keyring, VLAN, jq, quiet, target family failure -------------
mkdir -p "$WORK/p-link"
TLS_PSK_HEX='000102030405060708090a0b0c0d0e0f'
build_nbct_header "$WORK/p-link/NBCT" 1
build_entry "$WORK/p-link/NBCT" '192.0.2.130' '4420' 'nqn.2026-08.test:disk0' \
	'nqn.2026-08.test:host.test' '' '4421' "$TLS_PSK_HEX"
printf '1a2b3c4d I--Q---   1 perm 3f010000  1000 keyring  .nvme: 2\n' \
	> "$WORK/p-link/keys"
cat > "$WORK/p-link/keyctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$KEYCTL_LOG"
case "$1" in
link) exit 1 ;;
padd) cat > "$KEYCTL_STDIN" ;;
esac
EOF
chmod +x "$WORK/p-link/keyctl"
: > "$MOCK_LOG"; : > "$WORK/p-link/keyctl.log"; : > "$WORK/p-link/hosts"
rc=0
MOCK_LOG="$MOCK_LOG" NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/p-link" \
	KEYCTL="$WORK/p-link/keyctl" KEYS_FILE="$WORK/p-link/keys" \
	HOSTS_FILE="$WORK/p-link/hosts" KEYCTL_LOG="$WORK/p-link/keyctl.log" \
	KEYCTL_STDIN="$WORK/p-link/stdin.bin" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/p-link/err" || rc=$?
check "keyring link failure is fatal and skips the TLS connect" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'failed to link kernel .nvme keyring' "$WORK/p-link/err" \
	&& ! grep -Fq '^padd ' "$WORK/p-link/keyctl.log"
EOF

mkdir -p "$WORK/p-vlan"
cat > "$WORK/p-vlan/mock-nvme" <<'JSONEOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:11", "ipaddr": "192.0.2.140", "subnet_mask_prefix": 24, "gateway_ipaddr": "192.0.2.1", "primary_dns_ipaddr": null, "secondary_dns_ipaddr": null, "vlan": "12;x", "dhcp_server_ipaddr": null}]},
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:12", "ipaddr": "192.0.2.141", "subnet_mask_prefix": 24, "gateway_ipaddr": "192.0.2.1", "primary_dns_ipaddr": null, "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]}
]
JSON
	exit 0
fi
exit 1
JSONEOF
chmod +x "$WORK/p-vlan/mock-nvme"
: > "$WORK/p-vlan/NBFT"
rc=0
NVMEOF_SYSFS_PATH="$WORK/p-vlan" NVME="$WORK/p-vlan/mock-nvme" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --entries > "$WORK/p-vlan/out" \
	2> "$WORK/p-vlan/err" || rc=$?
parse_entries "$WORK/p-vlan/out"
check "invalid VLAN drops that NBFT record and fails --entries" <<'EOF'
[ "$rc" -ne 0 ] && [ "$ENTRY_COUNT" -eq 1 ] \
	&& [ "${E_IP[0]-}" = "192.0.2.141" ] \
	&& grep -Fq 'invalid vlan on entry 0; skipping entry' "$WORK/p-vlan/err"
EOF

mkdir -p "$WORK/p-jq"
real_jq=$(command -v jq)
cat > "$WORK/p-jq/jq" <<EOF
#!/bin/sh
case "\$2" in
*'][1]'*) exit 1 ;;
esac
exec "$real_jq" "\$@"
EOF
chmod +x "$WORK/p-jq/jq"
: > "$WORK/p-jq/NBFT"
cat > "$WORK/p-jq/nvme" <<'JSONEOF'
#!/bin/sh
if [ "$1" = "nbft" ] && [ "$2" = "show" ]; then
	cat <<'JSON'
[
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:21", "ipaddr": "192.0.2.150", "subnet_mask_prefix": 24, "gateway_ipaddr": null, "primary_dns_ipaddr": null, "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]},
  {"hfi": [{"mac_addr": "52:54:00:aa:bb:22", "ipaddr": "192.0.2.151", "subnet_mask_prefix": 24, "gateway_ipaddr": null, "primary_dns_ipaddr": null, "secondary_dns_ipaddr": null, "vlan": 0, "dhcp_server_ipaddr": null}]}
]
JSON
	exit 0
fi
exit 1
JSONEOF
chmod +x "$WORK/p-jq/nvme"
rc=0
PATH="$WORK/p-jq:$PATH" NVMEOF_SYSFS_PATH="$WORK/p-jq" \
	NVME="$WORK/p-jq/nvme" "$SHELL_UNDER_TEST" "$SCRIPT" --entries \
	> "$WORK/p-jq/out" 2> "$WORK/p-jq/err" || rc=$?
parse_entries "$WORK/p-jq/out"
check "a single jq entry failure skips only that record" <<'EOF'
[ "$rc" -ne 0 ] && [ "$ENTRY_COUNT" -eq 1 ] \
	&& [ "${E_IP[0]-}" = "192.0.2.150" ] \
	&& grep -Fq 'cannot parse NBFT entry 1; skipping' "$WORK/p-jq/err"
EOF

: > "$MOCK_LOG"
rc=0
MOCK_LOG="$MOCK_LOG" NVME="$WORK/mock-nvme" \
	NVMEOF_SYSFS_PATH="$WORK/k" HOSTS_FILE="$WORK/e/hosts" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect --quiet \
	2>"$WORK/quiet.err" || rc=$?
check "--quiet suppresses warnings" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$WORK/quiet.err" ]
EOF

mkdir -p "$WORK/p-empty"
rc=0
got_empty=$(NVME=/bin/false NVMEOF_SYSFS_PATH="$WORK/p-empty" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --target-adrfam 2>"$WORK/p-empty/err") || rc=$?
: "$got_empty"
check "--target-adrfam fails without targets instead of defaulting to ipv4" <<'EOF'
[ "$rc" -ne 0 ] && [ -z "$got_empty" ]
EOF

# --- scenario Q: secret config write failure --------------------------------
mkdir -p "$WORK/q-fail"
build_nbct_header "$WORK/q-fail/NBCT" 1
build_entry "$WORK/q-fail/NBCT" '192.0.2.160' '4420' \
	'nqn.2026-08.test:disk0' 'nqn.2026-08.test:host.test' \
	'00112233445566778899aabbccddeeff' '' ''
: > "$MOCK_LOG"
rc=0
MOCK_LOG="$MOCK_LOG" TMPDIR="$WORK/q-fail/missing" \
	NVME="$WORK/mock-nvme" NVMEOF_SYSFS_PATH="$WORK/q-fail" \
	"$SHELL_UNDER_TEST" "$SCRIPT" --connect 2>"$WORK/q-fail/err" || rc=$?
check "secret config write failure fails closed without argv fallback" <<'EOF'
[ "$rc" -ne 0 ] && [ ! -s "$MOCK_LOG" ] \
	&& grep -Fq 'failed to create temporary nvme config' "$WORK/q-fail/err" \
	&& ! grep -Fq -- '--dhchap-secret' "$WORK/q-fail/err" \
	&& ! grep -Fq '00112233445566778899aabbccddeeff' "$WORK/q-fail/err"
EOF

# --- summary ----------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
	echo "test-nvmeof-connect: OK"
	exit 0
fi
echo "test-nvmeof-connect: FAILED" >&2
exit 1
