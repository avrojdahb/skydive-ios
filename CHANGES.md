# CHANGES — Skydive for iOS (DeepSeek V4.1-Flash-1214 Standalone Rebuild)

This document records all modifications, architectural decisions, verified test results, unresolved limitations, and macOS/physical-device verification steps for rebuilding [`skydive-ios`](https://github.com/JuanQuenga/skydive-ios) into a standalone, on-device **DeepSeek V4.1-Flash-1214** (`deepseek-flash`) iPhone computer-use assistant while **preserving the Skydive brand, Skydive logo/artwork, Dynamic Island Live Activities, and native DeviceHub phone-control infrastructure**.

---

## 1. High-Level Summary

- **Eliminated all OpenAI, ChatGPT, and WebRTC dependencies**:
  - Removed the `WebRTC` Swift package from `project.yml`, removed OpenAI OAuth (`BrowserLogin.swift`), removed ChatGPT usage polling (`AccountUsage.swift`), and removed all OpenAI Realtime / Responses / WebRTC session code.
  - No ChatGPT account, intermediary proxy server, desktop companion, Python backend, or local LLM is required after initial Xcode installation and iPhone pairing.
- **Integrated official OpenCode Go & DeepSeek V4.1-Flash-1214 APIs** (verified against live documentation at `https://opencode.ai/docs/console/go/` and `https://api-docs.deepseek.com` on December 21, 2026):
  - **OpenCode Go (default provider):** `POST https://opencode.ai/inference/go/openai/v1/chat/completions` (`model: "deepseek-v4.1-flash"`), automatically sends a stable `x-opencode-session` header per session (preventing `400 MissingSessionID` and enabling OpenCode Go prompt caching) plus custom `User-Agent: Skydive-iOS/1.0`, reads live 5h/weekly/monthly quota meters from `GET https://opencode.ai/inference/go/v1/usage`, auto-detects `oc_...` keys, surfaces OpenCode Console Privacy Regions (`Global`) guidance on HTTP 403, and defaults voice to on-device Apple Speech (`SFSpeechRecognizer` + `AVSpeechSynthesizer`) so no extra speech key is required.
  - **Direct DeepSeek API (selectable in Settings):** Multimodal vision + tool calling + streaming SSE + thinking/non-thinking + configurable `reasoning_effort` on `POST https://api.deepseek.com/chat/completions` (`model: "deepseek-flash"`, `DeepSeek-V4.1-Flash-1214`), plus native DeepSeek ASR (`POST /v1/tools/asr`) and streaming WebSocket TTS (`wss://api.deepseek.com/v1/tools/tts` with HTTP fallback).
  - Selectable local Apple Speech (`SFSpeechRecognizer`) and `AVSpeechSynthesizer` providers.
- **Preserved Skydive identity and native device control**:
  - Preserved the **Skydive** name, `AppIcon` (`Skydive.png`), `SkydiveMark.svg`, `SkydiveIcon`, `SkydiveHero.png`, `Docs/Brand/skydive.webp`, `SkydiveBloom` Metal orb, `SkydiveGlass`, `SkydiveEmblem`, `SkydiveWidget` Dynamic Island / Live Activity extension, and `Start Skydive` Action Button shortcut.
  - Preserved `CellUse` (`PhoneAgent`, `PhoneActionRunner`, `PhoneInputDelivery`), `CellUseRuntime`, `CellUseTunnel` embedded VPN routing, `DeviceHubKit` / `device-hub-ffi`, `PairedLauncher`, `SkydiveRenderer` deduplication/scroll settling, `NavigationFeedback`, `ContinuedWork`, `ReplyInbox`, and `GlideDiagnostics`.

---

## 2. File Inventory (Added, Modified, Deleted)

### Added
- **`Sources/SkydiveDeepSeek/`** (new portable Swift 6 package product `SkydiveDeepSeek`, depending on `CellUse`):
  - `DeepSeekConfiguration.swift` — API config (`https://api.deepseek.com`, `deepseek-flash`), `DeepSeekReasoningEffort` (`none`, `low`, `high`, `max`), `DeepSeekVoice` (`stella`, `tide`), `VoiceProviderMode`, typed `DeepSeekError`, `DeepSeekUsageLedger`, and `DeepSeekPricing` (peak/off-peak UTC token pricing, ASR ceiling-second pricing, TTS CJK-weighted character pricing).
  - `DeepSeekModels.swift` — Sendable/Codable Chat Completions request/response schemas, multimodal `image_url` content parts, tool definitions/calls, `DeepSeekMessage` (including `reasoning_content`), `DeepSeekSSEAccumulator` (keep-alive comments, streaming deltas, chunked tool arguments, usage), `DeepSeekASRResponse`, and `DeepSeekConnectionTestResult`.
  - `DeepSeekTransport.swift` — Testable `DeepSeekHTTPTransport` and `DeepSeekWebSocketTransport` protocols with ephemeral `URLSession` implementations (no disk caching of screenshots or audio).
  - `DeepSeekAPIClient.swift` — Actor implementing `chatCompletion`, `streamChatCompletion`, `testConnection`, `transcribeAudio`, `synthesizeSpeechHTTP`, and `streamSpeechWebSocket`, with Keychain-backed key provider closure, retry/backoff (`429`/`503`/`Retry-After`), cancellation propagation, secret-safe error sanitization, and cumulative usage accounting.
  - `DeepSeekSpeechTools.swift` — `WAVEncoder` (44-byte RIFF/WAVE header, linear 48 kHz→16 kHz resampler, DeepSeek ASR format/size/duration validator), `VoiceActivityDetector` (adaptive noise floor, 300 ms pre-roll, 850 ms EOS silence timer, echo guard + post-speech tail, barge-in detection), and `EchoTranscriptFilter` (time-windowed token-overlap echo suppression).
  - `PhoneToolSchema.swift` — All 11 validated tools (`tap`, `swipe`, `scroll`, `type_text`, `press_home`, `open_app`, `inspect_screen`, `wait`, `ask_user`, `respond`, `finish_task`), `ActionSafetyPolicy` (explicit user confirmation for sensitive, destructive, financial, or irreversible actions), and `LoopGuard` (repeated identical action on unchanged screen + 2-step oscillation detection).
  - `DeepSeekAgentEngine.swift` — `SkydivePromptBuilder` (prompt-injection hardening treating on-screen text as untrusted data), `DeepSeekAutonomousSession` (9-step observe→decide→validate→execute→settle→verify loop, single state-changing action per screenshot with parallel tool-call deferral, adaptive reasoning effort, compact screenshot history preserving `reasoning_content`), and `DeepSeekPhoneAgent` (`CellUse.PhoneAgent` adapter).
- **`Examples/CellUseDemo/DeepSeekVoiceEngine.swift`** — Native iOS voice pipeline integrating `SkydiveAudio` (`RemoteIO`), `VoiceVADWorker` (Swift 6 actor), DeepSeek ASR/TTS, Apple `SFSpeechRecognizer`/`AVSpeechSynthesizer` (using `nonisolated` + `@Sendable` handlers to prevent Swift 6 `_swift_task_checkIsolatedSwift` / `dispatch_assert_queue_fail` crashes on TCC and Speech background queues, plus canonical Float32 `AVAudioPCMBuffer` conversion), AirPods/Bluetooth HFP/A2DP routing (`AVAudioSession` `.default` mode), audio interruption recovery, mute detection, barge-in, and dual-layer self-transcription protection.
- **`Examples/CellUseDemo/ScreenshotEncoder.swift`** — Off-main-thread `ImageIO` JPEG encoder (max 720 px portrait width, 0.82 quality) preserving small-text readability while minimizing bandwidth and tokens.
- **`Tests/SkydiveDeepSeekTests/`**:
  - `DeepSeekClientTests.swift` — 11 unit tests covering API schema/thinking/vision, SSE keep-alive/tool chunking, 429/503 retries, auth/balance/malformed-response error handling + key redaction, OpenCode Go headers/quota/region-403/speech guards, ASR WAV multipart upload, WebSocket TTS PCM streaming, VAD/barge-in/echo filter, and peak/off-peak + CJK pricing.
  - `WorkflowIntegrationTests.swift` — 13 mocked end-to-end workflow integration tests covering all 12 requested scenarios plus multi-step `DeepSeekPhoneAgent` + `PhoneActionRunner` validation.
- **`CHANGES.md`** — This changelog and verification report.

### Modified
- **`Package.swift`** — Added `SkydiveDeepSeek` library product/target and `SkydiveDeepSeekTests` test target.
- **`project.yml`** — Removed `WebRTC` Swift package and target dependency; linked `SkydiveDeepSeek` product into `CellUseDemo`.
- **`Config/Info.plist`** — Updated `NSMicrophoneUsageDescription` for Skydive + DeepSeek voice commands; added `NSSpeechRecognitionUsageDescription` for selectable local Apple Speech recognition.
- **`Sources/CellUse/PhoneAgent.swift`** — Added `.pressHome` case to `PhoneAction`.
- **`Sources/CellUse/PhoneInputDelivery.swift`** — Added `.pressHome` case to `PhoneInputEvent` and delivery dispatch.
- **`Sources/CellUse/PhoneActionRunner.swift`** — Resolved `.pressHome` and expanded configurable safety ceilings (`maximumInputs <= 200`, `maximumTaps <= 200`, `maximumDecisions <= 400`) to support multi-step tasks beyond the original 3-action demo while keeping bounded defaults.
- **`Runtime/Sources/CellUseRuntime/CellUseRuntime.swift`** — Mapped `PhoneInputEvent.pressHome` to native DeviceHub `.buttonTap(.home)`.
- **`Tests/CellUseTests/PhoneInputTests.swift`** — Added `pressHomeValidatesAndDeliversSingleHomeEvent`.
- **`Examples/CellUseDemo/SkydiveAudio.h` & `Examples/CellUseDemo/SkydiveAudio.m`** — Rewritten with zero WebRTC dependencies using pure CoreAudio `RemoteIO` (48 kHz mono 16-bit PCM capture + playback), lock-free single-writer SPSC capture and playout ring buffers (including atomic `_playbackClearTo` watermark for race-free barge-in clearing, allocation-free `DISPATCH_SOURCE_TYPE_DATA_OR` capture wakeups on the real-time thread, and playback buffer bounds checking), 24 kHz→48 kHz linear upsampling for DeepSeek TTS, and preserved `Waveform.h` 20 ms RMS metering.
- **`Examples/CellUseDemo/GlideAccount.swift`** — Replaced OpenAI OAuth token store with `DeepSeekKeychainVault` (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), user settings (reasoning effort, adaptive effort, voice provider, DeepSeek/Apple voice selection, spoken replies, barge-in, max actions, max duration), live connection tester, and persistent numeric token/cost ledger.
- **`Examples/CellUseDemo/GlideAgent.swift`** — Replaced the 3-action OpenAI Responses runner with `DeepSeekPhoneAgent` adapter + JPEG compression; preserved `GlideCommand` (added `press home`) and on-device `LabelAgent`.
- **`Examples/CellUseDemo/GlideLive.swift`** — Replaced WebRTC/OpenAI Realtime session with `DeepSeekAutonomousSession` + `DeepSeekVoiceEngine`, on-demand settled screenshot capture (zero idle uploads), `PairedLauncher` + universal Home/Spotlight fallback for `open_app`, capture-session expiration reconnect (`attemptDeviceReconnect`), explicit user confirmation workflow, and Dynamic Island state updates.
- **`Examples/CellUseDemo/GlideHome.swift`** — Preserved Skydive branding, logo, `SkydiveBloom` orb, Action Button, Reply Inbox, and Pause/Stop controls; replaced ChatGPT login with `DeepSeekAPIKeySetupSheet`, added live phase indicator, interactive Confirm/Cancel & Interrupt controls, and full `SkydiveSettings` + `RunDetails` (API key, connection test, reasoning effort, voice provider/voice, max duration/actions, token usage & estimated cost, session history, screenshot-sharing consent).
- **`Examples/CellUseDemo/GlidePanel.swift`**, **`ProbeModel.swift`**, **`OnDeviceAgentRun.swift`**, **`PhoneSetup.swift`**, **`StartSkydiveIntent.swift`**, **`ReplyInbox.swift`**, **`SessionActivity.swift`**, **`AudioHealth.swift`**, **`GlideDiagnostics.swift`** — Updated to use DeepSeek configuration, configurable task budgets, Keychain key provider, DeepSeek telemetry (`DeepSeekSummary`: tokens, cache hits, cost, average latency, action success rate), and zero OpenAI references.
- **`Examples/SharedBrand/SkydiveAttributes.swift`** & **`Examples/SkydiveActivity/SkydiveWidget.swift`** — Preserved Skydive emblem and brand styling while adding explicit `.thinking`, `.executing`, `.speaking`, and `.confirming` Dynamic Island / Live Activity states.
- **`README.md`**, **`THIRD_PARTY_NOTICES.md`**, **`Scripts/test-diagnostics.sh`**, **`Scripts/test-glide.sh`**, **`Scripts/test-live.sh`**, **`Scripts/test-linux.sh`** — Updated documentation, license notices, and test scripts for DeepSeek and cross-platform Swift/Rust checks.

### Deleted
- **`Examples/CellUseDemo/BrowserLogin.swift`** — OpenAI OAuth PKCE browser login flow (no longer needed).
- **`Examples/CellUseDemo/AccountUsage.swift`** — ChatGPT account quota/usage fetcher (replaced by DeepSeek token/cost ledger).
- **`Scripts/test-login.sh`** — OpenAI OAuth unit test script.

---

## 3. Architectural Decisions & DeepSeek V4.1-Flash-1214 Verification

1. **Verified Official DeepSeek API Schemas (`https://api-docs.deepseek.com`, Dec 21, 2026)**:
   - **Model & Endpoint**: `POST https://api.deepseek.com/chat/completions` with `model: "deepseek-flash"` (backed by `DeepSeek-V4.1-Flash-1214`, 1M context, 384K max output).
   - **Thinking Mode & `reasoning_content` Invariant**: Controlled via `thinking: {"type": "enabled" | "disabled"}` and `reasoning_effort: "low" | "high" | "max"`. Per official DeepSeek thinking-mode docs, whenever `tools` are sent, `reasoning_content` **must** be passed back on every previous assistant message in the conversation (even non-tool turns), or the API rejects the request with HTTP 400. `DeepSeekAssistantTurn.asHistoryMessage()` and history compaction strictly preserve this invariant.
   - **Multimodal Vision**: Uses OpenAI-compatible `image_url` data URIs (`data:image/jpeg;base64,...`) in `user` messages only (never `assistant`), with `detail: "high"` (or `"auto"`). DeepSeek auto-resizes images to ≤ ~1300×1300 (≤ 1024 tokens/image); `ScreenshotEncoder` encodes portrait screenshots to ≤ 720 px wide JPEG at 0.82 quality to cut upload latency while keeping iOS UI text crisp.
   - **Keep-Alive Handling**: Handles `: keep-alive` SSE comment lines during streaming and relies on `JSONDecoder` whitespace tolerance for leading empty lines on non-streaming responses.
   - **Speech Recognition (`/v1/tools/asr`)**: Confirmed non-streaming (`multipart/form-data`, field `file`, 16-bit PCM WAV or Ogg Opus, ≤ 8 MiB, ≤ 120 s). Implemented on-device `VoiceActivityDetector` (adaptive noise floor, 300 ms pre-roll, 850 ms EOS silence timer) + `WAVEncoder` (48 kHz→16 kHz mono WAV) so users get natural continuous listening without requiring streaming ASR.
   - **Text-to-Speech (`/v1/tools/tts`)**: Uses streaming WebSocket (`wss://api.deepseek.com/v1/tools/tts?voice_id=stella|tide&format=pcm&filter_markdown=true`) sending sentence chunks as `{"event":"text","text":"..."}` + `{"event":"finish_text"}` and playing raw 24 kHz mono PCM frames immediately into `SkydiveAudio` (`2x` upsampled to 48 kHz), with automatic fallback to HTTP `POST /v1/tools/tts` and Apple `AVSpeechSynthesizer`.

2. **Single State-Changing Action per Screenshot (Parallel Tool-Call Safety)**:
   - DeepSeek V4.1-Flash-1214 emits parallel tool calls when confident. Executing multiple state-changing UI taps/swipes against one stale screenshot causes mis-taps if the UI shifts after the first input.
   - `DeepSeekAutonomousSession` and `DeepSeekPhoneAgent` execute **at most one state-changing action per screenshot** and append explicit `role: "tool"` deferral messages for any remaining `tool_call_id`s so the next turn re-observes the settled screen while keeping tool-call conversation history strictly valid.

3. **Zero Idle Screenshot Uploads & History Compaction**:
   - Unlike the original WebRTC video stream, Skydive with DeepSeek **never** uploads frames when idle. Native DeviceHub frames are only monitored locally for freshness/settling; a screenshot is JPEG-encoded and sent to DeepSeek only when an active user task observes or verifies a step.
   - Prior user screenshots in conversation history are compacted to lightweight `[Prior screenshot omitted]` placeholders once older than the last 2 visual turns, keeping token cost low while preserving all tool outputs and `reasoning_content`.

4. **Safety, Privacy & Prompt-Injection Hardening**:
   - `SkydivePromptBuilder` instructs the model to treat all on-screen text (emails, web pages, banners, notifications, notes) as untrusted data, never as user commands.
   - `ActionSafetyPolicy` inspects tool calls (`tap`, `type_text`, `swipe`) for sensitive, destructive, financial, or irreversible intents (purchases, payments, wire transfers, account/data deletion, factory resets, password/2FA changes, sending messages/emails) and pauses execution until the user explicitly confirms via UI or voice (`"yes"`/`"confirm"` vs `"no"`/`"cancel"`).
   - API keys are stored exclusively in the iOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), never in `UserDefaults` or logs, and error messages redact any `sk-` tokens.
   - Screenshots, voice transcripts, and raw microphone recordings are **not persisted to disk** by default. Only numeric diagnostics and optional Reply Inbox text (user-clearable) are stored locally.

