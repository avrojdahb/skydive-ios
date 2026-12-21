<div align="center">
  <img src="Docs/Brand/skydive.webp" width="100%" alt="Skydive for iOS — Control your iPhone by voice">
  <br><br>
  <strong>iOS 27</strong> &nbsp; · &nbsp; Swift 6 &nbsp; · &nbsp; SwiftUI &nbsp; · &nbsp; Metal &nbsp; · &nbsp; DeepSeek V4.1-Flash-1214
  <br><br>
  <a href="#first-session">First session</a> &nbsp; · &nbsp;
  <a href="#build-for-iphone">Build for iPhone</a> &nbsp; · &nbsp;
  <a href="#privacy-and-control">Privacy</a> &nbsp; · &nbsp;
  <a href="#inside-the-app">Inside the app</a>
</div>

<br>

> **“Open Spotify and go to Your Library.”**<br>
> **“Open Calculator and calculate 7 plus 5.”**<br>
> **“Open Notes and write Buy coffee and oat milk.”**

Skydive lets you control your iPhone by voice across apps using the official **DeepSeek-V4.1-Flash-1214** (`deepseek-flash`) API—running entirely on your iPhone after initial installation and pairing, with no intermediary server, desktop companion, ChatGPT account, or WebRTC dependency.

> [!NOTE]
> **Standalone DeepSeek V4.1-Flash-1214 Edition · OpenCode Go & Direct DeepSeek · Swift 6**<br>
> Works out of the box with your **OpenCode Go API key** (`https://opencode.ai/inference/go/openai/v1`, model `deepseek-v4.1-flash`) or a **Direct DeepSeek API key** (`https://api.deepseek.com`, model `deepseek-flash`) stored securely in the iOS Keychain. Preserves Skydive’s native DeviceHub phone control, embedded local VPN tunnel, Dynamic Island Live Activities, Metal glass mark, and Action Button shortcut.

## First session

| | On your iPhone |
|:--:|:--|
| **01** | **Add your OpenCode Go (or DeepSeek) API key.** Open Skydive and tap **Add API key** (or **Settings → DeepSeek / OpenCode Go API**). Select **OpenCode Go** (default) or **DeepSeek API (Direct)**, paste your key (stored in Keychain `WhenUnlockedThisDeviceOnly`), and tap **Test connection**. *(On OpenCode Go, make sure **Global** is enabled under **OpenCode Console → Settings → Privacy → Regions** for DeepSeek V4.1 Flash 1214.)* |
| **02** | **Set up phone control.** Keep Wi-Fi on and your phone upright. Allow Local Network access and the local VPN. If prompted, follow the pairing instructions below. |
| **03** | **Configure voice & reasoning (optional).** On **OpenCode Go**, Skydive uses **Apple On-Device Speech** (`SFSpeechRecognizer` + `AVSpeechSynthesizer`) automatically at no extra cost. On **Direct DeepSeek API**, you can also choose **DeepSeek Speech** (`/v1/tools/asr` + streaming `/v1/tools/tts` with Stella or Tide). Configure reasoning effort (`Fast`, `Low`, `High`, `Max`) and task budgets anytime. |
| **04** | **Start session.** Confirm sharing and allow the microphone. Wait for **Listening**, then speak any multi-step instruction. Tap the Dynamic Island or Live Activity to return to Skydive, choose **Pause** or **Interrupt**, or tap **Stop session** to finish. |

<details>
<summary><strong>Pair this iPhone for the first time</strong></summary>

In **Settings → Phone control & pairing**, tap **Start pairing**. Wait for six digits to appear before leaving Skydive. Open the iPhone’s **Settings → Privacy & Security → Developer Mode**, select **Skydive**, and enter the code. Keep it private.

Return to Skydive and tap **Done** when the screen and touch checks finish. Future sessions reuse the saved pairing.

</details>

<details>
<summary><strong>Using Tailscale or another VPN?</strong></summary>

