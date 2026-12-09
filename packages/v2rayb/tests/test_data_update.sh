#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-data-update-test-$$
mkdir -p "$TEST_DIR/bin"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

cat > "$TEST_DIR/bin/cn-update" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$V2RAYB_TEST_CN_CALLS"
printf '%s\n' 'records=2 changed=1'
EOF
cat > "$TEST_DIR/bin/geodata-update" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$V2RAYB_TEST_GEODATA_CALLS"
printf '%s\n' 'version=202612082203 changed=1'
EOF
cat > "$TEST_DIR/bin/data-status" <<'EOF'
#!/bin/sh
[ "$1" = cn-list ] || exit 1
printf '{"query":"%s","limit":%s,"total":1,"entries":["1.0.1.0/24"]}\n' "$2" "$3"
EOF
mkdir -p "$TEST_DIR/bin-sync"
cat > "$TEST_DIR/bin-sync/start-stop-daemon" <<'EOF'
#!/bin/sh
worker=''
pidfile=''
while [ "$#" -gt 0 ]; do
	case "$1" in
		-x) worker="$2"; shift 2 ;;
		-p) pidfile="$2"; shift 2 ;;
		*) shift ;;
	esac
done
[ -n "$worker" ] && [ -n "$pidfile" ] || exit 1
printf '%s\n' "$$" > "$pidfile"
"$worker"
EOF
chmod +x "$TEST_DIR/bin/cn-update" "$TEST_DIR/bin/geodata-update" "$TEST_DIR/bin/data-status" \
	"$TEST_DIR/bin-sync/start-stop-daemon"

export V2RAYB_DB="$TEST_DIR/db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/state"
export V2RAYB_RULE_DIR="$TEST_DIR/rules"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"
export V2RAYB_CN_IP_UPDATER="$TEST_DIR/bin/cn-update"
export V2RAYB_GEODATA_UPDATER="$TEST_DIR/bin/geodata-update"
export V2RAYB_DATA_STATUS_TOOL="$TEST_DIR/bin/data-status"
export V2RAYB_TEST_CN_CALLS="$TEST_DIR/cn-calls"
export V2RAYB_TEST_GEODATA_CALLS="$TEST_DIR/geodata-calls"

ctl="$ROOT/files/usr/libexec/v2rayB/v2rayBctl"
"$ctl" init-db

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

# Exercise the asynchronous worker boundary, including generated quoting and
# the job-directory handoff into data_job_write.
PATH="$TEST_DIR/bin-sync:$PATH" "$ctl" data-update-start apnic > "$TEST_DIR/start.json"
job_id="$(sed -n 's/.*"job_id":"\([^"]*\)".*/\1/p' "$TEST_DIR/start.json")"
[ -n "$job_id" ]
[ "$(cat "$TEST_DIR/state/data-jobs/$job_id/status")" = done ]
[ "$(cat "$TEST_DIR/state/data-jobs/$job_id/stage")" = complete ]
[ "$(cat "$TEST_DIR/state/data-jobs/$job_id/rc")" = 0 ]
[ ! -e "$TEST_DIR/state/data-update-active" ]

run_job apnic
grep -qx -- '--refresh' "$V2RAYB_TEST_CN_CALLS"

run_job geoip
grep -q 'version=202612082203' "$TEST_DIR/state/data-jobs/geoip/output"

"$ctl" data-cn-list 1.0 25 | grep -q '"entries":\["1.0.1.0/24"\]'
if "$ctl" data-cn-list 1.0 501 >/dev/null 2>&1; then
	echo "invalid CN entry limit unexpectedly accepted" >&2
	exit 1
fi

printf '%s\n' 'Data update job tests: ok'
