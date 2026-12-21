#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
EXT="so"
[[ "$(uname -s)" == "Darwin" ]] && EXT="dylib"
swiftc -swift-version 6 -emit-module -emit-library -module-name CellUse Sources/CellUse/*.swift -o "$tmp/libCellUse.$EXT" -emit-module-path "$tmp/CellUse.swiftmodule"
swiftc -swift-version 6 -I "$tmp" -L "$tmp" -lCellUse -emit-module -emit-library -module-name SkydiveDeepSeek Sources/SkydiveDeepSeek/*.swift -o "$tmp/libSkydiveDeepSeek.$EXT" -emit-module-path "$tmp/SkydiveDeepSeek.swiftmodule"
cat >"$tmp/main.swift" <<'SWIFT'
import Foundation
import CellUse
import SkydiveDeepSeek
precondition(GlideCommand.local("Scroll down.") == .swipe(fromX:0.5,fromY:0.73,toX:0.5,toY:1.05-0.73,duration:0.5))
precondition(GlideCommand.local("press home") == .pressHome)
precondition(GlideCommand.local("TYPE Hello") == .typeText("Hello"))
precondition(GlideCommand.local("Type " + String(repeating:"x",count:33)) == nil)
precondition(GlideCommand.local("send email") == nil)
// Validate DeepSeek PhoneToolSchema parsing & safety rules.
let tap = try PhoneToolSchema.parse(DeepSeekToolCall(id: "t1", function: .init(name: "tap", arguments: #"{"x":0.2,"y":0.4}"#)))
precondition(tap.toPhoneAction() == .tap(x: 0.2, y: 0.4))
do { _ = try PhoneToolSchema.parse(DeepSeekToolCall(id: "t2", function: .init(name: "tap", arguments: #"{"x":1.2,"y":0.4}"#))); fatalError("Accepted out of bounds tap") } catch {}
do { _ = try PhoneToolSchema.parse(DeepSeekToolCall(id: "t3", function: .init(name: "type_text", arguments: #"{"text":"abc\n"}"#))); fatalError("Accepted newline") } catch {}
let home = try PhoneToolSchema.parse(DeepSeekToolCall(id: "t4", function: .init(name: "press_home", arguments: "{}")))
precondition(home.toPhoneAction() == .pressHome)
print("DeepSeek GlideCommand and tool validation checks passed")
SWIFT
swiftc -swift-version 6 -I "$tmp" -L "$tmp" -lCellUse -lSkydiveDeepSeek -Xlinker -rpath -Xlinker "$tmp" Examples/CellUseDemo/{GlideAgent,ScreenshotEncoder}.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
