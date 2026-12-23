#!/bin/zsh
# Builds "Writer Blood.app" into dist/, signed with your Apple Development identity (or ad hoc).
set -e
export PATH=$HOME/.blood/bin:$PATH
cd ${0:A:h}
APP="dist/Writer Blood.app"
C="$PWD/$APP/Contents"
mkdir -p "$C/MacOS" "$C/Resources"
blood build writer.main -o "$C/MacOS/writer" --release 2>&1 | grep -v "^  hint"
cp mac/Info.plist "$C/Info.plist"
cp mac/icon.icns "$C/Resources/icon.icns"
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
[ -f quicklook/build.sh ] && quicklook/build.sh "$C" "${ID:--}"
codesign --force --options runtime --sign "${ID:--}" "$APP"
codesign --verify --strict "$APP" && du -sh "$APP"
