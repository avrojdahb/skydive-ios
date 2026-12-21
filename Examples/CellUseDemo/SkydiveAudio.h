#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SkydivePCMInputHandler)(NSData *pcm16Mono48kData, double sampleRate);

/// Native CoreAudio RemoteIO microphone capture and 24 kHz -> 48 kHz PCM playback engine.
/// Zero WebRTC dependencies. Feeds real-time 20 ms RMS metering to the Dynamic Island waveform,
/// delivers 48 kHz mono 16-bit PCM frames to the voice pipeline, and plays streaming DeepSeek TTS PCM.
@interface SkydiveAudio : NSObject

- (BOOL)startCapture;
- (void)stopCapture;

/// Enqueues raw 16-bit signed little-endian mono PCM at 24 kHz (DeepSeek TTS format).
/// Resamples to 48 kHz internally into a lock-free playout ring buffer.
- (void)enqueuePlaybackPCM24k:(NSData *)pcm24kData;

/// Immediately clears queued TTS playout audio (for user interruption, barge-in, pause, or stop).
- (void)clearPlayback;

@property(nonatomic, copy, nullable) SkydivePCMInputHandler onPCMInput;
@property(nonatomic, readonly) double sampleRate;
@property(nonatomic, readonly) uint64_t waveformSnapshot;
@property(nonatomic, readonly) NSUInteger inputFrames;
@property(nonatomic, readonly) NSUInteger deliveredFrames;
@property(nonatomic, readonly) BOOL hasSignal;
@property(nonatomic, readonly) BOOL isPlayingAudio;
@property(nonatomic, readonly) int32_t lastStatus;

@end

NS_ASSUME_NONNULL_END
