#!/bin/bash
# Rebuild against Meta idb revision eaf0f0c4f44bcc9f95d3e3f651d663f7df5e0460.
# Pass the extracted source directory. Requires Xcode and XcodeGen.
set -eu
src=$(cd "$(dirname "$0")" && pwd)
idb=$(cd "${1:?Pass the path to the idb source at eaf0f0c4f44bcc9f95d3e3f651d663f7df5e0460}" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
(cd "$idb" && xcodegen generate && python3 -m CI.xcodegen_headers FBSimulatorControl.xcodeproj/project.pbxproj)
xcodebuild -quiet -project "$idb/FBSimulatorControl.xcodeproj" -scheme FBSimulatorControl \
    -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$work/Build" ARCHS=arm64 build
lib="$work/Build/Build/Products/Release"
bundle="$work/CueSurface.xpc"
mkdir -p "$bundle/Contents/MacOS"
xcrun --sdk macosx swiftc -swift-version 5 -O -target arm64-apple-macos15.0 -module-name CueSurface \
        "$src/../../../Features/Simulator/SimulatorSurfaceProtocol.swift" "$src/main.swift" -o "$bundle/Contents/MacOS/CueSurface" \
        -I "$lib" -I "$idb/FBControlCoreObjC/include" -I "$idb/ZstdDecompress/include" -I "$idb/PrivateHeaders" \
        -Xcc -I"$lib/include" -L "$lib" -lFBSimulatorControl -lFBSimulatorBridgeProtocol -lFBControlCore \
        -lFBControlCoreObjC -lSimulatorIPC -Xlinker -ObjC \
        -Xlinker -weak_library -Xlinker "$idb/PrivateHeaders/CoreSimulator/CoreSimulator.tbd" \
        -Xlinker -weak_library -Xlinker "$idb/PrivateHeaders/AccessibilityPlatformTranslation/AccessibilityPlatformTranslation.tbd"
strip -x "$bundle/Contents/MacOS/CueSurface"
cp "$src/Info.plist" "$bundle/Contents/"
codesign --force -s - "$bundle"
ditto "$bundle" "$src/../CueSurface.xpc"
