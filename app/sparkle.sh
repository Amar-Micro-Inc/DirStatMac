#!/bin/bash
# Copyright © 2026 Amar Micro Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
# Fetches one known version of Sparkle, once, and prints where it is. Outside the project, because a cloud folder can break its links.
set -euo pipefail
version=2.11.2
sum=5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528
sdk="$HOME/Library/Caches/DirStatMac/Sparkle-$version"
if [[ ! -d $sdk ]]; then
    mkdir -p "${sdk%/*}"
    stage=$(mktemp -d "${sdk%/*}/stage.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    curl --proto '=https' -fsSL "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$stage/archive"
    echo "$sum  $stage/archive" | shasum -a 256 -c - >&2
    mkdir "$stage/sdk"
    tar -xf "$stage/archive" -C "$stage/sdk"
    mv "$stage/sdk" "$sdk"
fi
echo "$sdk"
