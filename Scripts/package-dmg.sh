#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${ROOT_DIR}/build/Mac Cleaner.app"

"${ROOT_DIR}/Scripts/build-app.sh" release universal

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

echo "==> Creating compressed DMG at ${DMG_PATH}..."
hdiutil create \
    -volname "Mac Cleaner" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "${DMG_PATH}"

echo "==> Verifying DMG..."
hdiutil verify "${DMG_PATH}"

echo "==> Created: ${DMG_PATH}"
ls -lh "${DMG_PATH}"
