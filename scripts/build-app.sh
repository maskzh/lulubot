#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="LuluBot"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONFIG="${1:-release}"

echo "Building ${APP_NAME} (${CONFIG})..."
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product LuluBot
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product lulubot-mcp
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product lulubot-server
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product lulubot-cli
swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --product lulubot-menubar

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/LuluBot"

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/LuluBot"
# 注入给各 Agent 的 LuluBot MCP（协作工具与 memory 包装）
cp "${BIN_DIR}/lulubot-mcp" "${APP_BUNDLE}/Contents/MacOS/lulubot-mcp"
# 常驻后台的业务服务（由 App 拉起，App 退出后继续运行）
cp "${BIN_DIR}/lulubot-server" "${APP_BUNDLE}/Contents/MacOS/lulubot-server"
cp "${ROOT_DIR}/AppBundle/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${ROOT_DIR}/AppBundle/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
# 本地化资源（Finder / Dock / Spotlight / 权限面板的显示名统一为「Lulu Bot」，权限说明按系统语言显示）
cp -R "${ROOT_DIR}/AppBundle/Localization/zh-Hans.lproj" "${APP_BUNDLE}/Contents/Resources/"
cp -R "${ROOT_DIR}/AppBundle/Localization/en.lproj" "${APP_BUNDLE}/Contents/Resources/"
# 依赖包的资源包（如 MarkdownView 的本地化与图标），运行时由 Bundle.module 在 Contents/Resources 下查找
for bundle in MarkdownView_MarkdownView Litext_Litext SwiftMath_SwiftMath; do
  cp -R "${BIN_DIR}/${bundle}.bundle" "${APP_BUNDLE}/Contents/Resources/"
done
# App 强调色（Info.plist 的 NSAccentColorName）：系统强调色为「多色」时，焦点环、开关、默认按钮等系统绘制的控件统一用品牌色，
# 否则开启键盘导航后到处是系统蓝色聚焦环。需要 Xcode 的 actool。
# 同时编译 AppIcon.icon（Info.plist 的 CFBundleIconName）：暗色模式下系统换成黑底图标；上面的 AppIcon.icns 留给旧系统
xcrun actool "${ROOT_DIR}/AppBundle/Assets.xcassets" "${ROOT_DIR}/AppBundle/AppIcon.icon" --compile "${APP_BUNDLE}/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 --output-format human-readable-text \
  --output-partial-info-plist "$(mktemp)" > /dev/null

# 内置 herdr-core：保留 Herdr 官方签名，许可证随包附带
HC_DIR="$("${ROOT_DIR}/scripts/fetch-herdr-core.sh")"
mkdir -p "${APP_BUNDLE}/Contents/Helpers" "${APP_BUNDLE}/Contents/Resources/herdr-core"
cp -R "${HC_DIR}/Herdr Core.app" "${APP_BUNDLE}/Contents/Helpers/"
# 命令行客户端（Contents/MacOS 里有 LuluBot，大小写不敏感的文件系统上不能再放 lulubot）
cp "${BIN_DIR}/lulubot-cli" "${APP_BUNDLE}/Contents/Helpers/lulubot"
cp "${HC_DIR}/LICENSE" "${HC_DIR}/THIRD-PARTY-NOTICES" "${APP_BUNDLE}/Contents/Resources/herdr-core/"

# 内置独立菜单栏 Helper（纯 LSUIElement / .accessory，确保全屏 Space 下菜单栏 100% 稳定展开）
MENUBAR_APP="${APP_BUNDLE}/Contents/Helpers/LuluBotMenuBar.app"
mkdir -p "${MENUBAR_APP}/Contents/MacOS" "${MENUBAR_APP}/Contents/Resources"
cp "${BIN_DIR}/lulubot-menubar" "${MENUBAR_APP}/Contents/MacOS/lulubot-menubar"
# 沿用主 App 图标，活动监视器等处不再显示空白图标
cp "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/Assets.car" "${MENUBAR_APP}/Contents/Resources/"
cat > "${MENUBAR_APP}/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>lulubot-menubar</string>
	<key>CFBundleIdentifier</key>
	<string>com.maskzh.LuluBot.menubar</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIconName</key>
	<string>AppIcon</string>
	<key>CFBundleName</key>
	<string>LuluBot MenuBar</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

