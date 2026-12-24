#!/usr/bin/env bash
# worktree 统一验证入口：swift [filter] | go [pkg...] | ios | all
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
# git worktree 列表第一项即主仓路径
MAIN_DIR="$(git -C "$ROOT_DIR" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"

# 首次验证前自动完成幂等初始化（Frameworks 未链接或尚未初始化时）
if [ ! -f "$ROOT_DIR/.build/.worktree-setup" ] || { [ -d "$MAIN_DIR/Apps/iOS/Frameworks" ] && [ ! -L "$ROOT_DIR/Apps/iOS/Frameworks" ]; }; then
  bash "$ROOT_DIR/scripts/worktree-setup.sh" "$MAIN_DIR"
fi

run_swift() {
  # 复用缓存并只使用 Package.resolved 锁定版本，避免联网解析
  if [ $# -gt 0 ]; then
    (cd "$ROOT_DIR" && swift test --skip-update --only-use-versions-from-resolved-file --filter "$1")
  else
    (cd "$ROOT_DIR" && swift test --skip-update --only-use-versions-from-resolved-file)
  fi
}

run_go() {
  if [ $# -gt 0 ]; then
    (cd "$ROOT_DIR/server" && mise exec -- go test -count=1 "$@")
  else
    (cd "$ROOT_DIR/server" && mise exec -- go test -count=1 ./...)
  fi
}

run_ios() {
  local project scheme
  project="$(ls -d "$ROOT_DIR"/Apps/iOS/*.xcodeproj | head -n 1)"
  scheme="$(basename "$project" .xcodeproj)"
  # 支持环境变量覆盖目标、缓存目录与签名配置
  local destination="${IOS_DESTINATION:-generic/platform=iOS}"
  local derived_data="${IOS_DERIVED_DATA:-$ROOT_DIR/.build/ios-device-dd}"
  local packages_dir="${IOS_PACKAGES_DIR:-$ROOT_DIR/.build/ios-packages}"
  local signing_allowed="${IOS_CODE_SIGNING_ALLOWED:-NO}"
  local team="${IOS_DEVELOPMENT_TEAM:-JQHDS4J92H}"
  xcodebuild -project "$project" -scheme "$scheme" -destination "$destination" \
    -derivedDataPath "$derived_data" -clonedSourcePackagesDirPath "$packages_dir" \
    -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile \
    "CODE_SIGNING_ALLOWED=$signing_allowed" "DEVELOPMENT_TEAM=$team" build
}

if [ $# -lt 1 ]; then
  echo "用法: $0 {swift [filter]|go [pkg...]|ios|all}" >&2
  exit 1
fi
cmd="$1"
shift
case "$cmd" in
  swift) run_swift "$@" ;;
  go) run_go "$@" ;;
  ios) run_ios ;;
  all)
    run_swift
    run_go
    run_ios
    ;;
  *)
    echo "用法: $0 {swift [filter]|go [pkg...]|ios|all}" >&2
    exit 1
    ;;
esac
