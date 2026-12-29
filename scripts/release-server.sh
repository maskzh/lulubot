#!/usr/bin/env bash
# 发布 Go 单二进制 lulubot（server / CLI / MCP 等）到公开的 Homebrew tap：交叉编译多平台 → 打包 → 上传 Release → 更新 Formula。
# 版本号默认与桌面端一致（取自 AppBundle/Info.plist），也可通过参数指定（X.Y.Z）；同一版本只能发布一次。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 托管二进制与 formula 的公开 tap 仓库
TAP_REPO="maskzh/homebrew-tap"
# 安装后的可执行文件名（server/ 下 Go module 的构建产物名）
BIN_NAME="lulubot"
# formula 名（桌面端 cask 已占用 lulubot，避免 Homebrew 同名冲突）
FORMULA_TOKEN="lulubot-server"
if [ -n "${1:-}" ]; then
  VERSION="$1"
elif [ -x /usr/libexec/PlistBuddy ]; then
  VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${ROOT_DIR}/AppBundle/Info.plist")"
else
  VERSION="$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleShortVersionString"])' "${ROOT_DIR}/AppBundle/Info.plist")"
fi
# 发布平台列表（GOOS/GOARCH；macOS 仅 arm64，与桌面端一致）
PLATFORMS=("darwin/arm64" "linux/amd64" "linux/arm64")

if [[ ! "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法：$0 <版本号>（如 0.1.0）" >&2
  exit 1
fi
TAG="${FORMULA_TOKEN}-v${VERSION}"
OUT_DIR="${ROOT_DIR}/dist/release-${FORMULA_TOKEN}/${VERSION}"

if gh release view "${TAG}" -R "${TAP_REPO}" >/dev/null 2>&1; then
  echo "${TAG} 已发布过；发新版请更换版本号" >&2
  exit 1
fi

if command -v mise >/dev/null 2>&1; then
  GO_CMD=(mise exec -- go)
else
  GO_CMD=(go)
fi

rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}"
# 各平台归档的 sha256（macOS 自带 bash 3.2 不支持关联数组，按平台变量保存）
SHA_DARWIN_ARM64=""
SHA_LINUX_AMD64=""
SHA_LINUX_ARM64=""
for platform in "${PLATFORMS[@]}"; do
  goos="${platform%/*}"
  goarch="${platform#*/}"
  work="${OUT_DIR}/${goos}-${goarch}"
  mkdir -p "${work}"
  (
    cd "${ROOT_DIR}/server"
    CGO_ENABLED=0 GOOS="${goos}" GOARCH="${goarch}" "${GO_CMD[@]}" build \
      -trimpath -ldflags "-s -w -X main.version=${VERSION}" \
      -o "${work}/${BIN_NAME}" ./cmd/lulubot
  )
  archive="${BIN_NAME}-${VERSION}-${goos}-${goarch}.tar.gz"
  tar -czf "${OUT_DIR}/${archive}" -C "${work}" "${BIN_NAME}"
  sha="$(shasum -a 256 "${OUT_DIR}/${archive}" | cut -d' ' -f1)"
  case "${platform}" in
    darwin/arm64) SHA_DARWIN_ARM64="${sha}" ;;
    linux/amd64) SHA_LINUX_AMD64="${sha}" ;;
    linux/arm64) SHA_LINUX_ARM64="${sha}" ;;
  esac
done
(cd "${OUT_DIR}" && shasum -a 256 ./*.tar.gz > checksums.txt)

gh release create "${TAG}" "${OUT_DIR}"/*.tar.gz "${OUT_DIR}/checksums.txt" -R "${TAP_REPO}" \
  --title "LuluBot Server ${VERSION}" \
  --notes "brew install ${TAP_REPO%%/*}/tap/${FORMULA_TOKEN}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
gh repo clone "${TAP_REPO}" "${WORK_DIR}/tap" -- --quiet --depth 1
mkdir -p "${WORK_DIR}/tap/Formula"
cat > "${WORK_DIR}/tap/Formula/${FORMULA_TOKEN}.rb" <<FORMULA
class LulubotServer < Formula
  desc "Headless backend, CLI and MCP for Lulu Bot"
  homepage "https://github.com/${TAP_REPO}"
  version "${VERSION}"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/${TAP_REPO}/releases/download/${TAG}/lulubot-#{version}-darwin-arm64.tar.gz"
      sha256 "${SHA_DARWIN_ARM64}"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/${TAP_REPO}/releases/download/${TAG}/lulubot-#{version}-linux-amd64.tar.gz"
      sha256 "${SHA_LINUX_AMD64}"
    end
    on_arm do
      url "https://github.com/${TAP_REPO}/releases/download/${TAG}/lulubot-#{version}-linux-arm64.tar.gz"
      sha256 "${SHA_LINUX_ARM64}"
    end
  end

  def install
    bin.install "${BIN_NAME}"
  end

  test do
    assert_match "lulubot #{version}", shell_output("#{bin}/lulubot --version")
  end

  def caveats
    <<~EOS
      在 macOS 上直接运行 lulubot server 会占用 ~/.lulubot/run/server.sock，与 LuluBot.app 内置服务冲突；
      只用 CLI 子命令（status / tasks / send）或先退出 LuluBot 再启动独立 server。
    EOS
  end
end
FORMULA
if ! grep -q "${FORMULA_TOKEN}" "${WORK_DIR}/tap/README.md"; then
  printf '%s\n' '' '```bash' "brew install ${TAP_REPO%%/*}/tap/${FORMULA_TOKEN}" '```' >> "${WORK_DIR}/tap/README.md"
fi
git -C "${WORK_DIR}/tap" add -A
git -C "${WORK_DIR}/tap" commit --quiet -m "${FORMULA_TOKEN} ${VERSION}"
git -C "${WORK_DIR}/tap" pull --rebase --quiet
git -C "${WORK_DIR}/tap" push --quiet

echo "已发布 ${TAG}：brew install ${TAP_REPO%%/*}/tap/${FORMULA_TOKEN}"