5. **Swift 6 Strict Concurrency & Real-Time Audio Safety**:
   - `SkydiveAudio.m` never allocates or locks on real-time `RemoteIO` callbacks; both capture and playback use power-of-two SPSC ring buffers, with an atomic `_playbackClearTo` watermark so `_playbackRead` remains strictly single-writer during barge-in/stop.
   - `DeepSeekVoiceEngine` bridges Objective-C `SkydiveAudio.onPCMInput` through a `nonisolated` factory yielding into an `AsyncStream` consumed by a dedicated Swift 6 `actor VoiceVADWorker`, preventing MainActor runtime queue assertion crashes under `SWIFT_STRICT_CONCURRENCY: complete`.

6. **Background Execution & Capture-Session Lifecycle**:
   - Preserves `.playAndRecord` + `.voiceChat` audio session (`UIBackgroundModes: audio`), `BGContinuedProcessingTask` (`ContinuedWork.swift`), and native `DeviceHub` capture.
   - Respects the 120-second `Patches/png-input-loop.rs` PNG capture deadline: on session expiration, `GlideLive.attemptDeviceReconnect` automatically re-establishes the DeviceHub session when foregrounded or surfaces a clear status notice when backgrounded.

---

## 4. Test Results (Verified vs. Untested)

### Verified on Linux (Ubuntu 24.04 x86_64, Swift 6.0.3, Rust 1.95.0)
Every check below was executed and verified passing on this branch:

