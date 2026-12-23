#!/bin/zsh
# build.sh CONTENTS_DIR SIGNING_IDENTITY   adds the extension to an app bundle
# build.sh --tool OUT                      builds the command-line renderer used by tests
set -e
export PATH=$HOME/.blood/bin:$PATH
cd ${0:A:h}
mkdir -p ../dist/obj
blood build preview.page_make -o ../dist/obj/libpreview.a --emit staticlib --release 2>&1 | grep -v "^  hint"
FLAGS=(-fobjc-arc -O2 -mmacosx-version-min=15.0 extension.m ../dist/obj/libpreview.a -framework Foundation -framework QuickLookUI -framework UniformTypeIdentifiers)
if [ "$1" = "--tool" ]; then clang -DWR_TOOL $FLAGS -o "$2"; exit; fi
X="$1/PlugIns/WriterPreview.appex/Contents"
mkdir -p "$X/MacOS" "$X/Resources"
clang $FLAGS -fapplication-extension -e _NSExtensionMain -o "$X/MacOS/WriterPreview"
cp Info.plist "$X/Info.plist"
cp page.css "$X/Resources/page.css"
codesign --force --options runtime --entitlements entitlements.plist --sign "$2" "$1/PlugIns/WriterPreview.appex"
