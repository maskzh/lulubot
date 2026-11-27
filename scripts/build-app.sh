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

# 使用 ad-hoc 签名以固定 Bundle Identity，避免 macOS 辅助功能/屏幕录制权限失效
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "Built bundle: ${APP_BUNDLE}"
echo "Install with: cp -R \"${APP_BUNDLE}\" /Applications/"
