#!/usr/bin/env bash
# Installs the app bundle into a folder, launches it, and checks that it stays running with a window.
# Usage: smoke-test.sh <app bundle> [install folder, default: a temporary one]
set -euo pipefail

SOURCE_APP="${1:?Usage: smoke-test.sh <app bundle> [install folder]}"
INSTALL_DIR="${2:-$(mktemp -d "${TMPDIR:-/tmp}/mac-cleaner-smoke.XXXXXX")}"
APP="${INSTALL_DIR}/$(basename "${SOURCE_APP}")"
BINARY="${APP}/Contents/MacOS/MacCleaner"

if [[ -e "${APP}" ]]; then
    echo "error: ${APP} already exists." >&2
    exit 1
fi
ditto "${SOURCE_APP}" "${APP}"
codesign --verify --deep --strict "${APP}"

open -n "${APP}"
sleep 10
# pwd -P: the process reports /private/var/..., not /var/...
PID="$(pgrep -f "$(cd "$(dirname "${BINARY}")" && pwd -P)/MacCleaner" | head -n 1 || pgrep -f "${BINARY}" | head -n 1 || true)"
if [[ -z "${PID}" ]]; then
    echo "error: the app is not running 10 seconds after launch." >&2
    exit 1
fi

WINDOWS="$(swift - "${PID}" <<'SWIFT'
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments.last!)!
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
let sizes = list.filter { $0[kCGWindowOwnerPID as String] as? Int == pid && $0[kCGWindowLayer as String] as? Int == 0 }
    .compactMap { $0[kCGWindowBounds as String] as? [String: Double] }
    .filter { ($0["Width"] ?? 0) > 300 && ($0["Height"] ?? 0) > 200 }
print(sizes.count)
SWIFT
)"
kill "${PID}"
if [[ "${WINDOWS}" == "0" ]]; then
    echo "error: the app is running but shows no window." >&2
    exit 1
fi
echo "==> $(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP}/Contents/Info.plist") launched (PID ${PID}, ${WINDOWS} window(s))."
