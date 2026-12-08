#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-data-update-test-$$
mkdir -p "$TEST_DIR/bin"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

cat > "$TEST_DIR/bin/cn-update" <<'EOF'
#!/bin/sh
printf '%s|%s\n' "$*" "$V2RAYB_APNIC_DELEGATED_URL" >> "$V2RAYB_TEST_CN_CALLS"
printf '%s\n' 'records=2 changed=1'
EOF
cat > "$TEST_DIR/bin/apk" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$V2RAYB_TEST_APK_CALLS"
EOF
cat > "$TEST_DIR/bin/data-status" <<'EOF'
#!/bin/sh
[ "$1" = cn-list ] || exit 1
printf '{"query":"%s","limit":%s,"total":1,"entries":["1.0.1.0-1.0.1.255"]}\n' "$2" "$3"
EOF
chmod +x "$TEST_DIR/bin/cn-update" "$TEST_DIR/bin/apk" "$TEST_DIR/bin/data-status"

export V2RAYB_DB="$TEST_DIR/db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/state"
export V2RAYB_RULE_DIR="$TEST_DIR/rules"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"
export V2RAYB_CN_IP_UPDATER="$TEST_DIR/bin/cn-update"
export V2RAYB_APK_BIN="$TEST_DIR/bin/apk"
export V2RAYB_DATA_STATUS_TOOL="$TEST_DIR/bin/data-status"
export V2RAYB_TEST_CN_CALLS="$TEST_DIR/cn-calls"
export V2RAYB_TEST_APK_CALLS="$TEST_DIR/apk-calls"

ctl="$ROOT/files/usr/libexec/v2rayB/v2rayBctl"
"$ctl" init-db
"$V2RAYB_SQLITE3" "$V2RAYB_DB" "UPDATE settings SET value='https://example.test/delegated-apnic' WHERE key='cn_apnic_source_url';"

run_job() {
	component="$1"
	job_dir="$TEST_DIR/state/data-jobs/$component"
	mkdir -p "$job_dir"
	: > "$job_dir/output"
	: > "$job_dir/error"
	"$ctl" data-update-run "$job_dir" "$component"
	[ "$(cat "$job_dir/status")" = done ]
	[ "$(cat "$job_dir/rc")" = 0 ]
	[ "$(cat "$job_dir/stage")" = complete ]
}

run_job apnic
grep -qx -- '--refresh|https://example.test/delegated-apnic' "$V2RAYB_TEST_CN_CALLS"

run_job geoip
grep -qx -- 'update' "$V2RAYB_TEST_APK_CALLS"
grep -qx -- 'add --upgrade v2ray-geoip v2ray-geosite' "$V2RAYB_TEST_APK_CALLS"

"$ctl" data-cn-list 1.0 25 | grep -q '"entries":\["1.0.1.0-1.0.1.255"\]'
if "$ctl" data-cn-list 1.0 501 >/dev/null 2>&1; then
	echo "invalid CN entry limit unexpectedly accepted" >&2
	exit 1
fi

printf '%s\n' 'Data update job tests: ok'
