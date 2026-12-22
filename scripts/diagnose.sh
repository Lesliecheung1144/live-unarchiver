#!/bin/bash
ARGS="-Xcc -I$OBJROOT/GeneratedModuleMaps-iphoneos"
for d in $(find "$SRCROOT/build/SourcePackages/checkouts" -maxdepth 5 -type d -name include 2>/dev/null); do ARGS="$ARGS -Xcc -I$d"; done
for d in $(find "$SRCROOT/build/SourcePackages/checkouts" -maxdepth 3 -type d \( -name SSZipArchive -o -name UnrarKit \) 2>/dev/null); do ARGS="$ARGS -Xcc -I$d"; done
xcrun swiftc -typecheck -sdk "$SDKROOT" -target arm64-apple-ios16.0 \
  -I "$BUILT_PRODUCTS_DIR" $ARGS \
  "$SRCROOT/LiveUnarchiver/ZipFix.swift" \
  "$SRCROOT/LiveUnarchiver/Extractor.swift" \
  "$SRCROOT/LiveUnarchiver/Compressor.swift" \
  "$SRCROOT/LiveUnarchiver/ContentView.swift" \
  "$SRCROOT/LiveUnarchiver/LiveUnarchiverApp.swift" 2>&1 | grep -E "error:" | head -25 | while IFS= read -r line; do
    echo "::error::$line"
  done
exit 0
