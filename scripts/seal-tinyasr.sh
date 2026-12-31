#!/usr/bin/env bash
# seal-tinyasr.sh <in.a> <out.a>: keeps only the tinyasr_* functions visible. Evoo also links another Rust library
# (FluidAudio's text processing), and two copies of Rust's runtime clash: "duplicate symbol _rust_eh_personality".
set -euo pipefail
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ld -r -arch arm64 -platform_version macos 14.0 14.0 -all_load -exported_symbol '_tinyasr_*' -o "$TMP/tinyasr.o" "$1"
strip -S -x "$TMP/tinyasr.o"
libtool -static -o "$TMP/out.a" "$TMP/tinyasr.o"
mv "$TMP/out.a" "$2"
