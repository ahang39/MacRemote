#!/bin/bash
# Fetch the pinned upstream universal Sparkle distribution into a caller-owned directory.
set -euo pipefail
dest="$1"
mkdir -p "$dest"
curl -fsSL --retry 3 https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz -o "$dest/Sparkle.tar.xz"
printf '1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  %s\n' "$dest/Sparkle.tar.xz" | shasum -a 256 -c - >&2
tar -xf "$dest/Sparkle.tar.xz" -C "$dest"
