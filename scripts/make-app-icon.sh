#!/usr/bin/env bash
# 由 AppBundle/AppIcon.svg 生成 AppBundle/AppIcon.icns（需要 rsvg-convert：brew install librsvg）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SVG="${ROOT_DIR}/AppBundle/AppIcon.svg"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "${ICONSET}"

for size in 16 32 128 256 512; do
  rsvg-convert -w "${size}" -h "${size}" "${SVG}" -o "${ICONSET}/icon_${size}x${size}.png"
  rsvg-convert -w $((size * 2)) -h $((size * 2)) "${SVG}" -o "${ICONSET}/icon_${size}x${size}@2x.png"
done

iconutil -c icns "${ICONSET}" -o "${ROOT_DIR}/AppBundle/AppIcon.icns"
echo "已生成 AppBundle/AppIcon.icns"
