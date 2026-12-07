#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-render-test-$$
rm -rf "$TEST_DIR" "$TEST_DIR-rules"
trap 'rm -rf "$TEST_DIR" "$TEST_DIR-rules"' EXIT HUP INT TERM
export V2RAYB_DB="$TEST_DIR/v2rayB.db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/runtime"
export V2RAYB_RULE_DIR="$TEST_DIR-rules"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"
mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/dig" <<'EOF'
#!/bin/sh
name=''
type=''
batch=''
emit() {
	if [ "$1" = subscriptions.example.com ]; then
		if [ "$2" = A ]; then printf '%s\n' 192.0.2.44; else printf '%s\n' 2001:db8::44; fi
	elif [ "$1" = spare.example.com ]; then
		[ "$2" != A ] || printf '%s\n' 192.0.2.45
	elif [ "$1" = subscription-node.example.com ]; then
		[ "$2" != A ] || printf '%s\n' 192.0.2.46
	fi
}
while [ "$#" -gt 0 ]; do
	case "$1" in
		-f) batch="$2"; shift 2 ;;
		A|AAAA) type="$1"; shift ;;
		@*) shift ;;
		+*) shift ;;
		*) name="$1"; shift ;;
	esac
done
if [ -n "$batch" ]; then
	while read -r name type; do
		emit "$name" "$type"
	done < "$batch"
else
	emit "$name" "$type"
fi
EOF
chmod +x "$TEST_DIR/bin/dig"
export PATH="$TEST_DIR/bin:$PATH"

ctl="$ROOT/files/usr/libexec/v2rayB/v2rayBctl"
"$ctl" init-db
"$ctl" add-source subscription sub https://subscriptions.example.com/api/v1/sub/v2ray auto 1
"$ctl" add-node hk vless hk2.example.com 443 '{"marker":"a=b","settings":{"vnext":[{"address":"hk2.example.com","port":443,"users":[{"id":"00000000-0000-0000-0000-000000000000","encryption":"none"}]}]},"streamSettings":{"network":"tcp"}}'
"$ctl" add-node spare vless spare.example.com 443 '{"settings":{"vnext":[{"address":"spare.example.com","port":443,"users":[{"id":"00000000-0000-0000-0000-000000000000","encryption":"none"}]}]},"streamSettings":{"network":"tcp"}}' >/dev/null
"$ctl" add-profile hk-profile 1 >/dev/null
"$ctl" apply-draft
subscription_source_id="$("$V2RAYB_SQLITE3" "$V2RAYB_DB" "SELECT id FROM sources WHERE name='sub';")"
"$V2RAYB_SQLITE3" "$V2RAYB_DB" "INSERT INTO nodes(source_id,name,protocol,server,port,data_json) VALUES($subscription_source_id,'subscription-node','vless','subscription-node.example.com',443,'{}');"
if "$ctl" add-profile hk-profile 1 >/dev/null 2>&1; then
	echo "duplicate profile name unexpectedly accepted" >&2
	exit 1
