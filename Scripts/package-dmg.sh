#!/usr/bin/env bash
# Packages build/Mac Cleaner.app into build/Mac Cleaner-<version>.dmg with an /Applications symlink.
# Usage: package-dmg.sh [--skip-build]
#   --skip-build  package the existing build/Mac Cleaner.app (for example after stapling) instead of rebuilding it.
# With a Developer ID Application identity configured, the DMG itself is signed with a secure timestamp.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${ROOT_DIR}/build/Mac Cleaner.app"

# shellcheck source=signing-common.sh
source "${ROOT_DIR}/Scripts/signing-common.sh"

# Resolve the identity first so a missing or ambiguous certificate fails before packaging.
resolve_signing_identity_vars "${ROOT_DIR}"

SKIP_BUILD=0
for arg in "$@"; do
    case "${arg}" in
        --skip-build) SKIP_BUILD=1 ;;
        *)
            echo "Usage: $(basename "$0") [--skip-build]" >&2
            exit 2
            ;;
    esac
done

if [[ "${SKIP_BUILD}" == "0" ]]; then
    "${ROOT_DIR}/Scripts/build-app.sh" release universal
fi

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "Error: expected app bundle at ${APP_BUNDLE}" >&2
    exit 1
fi

codesign --verify --deep --strict "${APP_BUNDLE}"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP_BUNDLE}/Contents/Info.plist")"
if [[ -z "${VERSION}" ]]; then
    echo "Error: CFBundleShortVersionString missing from ${APP_BUNDLE}/Contents/Info.plist" >&2
    exit 1
fi

DMG_PATH="${ROOT_DIR}/build/Mac Cleaner-${VERSION}.dmg"
rm -f "${DMG_PATH}"

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-cleaner-dmg.XXXXXX")"
cleanup() {
    rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

ditto "${APP_BUNDLE}" "${STAGING_DIR}/Mac Cleaner.app"
ln -s /Applications "${STAGING_DIR}/Applications"
cp "${ROOT_DIR}/LICENSE" "${STAGING_DIR}/LICENSE"

echo "==> Creating compressed DMG at ${DMG_PATH}..."
hdiutil create \
    -volname "Mac Cleaner" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "${DMG_PATH}"

if is_developer_id_identity "${SIGNING_IDENTITY_NAME}"; then
    echo "==> Signing DMG with '${SIGNING_IDENTITY_NAME}'..."
    codesign --force --timestamp --sign "${SIGNING_IDENTITY_REF}" "${DMG_PATH}"
    codesign --verify --strict "${DMG_PATH}"
fi

echo "==> Verifying DMG..."
hdiutil verify "${DMG_PATH}"

echo "==> Created: ${DMG_PATH}"
ls -lh "${DMG_PATH}"