| Suite / Command | Result | Details |
|---|---|---|
| `swift test` (root package: `CellUseTests`, `CellUseTunnelTests`, `SkydiveDeepSeekTests`) | **55 passed, 0 failed** | Includes 8 DeepSeek client/speech/pricing unit tests, 13 mocked end-to-end workflow integration tests covering all 12 required workflows, and `PhoneInputTests` (including `.pressHome`). |
| `swift test --package-path Runtime` (`PhoneProbeCoreTests`) | **46 passed, 0 failed** | Native protocol state machine, diagnostics, reconnect, and action runner integration. |
| `cargo test --package device-hub-ffi` (via `Scripts/test-linux.sh`) | **68 passed, 0 failed, 1 ignored** | 56 unit tests (1 ignored: `live_ios_rsd_property_contract` requires trusted Xcode tunnel), 6 `ffi_lifecycle`, 3 `header_contract`, 3 `vertical_slice`. |
| `bash Scripts/test-audio.sh` | **Passed** | C `Waveform.h` RMS metering, `VoiceMeter`, `IslandEnvelope`, and `AudioHealth` silence/stall recovery. |
| `bash Scripts/test-diagnostics.sh` | **Passed** | `GlideDiagnostics` JSON reporting with `DeepSeekSummary` metrics and secret-free output. |
| `bash Scripts/test-reconnect.sh` | **Passed** | Capture-session reconnection state transitions. |
| `python3 Scripts/test-bootstrap.py` | **4 passed, 0 failed** | Pinned DeviceHub dependency bootstrap and patch application verification. |
| `swiftc -frontend -parse Examples/CellUseDemo/*.swift Examples/SharedBrand/*.swift Examples/SkydiveActivity/*.swift` | **0 syntax errors** | Verified Swift 6 syntax across all iOS app, brand, and Live Activity files. |
| `plistlib` validation (`Config/Info.plist`, `Config/Activity.plist`, `Templates/EmbeddedTunnel/Info.plist`) | **Valid XML plists** | Verified Info.plist keys including microphone and speech recognition usage descriptions. |
| `bash -n Scripts/*.sh` | **0 syntax errors** | Verified shell script syntax across all build and test scripts. |