fi
"$ctl" revert-draft
"$ctl" render-all
python3 -m json.tool "$TEST_DIR/runtime/active/v2ray.json" >/dev/null
grep -q '"protocol":"vless"' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '"marker":"a=b"' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" get-v2ray-config | python3 -m json.tool >/dev/null
"$ctl" status | grep -q '^profile_direct_dns=223.5.5.5:53$'
"$ctl" dns-settings | grep -q '^subscription_domains=subscriptions.example.com$'
"$ctl" status | grep -q '^profile_transparent_proxy_ports=80,443,8080,8443$'
"$ctl" status | grep -q '^profile_transparent_proxy_port=12345$'
"$ctl" status | grep -q '^profile_probe_enabled=1$'
"$ctl" status | grep -q '^profile_probe_port=12346$'
"$ctl" status | grep -q '^profile_force_proxy_domains=$'
"$ctl" status | grep -q '^profile_engine=v2ray$'
! "$ctl" status | grep -q '^transparent_proxy_ports='
grep -q 'qname &.*/mosdns-direct-domains.txt' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'forward_direct' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'udp://223.5.5.5:53' "$TEST_DIR/runtime/active/mosdns.yaml"
grep -A4 'tag: direct_seq' "$TEST_DIR/runtime/active/mosdns.yaml" | grep -q 'exec: "$forward_proxy"'
grep -A4 'tag: proxy_seq' "$TEST_DIR/runtime/active/mosdns.yaml" | grep -q 'exec: "$forward_proxy"'
grep -q 'exec: "nftset inet,v2rayB,direct4,ipv4_addr,32' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'type: nftset' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'force_proxy' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'force_proxy' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'set direct_static4' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q 'elements = { *}' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'flags timeout; timeout 12h' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'set pass { type ipv4_addr; flags interval; }' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '192.0.2.44' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '192.0.2.45' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '192.0.2.46' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q 'hk2.example.com' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'set pass6 { type ipv6_addr; flags interval; }' "$TEST_DIR/runtime/active/nftables.nft"
"$ctl" dns-settings | grep -q '^node_endpoint_domains=hk2.example.com$'
"$ctl" dns-settings | grep -q '^subscription_domains=subscriptions.example.com$'
! grep -q 'chain output' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'ip daddr @pass return' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'tcp dport { 80, 443, 8080, 8443 } redirect to :12345' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '"force-proxy-in"' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '"tag":"health-in","listen":"127.0.0.1","port":12346' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '"inboundTag":\["dns-in","health-in"\]' "$TEST_DIR/runtime/active/v2ray.json"
grep -q 'table inet v2rayB' "$TEST_DIR/runtime/active/nftables.nft"

"$ctl" status | grep -q '^auto_pass_node_endpoints=0$'
"$ctl" status | grep -q '^draft_auto_pass_node_endpoints=0$'
"$ctl" set-setting auto_pass_node_endpoints 1
"$ctl" status | grep -q '^auto_pass_node_endpoints=0$'
"$ctl" status | grep -q '^draft_auto_pass_node_endpoints=1$'
"$ctl" apply-draft
"$ctl" render-all
grep -q 'set pass { type ipv4_addr; flags interval; }' "$TEST_DIR/runtime/active/nftables.nft"
"$ctl" status | grep -q '^auto_pass_node_endpoints=1$'
"$ctl" dns-settings | grep -q '^node_endpoint_domains=hk2.example.com,spare.example.com,subscription-node.example.com$'
"$ctl" set-setting auto_pass_node_endpoints 0
"$ctl" apply-draft
"$ctl" dns-settings | grep -q '^node_endpoint_domains=hk2.example.com$'
"$ctl" set-setting auto_pass_node_endpoints 1
"$ctl" apply-draft
"$ctl" set-setting auto_pass_node_endpoints 0
"$ctl" apply-draft
"$ctl" render-all

"$ctl" set-setting bypass_sources4 '192.168.101.229 10.0.0.0/24,192.168.101.229'
"$ctl" status | grep -q '^bypass_sources4=$'
"$ctl" status | grep -q '^draft_bypass_sources4=192.168.101.229/32,10.0.0.0/24$'
for sources in '192.168.1.300' '192.168.1' '192.168.1.1/33' 'host.example'; do
	if "$ctl" set-setting bypass_sources4 "$sources" >/dev/null 2>&1; then
		echo "invalid bypass source list unexpectedly accepted: $sources" >&2
		exit 1
	fi
done
"$ctl" apply-draft
"$ctl" status | grep -q '^bypass_sources4=192.168.101.229/32,10.0.0.0/24$'
"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 'services.googleapis.cn example.com' >/dev/null
"$ctl" apply-draft
"$ctl" render-all
grep -q 'set bypass_source4 { type ipv4_addr; flags interval; elements = { 192.168.101.229/32, 10.0.0.0/24 }; }' "$TEST_DIR/runtime/active/nftables.nft"
awk '
	/ip saddr @bypass_source4 return/ { bypass = NR }
	/ip daddr @force_proxy4 tcp dport/ { force = NR }
	/tcp dport \{ 80, 443 \} redirect to :12345/ { redirect = NR }
	END { exit !(bypass && force && redirect && bypass < force && force < redirect) }
' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'ip saddr @bypass_source4 return' "$TEST_DIR/runtime/active/nftables.nft"
if command -v nft >/dev/null 2>&1; then
	nft -c -f "$TEST_DIR/runtime/active/nftables.nft"
fi
"$ctl" set-setting bypass_sources4 ''
"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 '' >/dev/null
"$ctl" apply-draft
"$ctl" render-all
! grep -q 'bypass_source4' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q 'force_proxy4' "$TEST_DIR/runtime/active/nftables.nft"

"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 'services.googleapis.cn example.com,services.googleapis.cn'
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" force_proxy_domains services.googleapis.cn,example.com
for domains in 'example..com' '.example.com' 'example.com.' 'bad/domain'; do
	if "$ctl" set-profile-policy 1 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 "$domains" >/dev/null 2>&1; then
		echo "invalid force proxy domain list unexpectedly accepted: $domains" >&2
		exit 1
	fi
done
"$ctl" apply-draft
"$ctl" get-applied-profile | grep -q 'services.googleapis.cn,example.com'
"$ctl" render-all
grep -q '"sniffing":{"enabled":true,"destOverride":\["http","tls"\],"routeOnly":true}' "$TEST_DIR/runtime/active/v2ray.json"
grep -q '"domain":\["full:services.googleapis.cn","full:example.com"\],"outboundTag":"proxy"' "$TEST_DIR/runtime/active/v2ray.json"
awk '
	index($0, "\"domain\":[\"full:services.googleapis.cn") { force = NR }
	/geoip:cn/ { china = NR }
	END { exit !(force && china && force < china) }
' "$TEST_DIR/runtime/active/v2ray.json"
grep -q 'set force_proxy4 { type ipv4_addr; flags timeout; timeout 12h; }' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'set force_proxy6 { type ipv6_addr; flags timeout; timeout 12h; }' "$TEST_DIR/runtime/active/nftables.nft"
awk '
	/ip daddr @force_proxy4 tcp dport/ { force = NR }
	/ip daddr @pass return/ { pass = NR }
	END { exit !(force && pass && force < pass) }
' "$TEST_DIR/runtime/active/nftables.nft"
"$ctl" add-profile second-profile 1 >/dev/null
second_id="$("$ctl" list-profiles | awk -F '\t' '$2 == "second-profile" { print $1 }')"
"$ctl" set-profile-policy "$second_id" 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 ''
"$ctl" select-profile "$second_id"
"$ctl" apply-draft
"$ctl" get-applied-profile | grep -q '^'$second_id'	second-profile	'
! "$ctl" get-applied-profile | grep -q 'services.googleapis.cn'
"$ctl" render-all
! grep -q 'force_proxy4' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '"sniffing"' "$TEST_DIR/runtime/active/v2ray.json"
! grep -q '"full:services.googleapis.cn"' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" set-profile-policy 1 223.5.5.5:53 '80,443' 1 1 1 'xn--ngstr-lra8j.com' '' 0 12345 1 12346 ''
"$ctl" select-profile 1
"$ctl" apply-draft
"$ctl" set-profile-enabled "$second_id" 0
"$ctl" delete-profile "$second_id"
"$ctl" apply-draft
"$ctl" render-all
! grep -q 'force_proxy4' "$TEST_DIR/runtime/active/nftables.nft"

