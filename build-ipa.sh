#!/usr/bin/env bash
# 生成未签名 IPA（macOS 或 GitHub Actions macos-14 上运行）
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

APP="CarPlayBridge"
OUT="$ROOT/build"
ARCHIVE="$OUT/$APP.xcarchive"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "错误：xcodebuild 只在 macOS 可用（当前 $(uname -s)）" >&2
  exit 1
fi
command -v xcodegen >/dev/null 2>&1 || { echo "缺少 xcodegen：brew install xcodegen" >&2; exit 1; }

echo "==> generate xcodeproj"
rm -rf "$APP.xcodeproj"
xcodegen generate --spec "$ROOT/project.yml" --project "$ROOT"

mkdir -p "$OUT"
echo "==> archive (unsigned)"
xcodebuild -project "$ROOT/$APP.xcodeproj" -scheme "$APP" -configuration Release \
  -sdk iphoneos -derivedDataPath "$OUT/DerivedData" -archivePath "$ARCHIVE" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  MARKETING_VERSION="${VERSION:-1.0.0}" CURRENT_PROJECT_VERSION="${BUILD:-1}" \
  archive

APP_PATH="$ARCHIVE/Products/Applications/$APP.app"
[[ -d "$APP_PATH" ]] || { echo "未产出 .app: $APP_PATH" >&2; exit 1; }

echo "==> package Payload"
rm -rf "$OUT/Payload" "$OUT/$APP-unsigned.ipa"
mkdir -p "$OUT/Payload"
cp -R "$APP_PATH" "$OUT/Payload/"
( cd "$OUT" && zip -qry "$APP-unsigned.ipa" Payload )

ls -lh "$OUT/$APP-unsigned.ipa"
echo "==> 校验"
unzip -l "$OUT/$APP-unsigned.ipa" | head -20
