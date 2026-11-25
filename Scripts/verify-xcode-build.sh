#!/usr/bin/env bash
# Builds Mac Cleaner with xcodebuild and verifies the produced app bundle.
#
# Usage:
#   verify-xcode-build.sh                 Release build + Debug test run with Xcode, then verify the Release bundle.
#   verify-xcode-build.sh --skip-tests    Same, without the test run.
#   verify-xcode-build.sh --app <path>    Only verify an existing bundle (for example build/Mac Cleaner.app from
#                                         build-app.sh); Xcode-only checks such as Assets.car become optional.
#
# Bundle checks: executable and bundle identifiers, universal binaries, compiled asset catalog and app icon,
# compiled string catalog, embedded helper Info.plist section, helper entitlements and hardened runtime after
# CodeSignOnCopy, embedded LaunchDaemon plist, strict signature verification, and matching Team IDs when signed.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=signing-common.sh
source "${ROOT_DIR}/Scripts/signing-common.sh"

usage() {
    sed -n '4,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

MODE="xcode"
SKIP_TESTS=0
APP_BUNDLE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            MODE="bundle"
            APP_BUNDLE="$2"
            shift 2
            ;;
        --skip-tests)
            SKIP_TESTS=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

# --- Xcode build and tests -------------------------------------------------------------------------------------

if [[ "${MODE}" == "xcode" ]]; then
    DEVELOPER_DIR_PATH="$(xcode-select -p 2>/dev/null || true)"
    if [[ "${DEVELOPER_DIR_PATH}" != *.app/Contents/Developer ]] || ! xcodebuild -version >/dev/null 2>&1; then
        echo "Error: xcodebuild needs Xcode.app; the active developer directory is '${DEVELOPER_DIR_PATH:-none}'." >&2
        echo "       Install Xcode 26 or later, then run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
        echo "       To check a bundle built with Command Line Tools instead: $(basename "$0") --app \"build/Mac Cleaner.app\"" >&2
        exit 1
    fi
    xcodebuild -version

    DERIVED_DATA="${ROOT_DIR}/build/DerivedData"
    XCODEBUILD_ARGS=(
        -project "${ROOT_DIR}/MacCleaner.xcodeproj"
        -scheme MacCleaner
        -derivedDataPath "${DERIVED_DATA}"
        -destination "generic/platform=macOS"
    )

    echo "==> xcodebuild Release build..."
    xcodebuild "${XCODEBUILD_ARGS[@]}" -configuration Release build

    if [[ "${SKIP_TESTS}" == "0" ]]; then
        echo "==> xcodebuild Debug test (MacCleanerCoreTests)..."
        xcodebuild -project "${ROOT_DIR}/MacCleaner.xcodeproj" \
            -scheme MacCleaner \
            -derivedDataPath "${DERIVED_DATA}" \
            -destination "platform=macOS" \
            -configuration Debug \
            test
    fi

    APP_BUNDLE="${DERIVED_DATA}/Build/Products/Release/Mac Cleaner.app"
fi

# --- Bundle checks ---------------------------------------------------------------------------------------------

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "Error: app bundle not found at ${APP_BUNDLE}" >&2
    exit 1
fi

CONTENTS="${APP_BUNDLE}/Contents"
INFO_PLIST="${CONTENTS}/Info.plist"
MAIN_EXEC="${CONTENTS}/MacOS/MacCleaner"
HELPER="${CONTENTS}/MacOS/MacCleanerHelper"
RESOURCES="${CONTENTS}/Resources"
DAEMON_PLIST="${CONTENTS}/Library/LaunchDaemons/com.sajad.MacCleaner.Helper.plist"

FAILURES=0
pass() { echo "  ok    $1"; }
fail() { echo "  FAIL  $1" >&2; FAILURES=$((FAILURES + 1)); }
skip() { echo "  skip  $1"; }
check() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        pass "${description}"
    else
        fail "${description}"
    fi
}

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

plist_equals() {
    [[ "$(plist_value "$1" "$2")" == "$3" ]]
}

is_universal() {
    local archs
    archs=" $(lipo -archs "$1") "
    [[ "${archs}" == *" arm64 "* && "${archs}" == *" x86_64 "* ]]
}

# Every architecture slice of the helper must carry __TEXT,__info_plist with the helper bundle identifier.
helper_info_plist_embedded() {
    local arch
    for arch in $(lipo -archs "${HELPER}"); do
        otool -arch "${arch}" -s __TEXT __info_plist "${HELPER}" | grep -q -E '^[0-9a-f]+[[:space:]]' || return 1
    done
    launchctl plist __TEXT,__info_plist "${HELPER}" | grep -q '"CFBundleIdentifier" = "com.sajad.MacCleaner.Helper"'
}

