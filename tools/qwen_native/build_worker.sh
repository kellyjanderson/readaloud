#!/bin/bash
# Compile the pinned Swift inference code and Metal shaders. No model acquisition.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="${1:-$root/.readaloud-tools/qwen-worker}"
mkdir -p "$dest"
dest="$(cd "$dest" && pwd)"
source_repo="$dest/mlx-audio-swift"
package="$dest/worker"
source_revision=c7755e2504181a771941bb6f9f26ea79b3cdfce3
if [[ ! -d "$source_repo/.git" ]]; then
  git init --quiet "$source_repo"
  git -C "$source_repo" fetch --quiet --depth 1 https://github.com/Neywa-Labs/mlx-audio-swift.git "$source_revision"
  git -C "$source_repo" checkout --quiet --detach FETCH_HEAD
fi
test "$(git -C "$source_repo" rev-parse HEAD)" = "$source_revision"
mkdir -p "$package/Sources/QwenNativeWorker"
git -C "$source_repo" archive "$source_revision" LICENSE Sources/MLXAudioCore Sources/MLXAudioCodecs \
  Sources/MLXAudioTTS/Generation.swift Sources/MLXAudioTTS/Models/Qwen3TTS | tar -xf - -C "$package"
cp -p "$root/macos/QwenNative/Package.swift" "$root/macos/QwenNative/Package.resolved" "$package/"
cp -p "$root/macos/QwenNative/"{Profile,Snapshot,Worker}.swift "$package/Sources/QwenNativeWorker/"
cp -p "$root/macos/QwenNative/Streaming.swift" \
  "$package/Sources/MLXAudioTTS/Models/Qwen3TTS/ReadAloudStreaming.swift"
swift build --package-path "$package" --only-use-versions-from-resolved-file --arch arm64 \
  --jobs 4 --configuration release --product QwenNativeWorker
release="$package/.build/release"
install -m 0644 "$release/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$release/mlx.metallib"
ruby "$root/tools/fish_native_notices.rb" "$package" QwenNativeNotices mlx-audio-swift-LICENSE
printf '%s\n' "$source_revision" > "$release/QwenNativeNotices/source-revision.txt"
