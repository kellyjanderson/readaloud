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
sources=("$root/macos/QwenNative/Profile.swift" "$root/macos/VoxtralNative/VoxtralFullNativeProfile.swift" \
         "$root/macos/MossNative/MossNativeProfile.swift" "$service"/*.swift "$store/FishStore.swift" "$store/FishStoreManifest.swift" "$store/FishStoreTransfer.swift")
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
service_name="${PRODUCT_BUNDLE_IDENTIFIER:?}.fish"
[[ "$service_name" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ && ${#service_name} -le 128 ]]
agent="$agents/$service_name.plist"
for prior in "$agents"/com.kellyjanderson.readAloud*.fish.plist; do
  [[ "$prior" == "$agent" ]] || rm -f "$prior"
done
cp "$root/macos/FishAgent/com.kellyjanderson.readAloud.fish.plist" "$agent"
if [[ "$service_name" != com.kellyjanderson.readAloud.fish ]]; then
  plutil -replace Label -string "$service_name" "$agent"
  plutil -replace MachServices -json "{\"$service_name\":true}" "$agent"
fi
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
# Keep each worker's Metal library in its signed bundle for unambiguous
# executable-relative lookup.
embed_native_worker() {
  local name="$1" products="$2" bundle="$3"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
  install -m 644 "$root/macos/$name/HelperInfo.plist" "$bundle/Contents/Info.plist"
  install -m 755 "$products/${name}Worker" "$bundle/Contents/MacOS/${name}Worker"
  install -m 644 "$products/mlx.metallib" "$bundle/Contents/Resources/mlx.metallib"
  ln -sfn ../Resources/mlx.metallib "$bundle/Contents/MacOS/mlx.metallib"
  ditto "$products/${name}Notices" "$bundle/Contents/Resources/notices"
  codesign --force --sign "$identity" "$bundle"
}
has_dart_define() {
  ruby -rbase64 -e 'exit(ENV.fetch("DART_DEFINES", "").split(",").any? { |x| ARGV.include?(Base64.decode64(x)) } ? 0 : 1)' "$@"
}
qwen_app="$helpers/QwenNative.app"
if has_dart_define READALOUD_NATIVE_QWEN_BASE=true READALOUD_NATIVE_QWEN_CUSTOMVOICE=true; then
  qwen_products="${READALOUD_QWEN_NATIVE_PRODUCTS:-}"
  if [[ -z "$qwen_products" ]]; then
    "$root/tools/qwen_native/build_worker.sh"
    qwen_products="$root/.readaloud-tools/qwen-worker/worker/.build/release"
  fi
  embed_native_worker QwenNative "$qwen_products" "$qwen_app"
elif [[ -d "$qwen_app" ]]; then
  rm -rf "$qwen_app"
fi
voxtral_app="$helpers/VoxtralNative.app"
if has_dart_define READALOUD_NATIVE_VOXTRAL_FULL=true READALOUD_NATIVE_VOXTRAL_FAST=true; then
  voxtral_products="${READALOUD_VOXTRAL_NATIVE_PRODUCTS:-}"
  if [[ -z "$voxtral_products" ]]; then
    "$root/tools/voxtral_native/build_worker.sh"
    voxtral_products="$root/.readaloud-tools/voxtral-worker/worker/.build/release"
  fi
  embed_native_worker VoxtralNative "$voxtral_products" "$voxtral_app"
elif [[ -d "$voxtral_app" ]]; then
  rm -rf "$voxtral_app"
fi
moss_app="$helpers/MossNative.app"
if has_dart_define READALOUD_NATIVE_MOSS=true; then
  moss_products="${READALOUD_MOSS_NATIVE_PRODUCTS:-}"
  if [[ -z "$moss_products" ]]; then
    "$root/tools/moss_native/build_worker.sh"
    moss_products="$root/.readaloud-tools/moss-worker/worker/.build/release"
  fi
  embed_native_worker MossNative "$moss_products" "$moss_app"
elif [[ -d "$moss_app" ]]; then
  rm -rf "$moss_app"
fi
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishNativeWorker "$helpers/FishNativeWorker"
codesign --force --sign "$identity" --identifier com.kellyjanderson.readAloud.FishService "$helpers/FishService"
