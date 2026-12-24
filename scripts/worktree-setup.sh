#!/usr/bin/env bash
# 为新建 worktree 准备热研发环境：软链 iOS 静态库，并用 APFS CoW 隔离复用主仓缓存。
# 幂等：在主仓内直接退出，已存在的目录不覆盖。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
# iOS 内置 Tailscale 静态库在仓库内的相对路径（不入库，只软链主仓产物）
FRAMEWORKS_REL="Apps/iOS/Frameworks"

# --cleanup <主仓>：删除 worktree 前仅清理指向主仓的已知软链
if [ "${1:-}" = "--cleanup" ]; then
  [ $# -ge 2 ] || { echo "用法: $0 --cleanup <主仓路径>" >&2; exit 1; }
  MAIN_DIR="$(cd "$2" && pwd -P)"
  link="$ROOT_DIR/$FRAMEWORKS_REL"
  if [ -L "$link" ] && [ "$(readlink "$link")" = "$MAIN_DIR/$FRAMEWORKS_REL" ]; then
    rm -f "$link"
  fi
  exit 0
fi

[ $# -ge 1 ] || { echo "用法: $0 <主仓路径>" >&2; exit 1; }
MAIN_DIR="$(cd "$1" && pwd -P)"
# 主仓自身无需初始化
if [ "$ROOT_DIR" = "$MAIN_DIR" ]; then
  exit 0
fi

# 优先 APFS CoW 克隆（省空间且快），非 APFS 回退普通复制
clone_dir() {
  local src="$1" dst="$2"
  [ -d "$src" ] || return 0
  [ -e "$dst" ] && return 0
  mkdir -p "$(dirname "$dst")"
  if ! cp -cR "$src" "$dst" 2>/dev/null; then
    rm -rf "$dst"
    cp -a "$src" "$dst"
  fi
}

# 1. 软链主仓 Apps/iOS/Frameworks
if [ -d "$MAIN_DIR/$FRAMEWORKS_REL" ] && [ ! -e "$ROOT_DIR/$FRAMEWORKS_REL" ]; then
  # 清理失效软链，避免 ln 报 File exists
  [ -L "$ROOT_DIR/$FRAMEWORKS_REL" ] && rm -f "$ROOT_DIR/$FRAMEWORKS_REL"
  mkdir -p "$(dirname "$ROOT_DIR/$FRAMEWORKS_REL")"
  ln -s "$MAIN_DIR/$FRAMEWORKS_REL" "$ROOT_DIR/$FRAMEWORKS_REL"
fi

# 2. 隔离复用内置工具缓存（体积小，避免跨 worktree 写坏主仓）
clone_dir "$MAIN_DIR/.build/herdr-core" "$ROOT_DIR/.build/herdr-core"
clone_dir "$MAIN_DIR/.build/ai-memory" "$ROOT_DIR/.build/ai-memory"

# 3. 复用 SwiftPM 依赖与编译产物（Package.resolved 一致时才复用）
if [ -f "$MAIN_DIR/Package.resolved" ] && cmp -s "$MAIN_DIR/Package.resolved" "$ROOT_DIR/Package.resolved"; then
  for name in checkouts repositories prebuilts plugins out; do
    clone_dir "$MAIN_DIR/.build/$name" "$ROOT_DIR/.build/$name"
  done
  # 不复制 .lock 与含绝对路径的 manifest.pif，由 SwiftPM 自行生成
  for name in workspace-state.json .buildSystem_debug .buildSystem_release CACHEDIR.TAG; do
    if [ -f "$MAIN_DIR/.build/$name" ] && [ ! -e "$ROOT_DIR/.build/$name" ]; then
      cp "$MAIN_DIR/.build/$name" "$ROOT_DIR/.build/$name"
    fi
  done
  ln -sfn out/Products/Debug "$ROOT_DIR/.build/debug"
  ln -sfn out/Products/Release "$ROOT_DIR/.build/release"
  # checkouts 的 git 远端指向主仓本地仓库，改写到当前 worktree
  if [ -d "$ROOT_DIR/.build/checkouts" ]; then
    find "$ROOT_DIR/.build/checkouts" -maxdepth 3 -path '*/.git/config' -type f 2>/dev/null | while IFS= read -r cfg; do
      sed -i '' "s|$MAIN_DIR/|$ROOT_DIR/|g" "$cfg"
    done
  fi
fi

# 4. 复用 Xcode 包缓存（包目录独立于 worktree，xcodebuild 会按需切换版本）
if [ -d "$MAIN_DIR/Apps/iOS" ] && [ -d "$ROOT_DIR/Apps/iOS" ]; then
  PACKAGES_SRC=""
  for dd in ios-device-dd ios-sim-dd; do
    if [ -d "$MAIN_DIR/.build/$dd/SourcePackages" ]; then
      PACKAGES_SRC="$MAIN_DIR/.build/$dd/SourcePackages"
      break
    fi
  done
  if [ -n "$PACKAGES_SRC" ] && [ ! -e "$ROOT_DIR/.build/ios-packages" ]; then
    clone_dir "$PACKAGES_SRC" "$ROOT_DIR/.build/ios-packages"
    # 本地包路径与 git 远端原先指向主仓，统一改到当前 worktree 的包缓存
    DD_NAME="$(basename "$(dirname "$PACKAGES_SRC")")"
    SRC_PREFIX="$MAIN_DIR/.build/$DD_NAME/SourcePackages"
    sed -i '' "s|$SRC_PREFIX|$ROOT_DIR/.build/ios-packages|g; s|\"$MAIN_DIR\"|\"$ROOT_DIR\"|g" "$ROOT_DIR/.build/ios-packages/workspace-state.json"
    find "$ROOT_DIR/.build/ios-packages/checkouts" -maxdepth 3 -path '*/.git/config' -type f 2>/dev/null | while IFS= read -r cfg; do
      sed -i '' "s|$SRC_PREFIX|$ROOT_DIR/.build/ios-packages|g" "$cfg"
    done
  fi
fi

mkdir -p "$ROOT_DIR/.build"
# 初始化完成标记，供 wt-verify.sh 判断是否需要补做初始化
touch "$ROOT_DIR/.build/.worktree-setup"
