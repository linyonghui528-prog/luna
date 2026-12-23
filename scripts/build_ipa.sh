#!/usr/bin/env bash
#
# 在 macOS 上把 LunaMotion 打成可安装的 IPA。
#
# 用法：
#   DEVELOPMENT_TEAM=你的TeamID ./scripts/build_ipa.sh                 # 开发签名，装自己/团队设备
#   DEVELOPMENT_TEAM=你的TeamID METHOD=ad-hoc ./scripts/build_ipa.sh   # Ad Hoc，需先在后台登记 UDID
#
# 产物：build/LunaMotion.ipa
# Team ID 在 developer.apple.com → Membership 里看，10 位。

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

METHOD="${METHOD:-development}"
SCHEME="LunaMotion"
BUILD_DIR="$ROOT/build"
ARCHIVE="$BUILD_DIR/LunaMotion.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"

if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
  echo "缺少 DEVELOPMENT_TEAM。" >&2
  echo "用法：DEVELOPMENT_TEAM=ABCDE12345 ./scripts/build_ipa.sh" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "需要 xcodegen：brew install xcodegen" >&2
  exit 1
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "没找到 xcodebuild，请先装 Xcode 并执行 sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
fi

echo "==> 生成工程"
xcodegen generate

echo "==> 写 ExportOptions（method=$METHOD）"
mkdir -p "$BUILD_DIR"
cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>${METHOD}</string>
    <key>teamID</key>
    <string>${DEVELOPMENT_TEAM}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>stripSwiftSymbols</key>
    <true/>
    <key>compileBitcode</key>
    <false/>
    <key>destination</key>
    <string>export</string>
</dict>
</plist>
PLIST

echo "==> archive"
xcodebuild \
  -project LunaMotion.xcodeproj \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  CODE_SIGN_STYLE=Automatic \
  archive

echo "==> export ipa"
rm -rf "$EXPORT_DIR"
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist"

IPA="$(find "$EXPORT_DIR" -name '*.ipa' | head -n 1)"
if [[ -z "$IPA" ]]; then
  echo "导出目录里没有 ipa，检查签名证书和 provisioning profile。" >&2
  exit 1
fi

cp "$IPA" "$BUILD_DIR/LunaMotion.ipa"
echo "完成：$BUILD_DIR/LunaMotion.ipa"
echo "安装：Xcode → Window → Devices and Simulators 拖进去；或 Apple Configurator 2。"
