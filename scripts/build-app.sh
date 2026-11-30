#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="LuluBot"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONFIG="${1:-release}"

echo "Building ${APP_NAME} (${CONFIG})..."
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product LuluBotApp
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product lulubot-mcp

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/LuluBotApp"

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/LuluBotApp"
# 注入给各 Agent 的 LuluBot MCP（协作工具与 memory 包装）
cp "${BIN_DIR}/lulubot-mcp" "${APP_BUNDLE}/Contents/MacOS/lulubot-mcp"
cp "${ROOT_DIR}/AppBundle/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${ROOT_DIR}/AppBundle/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
# 本地化资源（让 Finder / Dock / Spotlight / 权限面板在中文系统显示「鹿鹿」、英文系统显示「LuluBot」）
cp -R "${ROOT_DIR}/AppBundle/Localization/zh-Hans.lproj" "${APP_BUNDLE}/Contents/Resources/"
cp -R "${ROOT_DIR}/AppBundle/Localization/en.lproj" "${APP_BUNDLE}/Contents/Resources/"
# App 强调色（Info.plist 的 NSAccentColorName）：系统强调色为「多色」时，焦点环、开关、默认按钮等系统绘制的控件统一用品牌色，
# 否则开启键盘导航后到处是系统蓝色聚焦环。需要 Xcode 的 actool
xcrun actool "${ROOT_DIR}/AppBundle/Assets.xcassets" --compile "${APP_BUNDLE}/Contents/Resources" \
  --platform macosx --minimum-deployment-target 26.0 --output-format human-readable-text \
  --output-partial-info-plist "$(mktemp)" > /dev/null

# 内置 herdr-core：保留 Herdr 官方签名，许可证随包附带
HC_DIR="$("${ROOT_DIR}/scripts/fetch-herdr-core.sh")"
mkdir -p "${APP_BUNDLE}/Contents/Helpers" "${APP_BUNDLE}/Contents/Resources/herdr-core"
cp -R "${HC_DIR}/Herdr Core.app" "${APP_BUNDLE}/Contents/Helpers/"
cp "${HC_DIR}/LICENSE" "${HC_DIR}/THIRD-PARTY-NOTICES" "${APP_BUNDLE}/Contents/Resources/herdr-core/"

# 内置 memory（ai-memory，Apache-2.0）
AM_DIR="$("${ROOT_DIR}/scripts/fetch-ai-memory.sh")"
cp "${AM_DIR}/ai-memory" "${APP_BUNDLE}/Contents/Helpers/ai-memory"
mkdir -p "${APP_BUNDLE}/Contents/Resources/ai-memory"
printf '%s\n' "ai-memory 0.10.0 — Apache License 2.0" "https://github.com/alphaonedev/ai-memory-mcp" > "${APP_BUNDLE}/Contents/Resources/ai-memory/NOTICE"

# 优先使用专用签名钥匙串里的固定签名身份（scripts/create-signing-cert.sh 创建，不弹系统窗口），否则 ad-hoc 签名。
# ad-hoc 签名每次构建 cdhash 都会变化，系统会让辅助功能/屏幕录制授权失效。
# 不使用 --deep，避免覆盖内置 Herdr Core.app 的官方签名。
source "${ROOT_DIR}/scripts/signing-env.sh"
if ! unlock_signing_keychain; then
  echo "未找到固定签名证书，正在创建..."
  "${ROOT_DIR}/scripts/create-signing-cert.sh" || true
fi
if unlock_signing_keychain; then
  SIGN=(codesign --force --keychain "${SIGN_KEYCHAIN}" --sign "${SIGN_IDENTITY}")
else
  SIGN=(codesign --force --sign -)
  echo "WARNING: 使用 ad-hoc 签名，重新构建后需重新授权。运行 scripts/create-signing-cert.sh 可固定签名身份。"
fi
# 附带的可执行文件需先单独签名，再签整个 App
"${SIGN[@]}" --identifier com.maskzh.LuluBot.mcp "${APP_BUNDLE}/Contents/MacOS/lulubot-mcp"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.memory "${APP_BUNDLE}/Contents/Helpers/ai-memory"
"${SIGN[@]}" --identifier com.maskzh.LuluBot "${APP_BUNDLE}"

codesign --verify --deep --strict "${APP_BUNDLE}"
echo "Built bundle: ${APP_BUNDLE}"
echo "Install with: cp -R \"${APP_BUNDLE}\" /Applications/"
