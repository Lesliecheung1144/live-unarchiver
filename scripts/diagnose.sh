#!/bin/bash
find "$OBJROOT" -name "*.modulemap" 2>/dev/null | head -20 | while IFS= read -r f; do echo "::error::MM $f"; done
ls "$SRCROOT/build/SourcePackages/checkouts" 2>/dev/null | while IFS= read -r f; do echo "::error::CO $f"; done
MMDIRS=$(find "$OBJROOT" -name "*.modulemap" 2>/dev/null | xargs -n1 dirname | sort -u)
ARGS=""
for d in $MMDIRS; do ARGS="$ARGS -Xcc -I$d"; done
for d in $(find "$SRCROOT/build/SourcePackages/checkouts" -maxdepth 4 -type d \( -name include -o -name SSZipArchive -o -name lib \) 2>/dev/null); do ARGS="$ARGS -Xcc -I$d"; done
echo "::error::ARGS $ARGS"
xcrun swiftc -typecheck -sdk "$SDKROOT" -target arm64-apple-ios16.0 \
  -I "$BUILT_PRODUCTS_DIR" $ARGS \
  "$SRCROOT/LiveUnarchiver/ZipFix.swift" \
  "$SRCROOT/LiveUnarchiver/Extractor.swift" \
  "$SRCROOT/LiveUnarchiver/Compressor.swift" \
  "$SRCROOT/LiveUnarchiver/ContentView.swift" \
  "$SRCROOT/LiveUnarchiver/LiveUnarchiverApp.swift" 2>&1 | grep -E "error:" | head -40 | while IFS= read -r line; do
    echo "::error::$line"
  done
exit 0
