#!/bin/bash
# Compiles the copy/move logic with its checks and runs them. No Xcode target needed.
set -euo pipefail
cd "$(dirname "$0")/.."

BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

xcrun swiftc -swift-version 5 -default-isolation MainActor -o "$BUILD/tests" \
    BetterFinder/Extensions/URL+Extensions.swift \
    BetterFinder/Services/FileIdentity.swift \
    BetterFinder/Services/TransferPlanner.swift \
    BetterFinder/Services/FileOperationService.swift \
    Tests/*.swift
"$BUILD/tests"
