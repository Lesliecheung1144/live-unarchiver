#!/bin/bash
echo "::error::DIAG SYMROOT=$SYMROOT OBJROOT=$OBJROOT BUILD_DIR=$BUILD_DIR DERIVED=$DERIVED_FILE_DIR"
for base in "$SYMROOT" "$OBJROOT" "$BUILD_DIR" "$HOME/Library/Developer/Xcode/DerivedData"; do
  find "$base" -name "*.swiftmodule" 2>/dev/null | head -30 | while IFS= read -r f; do echo "::error::MOD $f"; done
done
INCLUDES=""
for d in $(find "$SYMROOT" "$OBJROOT" "$BUILD_DIR" "$HOME/Library/Developer/Xcode/DerivedData" -name "*.swiftmodule" 2>/dev/null | xargs -n1 dirname | sort -u); do INCLUDES="$INCLUDES -I $d"; done
# clang modules (ZipArchive/UnrarKit/libzstd) via modulemaps in SourcePackages checkouts
for mm in $(find "$HOME/Library/Developer/Xcode/DerivedData" "$BUILD_DIR/.." -name "module.modulemap" 2>/dev/null | head -40); do
  echo "::error::MM $mm"
done
xcrun swiftc -typecheck -sdk "$SDKROOT" -target arm64-apple-ios16.0 $INCLUDES \
  "$SRCROOT/LiveUnarchiver/ZipFix.swift" \
  "$SRCROOT/LiveUnarchiver/Extractor.swift" \
  "$SRCROOT/LiveUnarchiver/Compressor.swift" \
  "$SRCROOT/LiveUnarchiver/ContentView.swift" \
  "$SRCROOT/LiveUnarchiver/LiveUnarchiverApp.swift" 2>&1 | head -80 | while IFS= read -r line; do
    echo "::error::$line"
  done
exit 0
