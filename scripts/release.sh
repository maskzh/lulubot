#!/usr/bin/env bash
# 发布 LuluBot 到 Homebrew tap：固定证书签名打包 → zip → 上传到 tap 仓库的 Release → 更新 cask。
# 版本号取自 AppBundle/Info.plist 的 CFBundleShortVersionString；同一版本只能发布一次（发新版先改 Info.plist）。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 托管安装包与 cask 的公开 tap 仓库
TAP_REPO="maskzh/homebrew-tap"
# cask 名（Homebrew 官方已有 cask「lulu」，故用 lulubot）
CASK_TOKEN="lulubot"
# 打包产物名，需与 build-app.sh 的 APP_NAME 一致
APP_NAME="LuluBot"
# shellcheck source=signing-env.sh
source "${ROOT_DIR}/scripts/signing-env.sh"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${ROOT_DIR}/AppBundle/Info.plist")"
TAG="${CASK_TOKEN}-v${VERSION}"
ZIP_PATH="${ROOT_DIR}/dist/${APP_NAME}.zip"

# 发布必须使用固定签名身份：ad-hoc 签名每版都会变，用户升级后辅助功能 / 屏幕录制授权会失效
if ! unlock_signing_keychain; then
  echo "缺少固定签名证书「${SIGN_IDENTITY}」，先运行 scripts/create-signing-cert.sh" >&2
  exit 1
fi
if gh release view "${TAG}" -R "${TAP_REPO}" >/dev/null 2>&1; then
  echo "${TAG} 已发布过；发新版请先修改 AppBundle/Info.plist 的版本号" >&2
  exit 1
fi

"${ROOT_DIR}/scripts/build-app.sh" release
rm -f "${ZIP_PATH}"
ditto -c -k --keepParent "${ROOT_DIR}/dist/${APP_NAME}.app" "${ZIP_PATH}"
SHA256="$(shasum -a 256 "${ZIP_PATH}" | cut -d' ' -f1)"

gh release create "${TAG}" "${ZIP_PATH}" -R "${TAP_REPO}" \
  --title "${APP_NAME} ${VERSION}" \
  --notes "brew install --cask maskzh/tap/${CASK_TOKEN}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
gh repo clone "${TAP_REPO}" "${WORK_DIR}/tap" -- --quiet --depth 1
cat > "${WORK_DIR}/tap/Casks/${CASK_TOKEN}.rb" <<CASK
cask "${CASK_TOKEN}" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/${TAP_REPO}/releases/download/${CASK_TOKEN}-v#{version}/${APP_NAME}.zip"
  name "${APP_NAME}"
  name "Lulu Bot"
  desc "Menu bar hub that runs coding agents as personal bots"
  homepage "https://github.com/${TAP_REPO}"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "${APP_NAME}.app"

  # Not notarized: drop the quarantine flag so Gatekeeper doesn't block launch.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/${APP_NAME}.app"]
  end

  # The app only hides to the menu bar on a normal quit, so stop its herdr-core and terminate it explicitly.
  # Homebrew skips :signal on upgrade/reinstall unless on_upgrade lists it; without it the old build keeps running.
  uninstall signal:     [["TERM", "com.maskzh.LuluBot"]],
            script:     {
              executable:   "/usr/bin/env",
              args:         [
                "HC_SESSION=lulubot",
                "#{appdir}/${APP_NAME}.app/Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core",
                "server",
                "stop",
              ],
              must_succeed: false,
            },
            on_upgrade: :signal

  zap trash: [
    "~/.local/state/herdr-core/lulubot",
    "~/.lulubot",
    "~/Library/Preferences/com.maskzh.LuluBot.plist",
  ]

  caveats <<~EOS
    LuluBot runs your locally installed coding agents (Claude Code, Codex or Antigravity).
    Install at least one of them before creating bots.
  EOS
end
CASK
if ! grep -q "maskzh/tap/${CASK_TOKEN}" "${WORK_DIR}/tap/README.md"; then
  printf '%s\n' '' '```bash' "brew install --cask maskzh/tap/${CASK_TOKEN}" '```' >> "${WORK_DIR}/tap/README.md"
fi
git -C "${WORK_DIR}/tap" add -A
git -C "${WORK_DIR}/tap" commit --quiet -m "${CASK_TOKEN} ${VERSION}"
git -C "${WORK_DIR}/tap" push --quiet

echo "已发布 ${TAG}：brew install --cask maskzh/tap/${CASK_TOKEN}"
