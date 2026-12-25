#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
Scripts/lint.sh
PYTHONPATH="Relay:Cue/Resources/Helpers" python3 -B -m unittest discover -s Tests/Python

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcodebuild -quiet -project Cue.xcodeproj -scheme Cue -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$work/build" build

products="$work/build/Build/Products/Debug"
app="$products/Cue.app"
probe="$work/LocalizationTests.app/Contents"
mkdir -p "$probe/MacOS"
cp "$app/Contents/Info.plist" "$probe/Info.plist"
ln -s "$app/Contents/Resources" "$probe/Resources"
xcrun swiftc Tests/Swift/LocalizationTests.swift -o "$probe/MacOS/Cue"
for language in en fr; do
    "$probe/MacOS/Cue" -AppleLanguages "($language)" "$language"
done

transcript=Cue/Features/Discussions/Transcript
set -- "$transcript/DiagramRenderer.swift" "$transcript/NativeGraphParser.swift" \
    "$transcript/NativeUMLParser.swift" "$transcript/NativeDiagramDrawing.swift"
target="$(uname -m)-apple-macos15.0"

# Run the model harness with the same bundled relay as the application.
mkdir -p "$work/Contents"
ln -s "$app/Contents/Resources" "$work/Contents/Resources"

xcrun swiftc -target "$target" -parse-as-library -I "$products" \
    "$app/Contents/MacOS/Cue.debug.dylib" -Xlinker -rpath -Xlinker "$app/Contents/MacOS" \
    Tests/Swift/DiscussionModelTests.swift -o "$work/discussions"
"$work/discussions"

xcrun swiftc -target "$target" -parse-as-library -I "$products" \
    "$app/Contents/MacOS/Cue.debug.dylib" -Xlinker -rpath -Xlinker "$app/Contents/MacOS" \
    Tests/Swift/MessageArrivalTests.swift -o "$work/arrival"
mkdir -p "$work/arrival-home"
HOME="$work/arrival-home" CFFIXED_USER_HOME="$work/arrival-home" "$work/arrival" "$work/arrival-home"

xcrun swiftc -target "$target" "$@" "$transcript/TranscriptMedia.swift" \
    Tests/Swift/TranscriptMediaTests.swift -o "$work/media"
"$work/media"

xcrun swiftc -target "$target" "$@" \
    Tests/Swift/DiagramRendererTests.swift -o "$work/diagrams"
"$work/diagrams"

xcrun swiftc -target "$target" -parse-as-library -I "$products" \
    "$app/Contents/MacOS/Cue.debug.dylib" -Xlinker -rpath -Xlinker "$app/Contents/MacOS" \
    Tests/Swift/SkillRunTests.swift -o "$work/skills"
"$work/skills"

xcrun swiftc -target "$target" -parse-as-library -I "$products" \
    "$app/Contents/MacOS/Cue.debug.dylib" -Xlinker -rpath -Xlinker "$app/Contents/MacOS" \
    Tests/Swift/MockupTests.swift -o "$work/mockups"
"$work/mockups"
