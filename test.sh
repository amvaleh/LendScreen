#!/bin/bash
# Tests pairing, rejection, encryption keys and streaming on one Mac with a generated picture.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -parse-as-library -suppress-warnings -D TESTING -import-objc-header Sources/VirtualDisplay.h \
  Sources/*.swift Tests/Harness.swift -o build/test
T=$(mktemp -d); X=build/test; SP=
trap '[ -z "$SP" ] || kill $SP 2>/dev/null || true; rm -rf "$T"' EXIT
export LENDSCREEN_HOME="$T/a"
$X math
echo "-- pairing"
$X pair-share & a=$!; sleep 0.5; $X pair-show; wait $a
cmp "$T/a/share.json" "$T/a/show.json" >/dev/null 2>&1 || python3 - "$T/a" <<'P'
import json,sys
a,b=(json.load(open(f"{sys.argv[1]}/{r}.json")) for r in("share","show")); assert a["key"]==b["key"] and a["id"]==b["id"]
P
[ "$(stat -f %Lp "$T/a/share.json")" = 600 ]; echo "keys match, file is private"
echo "-- a rejected code must not pair"
export LENDSCREEN_HOME="$T/b"
$X pair-share > "$T/rs" & a=$!; sleep 0.5
if REJECT=1 $X pair-show; then exit 1; fi
if wait $a; then exit 1; fi
[ ! -e "$T/b/share.json" ] && [ ! -e "$T/b/show.json" ]; echo "not paired"
echo "-- streaming"
export LENDSCREEN_HOME="$T/a"
$X share & SP=$!; sleep 0.5
$X show 1920 1080 1
$X show 2560 1440 2
echo "-- wrong key must get nothing"
mkdir "$T/c"; python3 - "$T" <<'P'
import json,sys,base64,os
p=json.load(open(sys.argv[1]+"/a/show.json")); p["key"]=base64.b64encode(os.urandom(32)).decode(); json.dump(p,open(sys.argv[1]+"/c/show.json","w"))
P
if LENDSCREEN_HOME="$T/c" $X show 1920 1080 1; then exit 1; fi
echo "ALL PASSED"
