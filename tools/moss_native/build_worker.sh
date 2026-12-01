#!/bin/bash
# Compile the pinned Swift worker and its Metal library. Model loading is local-only.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="${1:-$root/.readaloud-tools/moss-worker}"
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

mkdir -p "$package/Sources/MossNativeWorker"
git -C "$source_repo" archive "$source_revision" LICENSE Sources/MLXAudioCore   Sources/MLXAudioCodecs/MossAudioTokenizer Sources/MLXAudioTTS/Generation.swift   Sources/MLXAudioTTS/Models/MossTTS | tar -xf - -C "$package"
# Stage the three small shared declarations that MOSS imports from files that
# also contain unrelated models. The SDK source remains the owner of their code.
source_file() {
  git -C "$source_repo" show "$source_revision:Sources/MLXAudioTTS/$1"
}
source_file TTSModel.swift | sed '/^public enum TTS {/,$d' > "$package/Sources/MLXAudioTTS/TTSModelError.swift"
source_file Models/MossTTSNano/MossTTSSampling.swift | sed '/^public func mossSampleNextToken(/,$d'   > "$package/Sources/MLXAudioTTS/MossSampling.swift"
{
  printf 'import Foundation\nimport MLX\n'
  source_file Models/Qwen3/Qwen3.swift | sed -n '/^func loadWeights(from directory: URL)/,$p'
} > "$package/Sources/MLXAudioTTS/WeightLoading.swift"
git -C "$package" apply "$root/macos/MossNative/Generation.patch"
cp -p "$root/macos/MossNative/Package.swift" "$root/macos/QwenNative/Package.resolved" "$package/"
cp -p "$root/macos/MossNative/"{MossNativeProfile,Snapshot,Worker}.swift   "$root/macos/NativeSpeech/VerifiedSnapshotFile.swift" "$package/Sources/MossNativeWorker/"
swift build --package-path "$package" --only-use-versions-from-resolved-file --arch arm64   --jobs 4 --configuration release --product MossNativeWorker
release="$package/.build/release"
install -m 0644 "$release/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$release/mlx.metallib"
ruby "$root/tools/fish_native_notices.rb" "$package" MossNativeNotices mlx-audio-swift-LICENSE
printf '%s\n' "$source_revision" > "$release/MossNativeNotices/source-revision.txt"
