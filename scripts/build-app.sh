#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="BotDock"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONFIG="${1:-release}"

echo "Building ${APP_NAME} (${CONFIG})..."
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product BotDockApp

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/BotDockApp"

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/BotDockApp"
cp "${ROOT_DIR}/AppBundle/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

# 优先使用固定签名身份（scripts/create-signing-cert.sh 创建），否则 ad-hoc 签名。
# ad-hoc 签名每次构建 cdhash 都会变化，系统会让辅助功能/屏幕录制授权失效。
SIGN_IDENTITY="${BOTDOCK_SIGN_IDENTITY:-BotDock Local Signing}"
if security find-certificate -c "${SIGN_IDENTITY}" >/dev/null 2>&1; then
  codesign --force --deep --sign "${SIGN_IDENTITY}" --identifier com.maskzh.BotDock "${APP_BUNDLE}"
  echo "Signed with: ${SIGN_IDENTITY}"
else
  codesign --force --deep --sign - "${APP_BUNDLE}"
  echo "WARNING: 使用 ad-hoc 签名，重新构建后需重新授权。运行 scripts/create-signing-cert.sh 可固定签名身份。"
fi

echo "Built bundle: ${APP_BUNDLE}"
echo "Install with: cp -R \"${APP_BUNDLE}\" /Applications/"
