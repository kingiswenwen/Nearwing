#!/bin/sh
# Build only the static library at RustDesk 1.5.5's libyuv revision.
set -eu
rev=0faf8dd0e004520a61a603a4d2996d5ecc80dc3f
dir=.build/source-libyuv
mkdir -p "$dir" .build/yuv/obj
if ! test -d "$dir/.git"; then git -C "$dir" init -q; fi
if ! git -C "$dir" cat-file -e "$rev" 2>/dev/null; then
    git -C "$dir" fetch --depth=1 --no-tags https://chromium.googlesource.com/libyuv/libyuv "$rev"
fi
git -C "$dir" archive -o "$PWD/.build/yuv/source.tar" "$rev" include source LICENSE PATENTS
cd .build/yuv
tar -xf source.tar
cd obj
printf '%s\n' ../source/*.cc | xargs -n1 -P3 xcrun clang++ -std=c++17 -O3 -fPIC -I../include -c
xcrun libtool -static -o ../libyuv.a ./*.o