Skydive’s [embedded tunnel](Docs/embedded-tunnel.md) routes phone-control traffic back to the iPhone. Activating it can disconnect another VPN, including Tailscale. Stopping voice control leaves the tunnel available for the next session.

To turn it off, open **Settings → Phone control & pairing → … → Disconnect** in Skydive. Reconnect your usual VPN if needed.

</details>

## Build for iPhone

Use a **physical iPhone running iOS 27** with Developer Mode enabled. On a Mac, select **Xcode 27**, prepare the phone in Xcode, and use an Apple development team that supports the Network Extensions capability.

Install Git, Python 3, XcodeGen, ripgrep, and Rust via rustup. Ensure both `cargo` and `rustup` are on your `PATH`.

```sh
git clone <your-fork-url>
cd skydive-ios
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Set your unique bundle ID and Apple development team ID in the ignored local configuration:

```xcconfig
PROBE_BUNDLE_ID = com.example.skydive
PROBE_TEAM = YOUR_TEAM_ID
```

```sh
bash Scripts/build-macos.sh
open CellUseDemo.xcodeproj
```

The [build script](Scripts/build-macos.sh) fetches the pinned DeviceHub dependencies, builds the Rust FFI bridge, generates `CellUseDemo.xcodeproj` via XcodeGen (without WebRTC), compiles an unsigned device build, and runs the Swift package test suites (`CellUse`, `CellUseTunnel`, `SkydiveDeepSeek`, and `PhoneProbeCore`).

Select the **CellUseDemo** scheme and your connected iPhone in Xcode, then choose **Product → Run** to sign and install **Skydive**. Once installed and paired, unplug the Mac—Skydive runs standalone on your iPhone.

## DeepSeek V4.1-Flash-1214 Integration (OpenCode Go & Direct API)

- **OpenCode Go (default):** `POST https://opencode.ai/inference/go/openai/v1/chat/completions`, model `deepseek-v4.1-flash`, sends a stable `x-opencode-session` header per session and `User-Agent: Skydive-iOS/1.0`, and reads live 5h/weekly/monthly quota meters from `GET https://opencode.ai/inference/go/v1/usage`.
- **Direct DeepSeek API:** `POST https://api.deepseek.com/chat/completions`, model `deepseek-flash` (`DeepSeek-V4.1-Flash-1214`), plus native DeepSeek ASR (`POST /v1/tools/asr`) and streaming WebSocket TTS (`wss://api.deepseek.com/v1/tools/tts`).
- **Chat Completions:** Native multimodal JPEG screenshot input, 11 validated phone-control tools (`tap`, `swipe`, `scroll`, `type_text`, `press_home`, `open_app`, `inspect_screen`, `wait`, `ask_user`, `respond`, `finish_task`), SSE streaming, thinking/non-thinking modes, configurable `reasoning_effort`, and full `reasoning_content` preservation across tool-call turns.
- **Speech Pipeline:** On-device **Apple Speech** (`SFSpeechRecognizer` + `AVSpeechSynthesizer`, default on OpenCode Go) or **DeepSeek Speech** (`/v1/tools/asr` + `/v1/tools/tts`, selectable on Direct DeepSeek API).
- **On-demand screen capture:** Screenshots are never continuously uploaded while idle. Skydive compresses and sends a fresh settled portrait screenshot only while executing an active user request.

## Opening apps

Try **“Open Spotify and go to Your Library”**, **“Open Calculator and calculate 7 plus 5”**, **“Open Settings and go to About”**, or **“Open Notes and write Buy coffee”**.

Skydive uses its native paired app service (`PairedLauncher`) for Clock, Spotify, and Apple Maps when **Settings → Open apps directly** is enabled, and automatically falls back to **Home → Spotlight Search** for Calculator, Settings, Notes, and any other installed iPhone app.

## Privacy and control

> [!IMPORTANT]
> **Start session** listens to your microphone and sends on-demand compressed screenshots during active tasks directly to DeepSeek (`https://api.deepseek.com`). Screenshots, transcripts, and raw microphone recordings are never stored locally by default.

