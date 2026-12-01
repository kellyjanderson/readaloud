#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/readaloud-fish-test.XXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
mkdir "$work/scratch"
service="$root/macos/FishService"
fixtures="$root/tools/fixtures/fish_service"
xcrun swiftc -parse-as-library "$fixtures/Worker.swift" -o "$work/worker"
xcrun swiftc "$root/macos/QwenNative/Profile.swift" "$root/macos/VoxtralNative/VoxtralFullNativeProfile.swift" "$root/macos/MossNative/MossNativeProfile.swift" \
    "$service/FishService.swift" "$service/FishServiceMemory.swift" \
    "$service/FishServiceProtocol.swift" "$service/FishServiceWorker.swift" \
    "$fixtures/OwnerTest.swift" -o "$work/test"
"$work/test" "$work/worker" "$work/scratch"
