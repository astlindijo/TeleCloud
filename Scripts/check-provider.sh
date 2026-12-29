#!/bin/bash
# Exercise the actual File Provider callbacks without registering a domain or signing in.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/telecloud-provider.XXXXXX")"
trap 'rm -rf "$work"' EXIT
flags=(-target arm64-apple-macos15 -swift-version 6 -warnings-as-errors -whole-module-optimization
       -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/cache}" -I "$work" -parse-as-library -application-extension)

for module in TelegramKit TeleCloudCore; do
    xcrun swiftc "${flags[@]}" -module-name "$module" -enable-testing -emit-library -static \
        -emit-module -emit-module-path "$work/$module.swiftmodule" \
        Sources/"$module"/*.swift -o "$work/lib$module.a"
done
xcrun swiftc "${flags[@]}" -module-name TeleCloudFileProvider \
    TeleCloudFileProvider/*.swift Tests/ProviderSmoke/*.swift \
    -L "$work" -lTeleCloudCore -lTelegramKit -lsqlite3 -o "$work/check-provider"
"$work/check-provider" "$work"
