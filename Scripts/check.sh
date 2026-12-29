#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

plutil -lint Config/*.plist Config/*.entitlements TeleCloud.xcodeproj/project.pbxproj
for script in Scripts/*.sh; do /bin/bash -n "$script"; done

if xcodebuild -version >/dev/null 2>&1; then
    swift test "$@"
    xcodebuild -project TeleCloud.xcodeproj -scheme TeleCloud -configuration Debug \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData \
        CODE_SIGNING_ALLOWED=NO build
else
    tools="$(xcode-select -p)"
    plugin="$tools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
    if [[ ! -f "$plugin" ]]; then
        echo "Install full Xcode, or use Command Line Tools that include the Swift Testing plugin." >&2
        exit 1
    fi
    swift test --disable-xctest -Xswiftc -load-plugin-library -Xswiftc "$plugin" "$@"
fi

./Scripts/check-provider.sh
if [[ -f Vendor/TDLib/libtdjson.dylib ]]; then
    ./Scripts/check-tdlib.sh
else
    echo "Skipping the TDLib runtime check until Scripts/build-tdlib.sh has run."
fi
