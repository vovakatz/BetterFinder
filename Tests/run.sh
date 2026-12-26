#!/bin/bash
# Compiles the logic that works without the UI with its checks and runs them. No Xcode target needed.
set -euo pipefail
cd "$(dirname "$0")/.."

BUILD=$(mktemp -d)
# The app's settings classes make a preferences file named after the binary.
NAME=betterfinder-tests
trap 'rm -rf "$BUILD"; defaults delete $NAME >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$NAME.plist"' EXIT

# The terminal files need the SwiftTerm package.
SOURCES=$(ls BetterFinder/{Extensions,Models,Services}/*.swift | grep -v -e TerminalSession -e TerminalTheme)

xcrun swiftc -j "$(sysctl -n hw.ncpu)" -swift-version 5 -default-isolation MainActor -o "$BUILD/$NAME" \
    $SOURCES \
    BetterFinder/ViewModels/FileListViewModel.swift \
    BetterFinder/ViewModels/SidebarViewModel.swift \
    Tests/*.swift
"$BUILD/$NAME"
