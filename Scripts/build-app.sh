#!/bin/bash
# Build the standalone folder uploader with Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -f Vendor/TDLib/libtdjson.dylib ]] || { echo "Build TDLib first." >&2; exit 1; }

work="$(mktemp -d /tmp/telecloud-bundle.XXXXXX)"
trap 'rm -rf "$work"' EXIT
app="$work/TeleCloud.app"
contents="$app/Contents"
provider="$contents/PlugIns/TeleCloudFileProvider.appex/Contents"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
# Some CLT 27 installations omit the SwiftUI macro plugin. Prefer a
# side-by-side 26.5 SDK there while retaining the same deployment target.
if [[ "$(xcode-select -p)" == /Library/Developer/CommandLineTools &&
      -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
version="$(awk '/^MARKETING_VERSION = / { print $3 }' Config/Shared.xcconfig)"
build="$(awk '/^CURRENT_PROJECT_VERSION = / { print $3 }' Config/Shared.xcconfig)"
common=(-sdk "$sdk" -target arm64-apple-macos15 -swift-version 6 -warnings-as-errors -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" -O)
mkdir -p "$contents/"{MacOS,Frameworks,Resources/ThirdPartyNotices} "$provider/MacOS"

xcrun swiftc "${common[@]}" -emit-library -static -emit-module -module-name TelegramKit \
    -emit-module-path "$work/TelegramKit.swiftmodule" Sources/TelegramKit/*.swift -o "$work/libTelegramKit.a"
xcrun swiftc "${common[@]}" -emit-library -static -emit-module -module-name TeleCloudCore \
    -I "$work" -emit-module-path "$work/TeleCloudCore.swiftmodule" Sources/TeleCloudCore/*.swift -o "$work/libTeleCloudCore.a"

app_sources=(TeleCloudApp/*/*.swift)
xcrun swiftc "${common[@]}" -I "$work" -L "$work" -lTeleCloudCore -lTelegramKit -lsqlite3 \
    -module-name TeleCloud "${app_sources[@]}" -o "$contents/MacOS/TeleCloud"
xcrun swiftc "${common[@]}" -I "$work" -L "$work" -lTeleCloudCore -lTelegramKit -lsqlite3 \
    -application-extension -parse-as-library -module-name TeleCloudFileProvider \
    -Xlinker -e -Xlinker _NSExtensionMain TeleCloudFileProvider/*.swift -o "$provider/MacOS/TeleCloudFileProvider"

for target in App Provider; do
    if [[ "$target" == App ]]; then
        dir="$contents"
        name=TeleCloud
        identifier=com.telecloud.TeleCloud
    else
        dir="$provider"
        name=TeleCloudFileProvider
        identifier=com.telecloud.TeleCloud.FileProviderExtension
    fi
    sed -e 's/$(DEVELOPMENT_LANGUAGE)/en/g' -e "s/\$(EXECUTABLE_NAME)/$name/g" \
        -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$identifier/g" -e "s/\$(PRODUCT_NAME)/$name/g" \
        -e "s/\$(PRODUCT_MODULE_NAME)/$name/g" -e "s/\$(MARKETING_VERSION)/$version/g" \
        -e "s/\$(CURRENT_PROJECT_VERSION)/$build/g" -e 's/$(MACOSX_DEPLOYMENT_TARGET)/15.0/g' \
        "Config/$target-Info.plist" > "$dir/Info.plist"
    plutil -remove TeleCloudAppGroup "$dir/Info.plist"
    plutil -remove TeleCloudKeychainGroup "$dir/Info.plist"
    plutil -lint "$dir/Info.plist"
done
plutil -insert TeleCloudFolderMode -bool YES "$contents/Info.plist"
cp TeleCloudApp/Resources/TeleCloud.icns "$contents/Resources/"
cp Vendor/TDLib/libtdjson.dylib "$contents/Frameworks/"
cp Vendor/TDLib/*LICENSE* "$contents/Resources/ThirdPartyNotices/"
codesign --force --sign - "$contents/PlugIns/TeleCloudFileProvider.appex"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
file "$contents/MacOS/TeleCloud" "$provider/MacOS/TeleCloudFileProvider" "$contents/Frameworks/libtdjson.dylib"

mkdir -p Build/Release
ditto "$app" "Build/Release/TeleCloud.app"
codesign --verify --deep --strict --verbose=2 "Build/Release/TeleCloud.app"
printf '%s\n' "Built $PWD/Build/Release/TeleCloud.app"
