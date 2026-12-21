#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-subscription-test-$$
mkdir -p "$TEST_DIR/bin"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

PARSER="$ROOT/files/usr/libexec/v2rayB/v2rayB-subscription"
CTL="$ROOT/files/usr/libexec/v2rayB/v2rayBctl"
export V2RAYB_DB="$TEST_DIR/db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/state"
export V2RAYB_RULE_DIR="$TEST_DIR/rules"
export V2RAYB_SUBSCRIPTION_DIR="$TEST_DIR/subscriptions"
export V2RAYB_SUBSCRIPTION_PARSER="$PARSER"
export V2RAYB_SUBSCRIPTION_DOWNLOADER="$ROOT/files/usr/libexec/v2rayB/v2rayB-subscription-download"
export V2RAYB_SUBSCRIPTION_DOWNLOAD_USER="$(id -un)"
export V2RAYB_SUBSCRIPTION_DOWNLOAD_GROUP="$(id -gn)"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"

raw="$TEST_DIR/raw"
printf '%s\n' \
  'vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&type=ws&path=%2Ffoo&host=cdn.example.com&alpn=h2%2Chttp%2F1.1&mux=1&muxConcurrency=16#HK-Test' \
  'trojan://password@example.net:443?security=tls&sni=example.net&mux=0#Home-Test' \
  'ss://YWVzLTI1Ni1nY206cGFzcw==@ss.example.net:8388#SS-Test' > "$raw"
parsed="$TEST_DIR/parsed"
sh "$PARSER" "$raw" uri demo > "$parsed"
[ "$(wc -l < "$parsed" | tr -d '[:space:]')" = 3 ]
grep -q 'HK-Test.*vless.*example.com.*443' "$parsed"
grep -q 'Home-Test.*trojan.*example.net.*443' "$parsed"
grep -q 'SS-Test.*shadowsocks.*ss.example.net.*8388' "$parsed"
grep -q '"alpn":\["h2","http/1.1"\]' "$parsed"
python3 - "$parsed" <<'PY'
import json
import sys
rows = [line.rstrip('\n').split('\t') for line in open(sys.argv[1], encoding='utf-8')]
assert len(rows) == 3
vless = json.loads(rows[0][4])['mux']
assert vless == {'enabled': True, 'concurrency': 16}
assert json.loads(rows[1][4])['mux']['enabled'] is False
assert json.loads(rows[2][4])['mux']['enabled'] is False
PY

vmess="$(printf '%s' '{"v":"2","ps":"VMess-Test","add":"vmess.example.com","port":"8443","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"ws","type":"none","host":"cdn.example.com","path":"/vmess","tls":"tls","sni":"vmess.example.com","scy":"auto"}' | base64 -w0)"
printf 'vmess://%s\n' "$vmess" > "$TEST_DIR/vmess"
sh "$PARSER" "$TEST_DIR/vmess" uri demo > "$TEST_DIR/vmess.nodes" 2> "$TEST_DIR/vmess.err"
[ ! -s "$TEST_DIR/vmess.err" ]
grep -q 'VMess-Test.*vmess.*vmess.example.com.*8443' "$TEST_DIR/vmess.nodes"
cut -f5 "$TEST_DIR/vmess.nodes" | python3 -c 'import json,sys; assert json.load(sys.stdin)["mux"]["enabled"] is False'
vmess_mux="$(printf '%s' '{"v":"2","ps":"VMess-Mux","add":"vmess.example.com","port":"8443","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"ws","host":"cdn.example.com","path":"/vmess","tls":"tls","sni":"vmess.example.com","scy":"auto","mux":"1","muxConcurrency":"12"}' | base64 -w0)"
printf 'vmess://%s\n' "$vmess_mux" > "$TEST_DIR/vmess-mux"
sh "$PARSER" "$TEST_DIR/vmess-mux" uri demo > "$TEST_DIR/vmess-mux.nodes"
cut -f5 "$TEST_DIR/vmess-mux.nodes" | python3 -c 'import json,sys; assert json.load(sys.stdin)["mux"] == {"enabled": True, "concurrency": 12}'

printf '%s\n' 'vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls#Unpadded-Test' \
	| base64 -w0 | tr -d '=' > "$TEST_DIR/unpadded"
sh "$PARSER" "$TEST_DIR/unpadded" auto demo > "$TEST_DIR/unpadded.nodes"
grep -q 'Unpadded-Test.*vless.*example.com.*443' "$TEST_DIR/unpadded.nodes"
cut -f5 "$TEST_DIR/unpadded.nodes" | python3 -c 'import json,sys; json.load(sys.stdin)'
printf '===' >> "$TEST_DIR/unpadded"
sh "$PARSER" "$TEST_DIR/unpadded" auto demo > "$TEST_DIR/excess-padding.nodes"
grep -q 'Unpadded-Test.*vless.*example.com.*443' "$TEST_DIR/excess-padding.nodes"

printf '%s\n' 'vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls#香港__AWS|01' > "$TEST_DIR/unicode-name"
sh "$PARSER" "$TEST_DIR/unicode-name" uri demo > "$TEST_DIR/unicode-name.nodes"
grep -q '香港_AWS_01.*vless.*example.com.*443' "$TEST_DIR/unicode-name.nodes"

