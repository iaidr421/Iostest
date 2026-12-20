#!/usr/bin/env bash
# macOS 上的一条命令校验脚本：编译模拟器目标 + 跑协议层单测。
# 用法： ./Scripts/build.sh
set -euo pipefail

cd "$(dirname "$0")/.."

echo "==> 1/2 xcodebuild（iOS Simulator，Debug）"
xcodebuild \
  -project JwhApp.xcodeproj \
  -scheme JwhApp \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  build

echo "==> 2/2 swift test（Emm2Core 协议层单测）"
swift test

echo "全部完成：若两项都通过，这条输出就是「能编译」的证据。"
