#!/bin/sh
# Independent bundled CPU runtime. No speech dependencies or model weights.
set -eu
project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
runtime_root="${READALOUD_BOOKNLP_RUNTIME_ROOT:-$HOME/Library/Application Support/ReadAloudProviderQA/runtime}"
resources="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
if [ ! -x "$runtime_root/venv/bin/python" ]; then
  rm -rf "$resources/modernbooknlp-python" "$resources/python-runtimes/modernbooknlp-native" \
    "$resources/python-runtimes/modernbooknlp.json" "$resources/python-runtimes/modernbooknlp.zip"
  echo 'warning: ModernBookNLP runtime absent; its optional Settings action will report this.' >&2
  exit 0
fi
python_root=$(dirname "$(dirname "$(realpath "$runtime_root/venv/bin/python")")")
case "$python_root" in
  "$runtime_root"/python/*) ;;
  *) echo 'ModernBookNLP packaging requires a managed standalone Python under runtime/python.' >&2; exit 1 ;;
esac
# Assemble outside the bundle: expanded executable trees slow cold app admission.
destination=$(mktemp -d "${TARGET_TEMP_DIR:-${TMPDIR:-/tmp}}/modernbooknlp-python.XXXXXX")
trap 'rm -rf "$destination"' EXIT HUP INT TERM
ditto "$python_root" "$destination"
ditto "$runtime_root/venv/lib/python3.11/site-packages" "$destination/lib/python3.11/site-packages"
# Torch 2.6's bundled OpenMP aborts on SHM2 in the macOS app sandbox.
# LLVM 22.1.6 handles unavailable shared memory without disabling the sandbox.
# Pin the qualified arm64 artifact; never silently inherit a Homebrew upgrade.
openmp="${READALOUD_BOOKNLP_OPENMP_LIBRARY:-/opt/homebrew/opt/libomp/lib/libomp.dylib}"
openmp_license="${READALOUD_BOOKNLP_OPENMP_LICENSE:-/opt/homebrew/opt/libomp/LICENSE.TXT}"
expected_openmp=7f07009be4fb2ec519ef62f7cc864aa2412c7ece7de41c15eb89dce5eb991650
if [ ! -f "$openmp" ] || [ ! -f "$openmp_license" ]; then
  echo 'ModernBookNLP requires the qualified arm64 LLVM OpenMP 22.1.6 library and license; see docs/modernbooknlp-provider.md.' >&2
  exit 1
fi
actual_openmp=$(shasum -a 256 "$openmp" | cut -d ' ' -f 1)
[ "$actual_openmp" = "$expected_openmp" ] || { echo 'Unqualified ModernBookNLP OpenMP artifact; see docs/modernbooknlp-provider.md.' >&2; exit 1; }
cp "$openmp" "$destination/lib/python3.11/site-packages/torch/lib/libomp.dylib"
cp "$openmp_license" "$destination/lib/python3.11/site-packages/torch/lib/LLVM-OpenMP-LICENSE.txt"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
ruby "$project_root/tools/package_python_runtime.rb" --sign-native "$destination" "$identity" "$project_root/tools/mlx_python.entitlements" bin/python3.11

ruby "$project_root/tools/package_python_runtime.rb" --omit-redundant-bytecode "$destination" modernbooknlp bin/python3.11 "$resources/python-runtimes"
# Delete only obsolete expanded output, never the source runtime.
rm -rf "$resources/modernbooknlp-python"