# 内置 memory（ai-memory，Apache-2.0）
AM_DIR="$("${ROOT_DIR}/scripts/fetch-ai-memory.sh")"
cp "${AM_DIR}/ai-memory" "${APP_BUNDLE}/Contents/Helpers/ai-memory"
mkdir -p "${APP_BUNDLE}/Contents/Resources/ai-memory"
printf '%s\n' "ai-memory 0.10.0 — Apache License 2.0" "https://github.com/alphaonedev/ai-memory-mcp" > "${APP_BUNDLE}/Contents/Resources/ai-memory/NOTICE"

# 独立 Tailscale 节点的辅助进程（Go，见 docs/tailnet.md），-s -w 去掉符号与调试信息
(cd "${ROOT_DIR}/Tools/tailnet" && mise exec -- go build -trimpath -ldflags "-s -w" -o "${APP_BUNDLE}/Contents/Helpers/lulubot-tailnet" .)

# release 包去掉本地符号表，体积约减半
if [[ "${CONFIG}" == "release" ]]; then
  strip -x "${APP_BUNDLE}/Contents/MacOS/LuluBot" "${APP_BUNDLE}/Contents/MacOS/lulubot-mcp" \
    "${APP_BUNDLE}/Contents/MacOS/lulubot-server" "${APP_BUNDLE}/Contents/Helpers/lulubot" \
    "${MENUBAR_APP}/Contents/MacOS/lulubot-menubar"
fi

# 签名身份优先用带团队 ID 的 Apple Development 证书（登录钥匙串），找不到时回退专用钥匙串里的自签证书，
# 都没有才 ad-hoc 签名。ad-hoc 签名每次构建 cdhash 都会变化，系统会让辅助功能/屏幕录制授权失效。
# 不使用 --deep，避免覆盖内置 Herdr Core.app 的官方签名。
source "${ROOT_DIR}/scripts/signing-env.sh"
resolve_signing_identity
if [ -n "${SIGN_CODESIGN_KEYCHAIN}" ]; then
  if ! unlock_signing_keychain; then
    echo "未找到固定签名证书，正在创建..."
    "${ROOT_DIR}/scripts/create-signing-cert.sh" || true
  fi
  if unlock_signing_keychain; then
    SIGN=(codesign --force --keychain "${SIGN_CODESIGN_KEYCHAIN}" --sign "${SIGN_CODESIGN_IDENTITY}")
  else
    SIGN=(codesign --force --sign -)
    echo "WARNING: 使用 ad-hoc 签名，重新构建后需重新授权。运行 scripts/create-signing-cert.sh 可固定签名身份。"
  fi
else
  # Apple Development 证书在登录钥匙串里，不传 --keychain
  SIGN=(codesign --force --sign "${SIGN_CODESIGN_IDENTITY}")
fi
# 附带的可执行文件需先单独签名，再签整个 App
"${SIGN[@]}" --identifier com.maskzh.LuluBot.mcp "${APP_BUNDLE}/Contents/MacOS/lulubot-mcp"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.server "${APP_BUNDLE}/Contents/MacOS/lulubot-server"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.cli "${APP_BUNDLE}/Contents/Helpers/lulubot"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.menubar "${MENUBAR_APP}"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.tailnet "${APP_BUNDLE}/Contents/Helpers/lulubot-tailnet"
"${SIGN[@]}" --identifier com.maskzh.LuluBot.memory "${APP_BUNDLE}/Contents/Helpers/ai-memory"
"${SIGN[@]}" --identifier com.maskzh.LuluBot "${APP_BUNDLE}"

codesign --verify --deep --strict "${APP_BUNDLE}"
# 打印实际使用的身份，并核对 TeamIdentifier（Apple Development 必须带团队 ID）
SIGN_INFO="$(codesign -dvv "${APP_BUNDLE}/Contents/MacOS/lulubot-server" 2>&1)"
SIGN_AUTHORITY="$(printf '%s\n' "${SIGN_INFO}" | sed -n 's/^Authority=//p' | head -1)"
SIGN_TEAM="$(printf '%s\n' "${SIGN_INFO}" | sed -n 's/^TeamIdentifier=//p' | head -1)"
echo "签名身份：$(signing_identity_display_name)"
echo "签名信息：Authority=${SIGN_AUTHORITY:-未知}，TeamIdentifier=${SIGN_TEAM:-not set}"
if [ "${SIGN_USES_APPLE_DEVELOPMENT}" = "1" ] && [ "${SIGN_TEAM}" != "${SIGN_TEAM_ID}" ]; then
  echo "签名身份异常：TeamIdentifier=${SIGN_TEAM:-not set}（期望 ${SIGN_TEAM_ID}）" >&2
  exit 1
fi
echo "Built bundle: ${APP_BUNDLE}"
echo "Install with: cp -R \"${APP_BUNDLE}\" /Applications/"
