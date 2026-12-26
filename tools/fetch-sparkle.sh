#!/bin/bash
# Fetch the pinned upstream universal Sparkle distribution into a caller-owned directory.
set -euo pipefail
dest="$1"
mkdir -p "$dest"
curl -fsSL --retry 3 https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-2.11.1.tar.xz -o "$dest/Sparkle.tar.xz"
printf 'd1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98  %s\n' "$dest/Sparkle.tar.xz" | shasum -a 256 -c - >&2
tar -xf "$dest/Sparkle.tar.xz" -C "$dest"