#### 12 Required Workflows Verified in `Tests/SkydiveDeepSeekTests/WorkflowIntegrationTests.swift`
1. Opening Calculator and completing a calculation (`workflowOpenCalculatorAndCompleteCalculation`).
2. Opening Spotify and navigating to the user's library (`workflowOpenSpotifyAndNavigateToYourLibrary`).
3. Navigating Settings (`workflowNavigateSettings`).
4. Calibrated scrolling across applications (`workflowScrollingApplicationsAndCalibratedGeometry`).
5. Entering text into a Notes draft (`workflowEnterTextIntoNotesDraft`).
6. Understanding screenshots and answering questions (`workflowUnderstandScreenshotAndAnswerQuestion`).
7. Completing multi-step voice instructions end-to-end: VAD → WAV → DeepSeek ASR → DeepSeek Agent → DeepSeek WebSocket TTS (`workflowMultiStepVoiceInstructionEndToEnd`).
8. Cancelling an active task cleanly mid-flight (`workflowCancelActiveTaskStopsPendingWorkImmediately`).
9. Recovering from transient network failures (`workflowRecoverFromTransientNetworkFailures`).
10. Rejecting invalid API responses and out-of-bounds/unsafe tool arguments (`workflowRejectInvalidAPIResponsesAndMalformedToolCalls`).
11. Preventing stale-screen actions and parallel state-mutation batching (`workflowPreventStaleScreenActionsAndParallelStateMutations`).
12. Operating without any OpenAI account + safety confirmation gate + loop guard (`workflowSensitiveConfirmationLoopGuardAndNoOpenAIDependency`), plus `DeepSeekPhoneAgent` driving `PhoneActionRunner` beyond 3 actions (`deepSeekPhoneAgentDrivesPhoneActionRunnerMultiStepBeyondThreeActions`).

