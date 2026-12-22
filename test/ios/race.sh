#!/bin/sh
# Builds ios/BackdropEffect.swift for macOS with the Thread Sanitizer and runs test/ios/main.swift:
# frames on one queue and stats() read on another must not race. Needs Xcode on a Mac.
set -e
cd "$(dirname "$0")/../.."
OUT=$(mktemp -d)
xcrun swiftc -sanitize=thread -o "$OUT/race" ios/BackdropEffect.swift test/ios/main.swift
TSAN_OPTIONS=halt_on_error=1 "$OUT/race"