"$ctl" set-setting watchdog_enabled 0
"$ctl" set-setting watchdog_auto_recover 0
"$ctl" set-setting watchdog_restart_engine 0
"$ctl" status | grep -q '^watchdog_enabled=1$'
"$ctl" status | grep -q '^draft_watchdog_enabled=0$'
"$ctl" status | grep -q '^watchdog_auto_recover=1$'
"$ctl" status | grep -q '^draft_watchdog_auto_recover=0$'
"$ctl" status | grep -q '^watchdog_restart_engine=1$'
"$ctl" status | grep -q '^draft_watchdog_restart_engine=0$'
"$ctl" set-setting direct_dns_upstreams '1.1.1.1:53, 9.9.9.9:53'
"$ctl" status | grep -q '^direct_dns_upstreams=223.5.5.5:53$'
"$ctl" status | grep -q '^draft_direct_dns_upstreams=1.1.1.1:53,9.9.9.9:53$'
"$ctl" dns-settings | grep -q '^direct_dns_upstreams=223.5.5.5:53$'
"$ctl" apply-draft
"$ctl" status | grep -q '^watchdog_enabled=0$'
"$ctl" status | grep -q '^draft_watchdog_enabled=0$'
"$ctl" status | grep -q '^watchdog_auto_recover=0$'
"$ctl" status | grep -q '^draft_watchdog_auto_recover=0$'
"$ctl" status | grep -q '^watchdog_restart_engine=0$'
"$ctl" status | grep -q '^draft_watchdog_restart_engine=0$'
"$ctl" dns-settings | grep -q '^direct_dns_upstreams=1.1.1.1:53,9.9.9.9:53$'
"$ctl" render-all
! grep -q 'addr: "udp://1.1.1.1:53"' "$TEST_DIR/runtime/active/mosdns.yaml"
! grep -q 'addr: "udp://9.9.9.9:53"' "$TEST_DIR/runtime/active/mosdns.yaml"
grep -A4 'tag: direct_seq' "$TEST_DIR/runtime/active/mosdns.yaml" | grep -q 'exec: "$forward_proxy"'
"$ctl" status | grep -q '^direct_dns_upstreams=1.1.1.1:53,9.9.9.9:53$'

"$ctl" update-node 1 hk-updated vless hk3.example.com 8443 '{"settings":{"vnext":[{"address":"hk3.example.com","port":8443,"users":[{"id":"00000000-0000-0000-0000-000000000000","encryption":"none"}]}]},"streamSettings":{"network":"ws"}}' >/dev/null
"$ctl" list-nodes | grep -q 'hk-updated.*hk3.example.com.*8443'
if "$ctl" set-node-enabled 1 0 >/dev/null 2>&1; then
	echo "referenced node unexpectedly disabled" >&2
	exit 1
fi
for ports in '80,,443' '8443-8080' '0-443' '1-2-3'; do
	if "$ctl" set-profile-policy 1 223.5.5.5:53 "$ports" 1 >/dev/null 2>&1; then
		echo "invalid profile port list unexpectedly accepted: $ports" >&2
		exit 1
	fi
done
"$ctl" update-profile 1 hk-profile-updated 1 1.1.1.1:53 '80,443,8080-8443' 0 0 1 'example.com,xn--ngstr-lra8j.com' 'regexp:^cdn\.example\.com$' 0 12345 1 12346 xray >/dev/null
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" name hk-profile-updated
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" node_id 1
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" engine xray
"$ctl" status | grep -q '^active_engine=v2ray$'
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" use_v2ray_dns 0
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" mosdns_domains example.com,xn--ngstr-lra8j.com
"$ctl" get-profile-rules 1 | grep -q '^regexp:\^cdn\\.example\\.com\$'
"$ctl" apply-draft
"$ctl" status | grep -q '^active_engine=xray$'
"$ctl" get-active-engine | grep -qx xray
"$ctl" dns-settings | grep -q '^dnsmasq_default=1.1.1.1#53$'
"$ctl" dns-settings | grep -q '^use_v2ray_dns=0$'
"$ctl" dns-settings | grep -q '^mosdns_enabled=1$'
"$ctl" render-all
! grep -q 'addr: "udp://1.1.1.1:53"' "$TEST_DIR/runtime/active/mosdns.yaml"
grep -q 'qname &.*/mosdns-direct-domains.txt' "$TEST_DIR/runtime/active/mosdns.yaml"
grep -q 'regexp:\^cdn\\.example\\.com\$' "$TEST_DIR/runtime/active/mosdns-direct-domains.txt"
grep -q 'tcp dport { 80, 443, 8080-8443 } redirect to :12345' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q 'geoip:cn' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" set-profile-policy 1 1.1.1.1:53 '80,443,8080-8443' 0 1 0 'example.com' 'regexp:^cdn\.example\.com$
regexp:^rr[0-9]+\.googlevideo\.com$' 1
"$ctl" apply-draft
"$ctl" render-all
[ "$(wc -l < "$TEST_DIR/runtime/active/mosdns-direct-domains.txt")" -eq 2 ]
grep -q 'regexp:\^rr\[0-9\]+\\.googlevideo\\.com\$' "$TEST_DIR/runtime/active/mosdns-direct-domains.txt"
"$ctl" set-profile-policy 1 1.1.1.1:53 '80,443,8080-8443' 0 1 0 'example.com' 'regexp:^cdn\.example\.com$' 1
"$ctl" apply-draft
"$ctl" render-all
if command -v nft >/dev/null 2>&1; then
	nft -c -f "$TEST_DIR/runtime/active/nftables.nft"