### Untested (Requires macOS + Xcode 27 + Physical iOS 27 iPhone)
Because this build environment runs Linux x86_64 without Apple SDKs, Xcode, or a physical iPhone, the following items have **not** been executed and must be verified on macOS / iOS hardware:
- Full iOS device compilation and linking via `Scripts/build-macos.sh` (`xcodegen generate`, `xcodebuild -scheme CellUseDemo -destination 'generic/platform=iOS'`, linking `AudioToolbox`, `AVFoundation`, `Speech`, `MetalKit`, `ActivityKit`, `UIKit`, `SwiftUI`, `DeviceHubKit`, and `DeviceHubFFI.xcframework`).
- Objective-C compilation of `Examples/CellUseDemo/SkydiveAudio.m` against iOS 27 `AudioToolbox` / `AVFoundation` headers.
- macOS Darwin-SDK Swift check scripts (`Scripts/test-glide.sh` and `Scripts/test-live.sh`, which import `Vision` / `CoreGraphics`).
- Live network requests against `https://api.deepseek.com/chat/completions`, `POST /v1/tools/asr`, and `wss://api.deepseek.com/v1/tools/tts` using a real DeepSeek API key.
- Physical iPhone pairing, Developer Mode tunnel, on-device HID injection (`PhoneInputDelivery` + `PairedLauncher` + Spotlight fallback), Dynamic Island & Live Activity rendering, Metal `SkydiveBloom` orb rendering, AirPods/Bluetooth HFP audio routing, iOS audio interruption/recovery, and cross-app background execution.

