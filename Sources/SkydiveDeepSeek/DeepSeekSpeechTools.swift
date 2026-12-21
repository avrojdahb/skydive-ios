import Foundation

/// Pure-Swift 16-bit PCM WAV encoder and sample-rate converter for DeepSeek ASR (`POST /v1/tools/asr`).
/// DeepSeek ASR accepts 16-bit PCM WAV (8/16/22.05/24/32/44.1/48 kHz) or Ogg Opus, <= 8 MiB, <= 120 s.
public enum WAVEncoder {
    public static let defaultASRSampleRate = 16_000
    public static let supportedWAVSampleRates: Set<Int> = [8000, 16000, 22050, 24000, 32000, 44100, 48000]

    /// Encodes mono 16-bit signed little-endian PCM samples into a standards-compliant 44-byte header WAV buffer.
    public static func encodeMono16BitPCM(samples: [Int16], sampleRate: Int = defaultASRSampleRate) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(chunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16), to: &data) // PCM subchunk size
        appendLE(UInt16(1), to: &data)  // AudioFormat = 1 (PCM)
        appendLE(channels, to: &data)
        appendLE(UInt32(sampleRate), to: &data)
        appendLE(byteRate, to: &data)
        appendLE(blockAlign, to: &data)
        appendLE(bitsPerSample, to: &data)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize, to: &data)

        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Downsamples mono Int16 PCM from arbitrary capture rates (e.g. 48 kHz built-in mic or 24/16/8 kHz Bluetooth HFP)
    /// to 16 kHz for compact, low-latency DeepSeek ASR upload.
    public static func resampleMono(samples: [Int16], from sourceRate: Int, to targetRate: Int = defaultASRSampleRate) -> [Int16] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if sourceRate == targetRate { return samples }
        // Fast anti-aliased 3:1 box decimation for the standard iPhone 48 kHz -> 16 kHz path.
        if sourceRate == 48_000 && targetRate == 16_000 {
            let outCount = samples.count / 3
            var output = [Int16]()
            output.reserveCapacity(outCount)
            var idx = 0
            for _ in 0..<outCount {
                let sum = Int32(samples[idx]) + Int32(samples[idx + 1]) + Int32(samples[idx + 2])
                output.append(Int16(sum / 3))
                idx += 3
            }
            return output
        }
        let ratio = Double(sourceRate) / Double(targetRate)
        let outCount = max(1, Int(Double(samples.count) / ratio))
        var output = [Int16]()
        output.reserveCapacity(outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let lower = Int(pos)
            let upper = min(lower + 1, samples.count - 1)
            let frac = pos - Double(lower)
            let interp = Double(samples[lower]) * (1.0 - frac) + Double(samples[upper]) * frac
            let clamped = max(Double(Int16.min), min(Double(Int16.max), interp))
            output.append(Int16(clamped.rounded()))
        }
        return output
    }

    /// Validates RIFF/WAVE 16-bit PCM header or OggS container signature before sending to DeepSeek ASR.
    public static func isSupportedAudioPayload(_ data: Data) -> Bool {
        if data.count >= 4,
           data[0] == 0x4F, data[1] == 0x67, data[2] == 0x67, data[3] == 0x53 {
            return true // OggS (Opus)
        }
        guard data.count >= 44 else { return false }
        let riff = data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46
        let wave = data[8] == 0x57 && data[9] == 0x41 && data[10] == 0x56 && data[11] == 0x45
        let audioFormat = UInt16(data[20]) | (UInt16(data[21]) << 8)
        let bitsPerSample = UInt16(data[34]) | (UInt16(data[35]) << 8)
        let sampleRate = Int(UInt32(data[24]) | (UInt32(data[25]) << 8) | (UInt32(data[26]) << 16) | (UInt32(data[27]) << 24))
        return riff && wave && audioFormat == 1 && bitsPerSample == 16 && supportedWAVSampleRates.contains(sampleRate)
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// On-device Voice Activity Detection (VAD), pre-roll buffering, End-of-Speech (EOS) segmentation,
/// and Echo-Guard / Barge-In state machine.
///
/// Designed specifically for DeepSeek's utterance-based `POST /v1/tools/asr` endpoint so Skydive
/// continuously listens on-device with zero wasted uploads during silence and never transcribes
/// its own spoken TTS output.
public struct VoiceActivityDetector: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var sampleRate: Int = WAVEncoder.defaultASRSampleRate
        /// RMS speech activation floor (normalized 0...1).
        public var minimumSpeechRMS: Double = 0.015
        /// Multiplier above adaptive ambient noise floor to trigger speech onset.
        public var noiseFloorMultiplier: Double = 2.6
        /// Consecutive active frames (~20 ms each) required to open an utterance.
        public var speechOnsetFrames: Int = 3
        /// Silence duration required to finalize an utterance.
        public var endOfSpeechSilenceSeconds: Double = 0.85
        /// Minimum spoken duration to avoid sending transient clicks/coughs to ASR.
        public var minimumUtteranceSeconds: Double = 0.25
        /// Hard cap per utterance (well below DeepSeek ASR's 120-second limit).
        public var maximumUtteranceSeconds: Double = 30.0
        /// Pre-roll audio retained before onset so the first syllable is preserved.
        public var preRollSeconds: Double = 0.30
        /// Acoustic tail guard after assistant TTS playback stops.
        public var postSpeechGuardSeconds: Double = 0.35
        /// Allow user speech significantly louder than TTS playback to interrupt (barge-in).
        public var allowBargeIn: Bool = true
        /// Minimum RMS required during assistant playback to trigger barge-in.
        public var bargeInRMS: Double = 0.14
        /// Consecutive loud frames required for barge-in (~240 ms at 20 ms/frame).
        public var bargeInFrames: Int = 12

        public init() {}
    }

    public enum Event: Equatable, Sendable {
        case none
        case speechStarted
        case bargeInDetected
        case utteranceCompleted(wavData: Data, durationSeconds: Double)
    }

    public let configuration: Configuration
    public private(set) var isSpeechActive = false
    public private(set) var ambientNoiseFloor: Double = 0.005

    private var assistantSpeaking = false
    private var suppressUntil: Double = -Double.infinity
    private var preRoll: [[Int16]] = []
    private var activeSamples: [Int16] = []
    private var speechFramesCount = 0
    private var consecutiveSpeechFrames = 0
    private var consecutiveBargeInFrames = 0
    private var silenceDuration: Double = 0
    private var spokenDuration: Double = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Updates whether the assistant is currently speaking via TTS.
    /// Prevents self-transcription during playback and for `postSpeechGuardSeconds` afterward.
    public mutating func setAssistantSpeaking(_ speaking: Bool, now: Double) {
        if assistantSpeaking && !speaking {
            suppressUntil = max(suppressUntil, now + configuration.postSpeechGuardSeconds)
        }
        assistantSpeaking = speaking
        if speaking {
            resetActiveUtterance()
            consecutiveBargeInFrames = 0
        }
    }

    public mutating func reset() {
        resetActiveUtterance()
        preRoll.removeAll(keepingCapacity: true)
        consecutiveBargeInFrames = 0
    }

    /// Feeds a chunk of mono 16-bit PCM samples at `configuration.sampleRate`.
    public mutating func process(samples: [Int16], now: Double) -> Event {
        guard !samples.isEmpty else { return .none }
        let frameDuration = Double(samples.count) / Double(configuration.sampleRate)
        let rms = Self.computeRMS(samples)

        // While assistant is speaking or within post-speech acoustic tail guard, never capture into an utterance.
        if assistantSpeaking {
            if configuration.allowBargeIn && rms >= configuration.bargeInRMS {
                consecutiveBargeInFrames += 1
                if consecutiveBargeInFrames >= configuration.bargeInFrames {
                    consecutiveBargeInFrames = 0
                    assistantSpeaking = false
                    suppressUntil = -Double.infinity
                    return .bargeInDetected
                }
            } else {
                consecutiveBargeInFrames = 0
            }
            return .none
        }

        if now < suppressUntil {
            appendPreRoll(samples)
            return .none
        }

        let threshold = max(configuration.minimumSpeechRMS, ambientNoiseFloor * configuration.noiseFloorMultiplier)
        let isVoiceFrame = rms >= threshold

        if !isSpeechActive {
            appendPreRoll(samples)
            if isVoiceFrame {
                consecutiveSpeechFrames += 1
                if consecutiveSpeechFrames >= configuration.speechOnsetFrames {
                    isSpeechActive = true
                    silenceDuration = 0
                    spokenDuration = Double(consecutiveSpeechFrames) * frameDuration
                    activeSamples.removeAll(keepingCapacity: true)
                    for frame in preRoll {
                        activeSamples.append(contentsOf: frame)
                    }
                    preRoll.removeAll(keepingCapacity: true)
                    return .speechStarted
                }
            } else {
                consecutiveSpeechFrames = 0
                // Slowly adapt ambient noise floor during silence (exponential moving average).
                ambientNoiseFloor = min(0.05, max(0.002, ambientNoiseFloor * 0.96 + rms * 0.04))
            }
            return .none
        }

        // Active utterance collection
        activeSamples.append(contentsOf: samples)
        let totalDuration = Double(activeSamples.count) / Double(configuration.sampleRate)
        if isVoiceFrame {
            silenceDuration = 0
            spokenDuration += frameDuration
            speechFramesCount += 1
        } else {
            silenceDuration += frameDuration
        }

        if silenceDuration >= configuration.endOfSpeechSilenceSeconds || totalDuration >= configuration.maximumUtteranceSeconds {
            return finalizeUtterance()
        }
        return .none
    }

    /// Forces completion of any active utterance (e.g., user tapped Stop Listening / Push-to-Talk release).
    public mutating func flush() -> Event {
        guard isSpeechActive else { return .none }
        return finalizeUtterance()
    }

    private mutating func finalizeUtterance() -> Event {
        let duration = Double(activeSamples.count) / Double(configuration.sampleRate)
        let voiced = spokenDuration
        let captured = activeSamples
        resetActiveUtterance()
        guard voiced >= configuration.minimumUtteranceSeconds, !captured.isEmpty else {
            return .none
        }
        let wav = WAVEncoder.encodeMono16BitPCM(samples: captured, sampleRate: configuration.sampleRate)
        return .utteranceCompleted(wavData: wav, durationSeconds: duration)
    }

    private mutating func resetActiveUtterance() {
        isSpeechActive = false
        activeSamples.removeAll(keepingCapacity: true)
        consecutiveSpeechFrames = 0
        speechFramesCount = 0
        silenceDuration = 0
        spokenDuration = 0
    }

    private mutating func appendPreRoll(_ samples: [Int16]) {
        preRoll.append(samples)
        let maxSamples = Int(configuration.preRollSeconds * Double(configuration.sampleRate))
        var total = preRoll.reduce(0) { $0 + $1.count }
        while total > maxSamples && preRoll.count > 1 {
            total -= preRoll.removeFirst().count
        }
    }

    public static func computeRMS(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples {
            let normalized = Double(s) / 32768.0
            sum += normalized * normalized
        }
        return sqrt(sum / Double(samples.count))
    }
}

