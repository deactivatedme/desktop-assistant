# Shared by the build and test scripts. Works with Xcode or with the Command Line Tools alone.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

developer_dir="$(xcode-select -p)"
swift_flags=()
if [[ "$developer_dir" == */CommandLineTools ]]; then
  # The macOS 27 SDK's SwiftUI needs a macro plugin that ships only with Xcode, so use the newest macOS 26 SDK.
  if [[ -z "${SDKROOT:-}" ]]; then
    sdk="$(ls -d "$developer_dir"/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1 || true)"
    [[ -n "$sdk" ]] && export SDKROOT="$sdk"
  fi
  # The swift-testing macros are outside the default plugin search path here.
  testing_plugins="$developer_dir/usr/lib/swift/host/plugins/testing"
  [[ -d "$testing_plugins" ]] && swift_flags+=(-Xswiftc -plugin-path -Xswiftc "$testing_plugins")
fi
