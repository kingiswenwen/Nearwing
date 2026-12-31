#!/bin/sh
# Decoder-only, arm64, pinned source builds. Nothing is installed outside .build.
set -eu
test "$(uname -m)" = arm64 || { echo "An Apple Silicon build host is required" >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
source_dir="$PWD/.build/media-src"
sdk="$PWD/.build/media-sdk"
mkdir -p "$source_dir" "$sdk"
cd "$source_dir"
case "$1" in
vpx)
    if [ ! -f libvpx.tgz ]; then
        curl --retry 2 -fsSL https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz -o libvpx.tar.part
        mv libvpx.tar.part libvpx.tgz
    fi
    echo "1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a  libvpx.tgz" | shasum -a 256 -c -
    tar -xzf libvpx.tgz
    mkdir -p vpx-build
    cd vpx-build
    ../libvpx-1.17.0/configure --target=arm64-darwin23-gcc --disable-examples --disable-unit-tests \
         --disable-tools --disable-docs --enable-pic --disable-vp8-encoder --disable-vp9-encoder \
         --disable-dependency-tracking --prefix=/vpx
    make -j3
    make install DESTDIR="$sdk"
    cp ../libvpx-1.17.0/LICENSE ../libvpx-1.17.0/PATENTS "$sdk/vpx/"
    ;;
aom)
    rev=b141d9c45db236335351c8a4b2a14b3ade27c937
    if [ ! -d aom/.git ]; then git init -q aom; fi
    if ! git -C aom cat-file -e "$rev" 2>/dev/null; then
        git -C aom fetch --depth=1 --no-tags https://aomedia.googlesource.com/aom.git "$rev"
    fi
    git -C aom -c advice.detachedHead=false checkout --detach -q "$rev"
    git -C aom diff --exit-code "$rev" --quiet
    if command -v cmake >/dev/null 2>&1; then
        tool=cmake
    else
        wheel=cmake-3.31.6-py3-none-macosx_10_10_universal2.whl
        if [ ! -f "$wheel" ]; then
            python3 -m pip download --disable-pip-version-check --only-binary :all: --no-deps cmake==3.31.6
        fi
        echo "da9d4fd9abd571fd016ddb27da0428b10277010b23bb21e3678f8b9e96e1686e  $wheel" | shasum -a 256 -c -
        unzip -oq "$wheel" 'cmake/data/*'
        tool="$source_dir/cmake/data/bin/cmake"
    fi
    "$tool" -S aom -B aom-build -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DCMAKE_INSTALL_PREFIX=/aom \
        -DCONFIG_AV1_ENCODER=0 -DCONFIG_LIBYUV=0 -DCONFIG_WEBM_IO=0 -DENABLE_APPS=OFF \
        -DENABLE_DOCS=OFF -DENABLE_TESTS=OFF -DENABLE_TOOLS=OFF -DENABLE_EXAMPLES=OFF
    "$tool" --build aom-build --target aom -j3
    mkdir -p "$sdk/aom/include/aom" "$sdk/aom/lib"
    cp aom/aom/*.h "$sdk/aom/include/aom/"
    cp aom-build/libaom.a "$sdk/aom/lib/"
    cp aom/LICENSE aom/PATENTS "$sdk/aom/"
    ;;
*) exit 2 ;;
esac
