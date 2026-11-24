#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLT_DEV="/Library/Developer/CommandLineTools/Library/Developer"

if [[ -d "/Applications/Xcode.app" ]]; then
    swift test --package-path "${ROOT_DIR}/Packages/MacCleanerCore"
else
    DYLD_FRAMEWORK_PATH="${CLT_DEV}/Frameworks" \
    DYLD_LIBRARY_PATH="${CLT_DEV}/usr/lib" \
    swift test --package-path "${ROOT_DIR}/Packages/MacCleanerCore" \
        --disable-xctest --enable-swift-testing \
        -Xswiftc -F -Xswiftc "${CLT_DEV}/Frameworks" \
        -Xlinker -F -Xlinker "${CLT_DEV}/Frameworks" \
        -Xlinker -rpath -Xlinker "${CLT_DEV}/Frameworks" \
        -Xlinker -rpath -Xlinker "${CLT_DEV}/usr/lib"
fi