/// Secondary software safeguard preventing Skydive from acting on acoustic echoes of its own replies.
public struct EchoTranscriptFilter: Sendable {
    private struct RecentSpoken {
        let normalized: String
        let tokens: Set<String>
        let timestamp: Double
    }

    private var recent: [RecentSpoken] = []
    private let windowSeconds: Double

    public init(windowSeconds: Double = 12.0) {
        self.windowSeconds = windowSeconds
    }

    public mutating func recordSpoken(_ text: String, at now: Double) {
        prune(now: now)
        let norm = Self.normalize(text)
        guard !norm.isEmpty else { return }
        recent.append(RecentSpoken(normalized: norm, tokens: Set(norm.split(separator: " ").map(String.init)), timestamp: now))
        if recent.count > 12 { recent.removeFirst() }
    }

    /// Returns true if the recognized transcript is almost certainly an acoustic echo of a recent assistant utterance.
    public mutating func isLikelyEcho(_ transcript: String, at now: Double) -> Bool {
        prune(now: now)
        let norm = Self.normalize(transcript)
        guard !norm.isEmpty else { return true }
        let candidateTokens = Set(norm.split(separator: " ").map(String.init))
        for item in recent {
            if item.normalized == norm { return true }
            if norm.count >= 6 && item.normalized.contains(norm) { return true }
            if !candidateTokens.isEmpty && candidateTokens.count >= 3 {
                let overlap = candidateTokens.intersection(item.tokens).count
                if Double(overlap) / Double(candidateTokens.count) >= 0.8 {
                    return true
                }
            }
        }
        return false
    }

    private mutating func prune(now: Double) {
        recent.removeAll { now - $0.timestamp > windowSeconds }
    }

    private static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        let cleaned = lowered.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(cleaned).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
