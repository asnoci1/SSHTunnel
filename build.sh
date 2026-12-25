#!/bin/bash
set -eu
cd "$(dirname "$0")"
destination=/Applications/SSHTunnel.app
if [[ -e "$destination" ]]; then
    identifier=$(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")
    if [[ "$identifier" != local.wkx.SSHTunnel || -L "$destination" ]]; then
        echo "安装位置已有其他应用或符号链接，已停止更新。" >&2
        exit 1
    fi
fi

stage=$(mktemp -d /Applications/.SSHTunnel-build.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
app="$stage/SSHTunnel.app"
bundle="$app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Helpers"
cache="${TMPDIR:-/tmp}/tunnel-cache"
swiftc -module-cache-path "$cache" Sources/*.swift -o "$bundle/MacOS/SSHTunnel"
swiftc -module-cache-path "$cache" Ask.swift -o "$bundle/Helpers/ssh-askpass"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SSHTunnel</string>
<key>CFBundleName</key><string>SSHTunnel</string>
<key>CFBundleIdentifier</key><string>local.wkx.SSHTunnel</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$bundle/Helpers/ssh-askpass"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

# Swap complete bundles on the same volume so a failed build leaves the installed app usable.
swift -module-cache-path "$cache" - "$app" "$destination" <<'SWIFT'
import Darwin

let source = CommandLine.arguments[1]
let destination = CommandLine.arguments[2]
let flags = access(destination, F_OK) == 0 ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(source, destination, UInt32(flags)) == 0 else {
    perror("安装 SSHTunnel 失败")
    exit(1)
}
SWIFT
echo "已安装 $destination"
