#!/bin/bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Usage: $0 /path/to/TeleCloud.app /path/to/TeleCloud.dmg [notarytool-keychain-profile]" >&2
    exit 64
fi

app="$1"
dmg="$2"
profile="${3:-}"
[[ -d "${app}/Contents/PlugIns/TeleCloudFileProvider.appex" && -f "${app}/Contents/Frameworks/libtdjson.dylib" ]] || {
    echo "The build must contain both the File Provider and TDLib." >&2
    exit 65
}
[[ ! -e "${dmg}" ]] || {
    echo "Choose a new output path. The specified DMG already exists." >&2
    exit 73
}
/usr/bin/codesign --verify --deep --strict --verbose=2 "${app}"

if [[ -n "${profile}" ]]; then
    /usr/bin/codesign -v -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "${app}"
    signature="$(/usr/bin/codesign -d --verbose=4 "${app}" 2>&1)"
    signer="$(printf '%s\n' "${signature}" | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p')"
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Contents/Info.plist")"
    [[ -n "${signer}" && -n "${bundle_id}" ]] || {
        echo "The app must be signed with a Developer ID Application identity." >&2
        exit 65
    }
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/telecloud-dmg.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
ditto "${app}" "${scratch}/TeleCloud.app"
ln -s /Applications "${scratch}/Applications"
if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --volumeName TeleCloud --format UDZO "${scratch}" "${dmg}"
else
    hdiutil create -volname TeleCloud -srcfolder "${scratch}" -format UDZO "${dmg}"
fi

if [[ -n "${profile}" ]]; then
    /usr/bin/codesign --sign "${signer}" --identifier "${bundle_id}.dmg" --timestamp "${dmg}"
    xcrun notarytool submit "${dmg}" --keychain-profile "${profile}" --wait
    xcrun stapler staple "${dmg}"
    xcrun stapler validate "${dmg}"
fi
