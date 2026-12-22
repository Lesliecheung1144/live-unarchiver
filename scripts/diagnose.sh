#!/bin/bash
ls "$BUILT_PRODUCTS_DIR" | while IFS= read -r f; do echo "::error::PROD $f"; done
xcrun swiftc -typecheck -sdk "$SDKROOT" -target arm64-apple-ios16.0 \
  -I "$BUILT_PRODUCTS_DIR" -F "$BUILT_PRODUCTS_DIR" \
  -I "$OBJROOT/UninstalledProducts/iphoneos" -F "$OBJROOT/UninstalledProducts/iphoneos" \
  "$SRCROOT/LiveUnarchiver/ZipFix.swift" \
  "$SRCROOT/LiveUnarchiver/Extractor.swift" \
  "$SRCROOT/LiveUnarchiver/Compressor.swift" \
  "$SRCROOT/LiveUnarchiver/ContentView.swift" \
  "$SRCROOT/LiveUnarchiver/LiveUnarchiverApp.swift" 2>&1 | grep -E "error:|warning: .*never|expression too complex" | head -40 | while IFS= read -r line; do
    echo "::error::$line"
  done
exit 0
