#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
export V2RAYB_PROFILE_JSON_READER="$ROOT/tests/profile-json-read"
TEST_DIR=${TMPDIR:-/tmp}/v2rayB-migration-test-$$
mkdir -p "$TEST_DIR"
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

export V2RAYB_DB="$TEST_DIR/db"
export V2RAYB_SCHEMA="$ROOT/files/etc/v2rayB/schema.sql"
export V2RAYB_STATE_DIR="$TEST_DIR/state"
export V2RAYB_RULE_DIR="$TEST_DIR/rules"
export V2RAYB_SQLITE3="$ROOT/tests/sqlite3-wrapper.py"

sqlite="$ROOT/tests/sqlite3-wrapper.py"
mkdir -p "$V2RAYB_RULE_DIR"
printf '%s\n' '192.168.101.229' > "$V2RAYB_RULE_DIR/proxy_bypass_sources4.txt"
"$sqlite" "$V2RAYB_DB" '
CREATE TABLE policies (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  dns_policy_json TEXT NOT NULL DEFAULT "{}",
  routing_policy_json TEXT NOT NULL DEFAULT "{}",
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE schema_migrations (
  version INTEGER PRIMARY KEY,
  applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE nodes (
  id INTEGER PRIMARY KEY,
  source_id INTEGER,
  name TEXT NOT NULL,
  protocol TEXT NOT NULL,
  server TEXT NOT NULL,
  port INTEGER NOT NULL,
  data_json TEXT NOT NULL DEFAULT "{}",
  enabled INTEGER NOT NULL DEFAULT 1,
  last_latency_ms INTEGER,
  last_checked_at TEXT,
  last_error TEXT,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE profiles (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  engine TEXT NOT NULL,
  policy_id INTEGER,
  engine_options_json TEXT NOT NULL DEFAULT "{}",
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE profile_nodes (
  profile_id INTEGER NOT NULL,
  node_id INTEGER NOT NULL,
  role TEXT NOT NULL DEFAULT "primary",
  priority INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(profile_id, node_id)
);
INSERT INTO schema_migrations(version) VALUES (1);
PRAGMA user_version=1;
'

"$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db

version=$("$sqlite" "$V2RAYB_DB" 'PRAGMA user_version;')
[ "$version" = 13 ]
"$sqlite" "$V2RAYB_DB" 'SELECT value FROM settings WHERE key="direct_dns_upstreams";' | grep -q '223.5.5.5:53'
"$sqlite" "$V2RAYB_DB" 'SELECT value FROM settings WHERE key="bypass_sources4";' | grep -qx '192.168.101.229/32'
"$sqlite" "$V2RAYB_DB" 'SELECT value FROM settings WHERE key="draft_bypass_sources4";' | grep -qx '192.168.101.229/32'
[ "$("$sqlite" "$V2RAYB_DB" 'SELECT COUNT(*) FROM settings WHERE key IN ("force_proxy_domains","draft_force_proxy_domains");')" = 0 ]
columns=$("$sqlite" "$V2RAYB_DB" 'PRAGMA table_info(policies);')
draft_columns=$("$sqlite" "$V2RAYB_DB" 'PRAGMA table_info(draft_policies);')
printf '%s\n' "$columns" | grep -q 'force_proxy_domains'
printf '%s\n' "$draft_columns" | grep -q 'force_proxy_domains'
printf '%s\n' "$columns" | grep -q 'direct_dns'
printf '%s\n' "$columns" | grep -q 'transparent_proxy_ports'
printf '%s\n' "$columns" | grep -q 'transparent_proxy_port'
printf '%s\n' "$columns" | grep -q 'probe_enabled'
printf '%s\n' "$columns" | grep -q 'probe_port'
printf '%s\n' "$columns" | grep -q 'bypass_china'
printf '%s\n' "$columns" | grep -q 'use_v2ray_dns'
printf '%s\n' "$columns" | grep -q 'mosdns_enabled'
printf '%s\n' "$columns" | grep -q 'mosdns_domains'
printf '%s\n' "$columns" | grep -q 'mosdns_match_rules'
printf '%s\n' "$columns" | grep -q 'proxy_router_traffic'
source_columns=$("$sqlite" "$V2RAYB_DB" 'PRAGMA table_info(sources);')
printf '%s\n' "$source_columns" | grep -q 'ipv4_only'
"$sqlite" "$V2RAYB_DB" 'SELECT version FROM schema_migrations ORDER BY version;' | grep -q '^13$'

# Old databases append new policy columns at the end, unlike freshly created
# tables. Draft copies and apply-back must address columns explicitly.
"$sqlite" "$V2RAYB_DB" '
INSERT INTO policies(name,direct_dns,transparent_proxy_ports,bypass_china,use_v2ray_dns,mosdns_enabled,mosdns_domains,mosdns_match_rules)
VALUES("profile-1","223.5.5.5:53","80,443",1,1,1,"example.com","domain:example.com");
INSERT INTO nodes(id,name,protocol,server,port,data_json) VALUES(1,"node-1","vless","example.com",443,"{}");
INSERT INTO profiles(id,name,engine,policy_id) VALUES(1,"profile one","v2ray",1);
INSERT INTO profile_nodes(profile_id,node_id) VALUES(1,1);
'
"$ROOT/files/usr/libexec/v2rayB/v2rayBctl" set-node-enabled 1 1
"$sqlite" "$V2RAYB_DB" 'SELECT bypass_china || "|" || use_v2ray_dns || "|" || mosdns_enabled FROM draft_policies WHERE id=1;' | grep -q '^1|1|1$'
"$ROOT/files/usr/libexec/v2rayB/v2rayBctl" set-setting active_profile 1
"$ROOT/files/usr/libexec/v2rayB/v2rayBctl" apply-draft
"$sqlite" "$V2RAYB_DB" 'SELECT bypass_china || "|" || use_v2ray_dns || "|" || mosdns_enabled FROM policies WHERE id=1;' | grep -q '^1|1|1$'

# Legacy global DNS/port defaults are removed from the database.
"$sqlite" "$V2RAYB_DB" '
INSERT INTO settings(key,value) VALUES("direct_dns","1.1.1.1:53")
ON CONFLICT(key) DO UPDATE SET value=excluded.value;
INSERT INTO settings(key,value) VALUES("transparent_proxy_ports","443")
ON CONFLICT(key) DO UPDATE SET value=excluded.value;
'
"$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db
count=$("$sqlite" "$V2RAYB_DB" '
SELECT COUNT(*) FROM settings
WHERE key IN ("direct_dns","transparent_proxy_ports",
              "draft_direct_dns","draft_transparent_proxy_ports");
')
[ "$count" = 0 ]

# A development v11 database moves the global force-proxy list into the
# active profile policy and removes the obsolete global settings.
legacy_v11="$TEST_DIR/legacy-v11-db"
"$sqlite" "$legacy_v11" < "$V2RAYB_SCHEMA"
"$sqlite" "$legacy_v11" '
ALTER TABLE policies DROP COLUMN force_proxy_domains;
ALTER TABLE draft_policies DROP COLUMN force_proxy_domains;
INSERT INTO settings(key,value) VALUES("active_profile","7")
ON CONFLICT(key) DO UPDATE SET value=excluded.value;
INSERT INTO settings(key,value) VALUES("force_proxy_domains","Services.GoogleApis.CN,example.com")
ON CONFLICT(key) DO UPDATE SET value=excluded.value;
INSERT INTO settings(key,value) VALUES("draft_force_proxy_domains","stale.example.com")
ON CONFLICT(key) DO UPDATE SET value=excluded.value;
INSERT INTO policies(id,name) VALUES(70,"policy seven");
INSERT INTO profiles(id,name,engine,policy_id) VALUES(7,"profile seven","v2ray",70);
INSERT INTO draft_policies(id,name) VALUES(70,"policy seven");
DELETE FROM schema_migrations WHERE version=12;
PRAGMA user_version=11;
'
V2RAYB_DB="$legacy_v11" "$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db
[ "$($sqlite "$legacy_v11" 'PRAGMA user_version;')" = 13 ]
"$sqlite" "$legacy_v11" 'SELECT force_proxy_domains FROM policies WHERE id=70;' | grep -qx 'services.googleapis.cn,example.com'
[ "$("$sqlite" "$legacy_v11" 'SELECT COUNT(*) FROM settings WHERE key IN ("force_proxy_domains","draft_force_proxy_domains");')" = 0 ]
[ "$("$sqlite" "$legacy_v11" 'SELECT COUNT(*) FROM settings WHERE key IN ("force_proxy_domains","draft_force_proxy_domains");')" = 0 ]

# v12 profiles created with the broken default GGC matcher are repaired without
# touching custom rules.
legacy_v12="$TEST_DIR/legacy-v12-db"
"$sqlite" "$legacy_v12" < "$V2RAYB_SCHEMA"
"$sqlite" "$legacy_v12" '
INSERT INTO policies(id,name,mosdns_match_rules) VALUES(80,"broken","regexp:^r\+[0-9]+(---|\.)sn-(2x3|ni5|j5o)[a-z0-9_]{5}\.xn--ngstr-lra8j\.com$");
INSERT INTO policies(id,name,mosdns_match_rules) VALUES(81,"custom","regexp:^custom\.example\.com$");
INSERT INTO draft_policies(id,name,mosdns_match_rules) VALUES(80,"broken","regexp:^r\+[0-9]+(---|\.)sn-(2x3|ni5|j5o)[a-z0-9_]{5}\.xn--ngstr-lra8j\.com$");
DELETE FROM schema_migrations WHERE version=13;
PRAGMA user_version=12;
'
V2RAYB_DB="$legacy_v12" "$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db
[ "$($sqlite "$legacy_v12" 'PRAGMA user_version;')" = 13 ]
good_ggc_rule='regexp:^rr[0-9]+(---|\.)sn-(2x3|ni5|j5o)[a-z0-9_]{5}\.xn--ngstr-lra8j\.com$'
custom_rule='regexp:^custom\.example\.com$'
"$sqlite" "$legacy_v12" 'SELECT mosdns_match_rules FROM policies WHERE id=80;' | grep -Fqx "$good_ggc_rule"
"$sqlite" "$legacy_v12" 'SELECT mosdns_match_rules FROM policies WHERE id=81;' | grep -Fqx "$custom_rule"

# The withdrawn experimental UDP schema is accepted and returned to the
# TCP-only schema version without discarding the existing database.
legacy_v14="$TEST_DIR/legacy-v14-db"
"$sqlite" "$legacy_v14" < "$V2RAYB_SCHEMA"
"$sqlite" "$legacy_v14" '
ALTER TABLE policies ADD COLUMN transparent_proxy_udp_ports TEXT;
ALTER TABLE policies ADD COLUMN transparent_proxy_udp_port INTEGER NOT NULL DEFAULT 12347;
ALTER TABLE draft_policies ADD COLUMN transparent_proxy_udp_ports TEXT;
ALTER TABLE draft_policies ADD COLUMN transparent_proxy_udp_port INTEGER NOT NULL DEFAULT 12347;
INSERT INTO schema_migrations(version) VALUES (14);
PRAGMA user_version=14;
'
V2RAYB_DB="$legacy_v14" "$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db
[ "$($sqlite "$legacy_v14" 'PRAGMA user_version;')" = 13 ]
[ "$($sqlite "$legacy_v14" 'SELECT COUNT(*) FROM schema_migrations WHERE version=14;')" = 0 ]
[ "$($sqlite "$legacy_v14" 'SELECT value FROM settings WHERE key="auto_pass_node_endpoints";')" = 0 ]
[ "$($sqlite "$legacy_v14" 'SELECT value FROM settings WHERE key="draft_auto_pass_node_endpoints";')" = 0 ]
[ "$($sqlite "$legacy_v14" 'SELECT value FROM settings WHERE key="cn_apnic_source_url";')" = "https://ftp.apnic.net/stats/apnic/delegated-apnic-latest" ]
[ "$($sqlite "$legacy_v14" 'SELECT value FROM settings WHERE key="draft_cn_apnic_source_url";')" = "https://ftp.apnic.net/stats/apnic/delegated-apnic-latest" ]

# A partially applied v4 -> v5 migration must be safe to retry.
partial="$TEST_DIR/partial-db"
"$sqlite" "$partial" '
CREATE TABLE policies (id INTEGER PRIMARY KEY, name TEXT, proxy_router_traffic INTEGER NOT NULL DEFAULT 0);
CREATE TABLE profiles (id INTEGER PRIMARY KEY, name TEXT, policy_id INTEGER);
CREATE TABLE draft_policies (id INTEGER PRIMARY KEY, name TEXT);
CREATE TABLE sources (id INTEGER PRIMARY KEY, type TEXT, name TEXT);
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
INSERT INTO settings(key,value) VALUES("draft_pending","1");
PRAGMA user_version=4;
'
V2RAYB_DB="$partial" "$ROOT/files/usr/libexec/v2rayB/v2rayBctl" init-db
[ "$($sqlite "$partial" 'PRAGMA user_version;')" = 13 ]
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(policies);')" | grep -q 'proxy_router_traffic'
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(policies);')" | grep -q 'transparent_proxy_port'
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(policies);')" | grep -q 'probe_enabled'
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(policies);')" | grep -q 'probe_port'
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(draft_policies);')" | grep -q 'proxy_router_traffic'
printf '%s\n' "$($sqlite "$partial" 'PRAGMA table_info(sources);')" | grep -q 'ipv4_only'
echo "migration tests: ok"
