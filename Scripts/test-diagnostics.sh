#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
EXT="so"
[[ "$(uname -s)" == "Darwin" ]] && EXT="dylib"
swiftc -swift-version 6 -emit-module -emit-library -module-name CellUse Sources/CellUse/*.swift -o "$tmp/libCellUse.$EXT" -emit-module-path "$tmp/CellUse.swiftmodule"
swiftc -swift-version 6 -I "$tmp" -L "$tmp" -lCellUse -emit-module -emit-library -module-name SkydiveDeepSeek Sources/SkydiveDeepSeek/*.swift -o "$tmp/libSkydiveDeepSeek.$EXT" -emit-module-path "$tmp/SkydiveDeepSeek.swiftmodule"
cat > "$tmp/check.swift" <<'SWIFT'
import Foundation
import SkydiveDeepSeek
@main struct Check {
    @MainActor static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let d = GlideDiagnostics(directory: dir)
        let now = ProcessInfo.processInfo.systemUptime
        d.start(at: now, tappedAt: now - 1.25)
        d.firstSound()
        d.render(since: now, skipped: true, settleLimit: true)
        d.input(frames: 48000, forwarded: 47000, signal: true, status: -50)
        d.route(muted: false, builtIn: true, recordingOnly: true, signal: true)
        d.restartedAudio()
        d.render(since: now, skipped: true, moving: true)
        d.tapFrame(delay: 0.25)
        d.batch()
        d.navigationFrame(delay: 0.75)
        d.navigationTimeout()
        d.connected()
        d.sharing(true)
        d.frame(age: 0.100)
        d.frame(age: 0.200)
        d.tick(unavailable: true)
        d.record(.init(command: "type_text"), .accepted, since: now)
        d.record(.init(command: "SECRET_TOOL"), .unsupported, since: now)
        var ledger = DeepSeekUsageLedger()
        ledger.recordChatUsage(promptTokens: 1000, completionTokens: 120, cacheHitTokens: 600, cacheMissTokens: 400, reasoningTokens: 40, latencyMs: 320)
        d.recordDeepSeekUsage(ledger, effort: .low, voiceProvider: .deepseekAll)
        d.serviceError(code: "rate_limited", arrival: now)
        d.interruption()
        d.sharing(false)
        d.finish(.stopped)
        let r = GlideDiagnostics(directory: dir).load()!
        precondition(r.phoneSetupMs == 1250 && (r.firstSoundMs ?? 0) >= 1250)
        precondition(r.deepSeek?.promptTokens == 1000 && r.deepSeek?.cacheHitTokens == 600)
        precondition(r.serviceCode == "rate_limited")
        precondition(r.accepted == 1 && r.declined == 1 && r.actionSuccessRate == 0.5)
        let data = try Data(contentsOf: dir.appendingPathComponent("last-run.json"))
        precondition(!String(decoding: data, as: UTF8.self).contains("SECRET"))
        try d.delete()
        precondition(d.history().isEmpty && d.load() == nil)
        print("DeepSeek diagnostics tests passed")
    }
}
SWIFT
swiftc -swift-version 6 -I "$tmp" -L "$tmp" -lCellUse -lSkydiveDeepSeek -Xlinker -rpath -Xlinker "$tmp" Examples/CellUseDemo/GlideDiagnostics.swift "$tmp/check.swift" -o "$tmp/check"
"$tmp/check" "$tmp/report"