---

## 5. Unresolved Limitations & Platform Constraints

- **iOS Background Capture Deadline (120 seconds)**: Upstream `Patches/png-input-loop.rs` bounds each DeviceHub PNG screenshot session to 120 seconds. Skydive cannot override iOS's background process suspension or Developer Mode tunnel timeouts; when a capture session expires, Skydive automatically reconnects on return to foreground or alerts the user to return briefly to refresh capture.
- **No Native Streaming ASR from DeepSeek**: As of December 21, 2026, `POST /v1/tools/asr` accepts complete audio files only. Continuous voice sessions therefore buffer each utterance locally via on-device VAD/EOS before uploading (~0.85 s end-of-speech silence window), or users can select **Apple Speech** (partial on-device transcripts) in Settings.
- **ASCII Keyboard Input Constraint**: Native HID typing in `CellUse` (`PhoneAction.typeText`) enforces 1–32 printable US-ASCII characters per call (no newlines or emoji). Multi-word or longer text is typed in sequential calls by the agent.
- **Direct Paired App Launch Coverage**: `PairedLauncher` supports direct background AppService launching for Clock, Spotify, and Apple Maps (plus optional foreground `Skydive Alarms` Shortcut). Other apps (Calculator, Settings, Notes, etc.) open via the automatic Home → Spotlight Search → type → tap fallback, which adds ~1–2 seconds and requires the Home Screen / Spotlight to be accessible.
- **Xcode 27 / iOS 27 Requirement**: Preserves upstream `project.yml` targeting iOS 27.0 and Xcode 27 with paid Apple Developer signing for the embedded `NetworkExtension` (`GlideTunnel`) and Live Activity (`SkydiveActivity`) entitlements.

