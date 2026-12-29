#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
revision=61f2c63ee8aa0020f00d1d937b3eefb47a466767
source="$project/.build/tdlib-source"
build="$project/.build/tdlib-build"
destination="${1:-$project/Vendor/TDLib}"
jobs="${TELECLOUD_TDLIB_BUILD_JOBS:-2}"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Build the TeleCloud TDLib library in a native Apple Silicon shell." >&2
    exit 1
fi
for tool in cmake git gperf make perl xcrun codesign; do
    command -v "$tool" >/dev/null || { echo "Install $tool before building TDLib." >&2; exit 1; }
done
if [[ ! "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    echo "TELECLOUD_TDLIB_BUILD_JOBS must be a positive integer." >&2
    exit 1
fi

openssl_root="${TELECLOUD_OPENSSL_ROOT:-}"

build_openssl() (
    local openssl_revision=938b2b47eb2a7c2d12fd0f23aa14b560249883ca
    local scratch
    # OpenSSL's generated Makefiles require a source/build path without spaces.
    scratch="$(mktemp -d /private/tmp/telecloud-openssl.XXXXXX)"
    trap 'rm -rf "$scratch"' EXIT
    git init --quiet "$scratch/source"
    git -C "$scratch/source" fetch --depth 1 https://github.com/openssl/openssl.git "$openssl_revision"
    git -C "$scratch/source" checkout --quiet --detach "$openssl_revision"
    cd "$scratch/source"
    export MACOSX_DEPLOYMENT_TARGET=15.0
    perl ./Configure darwin64-arm64-cc no-shared no-tests no-docs no-apps --prefix="$scratch/install" --libdir=lib
    make -j "$jobs" build_sw > "$scratch/build.log" 2>&1 || { tail -100 "$scratch/build.log"; exit 1; }
    make install_sw > "$scratch/install.log" 2>&1 || { tail -100 "$scratch/install.log"; exit 1; }
    mkdir -p "$openssl_root/lib"
    cp -R "$scratch/install/include" "$openssl_root/"
    install -m 644 "$scratch/install/lib/libcrypto.a" "$scratch/install/lib/libssl.a" "$openssl_root/lib/"
    install -m 644 "$scratch/source/LICENSE.txt" "$openssl_root/LICENSE.txt"
)

if [[ -z "$openssl_root" ]]; then
    openssl_root="$project/.build/openssl-3.5.10-macos15-arm64"
    if [[ ! -f "$openssl_root/LICENSE.txt" ]]; then
        echo "Building OpenSSL 3.5.10 LTS for macOS 15"
        build_openssl
    fi
fi
if [[ ! -f "$openssl_root/lib/libssl.a" || ! -f "$openssl_root/lib/libcrypto.a" || ! -d "$openssl_root/include/openssl" ]]; then
    echo "TELECLOUD_OPENSSL_ROOT must contain headers and static OpenSSL 3 archives." >&2
    exit 1
fi
for archive in "$openssl_root/lib/libssl.a" "$openssl_root/lib/libcrypto.a"; do
    xcrun lipo -verify_arch arm64 "$archive"
    if ! xcrun otool -arch arm64 -l "$archive" | awk '$1 == "minos" && $2 + 0 > 15 { failed = 1 } END { exit failed }'; then
        echo "The OpenSSL archive $archive contains objects targeting a macOS version newer than 15." >&2
        exit 1
    fi
done

if [[ ! -d "$source/.git" ]]; then
    mkdir -p "$source"
    git -C "$source" init --quiet
fi
if ! git -C "$source" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$source" fetch --depth 1 https://github.com/tdlib/td.git "$revision"
fi
if [[ -n "$(git -C "$source" status --porcelain)" ]]; then
    echo "The TDLib checkout has local edits at $source." >&2
    exit 1
fi
git -C "$source" checkout --quiet --detach "$revision"

# TDLib's upstream LINK_FLAGS assignment splits the export-list path at spaces.
# Use CMake's structured linker option after the upstream target is created.
exports_config="$project/.build/tdlib-export-options.cmake"
cat > "$exports_config" <<'CMAKE'
function(telecloud_configure_tdlib_exports)
    set_property(TARGET tdjson PROPERTY LINK_FLAGS "")
    target_link_options(tdjson PRIVATE "LINKER:-exported_symbols_list,${CMAKE_SOURCE_DIR}/tdclientjson_export_list")
endfunction()
cmake_language(DEFER CALL telecloud_configure_tdlib_exports)
CMAKE

cmake -S "$source" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.10 \
    -DCMAKE_MACOSX_RPATH=ON \
    -DCMAKE_PROJECT_TDLib_INCLUDE="$exports_config" \
    -DOPENSSL_ROOT_DIR="$openssl_root" \
    -DOPENSSL_INCLUDE_DIR="$openssl_root/include" \
    -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DOPENSSL_SSL_LIBRARY="$openssl_root/lib/libssl.a" \
    -DOPENSSL_CRYPTO_LIBRARY="$openssl_root/lib/libcrypto.a"
cmake --build "$build" --config Release --target tdjson --parallel "$jobs"

mkdir -p "$destination"
temporary="$(mktemp -d "$destination/.tdlib.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
install -m 755 "$build/libtdjson.dylib" "$temporary/libtdjson.dylib"
xcrun install_name_tool -id @rpath/libtdjson.dylib "$temporary/libtdjson.dylib"
codesign --force --sign - "$temporary/libtdjson.dylib"
codesign --verify --strict "$temporary/libtdjson.dylib"
xcrun lipo -verify_arch arm64 "$temporary/libtdjson.dylib"
if ! xcrun otool -L "$temporary/libtdjson.dylib" | awk '
    NR == 1 { next }
    $1 == "@rpath/libtdjson.dylib" || $1 ~ /^\/usr\/lib\// || $1 ~ /^\/System\/Library\// { next }
    { print "Unexpected TDLib dependency: " $1; failed = 1 }
    END { exit failed }
'; then
    exit 1
fi

install -m 644 "$source/LICENSE_1_0.txt" "$temporary/TDLib-LICENSE.txt"
openssl_license=""
for candidate in "$openssl_root/LICENSE.txt" "$openssl_root/LICENSE"; do
    if [[ -f "$candidate" ]]; then
        openssl_license="$candidate"
        break
    fi
done
if [[ -z "$openssl_license" ]]; then
    echo "Install OpenSSL's accompanying LICENSE.txt in $openssl_root for distribution." >&2
    exit 1
fi
install -m 644 "$openssl_license" "$temporary/OpenSSL-LICENSE.txt"
for artifact in libtdjson.dylib TDLib-LICENSE.txt OpenSSL-LICENSE.txt; do
    mv -f "$temporary/$artifact" "$destination/$artifact"
done
echo "Built TDLib 1.8.73 at $destination/libtdjson.dylib"
