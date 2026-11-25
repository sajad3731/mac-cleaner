#!/usr/bin/env bash
# Builds, signs, notarizes, and staples a Developer ID release of Mac Cleaner.
#
# Steps:
#   1. Build and sign the universal app with the Developer ID Application identity (hardened runtime, secure timestamp).
#   2. Notarize a zip of the app, then staple the ticket to build/Mac Cleaner.app.
#   3. Package the stapled app into a signed DMG, notarize the DMG, then staple the DMG.
#   4. Check Gatekeeper on the app, the DMG, and the app inside the mounted DMG.
#
# Requirements:
#   - Config/Signing.xcconfig (or SIGNING_IDENTITY) set to a "Developer ID Application" identity in the keychain.
#   - A notarytool keychain profile, stored once with:
#       xcrun notarytool store-credentials MacCleanerNotary --apple-id <apple-id> --team-id <team-id>
#     Override the profile name with NOTARY_PROFILE.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${ROOT_DIR}/build/Mac Cleaner.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-MacCleanerNotary}"

# shellcheck source=signing-common.sh
source "${ROOT_DIR}/Scripts/signing-common.sh"

# --- Preflight -------------------------------------------------------------------------------------------------

resolve_signing_identity_vars "${ROOT_DIR}"
if ! is_developer_id_identity "${SIGNING_IDENTITY_NAME}"; then
    echo "Error: notarization needs a 'Developer ID Application' identity; configured identity is '${SIGNING_IDENTITY_NAME}'." >&2
    echo "       Set CODE_SIGN_IDENTITY in Config/Signing.xcconfig (see Config/Signing.example.xcconfig)." >&2
    exit 1
fi
echo "==> Signing identity: ${SIGNING_IDENTITY_NAME} (${SIGNING_IDENTITY_REF})"

if ! xcrun --find notarytool >/dev/null 2>&1 || ! xcrun --find stapler >/dev/null 2>&1; then
    echo "Error: notarytool and stapler are required (Xcode or Command Line Tools)." >&2
    exit 1
fi

if ! xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1; then
    echo "Error: notarytool keychain profile '${NOTARY_PROFILE}' is missing or its credentials are rejected." >&2
    echo "       Store it with: xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <apple-id> --team-id <team-id>" >&2
    exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-cleaner-notarize.XXXXXX")"
MOUNT_POINT="${WORK_DIR}/mount"
cleanup() {
    if [[ -d "${MOUNT_POINT}" ]]; then
        hdiutil detach "${MOUNT_POINT}" -quiet >/dev/null 2>&1 || true
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

# --- Helpers ---------------------------------------------------------------------------------------------------

json_field() {
    plutil -extract "$1" raw -o - - <<<"$2" 2>/dev/null || true
}

# Submits $1 to the notary service and waits; prints the notary log and fails unless the result is Accepted.
notarize_file() {
    local file="$1"
    local output id status
    echo "==> Submitting $(basename "${file}") for notarization (profile '${NOTARY_PROFILE}')..."
    output="$(xcrun notarytool submit "${file}" \
        --keychain-profile "${NOTARY_PROFILE}" \
        --wait \
        --output-format json)" || true
    id="$(json_field id "${output}")"
    status="$(json_field status "${output}")"

    if [[ "${status}" != "Accepted" ]]; then
        echo "Error: notarization of $(basename "${file}") finished with status '${status:-unknown}'." >&2
        if [[ -n "${output}" ]]; then
            echo "${output}" >&2
        fi
        if [[ -n "${id}" ]]; then
            echo "==> Notary log for submission ${id}:" >&2
            xcrun notarytool log "${id}" --keychain-profile "${NOTARY_PROFILE}" >&2 || true
        fi
        return 1
    fi
    echo "    Accepted (submission ${id})."
}

# Fails unless Gatekeeper accepts $2 as notarized Developer ID content; $1 is the spctl assessment type.
assess_notarized() {
    local type="$1"
    local path="$2"
    local output
    local args=(--assess --type "${type}" --verbose=4)
    if [[ "${type}" == "open" ]]; then
        args+=(--context context:primary-signature)
    fi
    if ! output="$(spctl "${args[@]}" "${path}" 2>&1)"; then
        echo "Error: Gatekeeper rejected ${path}:" >&2
        echo "${output}" >&2
        return 1
    fi
    if [[ "${output}" != *"source=Notarized Developer ID"* ]]; then
        echo "Error: Gatekeeper accepted ${path} but not as notarized Developer ID content:" >&2
        echo "${output}" >&2
        return 1
    fi
    echo "    Gatekeeper: $(basename "${path}") accepted (Notarized Developer ID)."
}

# --- App -------------------------------------------------------------------------------------------------------

"${ROOT_DIR}/Scripts/build-app.sh" release universal

APP_ZIP="${WORK_DIR}/Mac Cleaner.zip"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${APP_ZIP}"
notarize_file "${APP_ZIP}"

echo "==> Stapling app..."
xcrun stapler staple "${APP_BUNDLE}"
xcrun stapler validate "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

# --- DMG -------------------------------------------------------------------------------------------------------

"${ROOT_DIR}/Scripts/package-dmg.sh" --skip-build

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP_BUNDLE}/Contents/Info.plist")"
DMG_PATH="${ROOT_DIR}/build/Mac Cleaner-${VERSION}.dmg"
notarize_file "${DMG_PATH}"

echo "==> Stapling DMG..."
xcrun stapler staple "${DMG_PATH}"
xcrun stapler validate "${DMG_PATH}"

# --- Gatekeeper ------------------------------------------------------------------------------------------------

echo "==> Checking Gatekeeper..."
assess_notarized execute "${APP_BUNDLE}"
assess_notarized open "${DMG_PATH}"

mkdir -p "${MOUNT_POINT}"
hdiutil attach "${DMG_PATH}" -readonly -nobrowse -noautoopen -mountpoint "${MOUNT_POINT}" -quiet
xcrun stapler validate "${MOUNT_POINT}/Mac Cleaner.app"
assess_notarized execute "${MOUNT_POINT}/Mac Cleaner.app"
hdiutil detach "${MOUNT_POINT}" -quiet

echo "==> Notarized release ready: ${DMG_PATH}"
ls -lh "${DMG_PATH}"
