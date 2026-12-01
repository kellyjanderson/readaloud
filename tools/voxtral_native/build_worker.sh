#!/bin/bash
# Compile pinned Swift code and Metal shaders. There is no model acquisition.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="${1:-$root/.readaloud-tools/voxtral-worker}"
mkdir -p "$dest"
dest="$(cd "$dest" && pwd)"
source_repo="${READALOUD_MLX_AUDIO_SWIFT_SOURCE:-$dest/mlx-audio-swift}"
package="$dest/worker"
source_revision=c7755e2504181a771941bb6f9f26ea79b3cdfce3
if [[ -z "${READALOUD_MLX_AUDIO_SWIFT_SOURCE:-}" ]]; then
  if [[ ! -d "$source_repo/.git" ]]; then
    git init --quiet "$source_repo"
  fi
  if ! git -C "$source_repo" cat-file -e "$source_revision^{commit}" 2>/dev/null; then
    git -C "$source_repo" fetch --quiet --depth 1 https://github.com/Neywa-Labs/mlx-audio-swift.git "$source_revision"
  fi
fi
mkdir -p "$package/Sources/VoxtralNativeWorker"
git -C "$source_repo" archive "$source_revision" LICENSE Sources/MLXAudioCore \
  Sources/MLXAudioTTS/Generation.swift Sources/MLXAudioTTS/Models/VoxtralTTS | tar -xf - -C "$package"
git -C "$package" apply "$root/macos/VoxtralNative/Streaming.patch"
cp -p "$root/macos/VoxtralNative/Package.swift" "$root/macos/QwenNative/Package.resolved" "$package/"
cp -p "$root/macos/VoxtralNative/"{VoxtralFullNativeProfile,Snapshot,FastQuantization,Worker}.swift \
  "$root/macos/NativeSpeech/VerifiedSnapshotFile.swift" "$package/Sources/VoxtralNativeWorker/"
swift build --package-path "$package" --only-use-versions-from-resolved-file --arch arm64 \
  --jobs 4 --configuration release --product VoxtralNativeWorker
release="$package/.build/release"
install -m 0644 "$release/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$release/mlx.metallib"
ruby "$root/tools/fish_native_notices.rb" "$package" VoxtralNativeNotices mlx-audio-swift-LICENSE
printf '%s\n' "$source_revision" > "$release/VoxtralNativeNotices/source-revision.txt"
