#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"
temp=$(mktemp -d "${TMPDIR:-/tmp}/appcleanup-check.XXXXXXXX")
trap '/bin/rm -rf -- "$temp"' EXIT
xcrun swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O \
    Sources/Core.swift Sources/SelectionRules.swift Sources/DirectoryReview.swift Sources/ProjectStorage.swift \
    Sources/Inventory.swift Sources/Cleanup.swift Sources/ForceQuit.swift Sources/LargeFiles.swift Sources/UpgradeAuthorization.swift \
    Verification/Fixtures.swift Verification/Verify.swift \
    -o "$temp/verify"
"$temp/verify" "$@"
