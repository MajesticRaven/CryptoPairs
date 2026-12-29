#!/bin/bash
set -eu
cd "$(dirname "$0")/.."

test_build_dir=$(mktemp -d "${TMPDIR:-/tmp}/cryptopairs-checks.XXXXXX")
trap 'rm -rf "$test_build_dir"' EXIT

for check in Tests/*Checks.swift; do
    sources=(Shared/*.swift Shared/Localization/*.swift)
    set --
    case "$check" in
        Tests/LocalizationChecks.swift)
            bundle="$test_build_dir/Translations.bundle"
            mkdir -p "$bundle/Contents/Resources"
            cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.cryptopairs.localization-checks</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
</dict></plist>
PLIST
            xcrun xcstringstool compile Shared/Localization/Translations.xcstrings --output-directory "$bundle/Contents/Resources"
            set -- "$bundle"
            ;;
        Tests/AuditChecks.swift) sources+=(Tests/Audit/*.swift CryptoPairsApp/PriceStore.swift) ;;
        Tests/PriceStoreChecks.swift) sources+=(CryptoPairsApp/PriceStore.swift) ;;
        Tests/WidgetChecks.swift) sources=(CryptoPairsWidget/WidgetLayout.swift) ;;
    esac
    name=$(basename "$check" .swift)
    echo "$name"
    xcrun swiftc -swift-version 6 -module-cache-path "$test_build_dir/modules" \
        "${sources[@]}" "$check" -o "$test_build_dir/$name"
    "$test_build_dir/$name" "$@"
done
