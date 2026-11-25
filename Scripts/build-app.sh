#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${1:-release}"
ARCH_MODE="${2:-universal}"

# shellcheck source=signing-common.sh
source "${ROOT_DIR}/Scripts/signing-common.sh"

# Resolve the identity before building so a missing or ambiguous certificate fails fast.
resolve_signing_identity_vars "${ROOT_DIR}"
TIMESTAMP_FLAG="$(timestamp_flag_for_identity "${SIGNING_IDENTITY_NAME}")"

APP_BUNDLE="${ROOT_DIR}/build/Mac Cleaner.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
LAUNCHDAEMONS_DIR="${CONTENTS_DIR}/Library/LaunchDaemons"

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}/en.lproj" "${LAUNCHDAEMONS_DIR}"

if [[ "${ARCH_MODE}" == "universal" ]]; then
    echo "==> Building MacCleaner and MacCleanerHelper (${CONFIGURATION}, x86_64)..."
    swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --arch x86_64
    X86_BIN="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --arch x86_64 --show-bin-path)"

    echo "==> Building MacCleaner and MacCleanerHelper (${CONFIGURATION}, arm64)..."
    swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --arch arm64
    ARM_BIN="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --arch arm64 --show-bin-path)"

    echo "==> Creating universal Mach-O binaries with lipo..."
    lipo -create "${X86_BIN}/MacCleaner" "${ARM_BIN}/MacCleaner" -output "${MACOS_DIR}/MacCleaner"
    lipo -create "${X86_BIN}/MacCleanerHelper" "${ARM_BIN}/MacCleanerHelper" -output "${MACOS_DIR}/MacCleanerHelper"
else
    echo "==> Building MacCleaner and MacCleanerHelper (${CONFIGURATION}, native)..."
    swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}"
    BIN_PATH="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --show-bin-path)"
    cp "${BIN_PATH}/MacCleaner" "${MACOS_DIR}/MacCleaner"
    cp "${BIN_PATH}/MacCleanerHelper" "${MACOS_DIR}/MacCleanerHelper"
fi

cp "${ROOT_DIR}/MacCleaner/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${ROOT_DIR}/MacCleaner/Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
cp "${ROOT_DIR}/MacCleanerHelper/com.sajad.MacCleaner.Helper.plist" "${LAUNCHDAEMONS_DIR}/com.sajad.MacCleaner.Helper.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

# Compile Localizable.xcstrings into en.lproj/Localizable.strings for CLI builds without Xcode's xcstringstool.
python3 - "${ROOT_DIR}/MacCleaner/Resources/Localizable.xcstrings" "${RESOURCES_DIR}/en.lproj/Localizable.strings" <<'PY'
import json, sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, "r", encoding="utf-8") as f:
    catalog = json.load(f)

def escape_strings_val(s: str) -> str:
    return (
        s.replace("\\", "\\\\")
         .replace('"', '\\"')
         .replace("\n", "\\n")
         .replace("\r", "\\r")
         .replace("\t", "\\t")
    )

lines = []
for key, entry in sorted(catalog.get("strings", {}).items()):
    loc = entry.get("localizations", {}).get("en", {}).get("stringUnit", {}).get("value", key)
    lines.append(f'"{escape_strings_val(key)}" = "{escape_strings_val(loc)}";')

with open(dst, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY
plutil -convert binary1 "${RESOURCES_DIR}/en.lproj/Localizable.strings"

echo "==> Signing bundle with identity '${SIGNING_IDENTITY_NAME}'..."
codesign --force --options runtime "${TIMESTAMP_FLAG}" \
    --entitlements "${ROOT_DIR}/MacCleanerHelper/MacCleanerHelper.entitlements" \
    --sign "${SIGNING_IDENTITY_REF}" \
    "${MACOS_DIR}/MacCleanerHelper"

codesign --force --options runtime "${TIMESTAMP_FLAG}" \
    --entitlements "${ROOT_DIR}/MacCleaner/Resources/MacCleaner.entitlements" \
    --sign "${SIGNING_IDENTITY_REF}" \
    "${APP_BUNDLE}"

codesign --verify --deep --strict "${APP_BUNDLE}"

if ! is_adhoc_identity "${SIGNING_IDENTITY_NAME}"; then
    verify_matching_team_ids "${APP_BUNDLE}" "${MACOS_DIR}/MacCleanerHelper"
fi
if is_developer_id_identity "${SIGNING_IDENTITY_NAME}"; then
    verify_no_get_task_allow "${APP_BUNDLE}" "${MACOS_DIR}/MacCleanerHelper"
fi

echo "==> Built: ${APP_BUNDLE}"
lipo -info "${MACOS_DIR}/MacCleaner"
lipo -info "${MACOS_DIR}/MacCleanerHelper"
