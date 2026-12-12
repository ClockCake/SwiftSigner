#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
app=build/Build/Products/Release-iphoneos/SwiftSigner.app
stage=$(mktemp -d "$PWD/build/unsigned.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
cp -R "$app" "$stage/Payload/"
cd "$stage"

# 1.3.1 等旧签名器仅处理 Payload。等有两份授权的描述文件再将扩展放回 PlugIns。
plugins=Payload/SwiftSigner.app/PlugIns
mv "$plugins/PlumeTunnel.appex" ./
rmdir "$plugins"
plutil -convert xml1 PlumeTunnel.appex/Info.plist
zip -qry PlumeTunnel.zip PlumeTunnel.appex
zip -qry SwiftSigner-unsigned.ipa Payload PlumeTunnel.zip
mv SwiftSigner-unsigned.ipa ../../SwiftSigner-unsigned.ipa