"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'PRAGMA user_version;' >/dev/null
"$CTL" init-db
"$CTL" add-source subscription demo http://example.test/sub uri
"$CTL" add-source subscription '跨境订阅' http://example.test/cn uri 0
"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT ipv4_only FROM sources WHERE name='demo';" | grep -q '^1$'
"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT ipv4_only FROM sources WHERE name='跨境订阅';" | grep -q '^0$'
"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT name FROM sources WHERE type='subscription' AND name='跨境订阅';" | grep -Fx '跨境订阅' >/dev/null
# New sources join the draft; apply the initial setup before testing
# subscription refreshes against applied nodes.
setup_node_id="$("$CTL" add-node setup-node vless setup.example.com 443 '{"settings":{}}')"
"$CTL" add-profile setup-profile "$setup_node_id" >/dev/null
"$CTL" apply-draft
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM sources WHERE id IN (1,2);")" = 2 ]
cat > "$TEST_DIR/bin/curl" <<'EOF'
#!/bin/sh
if [ "${FAKE_CURL_FAIL:-0}" = 1 ]; then
	exit 22
fi
printf '%s\n' "$@" > "$CURL_ARGS_FILE"
output=''
while [ "$#" -gt 0 ]; do
	case "$1" in
		--output) output="$2"; shift 2 ;;
		*) shift ;;
	esac
done
printf '%s\n' 'vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls#HK-Test' > "$output"
EOF
cat > "$TEST_DIR/bin/start-stop-daemon" <<'EOF'
#!/bin/sh
helper=''
while [ "$#" -gt 0 ]; do
	case "$1" in
		-x) helper="$2"; shift 2 ;;
		--) shift; break ;;
		*) shift ;;
	esac
done
[ -n "$helper" ]
exec "$helper" "$@"
EOF
chmod +x "$TEST_DIR/bin/curl" "$TEST_DIR/bin/start-stop-daemon"
export CURL_ARGS_FILE="$TEST_DIR/curl.args"
export PATH="$TEST_DIR/bin:$PATH"

"$CTL" update-subscription 1 | grep -q '^nodes=1$'
grep -q -- '--ipv4' "$CURL_ARGS_FILE"
"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM nodes WHERE source_id=1;' | grep -q '^1$'
"$CTL" add-source subscription demo http://example.test/sub uri 0
"$CTL" update-subscription 1 | grep -q '^nodes=1$'
! grep -q -- '--ipv4' "$CURL_ARGS_FILE"
job_id="$("$CTL" subscription-update-start 1)"
job_status=""
for attempt in $(seq 1 50); do
	job_status="$("$CTL" subscription-update-status "$job_id")"
	if echo "$job_status" | grep -q '^status=done$'; then
		break
	fi
	if echo "$job_status" | grep -q '^status=failed$'; then
		echo "background subscription update failed: $job_status" >&2
		exit 1
	fi
	sleep 0.1
done
echo "$job_status" | grep -q '^status=done$'

if FAKE_CURL_FAIL=1 "$CTL" update-subscription 1 >/dev/null 2>&1; then
	echo "failed subscription download unexpectedly succeeded" >&2
	exit 1
fi
"$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM nodes WHERE source_id=1;' | grep -q '^1$'

# Re-adding a subscription after a staged deletion must cancel that hidden
# deletion and restore its draft nodes. The subscription must stay visible and
# updatable while the draft is pending.
"$CTL" delete-source 1
"$CTL" status | grep -q '^draft_pending=1$'
! "$CTL" list-sources | grep -q 'demo'
"$CTL" add-source subscription demo http://example.test/sub uri 0
"$CTL" list-sources | grep -q 'demo'
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM draft_source_deletions;')" = 0 ]
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM draft_nodes WHERE source_id=1;')" = 1 ]
"$CTL" update-subscription 1 | grep -q '^nodes=1$'
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM draft_nodes WHERE source_id=1;')" = 1 ]
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" 'SELECT COUNT(*) FROM nodes WHERE source_id=1;')" = 1 ]

# A new subscription added while a draft is pending is also fetchable; its
# nodes belong to the draft until Apply.
"$CTL" add-source subscription fresh http://example.test/fresh uri 0
fresh_id="$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT id FROM sources WHERE name='fresh';")"
"$CTL" list-sources | grep -q 'fresh'
"$CTL" update-subscription "$fresh_id" | grep -q '^nodes=1$'
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM draft_nodes WHERE source_id=$fresh_id;")" = 1 ]
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM nodes WHERE source_id=$fresh_id;")" = 0 ]
# Delete and re-add before Apply keeps the already fetched draft nodes and
# hides them from the node list while the source is staged for deletion.
"$CTL" delete-source "$fresh_id"
! "$CTL" list-sources | grep -q 'fresh'
! "$CTL" list-nodes | grep -q 'subscription.*fresh'
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM draft_nodes WHERE source_id=$fresh_id;")" = 1 ]
"$CTL" add-source subscription fresh http://example.test/fresh uri 0
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM draft_nodes WHERE source_id=$fresh_id;")" = 1 ]
"$CTL" revert-draft
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM sources WHERE id=$fresh_id;")" = 0 ]
! "$CTL" list-sources | grep -q 'fresh'

# Applying promotes a subscription fetched into the draft and clears the
# tracked-new-source marker.
manual_node_id="$("$CTL" add-node manual-node vless manual.example.com 443 '{"settings":{}}')"
"$CTL" add-profile applied-profile "$manual_node_id" >/dev/null
"$CTL" add-source subscription applied-draft http://example.test/applied uri 0
applied_draft_id="$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT id FROM sources WHERE name='applied-draft';")"
"$CTL" update-subscription "$applied_draft_id" | grep -q '^nodes=1$'
"$CTL" apply-draft
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM sources WHERE id=$applied_draft_id;")" = 1 ]
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM nodes WHERE source_id=$applied_draft_id;")" = 1 ]
[ "$("$ROOT/tests/sqlite3-wrapper.py" "$V2RAYB_DB" "SELECT COUNT(*) FROM settings WHERE key='draft_added_source_ids';")" = 0 ]

"$CTL" list-nodes | grep -q 'subscription.*demo'
"$CTL" list-nodes | grep -q 'manual'

echo "subscription tests: ok"
