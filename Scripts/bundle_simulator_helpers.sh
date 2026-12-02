#!/bin/sh
set -eu

vendor="${SRCROOT:?}/Cue/Vendor/FBSimulatorVideo"
contents="${TARGET_BUILD_DIR:?}/${CONTENTS_FOLDER_PATH:?}"
for path in Helpers/sim-video XPCServices/CueSurface.xpc; do
    source="$vendor/${path##*/}"
    destination="$contents/$path"
    # Remove a previous local copy when rebuilding from public sources.
    if [ ! -e "$source" ]; then
        rm -rf "$destination"
        continue
    fi
    mkdir -p "${destination%/*}"
    /usr/bin/ditto "$source" "$destination"
    if [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ]; then
        /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" \
            --preserve-metadata=identifier,entitlements,flags "$destination"
    fi
done