entitlements_match_source() {
    local signed_json source_json
    signed_json="$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null)" || return 1
    source_json="$(plutil -convert json -o - "$2")" || return 1
    [[ -n "${signed_json}" && "${signed_json}" == "${source_json}" ]]
}

has_hardened_runtime() {
    codesign -dv "$1" 2>&1 | grep -q -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime'
}

assets_car_has_app_icon() {
    assetutil --info "${RESOURCES}/Assets.car" 2>/dev/null | grep -q '"Name" : "AppIcon"'
}

strings_file_valid() {
    local file="${RESOURCES}/en.lproj/Localizable.strings"
    [[ -s "${file}" ]] && plutil -lint "${file}"
}

daemon_program_exists() {
    local program
    program="$(plist_value "${DAEMON_PLIST}" BundleProgram)" || return 1
    [[ -x "${APP_BUNDLE}/${program}" ]]
}

echo "==> Verifying ${APP_BUNDLE}"

check "Info.plist CFBundleExecutable = MacCleaner" plist_equals "${INFO_PLIST}" CFBundleExecutable MacCleaner
check "Info.plist CFBundleIdentifier = com.sajad.MacCleaner" plist_equals "${INFO_PLIST}" CFBundleIdentifier com.sajad.MacCleaner
check "Info.plist LSMinimumSystemVersion = 26.0" plist_equals "${INFO_PLIST}" LSMinimumSystemVersion 26.0
check "Contents/MacOS/MacCleaner is executable" test -x "${MAIN_EXEC}"
check "Contents/MacOS/MacCleanerHelper is executable" test -x "${HELPER}"
check "MacCleaner is universal (arm64 + x86_64)" is_universal "${MAIN_EXEC}"
check "MacCleanerHelper is universal (arm64 + x86_64)" is_universal "${HELPER}"

if [[ -f "${RESOURCES}/Assets.car" ]]; then
    check "Assets.car contains AppIcon" assets_car_has_app_icon
elif [[ "${MODE}" == "xcode" ]]; then
    fail "Resources/Assets.car compiled by actool"
else
    skip "Resources/Assets.car (only produced by Xcode builds)"
fi
check "Resources/AppIcon.icns present" test -s "${RESOURCES}/AppIcon.icns"
check "Info.plist CFBundleIconName = AppIcon" plist_equals "${INFO_PLIST}" CFBundleIconName AppIcon
check "en.lproj/Localizable.strings compiled from Localizable.xcstrings" strings_file_valid

check "helper __TEXT,__info_plist embedded in every slice" helper_info_plist_embedded
check "helper signing identifier = com.sajad.MacCleaner.Helper" \
    bash -c 'codesign -dv "$1" 2>&1 | grep -qx "Identifier=com.sajad.MacCleaner.Helper"' _ "${HELPER}"
check "helper entitlements match MacCleanerHelper.entitlements" \
    entitlements_match_source "${HELPER}" "${ROOT_DIR}/MacCleanerHelper/MacCleanerHelper.entitlements"
check "app entitlements match MacCleaner.entitlements" \
    entitlements_match_source "${APP_BUNDLE}" "${ROOT_DIR}/MacCleaner/Resources/MacCleaner.entitlements"
check "helper signed with hardened runtime" has_hardened_runtime "${HELPER}"
check "app signed with hardened runtime" has_hardened_runtime "${APP_BUNDLE}"

check "LaunchDaemon plist embedded and identical to source" \
    cmp -s "${DAEMON_PLIST}" "${ROOT_DIR}/MacCleanerHelper/com.sajad.MacCleaner.Helper.plist"
check "LaunchDaemon BundleProgram points at an executable in the bundle" daemon_program_exists

check "codesign --verify --deep --strict" codesign --verify --deep --strict "${APP_BUNDLE}"

APP_TEAM="$(code_team_identifier "${APP_BUNDLE}")"
if [[ -n "${APP_TEAM}" && "${APP_TEAM}" != "not set" ]]; then
    check "app and helper share Team ID ${APP_TEAM}" verify_matching_team_ids "${APP_BUNDLE}" "${HELPER}"
else
    skip "Team ID match (ad-hoc signature)"
fi

if [[ "${FAILURES}" -gt 0 ]]; then
    echo "==> ${FAILURES} check(s) failed." >&2
    exit 1
fi
echo "==> All bundle checks passed."
