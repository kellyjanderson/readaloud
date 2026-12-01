#!/bin/bash
# Xcode build phase for the shared arm64 Fish service. Model data stays in the
# authorized user store. READALOUD_FISH_NATIVE_PRODUCTS permits offline builds
# with the output of tools/build_fish_native_worker.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
service="$root/macos/FishService"
store="$root/macos/FishStore"
helpers="$app/Helpers"
resources="$app/Resources/fish-service"
agents="$app/Library/LaunchAgents"
mkdir -p "$helpers" "$resources" "$agents"
sources=("$service"/*.swift "$store/FishStore.swift" "$store/FishStoreManifest.swift" "$store/FishStoreTransfer.swift")
xcrun --sdk macosx swiftc -O -target arm64-apple-macos14.0 "${sources[@]}" -o "$helpers/FishService"
products="${READALOUD_FISH_NATIVE_PRODUCTS:-}"
if [[ -z "$products" ]]; then
  "$root/tools/build_fish_native_worker.sh"
  products="$root/.readaloud-tools/fish-worker/worker/.build/release"
fi
install -m 755 "$products/FishNativeWorker" "$helpers/FishNativeWorker"
# MLX looks up colocated mlx.metallib. Keep the sealed resource under Resources.
install -m 644 "$products/mlx.metallib" "$resources/mlx.metallib"
ln -sfn ../Resources/fish-service/mlx.metallib "$helpers/mlx.metallib"
ditto "$products/FishNativeNotices" "$resources/notices"
for bundle in "$products"/*.bundle; do
  ditto "$bundle" "$app/Resources/$(basename "$bundle")"
done
cp "$root/assets/fish_drama_models.json" "$root/assets/fish_drama_model_checksums.json" \
   "$root/assets/mlx_tts_worker.py" "$service/python_worker.py" "$resources/"
cp "$root/macos/FishAgent/com.kellyjanderson.readAloud.fish.plist" "$agents/"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishNativeWorker "$helpers/FishNativeWorker"
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishService "$helpers/FishService"
