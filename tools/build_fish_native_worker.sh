#!/bin/bash
# Build the pinned inference libraries and Metal kernels. No model is acquired.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="${1:-$root/.readaloud-tools/fish-worker}"
source_repo="$dest/speech"
package="$dest/worker"
revision=8effd8f8cbcb6aa1b9355cc6120c2290f05eafd7
mkdir -p "$package/Sources/FishNativeWorker"
if [[ ! -d "$source_repo/.git" ]]; then
  git clone --depth 1 --branch v0.0.30 --filter=blob:none --no-checkout \
    https://github.com/soniqo/speech-swift.git "$source_repo"
fi
test "$(git -C "$source_repo" rev-parse HEAD)" = "$revision"
git -C "$source_repo" archive "$revision" Sources/AudioCommon Sources/FishAudioTTS \
  Sources/MLXCommon Sources/SpeechRuntime scripts/build_mlx_metallib.sh LICENSE | tar -xf - -C "$package"
cp -p "$root/macos/FishNativeWorker/Package.swift" "$root/macos/FishNativeWorker/Package.resolved" "$package/"
cp -p "$root/macos/FishNativeWorker/Worker.swift" "$package/Sources/FishNativeWorker/"
swift build --package-path "$package" --only-use-versions-from-resolved-file --arch arm64 \
  --jobs 4 --configuration release --product FishNativeWorker
BUILD_DIR="$package/.build" bash "$package/scripts/build_mlx_metallib.sh" release
ruby "$root/tools/fish_native_notices.rb" "$package"
