#!/usr/bin/env python3

import json
import sys

if len(sys.argv) != 3:
    raise SystemExit(2)

profile = json.load(sys.stdin)
if not isinstance(profile, dict):
    raise SystemExit(1)

field, expected = sys.argv[1:]
actual = profile.get(field)
if actual is None:
    actual = ""

if str(actual) != expected:
    print(f"{field}: expected {expected!r}, got {actual!r}", file=sys.stderr)
    raise SystemExit(1)
