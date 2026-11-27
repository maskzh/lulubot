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

# 内置 herdr-core：保留 Herdr 官方签名，许可证随包附带
HC_DIR="$("${ROOT_DIR}/scripts/fetch-herdr-core.sh")"
mkdir -p "${APP_BUNDLE}/Contents/Helpers" "${APP_BUNDLE}/Contents/Resources/herdr-core"
cp -R "${HC_DIR}/Herdr Core.app" "${APP_BUNDLE}/Contents/Helpers/"
cp "${HC_DIR}/LICENSE" "${HC_DIR}/THIRD-PARTY-NOTICES" "${APP_BUNDLE}/Contents/Resources/herdr-core/"

# 优先使用固定签名身份（scripts/create-signing-cert.sh 创建），否则 ad-hoc 签名。
# ad-hoc 签名每次构建 cdhash 都会变化，系统会让辅助功能/屏幕录制授权失效。
# 不使用 --deep，避免覆盖内置 Herdr Core.app 的官方签名。
SIGN_IDENTITY="${BOTDOCK_SIGN_IDENTITY:-BotDock Local Signing}"
if ! security find-certificate -c "${SIGN_IDENTITY}" >/dev/null 2>&1 && [ -t 0 ]; then
  echo "未找到固定签名证书，正在创建（会弹出一次钥匙串密码确认）..."
  "${ROOT_DIR}/scripts/create-signing-cert.sh" || true
fi
if security find-certificate -c "${SIGN_IDENTITY}" >/dev/null 2>&1; then
  codesign --force --sign "${SIGN_IDENTITY}" --identifier com.maskzh.BotDock "${APP_BUNDLE}"
  echo "Signed with: ${SIGN_IDENTITY}"
else
  codesign --force --sign - --identifier com.maskzh.BotDock "${APP_BUNDLE}"
  echo "WARNING: 使用 ad-hoc 签名，重新构建后需重新授权。运行 scripts/create-signing-cert.sh 可固定签名身份。"
fi

codesign --verify --deep --strict "${APP_BUNDLE}"
echo "Built bundle: ${APP_BUNDLE}"
echo "Install with: cp -R \"${APP_BUNDLE}\" /Applications/"
