#!/bin/sh
# Xcode build phase: embed executable code; keep model weights in the cache.
set -eu
project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
runtime_root="${READALOUD_MLX_RUNTIME_ROOT:-$HOME/Library/Containers/com.kellyjanderson.readAloud/Data/Library/Application Support/read_aloud/mlx-tts/runtime}"
resources="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
if [ ! -x "$runtime_root/venv/bin/python" ]; then
  rm -rf "$resources/mlx-python" "$resources/python-runtimes/mlx-native" \
    "$resources/python-runtimes/mlx.json" "$resources/python-runtimes/mlx.zip"
  echo 'warning: Python MLX runtime is absent. Run tools/install_mlx_tts_runtime.sh to include the Python-backed engines.' >&2
  exit 0
fi
python_root=$(dirname "$(dirname "$(realpath "$runtime_root/venv/bin/python")")")
case "$python_root" in
  "$runtime_root"/python/*) ;;
  *) echo 'Refusing to embed an interpreter outside the managed MLX runtime.' >&2; exit 1 ;;
esac
# Assemble outside the bundle: expanded executable trees slow cold app admission.
destination=$(mktemp -d "${TARGET_TEMP_DIR:-${TMPDIR:-/tmp}}/mlx-python.XXXXXX")
trap 'rm -rf "$destination"' EXIT HUP INT TERM
ditto "$python_root" "$destination"
ditto "$runtime_root/venv/lib/python3.12/site-packages" "$destination/lib/python3.12/site-packages"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
ruby "$project_root/tools/package_python_runtime.rb" --sign-native "$destination" "$identity" "$project_root/tools/mlx_python.entitlements" bin/python3.12

ruby "$project_root/tools/package_python_runtime.rb" --omit-redundant-bytecode "$destination" mlx bin/python3.12 "$resources/python-runtimes"
# Delete only obsolete expanded output, never the source runtime.
rm -rf "$resources/mlx-python"
