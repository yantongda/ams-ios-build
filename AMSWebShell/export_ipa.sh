#!/usr/bin/env bash
# =============================================================================
# AMS OA iOS 壳 —— 一键归档并导出 IPA
# -----------------------------------------------------------------------------
# 只能在 macOS + Xcode 运行（苹果硬限制）。在 Windows/Linux 上会明确退出。
#
# 用法（Mac）：
#   ./export_ipa.sh                       # Ad-Hoc 导出（需已配置签名 Team/Bundle ID）
#   ./export_ipa.sh --development         # Development 导出（需注册设备 UDID）
#   ./export_ipa.sh --app-store           # App Store 导出（提交审核用）
#
# 产物：build/ipa/AMS-OA-<version>.ipa
# 前置：brew install xcodegen；Xcode → Preferences → Accounts 登录 Apple Developer
#      并下载 Distribution 证书；Bundle ID cn.tianbaoleyuan.ams.webshell 已在
#      Apple Developer 注册（Ad-Hoc/App Store 需对应 App ID + Provisioning Profile）。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
red()  { printf '\033[31m%s\033[0m\n' "$*"; }

if [ "$(uname -s)" != "Darwin" ]; then
  red "❌ iOS IPA 只能在 macOS + Xcode 编译（当前：$(uname -s)）。"
  echo "   Windows 上的替代：PWA（Safari 添加到主屏幕），见 tools/build/ios_install_guide.html。"
  exit 2
fi
command -v xcodebuild >/dev/null 2>&1 || { red "❌ 未找到 xcodebuild，请安装 Xcode 并 sudo xcode-select -s /Applications/Xcode.app"; exit 1; }

MODE="ad-hoc"
[ "${1:-}" = "--development" ] && MODE="development"
[ "${1:-}" = "--app-store" ] && MODE="app-store"

# 1) 生成工程
if [ ! -d AMSWebShell.xcodeproj ]; then
  command -v xcodegen >/dev/null 2>&1 || { red "❌ 缺少 xcodegen：brew install xcodegen"; exit 1; }
  bold "▶ xcodegen generate"
  xcodegen generate
fi

# 2) 归档（Release / 真机）
bold "▶ xcodebuild archive (Release, $MODE)"
xcodebuild -project AMSWebShell.xcodeproj -scheme AMSWebShell \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath build/AMSWebShell.xcarchive \
  CODE_SIGN_STYLE=Automatic \
  archive

# 3) 导出 IPA（用 xcodebuild -exportArchive + ExportOptions.plist）
mkdir -p build/ipa
cat > build/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>${MODE}</string>
  <key>teamID</key><string>${TEAM_ID:-}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>stripSwiftSymbols</key><true/>
  <key>uploadSymbols</key><false/>
</dict>
</plist>
EOF

bold "▶ xcodebuild -exportArchive ($MODE)"
xcodebuild -exportArchive \
  -archivePath build/AMSWebShell.xcarchive \
  -exportPath build/ipa \
  -exportOptionsPlist build/ExportOptions.plist

IPA=$(find build/ipa -name '*.ipa' | head -1)
[ -z "$IPA" ] && { red "❌ 未生成 IPA，请检查签名配置（TEAM_ID/Bundle ID/Provisioning Profile）"; exit 1; }
bold "✅ IPA 已生成：$IPA ($(du -h "$IPA" | cut -f1))"
echo "   分发：Ad-Hoc 需注册设备 UDID；TestFlight 用 --app-store 上传到 App Store Connect。"
