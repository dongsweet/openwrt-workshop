#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-cn-ip-test-$$
mkdir -p "$TEST_DIR"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

export V2RAYB_CN_IPV4_FILE="$TEST_DIR/direct_ipv4.txt"
export V2RAYB_CN_IPV4_BUNDLE="$TEST_DIR/bundled_ipv4.txt"
export V2RAYB_CN_IPV4_MIN_RECORDS=2
export V2RAYB_CTL="$TEST_DIR/ctl"

cat > "$TEST_DIR/delegated-apnic-latest" <<'EOF'
2|apnic|20261201|0|20261201|0|20261201|+1000
apnic|*|ipv4|*|0|summary
apnic|JP|ipv4|203.0.113.0|256|20100101|allocated
apnic|CN|ipv4|1.0.1.0|256|20100101|allocated
apnic|CN|ipv4|1.0.2.0|512|20100101|allocated
apnic|CN|ipv4|1.0.0.0|255|20100101|allocated
EOF

cat > "$TEST_DIR/bundled_ipv4.txt" <<'EOF'
# Packaged offline fallback.
1.0.1.0-1.0.1.255
1.0.2.0-1.0.3.255
EOF

cat > "$TEST_DIR/ctl" <<'EOF'
#!/bin/sh
printf '%s\n' 'state=normal'
EOF
chmod +x "$TEST_DIR/ctl"

script="$ROOT/files/usr/libexec/v2rayB/v2rayB-cn-ip-update"
converter="$ROOT/files/usr/libexec/v2rayB/v2rayB-apnic-convert"
sh -n "$script"
sh -n "$converter"
grep -Fqx "SOURCE_URL='https://ftp.apnic.net/stats/apnic/delegated-apnic-latest'" "$script"
! grep -q 'V2RAYB_APNIC_DELEGATED_URL' "$script"
V2RAYB_CN_IPV4_MIN_RECORDS=2 "$converter" "$TEST_DIR/delegated-apnic-latest" > "$TEST_DIR/converted"
grep -q '^1\.0\.1\.0/24$' "$TEST_DIR/converted"
grep -q '^1\.0\.2\.0/23$' "$TEST_DIR/converted"
! grep -q '1\.0\.0\.0/32' "$TEST_DIR/converted"
! grep -q '203\.0\.113' "$TEST_DIR/converted"

result=$("$script" --install)
printf '%s\n' "$result" | grep -q '^records=2 changed=1 '
grep -q '^1\.0\.2\.0-1\.0\.3\.255$' "$V2RAYB_CN_IPV4_FILE"
result=$("$script" --install)
printf '%s\n' "$result" | grep -q '^records=2 changed=0 '

cat > "$TEST_DIR/delegated-apnic-latest" <<'EOF'
2|apnic|20261201|0|20261201|0|20261201|+1000
apnic|CN|ipv4|not-an-ip|256|20100101|allocated
EOF
if V2RAYB_CN_IPV4_MIN_RECORDS=2 "$converter" "$TEST_DIR/delegated-apnic-latest" >/dev/null 2>&1; then
	echo "invalid APNIC data was unexpectedly accepted" >&2
	exit 1
fi
grep -q '^1\.0\.1\.0-1\.0\.1\.255$' "$V2RAYB_CN_IPV4_FILE"

echo "CN IPv4 update tests: ok"
