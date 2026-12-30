#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p target
swiftc -swift-version 6 -parse-as-library apps/ios/Sources/{DeviceBookStore,Localization}.swift \
  apps/ios/Sources/L10n/*.swift apps/ios/Tests/DeviceBookTests.swift -o target/test-ios-device-book
target/test-ios-device-book
