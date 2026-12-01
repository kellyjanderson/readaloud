#!/bin/sh
# Isolate a smoke-target bundle from the user's running application/profile.
set -eu
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || { echo 'Usage: prepare_mlx_playback_test_app.sh SOURCE_APP NEW_QA_APP [QA_BUNDLE_ID]' >&2; exit 2; }
[ ! -e "$2" ] && [ ! -L "$2" ] || { echo 'QA destination already exists.' >&2; exit 2; }
project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
qa_prefix=com.kellyjanderson.readAloud.mlxPlaybackTest
qa_id=${3:-$qa_prefix}
# Repeat runs can use e.g. "$qa_prefix.run-20261113-02". Keep prior QA data;
# callers must also target this fresh identity in their smoke runner.
case "$qa_id" in
  "$qa_prefix"|"$qa_prefix".*) ;;
  *) echo "QA bundle ID must be $qa_prefix or a suffixed identity." >&2; exit 2 ;;
esac
case "$qa_id" in
  *[!A-Za-z0-9.-]*|*..*|*.) echo 'Invalid QA bundle ID.' >&2; exit 2 ;;
esac
[ -f "$1/Contents/Info.plist" ] || { echo 'Source app must contain Contents/Info.plist.' >&2; exit 2; }
ruby "$project_root/tools/verify_macos_release_entitlements.rb" "$1"
source_id=$(plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist")
case "$source_id" in
  ''|*[!A-Za-z0-9.-]*|*..*|*.) echo 'Invalid source bundle ID.' >&2; exit 2 ;;
esac
source_data="$HOME/Library/Containers/$source_id/Data"
qa_data="$HOME/Library/Containers/$qa_id/Data"
[ ! -e "$qa_data" ] && [ ! -L "$qa_data" ] || { echo "QA data root already exists; pass a fresh suffixed QA_BUNDLE_ID as the third argument. Existing data is preserved." >&2; exit 2; }
# Metadata discovery is stdlib-only. A managed Python may be selected explicitly.
"${READALOUD_MLX_PYTHON:-python3}" "$project_root/tools/stage_mlx_qa_cache.py" "$source_data" "$qa_data" \
  --source-bundle-id "$source_id" --destination-bundle-id "$qa_id"
cp -cR "$1" "$2"
info="$2/Contents/Info.plist"
name="$qa_id.fish"
plutil -replace CFBundleIdentifier -string "$qa_id" "$info"
plutil -replace CFBundleName -string 'Read Aloud Playback Test' "$info"
entitlements=$(mktemp "${TMPDIR:-/tmp}/readaloud-playback-entitlements.XXXXXX")
trap 'rm -f "$entitlements"' EXIT HUP INT TERM
cp "$project_root/macos/Runner/Release.entitlements" "$entitlements"
mach_lookup='com\.apple\.security\.temporary-exception\.mach-lookup\.global-name'
if source_agent=$(plutil -extract ReadAloudFishServiceAgentPlist raw -o - "$info" 2>/dev/null); then
  [ "$source_agent" = "$source_id.fish.plist" ] || { echo 'Unexpected source Fish agent identity.' >&2; exit 2; }
  agents="$2/Contents/Library/LaunchAgents"
  agent="$agents/$name.plist"
  mv "$agents/$source_agent" "$agent"
  plutil -replace Label -string "$name" "$agent"
  plutil -replace MachServices -json "{\"$name\":true}" "$agent"
  plutil -replace ReadAloudFishServiceMachName -string "$name" "$info"
  plutil -replace ReadAloudFishServiceAgentPlist -string "$name.plist" "$info"
  plutil -replace "$mach_lookup" -json "[\"$name\"]" "$entitlements"
else
  plutil -remove "$mach_lookup" "$entitlements"
fi
codesign --force --sign - --entitlements "$entitlements" "$2"
ruby "$project_root/tools/verify_macos_release_entitlements.rb" "$2"
