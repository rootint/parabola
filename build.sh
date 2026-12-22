#!/bin/zsh
# Builds Parabola.app next to this script.
set -e
cd "${0:A:h}"
app=Parabola.app/Contents
mkdir -p $app/MacOS
swiftc -O -swift-version 5 -target arm64-apple-macos15.4 Sources/*.swift -o $app/MacOS/Parabola
cp Info.plist $app/Info.plist
mkdir -p $app/Resources && cp -R Resources/ $app/Resources/
codesign --force --sign - Parabola.app
# Tells macOS what this build can open, so it can be the default browser.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PWD/Parabola.app"
echo "Built ${PWD}/Parabola.app"
