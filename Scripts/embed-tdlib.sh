#!/bin/bash
set -euo pipefail

vendor="${SRCROOT}/Vendor/TDLib"
library="${vendor}/libtdjson.dylib"
output="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}/libtdjson.dylib"

if [[ ! -f "${library}" ]]; then
    rm -f "${output}"
    echo "warning: TDLib is missing. Run Scripts/build-tdlib.sh before connecting Telegram."
    exit 0
fi

mkdir -p "$(dirname "${output}")"
install -m 755 "${library}" "${output}"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    sign_args=(--force --sign "${EXPANDED_CODE_SIGN_IDENTITY}")
    if [[ "${CONFIGURATION:-}" == Release && "${EXPANDED_CODE_SIGN_IDENTITY}" != '-' ]]; then
        sign_args+=(--timestamp --options runtime)
    fi
    /usr/bin/codesign "${sign_args[@]}" "${output}"
fi

notices="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/ThirdPartyNotices"
mkdir -p "${notices}"
for license in "${vendor}"/*LICENSE* "${vendor}"/*NOTICE*; do
    [[ ! -f "${license}" ]] || cp "${license}" "${notices}/"
done
