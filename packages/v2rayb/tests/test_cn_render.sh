#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-cn-render-test-$$
trap 'rm -rf "$TEST_DIR" "$TEST_DIR-rules"' EXIT HUP INT TERM
mkdir -p "$TEST_DIR/bin" "$TEST_DIR-rules"
printf '%s\n' '1.0.1.0-1.0.1.255' '1.0.2.0-1.0.3.255' > "$TEST_DIR-rules/direct_ipv4.txt"
: > "$TEST_DIR-rules/direct_ipv6.txt"

cat > "$TEST_DIR/bin/dig" <<'EOF'
#!/bin/sh
printf '\n'
EOF
chmod +x "$TEST_DIR/bin/dig"
export PATH="$TEST_DIR/bin:$PATH"

export V2RAYB_DB="$TEST_DIR/v2rayB.db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/runtime"
export V2RAYB_RULE_DIR="$TEST_DIR-rules"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"

ctl="$ROOT/files/usr/libexec/v2rayB/v2rayBctl"
"$ctl" init-db
"$ctl" add-node hk vless hk.example.com 443 '{"settings":{"vnext":[{"address":"hk.example.com","port":443,"users":[{"id":"00000000-0000-0000-0000-000000000000","encryption":"none"}]}]},"streamSettings":{"network":"tcp"}}' >/dev/null
"$ctl" add-profile hk-profile 1 223.5.5.5:53 '80,443,8080,8443' 1 1 0 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 v2ray '' >/dev/null
"$ctl" apply-draft
"$ctl" render-all
! grep -q 'full:v2ray' "$TEST_DIR/runtime/active/v2ray.json"
! grep -q 'full:xray' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" render-nft
nft_file="$TEST_DIR/runtime/active/nftables.nft"
grep -q 'set direct_static4 { type ipv4_addr; flags interval; elements = { 1.0.1.0-1.0.1.255, 1.0.2.0-1.0.3.255 }; }' "$nft_file"
awk '
	/ip daddr @direct_static4 return/ { direct = NR }
	/tcp dport \{ 80, 443, 8080, 8443 \} redirect to :12345/ { redirect = NR }
	END { exit !(direct && redirect && direct < redirect) }
' "$nft_file"

"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443,8080,8443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 '' IPOnDemand 1 >/dev/null
"$ctl" apply-draft
"$ctl" render-all
grep -q '"domainStrategy":"IPOnDemand"' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '"dns": {"servers": \[{"address":"127.0.0.1","port":5353}\], "tag": "dns-bootstrap"}' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '{"type":"field","inboundTag":\["dns-bootstrap"\],"outboundTag":"proxy"}' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '1.0.1.0-1.0.1.255' "$nft_file"
"$ctl" set-profile-policy 1 223.5.5.5:5353 '80,443,8080,8443' 1 0 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 '' IPOnDemand 1 >/dev/null
"$ctl" apply-draft
"$ctl" render-all
grep -q '"servers": \[{"address":"223.5.5.5","port":5353}\]' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '{"type":"field","inboundTag":\["dns-bootstrap"\],"outboundTag":"direct"}' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443,8080,8443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 '' IPOnDemand 0 >/dev/null
"$ctl" apply-draft
"$ctl" render-all
! grep -q '1.0.1.0-1.0.1.255' "$nft_file"
grep -q 'geoip:cn' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443,8080,8443' 0 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 '' IPIfNonMatch 1 >/dev/null
"$ctl" apply-draft
"$ctl" render-all
! grep -q '1.0.1.0-1.0.1.255' "$nft_file"
! grep -q 'geoip:cn' "$TEST_DIR/runtime/active/v2ray.json"

echo "CN IPv4 render tests: ok"
