#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -f "$temp/server.o" "$temp/check"; rmdir "$temp"' EXIT
cc -pthread -c BLUR/Server.c -o "$temp/server.o"
swiftc -swift-version 6 -import-objc-header BLUR/Server.h BLUR/Library.swift BLUR/Listener.swift Tests/Online.swift Tests/Search.swift "$temp/server.o" -o "$temp/check"
"$temp/check"
if [[ "$(uname -s)" == Darwin ]]; then bash Tests/download.sh; fi