fi
! grep -q 'elements = {[[:space:]]*}' "$TEST_DIR/runtime/active/nftables.nft"
! sed -n '/elements = {/,/};/p' "$TEST_DIR/runtime/active/nftables.nft" | grep -q '^[[:space:]]*$'
grep -q 'chain output' "$TEST_DIR/runtime/active/nftables.nft"
grep -q 'type nat hook output priority -100' "$TEST_DIR/runtime/active/nftables.nft"
output_chain="$(sed -n '/chain output {/,/^  }/p' "$TEST_DIR/runtime/active/nftables.nft")"
v2ray_uid="$(id -u nobody)"
printf '%s\n' "$output_chain" | grep -q "^    meta skuid $v2ray_uid return$"
printf '%s\n' "$output_chain" | grep -q 'ip daddr @pass return'
printf '%s\n' "$output_chain" | grep -q 'tcp dport { 80, 443, 8080-8443 } redirect to :12345'
"$ctl" status | grep -q '^profile_proxy_router_traffic=1$'
grep -q 'tcp dport { 80, 443, 8080-8443 } redirect to :12345' "$TEST_DIR/runtime/active/nftables.nft"
"$ctl" dns-settings | grep -q '^dnsmasq_default=127.0.0.1#5353$'
"$ctl" dns-settings | grep -q '^mosdns_enabled=0$'
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" mosdns_domains example.com
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" transparent_proxy_port 12345
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" probe_enabled 1
"$ctl" get-profile 1 | python3 "$ROOT/tests/profile-json-assert.py" probe_port 12346
"$ctl" get-profile-rules 1 | grep -q '^regexp:\^cdn\\.example\\.com\$'
"$ctl" update-profile 1 hk-profile-updated 1 1.1.1.1:53 '80,443,8080-8443' 0 1 0 'example.com' 'regexp:^cdn\.example\.com$' 0 22345 0 22346 >/dev/null
"$ctl" apply-draft
"$ctl" render-all
grep -q 'tcp dport { 80, 443, 8080-8443 } redirect to :22345' "$TEST_DIR/runtime/active/nftables.nft"
! grep -q '"tag":"health-in"' "$TEST_DIR/runtime/active/v2ray.json"
"$ctl" status | grep -q '^profile_probe_enabled=0$'
"$ctl" set-profile-policy 1 1.1.1.1:53 '80,443,8080-8443' 0 1 0 '' 'regexp:^cdn\.example\.com$' 0
"$ctl" get-profile-rules 1 | grep -q '^regexp:\^cdn\\.example\\.com\$'
if "$ctl" set-profile-enabled 1 0 >/dev/null 2>&1; then
	echo "active profile unexpectedly disabled" >&2
	exit 1
fi
if "$ctl" delete-profile 1 >/dev/null 2>&1; then
	echo "active profile unexpectedly deleted" >&2
	exit 1
fi
"$ctl" set-setting active_profile ''
"$ctl" set-profile-enabled 1 0
"$ctl" set-profile-enabled 1 1
"$ctl" delete-profile 1
policy_count="$("$V2RAYB_SQLITE3" -batch -bail "$V2RAYB_DB" 'SELECT COUNT(*) FROM draft_policies;')"
[ "$policy_count" = 0 ]
"$ctl" set-node-enabled 1 0
"$ctl" delete-node 1
! "$ctl" list-nodes | grep -q 'hk-updated'
echo "render tests: ok"