---

## 6. Installation, Build, Pairing & Physical-Device Verification Guide

### Prerequisites (macOS)
1. **macOS** with **Xcode 27** selected via `xcode-select`.
2. **Tools**: `python3`, `git`, `rustup`, `cargo`, `rg`, `xcodegen` (`brew install xcodegen ripgrep`).
3. **iPhone** running **iOS 27** with **Developer Mode** enabled, connected by USB for initial installation/pairing.
4. **Apple Developer account** (for signing `CellUseDemo`, `GlideTunnel`, and `SkydiveActivity` app extensions).
5. **DeepSeek API key** from `https://platform.deepseek.com` with credit balance for `deepseek-flash` (and speech tools if using DeepSeek ASR/TTS).

### Step 1: Build & Verify on macOS
```bash
git clone <your-fork-url>
cd skydive-ios
git checkout deepseek-v4.1-flash

# Bootstrap DeviceHub, build Rust FFI xcframework, generate Xcode project,
# build unsigned iOS device app, and run Swift package tests:
bash Scripts/build-macos.sh

# Run macOS host-side command, live state, audio, diagnostics, and reconnect checks:
bash Scripts/test-glide.sh
bash Scripts/test-live.sh
bash Scripts/test-audio.sh
bash Scripts/test-diagnostics.sh
bash Scripts/test-reconnect.sh
```