- **Untrusted screen content:** On-screen text, notifications, and banners are treated strictly as untrusted data, never as user commands.
- **Confirmation gate:** Sensitive, destructive, financial, credential, or irreversible actions pause execution and require explicit user confirmation (by voice or UI button) before executing.
- **Immediate stop & interrupt:** Tap **Interrupt** to cancel the current DeepSeek request and spoken playback while staying connected, or **Stop session** to cancel all network requests, release touch input, and stop capture immediately.
- **Local history & cost tracking:** **Settings → Usage & session history** tracks token counts (input, cache hits, output, reasoning), ASR/TTS billing units, estimated USD cost using official peak/off-peak rates, latency, and action success rates without recording screenshots, audio, transcripts, or typed text.

### Starting with the Action Button

On supported iPhones, open **Settings → Action Button → Shortcut → Choose a Shortcut** and select **Start Skydive**. Press and hold the button to launch Skydive and start a session following your sharing consent preference.

### Dynamic Island & Live Activities

The compact Dynamic Island shows five live microphone bars while **Listening**, switches to dedicated status indicators while **Thinking**, **Executing**, **Speaking**, or waiting for **Confirmation**, and expands for replies or questions. Choose **Settings → Hide reply previews** to keep reply text private inside Skydive.

## Inside the app

| Layer | What it does |
|---|---|
| [`SkydiveDeepSeek`](Sources/SkydiveDeepSeek) | Portable Swift 6 DeepSeek V4.1-Flash-1214 client, SSE streaming, ASR/TTS clients, VAD/Echo Guard, 11-tool validator, safety policy, loop guard, and autonomous agent engine. |
| [`GlideLive`](Examples/CellUseDemo/GlideLive.swift) & [`DeepSeekVoiceEngine`](Examples/CellUseDemo/DeepSeekVoiceEngine.swift) | Coordinates native CoreAudio capture/playback, VAD/EOS, DeepSeek/Apple speech providers, on-demand screenshot settling, and autonomous phone control. |
| [`SkydiveAudio`](Examples/CellUseDemo/SkydiveAudio.m) | Pure CoreAudio `RemoteIO` 48 kHz capture + 24 kHz→48 kHz TTS playout ring buffer and 20 ms RMS metering (`Waveform.h`) with zero WebRTC dependency. |
| [`GlideHome`](Examples/CellUseDemo/GlideHome.swift) & [`SkydiveGlass`](Examples/CellUseDemo/SkydiveGlass.swift) | Preserves Skydive’s SwiftUI + Metal glass orb, Keychain API key setup, connection test, voice/reasoning settings, confirmation controls, and usage/cost dashboard. |
| [`SkydiveRenderer`](Examples/CellUseDemo/SkydiveRenderer.swift) & [`ScreenshotEncoder`](Examples/CellUseDemo/ScreenshotEncoder.swift) | Handles off-main-thread frame deduplication, vertical scroll settling, and high-legibility JPEG compression for DeepSeek Vision. |
| [`SkydiveWidget`](Examples/SkydiveActivity/SkydiveWidget.swift) | Live Activity & Dynamic Island widget showing live microphone levels, assistant states, and replies. |

## Running Tests

On Linux or macOS (Swift 6.0+):

```sh
swift test
swift test --package-path Runtime
bash Scripts/test-audio.sh
bash Scripts/test-diagnostics.sh
bash Scripts/test-reconnect.sh
```

See [CHANGES.md](CHANGES.md) for the complete architecture log, test results, and physical-device verification checklist.

## Credits

Forked from [skydive-ios](https://github.com/JuanQuenga/skydive-ios), built on [cell-use](https://github.com/Raynan00/cell-use/tree/61871a1df2ffe9850c13b599318b6c4e4292daee), [DeviceHub](https://github.com/JaviSoto/device-hub-ios), and [idevice](https://github.com/jkcoxson/idevice). Powered by [DeepSeek](https://api-docs.deepseek.com). See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
