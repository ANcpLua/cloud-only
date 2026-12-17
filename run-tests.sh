#!/bin/zsh
# Builds and runs the test suite with the Command Line Tools alone.
#
# The suite uses swift-testing. The CLT ship Testing.framework under
# Library/Developer/Frameworks and its lib_TestingInterop.dylib runtime under
# Library/Developer/usr/lib; SwiftPM adds neither to the rpath, so both are
# passed explicitly.
set -euo pipefail

PROJECT_DIR="${0:A:h}"
SCRATCH_DIR="${TMPDIR:-/tmp}/cloud-only-build"
DEV_ROOT="$(xcode-select -p)"
DEVELOPER="${DEV_ROOT}/Library/Developer"
TESTING_PLUGINS="${DEV_ROOT}/usr/lib/swift/host/plugins/testing"

PLUGIN_ARGS=()
if [[ -d "$TESTING_PLUGINS" ]]; then
  # macOS 27 Command Line Tools keep libTestingMacros.dylib under host/plugins/testing,
  # which SwiftPM's SwiftBuild backend does not add automatically without Xcode.
  PLUGIN_ARGS=(-Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS")
fi

exec swift test \
  --package-path "$PROJECT_DIR" \
  --scratch-path "$SCRATCH_DIR" \
  "${PLUGIN_ARGS[@]}" \
  -Xswiftc -F -Xswiftc "$DEVELOPER/Frameworks" \
  -Xlinker -F -Xlinker "$DEVELOPER/Frameworks" \
  -Xlinker -rpath -Xlinker "$DEVELOPER/Frameworks" \
  -Xlinker -rpath -Xlinker "$DEVELOPER/usr/lib" \
  "$@"
