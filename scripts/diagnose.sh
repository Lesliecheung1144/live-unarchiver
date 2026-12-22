#!/bin/bash
echo "DIAG SDKROOT=$SDKROOT SYMROOT=$SYMROOT OBJROOT=$OBJROOT BUILT=$BUILT_PRODUCTS_DIR"
find "$SYMROOT" -name "*.swiftmodule" 2>/dev/null | head -20
INCLUDES=""
for d in $(find "$SYMROOT" -name "*.swiftmodule" 2>/dev/null | xargs -n1 dirname | sort -u); do INCLUDES="$INCLUDES -I $d"; done
for d in $(find "$OBJROOT" -name "*.swiftmodule" 2>/dev/null | xargs -n1 dirname | sort -u); do INCLUDES="$INCLUDES -I $d"; done
echo "DIAG INCLUDES=$INCLUDES"
xcrun swiftc -typecheck -sdk "$SDKROOT" -target arm64-apple-ios16.0 $INCLUDES \
  "$SRCROOT/LiveUnarchiver/ZipFix.swift" \
  "$SRCROOT/LiveUnarchiver/Extractor.swift" \
  "$SRCROOT/LiveUnarchiver/Compressor.swift" \
  "$SRCROOT/LiveUnarchiver/ContentView.swift" \
  "$SRCROOT/LiveUnarchiver/LiveUnarchiverApp.swift" 2>&1 | head -60 | while IFS= read -r line; do
    echo "::error::$line"
  done
exit 0
