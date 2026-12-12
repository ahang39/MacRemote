#!/bin/bash
# Sign the upstream framework inside-out using the caller's code-signing identity.
set -euo pipefail
framework="$1"
shift
version="$framework/Versions/B"
codesign --force --options runtime "$@" "$version/Autoupdate"
codesign --force --options runtime "$@" "$version/Updater.app"
for service in "$version"/XPCServices/*.xpc; do
  codesign --force --options runtime "$@" "$service"
done
codesign --force --options runtime "$@" "$framework"
codesign --verify --deep --strict "$framework"
