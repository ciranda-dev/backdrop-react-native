#!/bin/sh
# The bundled pictures, from scratch: rendered by render-backgrounds.swift, then WebP with no
# metadata (cwebp -metadata none) at 1280 x 720, ≤ 150 KB each, and 288 x 180 thumbnails for a
# picker (assets/thumbnails, used by src/index.ts through Metro). Needs swift and cwebp.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
swift scripts/render-backgrounds.swift "$tmp"
mkdir -p assets/backgrounds assets/thumbnails
for name in mist linen lamp dusk; do
  cwebp -quiet -q 82 -metadata none "$tmp/$name.png" -o "assets/backgrounds/$name.webp"
  cwebp -quiet -q 80 -metadata none -resize 288 180 "$tmp/$name.png" -o "assets/thumbnails/$name.webp"
done
rm -rf "$tmp"
ls -l assets/backgrounds assets/thumbnails
