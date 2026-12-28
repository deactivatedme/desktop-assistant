#!/bin/bash
# Runs the automated tests. No account, network access or macOS permission is needed.
source "$(dirname "$0")/env.sh"
swift test ${swift_flags[@]+"${swift_flags[@]}"} "$@"
