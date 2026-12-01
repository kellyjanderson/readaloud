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
sources=("$root/macos/QwenNative/Profile.swift" "$service"/*.swift "$store/FishStore.swift" "$store/FishStoreManifest.swift" "$store/FishStoreTransfer.swift")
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
# The Qwen and Fish SDKs require different Metal libraries. Give the Qwen
# helper its own signed bundle so executable-relative lookup stays unambiguous.
qwen_app="$helpers/QwenNative.app"
if ruby -rbase64 -e 'profiles = %w[READALOUD_NATIVE_QWEN_BASE=true READALOUD_NATIVE_QWEN_CUSTOMVOICE=true]; exit(ENV.fetch("DART_DEFINES", "").split(",").any? { |x| profiles.include?(Base64.decode64(x)) } ? 0 : 1)'; then
  qwen_products="${READALOUD_QWEN_NATIVE_PRODUCTS:-}"
  if [[ -z "$qwen_products" ]]; then
    "$root/tools/qwen_native/build_worker.sh"
    qwen_products="$root/.readaloud-tools/qwen-worker/worker/.build/release"
  fi
  mkdir -p "$qwen_app/Contents/MacOS" "$qwen_app/Contents/Resources"
  install -m 644 "$root/macos/QwenNative/HelperInfo.plist" "$qwen_app/Contents/Info.plist"
  install -m 755 "$qwen_products/QwenNativeWorker" "$qwen_app/Contents/MacOS/QwenNativeWorker"
  install -m 644 "$qwen_products/mlx.metallib" "$qwen_app/Contents/Resources/mlx.metallib"
  ln -sfn ../Resources/mlx.metallib "$qwen_app/Contents/MacOS/mlx.metallib"
  ditto "$qwen_products/QwenNativeNotices" "$qwen_app/Contents/Resources/notices"
  codesign --force --sign "$identity" "$qwen_app"
elif [[ -d "$qwen_app" ]]; then
  rm -rf "$qwen_app"
fi
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishNativeWorker "$helpers/FishNativeWorker"
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishService "$helpers/FishService"
