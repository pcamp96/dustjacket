#!/usr/bin/env bash
# Runs the pure taste-engine and shelf-matching tests in the official Swift Linux image, for machines without
# Xcode (the Windows PC). Only files with no Apple-only frameworks are compiled; everything else still needs
# `xcodebuild test` on a Mac. Usage: scripts/test-engine-linux.sh [swift-image-tag]
set -euo pipefail

tag="${1:-6.1}"
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/Sources/Dustjacket" "$work/Tests/DustjacketTests"

app_files=(
  Dustjacket/Intelligence/BookTags.swift
  Dustjacket/Intelligence/TasteModels.swift
  Dustjacket/Intelligence/TasteProfileBuilder.swift
  Dustjacket/Intelligence/TasteScorer.swift
  Dustjacket/Intelligence/VectorMath.swift
  Dustjacket/Intelligence/ShelfMatching.swift
  Dustjacket/Intelligence/ShelfResults.swift
  Dustjacket/Intelligence/ShelfText.swift
  Dustjacket/Intelligence/ShelfTiling.swift
  Dustjacket/Intelligence/AIFallbacks.swift
  Dustjacket/Models/BookFormat.swift
  Dustjacket/Models/HalfStarRating.swift
  Dustjacket/Services/ReviewSlate.swift
  Dustjacket/Services/HardcoverResponseModels.swift
)
test_files=(
  DustjacketTests/TasteEngineTests.swift
  DustjacketTests/ShelfMatchingTests.swift
  DustjacketTests/ShelfFixtures.swift
  DustjacketTests/ShelfTilingTests.swift
)

for file in "${app_files[@]}"; do cp "$repo/$file" "$work/Sources/Dustjacket/"; done
for file in "${test_files[@]}"; do cp "$repo/$file" "$work/Tests/DustjacketTests/"; done

# ReadingStatus lives at the end of UserBook.swift, next to a struct that needs the whole app.
{
  echo "import Foundation"
  sed -n '/^enum ReadingStatus/,$p' "$repo/Dustjacket/Models/UserBook.swift"
} > "$work/Sources/Dustjacket/ReadingStatus.swift"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Dustjacket",
    targets: [
        .target(name: "Dustjacket"),
        .testTarget(name: "DustjacketTests", dependencies: ["Dustjacket"]),
    ]
)
SWIFT

# On Git Bash for Windows, Docker needs a Windows path for the mount, and MSYS must not rewrite /work.
mount="$work"
if command -v cygpath >/dev/null 2>&1; then mount="$(cygpath -w "$work")"; fi
# Build inside the container's own filesystem: Clang's module cache is unreliable on a Windows bind mount.
MSYS_NO_PATHCONV=1 docker run --rm -v "$mount:/src:ro" "swift:$tag" \
  bash -c 'cp -r /src /build && cd /build && swift test' 2>&1
