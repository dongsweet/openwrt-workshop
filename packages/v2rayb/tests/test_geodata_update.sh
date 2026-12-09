#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-geodata-test-$$
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/geo" "$TEST_DIR/state"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

# Fake release feed: two assets plus their checksums.
cat > "$TEST_DIR/geoip.dat" <<'EOF'
GEOIP-PAYLOAD-V1
EOF
cat > "$TEST_DIR/geosite.dat" <<'EOF'
GEOSITE-PAYLOAD-V1
EOF
geoip_sum="$(sha256sum "$TEST_DIR/geoip.dat" | awk '{ print $1 }')"
geosite_sum="$(sha256sum "$TEST_DIR/geosite.dat" | awk '{ print $1 }')"

cat > "$TEST_DIR/bin/curl" <<EOF
#!/bin/sh
url=''
out=''
while [ "\$#" -gt 0 ]; do
	case "\$1" in
		-o) out="\$2"; shift 2 ;;
		http*) url="\$1"; shift ;;
		*) shift ;;
	esac
done
case "\$url" in
	*releases/latest)
		printf '%s\n' '{"tag_name": "202612082203", "assets": ['
		printf '%s\n' '{"name": "geoip.dat", "browser_download_url": "https://example.test/download/202612082203/geoip.dat"},'
		printf '%s\n' '{"name": "geoip.dat.sha256sum", "browser_download_url": "https://example.test/download/202612082203/geoip.dat.sha256sum"},'
		printf '%s\n' '{"name": "geosite.dat", "browser_download_url": "https://example.test/download/202612082203/geosite.dat"},'
		printf '%s\n' '{"name": "geosite.dat.sha256sum", "browser_download_url": "https://example.test/download/202612082203/geosite.dat.sha256sum"}'
		printf '%s\n' ']}'
		;;
	*geoip.dat.sha256sum) printf '%s  geoip.dat\n' '$geoip_sum' ;;
	*geosite.dat.sha256sum) printf '%s  geosite.dat\n' '$geosite_sum' ;;
	*geoip.dat) cat '$TEST_DIR/geoip.dat' ;;
	*geosite.dat) cat '$TEST_DIR/geosite.dat' ;;
	*) exit 22 ;;
esac
EOF
cat > "$TEST_DIR/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TEST_DIR/bin/ctl" <<'EOF'
#!/bin/sh
printf '%s\n' 'state=normal'
EOF
cat > "$TEST_DIR/bin/init" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$GEO_TEST_INIT_CALLS"
EOF
chmod +x "$TEST_DIR/bin/curl" "$TEST_DIR/bin/logger" "$TEST_DIR/bin/ctl" "$TEST_DIR/bin/init"

export PATH="$TEST_DIR/bin:$PATH"
export GEO_TEST_INIT_CALLS="$TEST_DIR/init.calls"
export V2RAYB_GEO_DIR="$TEST_DIR/geo"
export V2RAYB_STATE_DIR="$TEST_DIR/state"
export V2RAYB_XRAY_ASSET_DIR="$TEST_DIR/xray"
export V2RAYB_CTL="$TEST_DIR/bin/ctl"
export V2RAYB_INIT_SCRIPT="$TEST_DIR/bin/init"
export V2RAYB_GEOIP_MIN_BYTES=1
export V2RAYB_GEOSITE_MIN_BYTES=1

updater="$ROOT/files/usr/libexec/v2rayB/v2rayB-geodata-update"
sh -n "$updater"

# First run installs both files and records the release tag.
result="$("$updater")"
printf '%s\n' "$result" | grep -q '^version=202612082203 changed=1 '
cmp -s "$TEST_DIR/geo/geoip.dat" "$TEST_DIR/geoip.dat"
cmp -s "$TEST_DIR/geo/geosite.dat" "$TEST_DIR/geosite.dat"
[ "$(cat "$TEST_DIR/state/geodata-version")" = 202612082203 ]

# A second run with identical content must not report a change.
result="$("$updater")"
printf '%s\n' "$result" | grep -q '^version=202612082203 changed=0 '

# A checksum mismatch must leave the installed files untouched.
printf '%s\n' 'TAMPERED' > "$TEST_DIR/geoip.dat"
tampered_sum="$(sha256sum "$TEST_DIR/geoip.dat" | awk '{ print $1 }')"
if "$updater" >/dev/null 2>&1; then
	:
fi
# The fake feed still advertises the original checksum, so this run must fail.
sed -i "s|$geoip_sum|0000000000000000000000000000000000000000000000000000000000000000|" "$TEST_DIR/bin/curl"
if "$updater" >/dev/null 2>&1; then
	echo "checksum mismatch was unexpectedly accepted" >&2
	exit 1
fi
grep -q 'GEOIP-PAYLOAD-V1' "$TEST_DIR/geo/geoip.dat"

# The Xray asset directory must be recreated with relative links so a package
# purge that removed /usr/share/xray cannot leave the engine without data.
grep -q 'GEOIP-PAYLOAD-V1' "$TEST_DIR/geo/geoip.dat"
[ -d "$TEST_DIR/xray" ]
[ "$(readlink "$TEST_DIR/xray/geoip.dat")" = ../v2ray/geoip.dat ]
[ "$(readlink "$TEST_DIR/xray/geosite.dat")" = ../v2ray/geosite.dat ]

# With the release feed unreachable the bundled dataset must be installed so a
# fresh router still has usable CN data.
BUNDLE_DIR="$TEST_DIR/bundle"
mkdir -p "$BUNDLE_DIR"
printf '%s\n' 'BUNDLED-CN-PAYLOAD' > "$BUNDLE_DIR/geoip-cn.dat"
printf '%s\n' '202612030025' > "$BUNDLE_DIR/geoip-cn.version"
rm -f "$TEST_DIR/geo/geoip.dat" "$TEST_DIR/geo/geosite.dat" "$TEST_DIR/state/geodata-version"
cat > "$TEST_DIR/bin/curl" <<'EOF'
#!/bin/sh
exit 7
EOF
chmod +x "$TEST_DIR/bin/curl"
export V2RAYB_BUNDLED_GEOIP="$BUNDLE_DIR/geoip-cn.dat"
export V2RAYB_BUNDLED_GEOIP_VERSION="$BUNDLE_DIR/geoip-cn.version"
result="$("$updater")"
printf '%s\n' "$result" | grep -q 'source=bundled'
grep -q 'BUNDLED-CN-PAYLOAD' "$TEST_DIR/geo/geoip.dat"
[ "$(cat "$TEST_DIR/state/geodata-version")" = 202612030025 ]

echo "geo data update tests: ok"