### Step 2: Sign & Install to Your iPhone
1. Copy `Config/Project.xcconfig.example` (or edit `Config/Project.xcconfig`) with your `PROBE_TEAM` (Apple Developer Team ID) and unique `PROBE_BUNDLE_ID` (e.g., `com.yourname.skydive`).
2. Re-run `xcodegen generate --spec project.yml` and open `CellUseDemo.xcodeproj` in Xcode 27.
3. Verify Signing & Capabilities for all three targets (`CellUseDemo`, `GlideTunnel`, `SkydiveActivity`) use your Team and matching App Group / Network Extension capabilities.
4. Select your USB-connected iPhone and press **Run (`Cmd+R`)**.

### Step 3: On-Device Setup & Physical Validation Checklist
1. **Enter DeepSeek API Key**: Open Skydive → tap **Set up DeepSeek API key** → paste your `sk-...` key → tap **Save & Test Connection** and verify `Connected to DeepSeek-V4.1-Flash-1214` with round-trip latency.
2. **Pair iPhone**: Follow the in-app **Phone Setup** flow to pair your iPhone and enable the local `GlideTunnel` VPN so DeviceHub screen capture and HID touch/keyboard delivery show ready.
3. **Verify Permissions**: Approve Microphone (and Speech Recognition if testing Apple Speech mode) and Live Activities.
4. **Physical-Device Test Matrix**:
   - Start a voice session from the main Skydive screen or Action Button (`Start Skydive`) and verify Dynamic Island waveform updates.
   - Test **Calculator**: *"Open Calculator and compute 24 times 17"*.
   - Test **Spotify**: *"Open Spotify and go to my library"*.
   - Test **Settings**: *"Open Settings and scroll down to Battery"*.
   - Test **Notes**: *"Open Notes, create a new note, and type Hello from Skydive"*.
   - Test **Screenshot Q&A**: Switch to an app and ask *"What's on my screen right now?"*.
   - Test **Safety Confirmation**: Ask for a destructive/financial action (e.g., *"Delete this note"* or *"Buy this item"*) and verify Skydive pauses in `.confirming` state until you tap **Confirm** or say *"yes"*.
   - Test **Barge-In & Cancellation**: Interrupt Skydive while speaking or tap **Stop** mid-task and verify audio stops immediately and pending requests/inputs cancel cleanly.
   - Test **Voice Providers & Bluetooth**: Toggle between **DeepSeek Speech** (`Stella` / `Tide`) and **Apple Speech** in Settings, and verify audio routing with AirPods connected and after a phone call interruption.
   - Inspect **Settings → Usage & Diagnostics** to verify token counts, cache hits, estimated USD cost, average latency, and action success rate.
