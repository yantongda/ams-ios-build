#!/usr/bin/env bash
# =============================================================================
# iOS 壳构建脚本（AMSWebShell）
# -----------------------------------------------------------------------------
# 硬约束：iOS 只能由 macOS + Xcode 编译。本脚本在非 macOS 上会明确退出，
#         不会假装成功。跨平台唯一的“编译”路径是 macOS CI 跑器（见 README）。
#
# 用法（macOS）：
#   ./build_ios.sh                # 生成工程并构建模拟器 Debug 包
#   ./build_ios.sh --archive      # 构建真机/归档 Release（需已配置签名 Team）
# 依赖：xcodebuild（Xcode 提供）；可选 xcodegen（brew install xcodegen）
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }

if [ "$(uname -s)" != "Darwin" ]; then
  bold "❌ iOS 编译需要 macOS + Xcode（当前系统：$(uname -s)）"
  echo "   Windows / Linux 上无法安装 Xcode，这是苹果的硬限制。可行路径："
  echo "     1) 在 Mac 上执行本脚本；"
  echo "     2) 用 macOS CI 跑器（如自建 Mac runner / Gitee Go 的 macOS 节点）执行。"
  echo "   两端工程本身已可构建：project.yml + Info.plist + Assets.xcassets 均在仓库内。"
  exit 2
fi

command -v xcodebuild >/dev/null 2>&1 || {
  echo "❌ 未找到 xcodebuild。请安装 Xcode（App Store）后执行：sudo xcode-select -s /Applications/Xcode.app"
  exit 1
}

# 1) 确保 .xcodeproj 存在（优先用 XcodeGen 从 project.yml 生成，避免提交易损的 pbxproj）
if [ ! -d AMSWebShell.xcodeproj ]; then
  if command -v xcodegen >/dev/null 2>&1; then
    bold "▶ 从 project.yml 生成 Xcode 工程（xcodegen generate）"
    xcodegen generate
  else
    echo "❌ 缺少 AMSWebShell.xcodeproj 且未安装 XcodeGen。"
    echo "   macOS 上安装：brew install xcodegen  然后重跑本脚本。"
    echo "   或在 Xcode 中手动新建工程并把 AMSWebShell/ 下的源码与 Info.plist 拖入。"
    exit 1
  fi
fi

# 2) 构建
if [ "${1:-}" = "--archive" ]; then
  bold "▶ xcodebuild archive (Release)"
  xcodebuild -project AMSWebShell.xcodeproj -scheme AMSWebShell \
    -configuration Release -destination 'generic/platform=iOS' \
    -archivePath build/AMSWebShell.xcarchive archive
  bold "✅ 归档完成：build/AMSWebShell.xcarchive"
else
  bold "▶ xcodebuild build (Debug, iOS Simulator, 不签名)"
  xcodebuild -project AMSWebShell.xcodeproj -scheme AMSWebShell \
    -configuration Debug -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' \
    CODE_SIGNING_ALLOWED=NO build | tail -n 40
  bold "✅ iOS 模拟器构建完成"
fi
