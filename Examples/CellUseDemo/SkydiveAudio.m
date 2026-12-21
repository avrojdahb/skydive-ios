#import "SkydiveAudio.h"
#import "Waveform.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

// RemoteIO runs at 48 kHz mono 16-bit signed PCM for both microphone capture and TTS playback.
// Real-time audio callbacks never allocate or lock: capture and playout use power-of-two SPSC ring buffers.
enum {
    SkydiveRate = 48000,
    SkydiveMaxSliceFrames = 8192,
    SkydiveCaptureRingCapacity = 131072,   // ~2.7 seconds @ 48 kHz (power of two)
    SkydiveCaptureRingMask = SkydiveCaptureRingCapacity - 1,
    SkydivePlaybackRingCapacity = 524288,  // ~10.9 seconds @ 48 kHz (power of two)
    SkydivePlaybackRingMask = SkydivePlaybackRingCapacity - 1
};

@implementation SkydiveAudio {
    AudioUnit _unit;
    dispatch_queue_t _deliveryQueue;
    dispatch_source_t _drainSource;
    SkydivePCMInputHandler _inputHandler;

    atomic_bool _running;
    atomic_bool _signal;
    atomic_ulong _received;
    atomic_ulong _sent;
    atomic_int _status;

    Waveform _wave;
    _Atomic(uint64_t) _snapshot;

    int16_t _renderScratch[SkydiveMaxSliceFrames];

    // Lock-free SPSC capture ring buffer (written by RemoteIO input thread, read by _deliveryQueue).
    int16_t *_captureRing;
    _Atomic(uint64_t) _captureWrite;
    _Atomic(uint64_t) _captureRead;

    // Lock-free SPSC playback ring buffer (written by TTS producer, read by RemoteIO output thread).
    int16_t *_playbackRing;
    _Atomic(uint64_t) _playbackWrite;
    _Atomic(uint64_t) _playbackRead;
    _Atomic(uint64_t) _playbackClearTo;
    int16_t _lastUpsampleSample;
    BOOL _hasUpsampleSample;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _deliveryQueue = dispatch_queue_create("skydive.audio.delivery", DISPATCH_QUEUE_SERIAL);
    _captureRing = (int16_t *)calloc(SkydiveCaptureRingCapacity, sizeof(int16_t));
    _playbackRing = (int16_t *)calloc(SkydivePlaybackRingCapacity, sizeof(int16_t));
    if (!_captureRing || !_playbackRing) {
        free(_captureRing);
        free(_playbackRing);
        return nil;
    }
    _drainSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, _deliveryQueue);
    __weak SkydiveAudio *weakSelf = self;
    dispatch_source_set_event_handler(_drainSource, ^{
        SkydiveAudio *strongSelf = weakSelf;
        if (strongSelf) drainCaptureRing(strongSelf);
    });
    dispatch_resume(_drainSource);
    return self;
}

- (void)dealloc {
    [self stopCapture];
    if (_drainSource) {
        dispatch_source_cancel(_drainSource);
        _drainSource = nil;
    }
    free(_captureRing);
    free(_playbackRing);
}

- (void)setOnPCMInput:(SkydivePCMInputHandler)onPCMInput {
    @synchronized (self) {
        _inputHandler = [onPCMInput copy];
    }
}

- (SkydivePCMInputHandler)onPCMInput {
    @synchronized (self) {
        return _inputHandler;
    }
}

static void drainCaptureRing(SkydiveAudio *self) {
    if (!atomic_load_explicit(&self->_running, memory_order_acquire)) return;

    uint64_t readIdx = atomic_load_explicit(&self->_captureRead, memory_order_relaxed);
    uint64_t writeIdx = atomic_load_explicit(&self->_captureWrite, memory_order_acquire);
    if (writeIdx <= readIdx) return;

    uint64_t available = writeIdx - readIdx;
    if (available > SkydiveCaptureRingCapacity) {
        readIdx = writeIdx - SkydiveCaptureRingCapacity;
        available = SkydiveCaptureRingCapacity;
    }

    NSMutableData *pcmData = [NSMutableData dataWithLength:(NSUInteger)(available * sizeof(int16_t))];
    int16_t *dst = (int16_t *)pcmData.mutableBytes;
    uint64_t startPos = readIdx & SkydiveCaptureRingMask;
    uint64_t firstChunk = SkydiveCaptureRingCapacity - startPos;
    if (firstChunk > available) firstChunk = available;
    memcpy(dst, self->_captureRing + startPos, (size_t)(firstChunk * sizeof(int16_t)));
    if (available > firstChunk) {
        memcpy(dst + firstChunk, self->_captureRing, (size_t)((available - firstChunk) * sizeof(int16_t)));
    }
    atomic_store_explicit(&self->_captureRead, readIdx + available, memory_order_release);

    SkydivePCMInputHandler handler = self.onPCMInput;
    if (handler) {
        handler(pcmData, (double)SkydiveRate);
        atomic_fetch_add_explicit(&self->_sent, (NSUInteger)available, memory_order_relaxed);
    }
}

static OSStatus captureCallback(void *context, AudioUnitRenderActionFlags *flags,
                                const AudioTimeStamp *time, UInt32 bus, UInt32 count,
                                AudioBufferList *unused) {
    __unsafe_unretained SkydiveAudio *d = (__bridge SkydiveAudio *)context;
    if (!atomic_load_explicit(&d->_running, memory_order_acquire) || count == 0) return noErr;
    if (count > SkydiveMaxSliceFrames) {
        atomic_store(&d->_status, kAudioUnitErr_TooManyFramesToProcess);
        return noErr;
    }

    AudioBufferList input = { .mNumberBuffers = 1, .mBuffers = {{ 1, count * 2, d->_renderScratch }} };
    OSStatus rc = AudioUnitRender(d->_unit, flags, time, 1, count, &input);
    if (rc != noErr) {
        atomic_store(&d->_status, rc);
        return noErr;
    }

    atomic_fetch_add_explicit(&d->_received, count, memory_order_relaxed);
    atomic_store_explicit(&d->_snapshot, waveformAppend(&d->_wave, d->_renderScratch, count), memory_order_relaxed);

    if (!atomic_load_explicit(&d->_signal, memory_order_relaxed)) {
        for (UInt32 i = 0; i < count; i++) {
            if (d->_renderScratch[i] > 3 || d->_renderScratch[i] < -3) {
                atomic_store_explicit(&d->_signal, true, memory_order_relaxed);
                break;
            }
        }
    }

    // Write samples into lock-free SPSC capture ring buffer and wake delivery queue without allocating.
    uint64_t writeIdx = atomic_load_explicit(&d->_captureWrite, memory_order_relaxed);
    uint64_t readIdx = atomic_load_explicit(&d->_captureRead, memory_order_acquire);
    uint64_t freeSpace = SkydiveCaptureRingCapacity - (writeIdx - readIdx);
    UInt32 toCopy = (count <= freeSpace) ? count : (UInt32)freeSpace;
    if (toCopy > 0) {
        uint64_t pos = writeIdx & SkydiveCaptureRingMask;
        uint64_t first = SkydiveCaptureRingCapacity - pos;
        if (first > toCopy) first = toCopy;
        memcpy(d->_captureRing + pos, d->_renderScratch, (size_t)(first * sizeof(int16_t)));
        if (toCopy > first) {
            memcpy(d->_captureRing, d->_renderScratch + first, (size_t)((toCopy - first) * sizeof(int16_t)));
        }
        atomic_store_explicit(&d->_captureWrite, writeIdx + toCopy, memory_order_release);
        if (d->_drainSource) {
            dispatch_source_merge_data(d->_drainSource, 1);
        }
    }
    return noErr;
}

static OSStatus playbackCallback(void *context, AudioUnitRenderActionFlags *flags,
                                 const AudioTimeStamp *time, UInt32 bus, UInt32 count,
                                 AudioBufferList *output) {
    __unsafe_unretained SkydiveAudio *d = (__bridge SkydiveAudio *)context;
    if (!atomic_load_explicit(&d->_running, memory_order_acquire) || output->mNumberBuffers == 0) {
        for (UInt32 i = 0; i < output->mNumberBuffers; i++) {
            memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
        }
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    for (UInt32 i = 1; i < output->mNumberBuffers; i++) {
        memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
    }

    uint64_t readIdx = atomic_load_explicit(&d->_playbackRead, memory_order_relaxed);
    uint64_t clearTo = atomic_load_explicit(&d->_playbackClearTo, memory_order_acquire);
    if (clearTo > readIdx) {
        readIdx = clearTo;
        atomic_store_explicit(&d->_playbackRead, readIdx, memory_order_release);
    }
    uint64_t writeIdx = atomic_load_explicit(&d->_playbackWrite, memory_order_acquire);
    uint64_t available = (writeIdx > readIdx) ? (writeIdx - readIdx) : 0;

    int16_t *dst = (int16_t *)output->mBuffers[0].mData;
    UInt32 maxOutputFrames = (UInt32)(output->mBuffers[0].mDataByteSize / sizeof(int16_t));
    UInt32 requestedFrames = (count <= maxOutputFrames) ? count : maxOutputFrames;
    if (available == 0 || requestedFrames == 0 || !dst) {
        if (dst) {
            memset(dst, 0, output->mBuffers[0].mDataByteSize);
        }
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    UInt32 toRead = (available >= requestedFrames) ? requestedFrames : (UInt32)available;
    uint64_t pos = readIdx & SkydivePlaybackRingMask;
    uint64_t first = SkydivePlaybackRingCapacity - pos;
    if (first > toRead) first = toRead;
    memcpy(dst, d->_playbackRing + pos, (size_t)(first * sizeof(int16_t)));
    if (toRead > first) {
        memcpy(dst + first, d->_playbackRing, (size_t)((toRead - first) * sizeof(int16_t)));
    }
    size_t writtenBytes = (size_t)toRead * sizeof(int16_t);
    if (writtenBytes < output->mBuffers[0].mDataByteSize) {
        memset((uint8_t *)dst + writtenBytes, 0, output->mBuffers[0].mDataByteSize - writtenBytes);
    }
    atomic_store_explicit(&d->_playbackRead, readIdx + toRead, memory_order_release);
    return noErr;
}

- (BOOL)startCapture {
    @synchronized (self) {
        [self closeUnit];
        atomic_store(&_signal, false);
        atomic_store(&_status, 0);
        atomic_store(&_captureWrite, 0);
        atomic_store(&_captureRead, 0);

        AudioComponentDescription desc = {
            kAudioUnitType_Output,
            kAudioUnitSubType_RemoteIO,
            kAudioUnitManufacturer_Apple,
            0,
            0
        };
        AudioComponent component = AudioComponentFindNext(NULL, &desc);
        if (!component) return NO;

        AudioStreamBasicDescription format = {
            SkydiveRate,
            kAudioFormatLinearPCM,
            kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            2, 1, 2, 1, 16, 0
        };

        BOOL inputOnly = [AVAudioSession.sharedInstance.category isEqualToString:AVAudioSessionCategoryRecord];
        UInt32 enabled = 1, disabled = 0, maximum = SkydiveMaxSliceFrames;
        AURenderCallbackStruct inCallback = { captureCallback, (__bridge void *)self };
        AURenderCallbackStruct outCallback = { playbackCallback, (__bridge void *)self };

        OSStatus result = AudioComponentInstanceNew(component, &_unit);
        if (!result) result = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled, sizeof(enabled));
        if (!result) result = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, sizeof(format));
        if (!result && inputOnly) result = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disabled, sizeof(disabled));
        if (!result && !inputOnly) result = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, sizeof(format));
        if (!result) result = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &inCallback, sizeof(inCallback));
        if (!result && !inputOnly) result = AudioUnitSetProperty(_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCallback, sizeof(outCallback));
        if (!result) result = AudioUnitSetProperty(_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum, sizeof(maximum));
        if (!result) result = AudioUnitInitialize(_unit);
        if (!result) {
            atomic_store_explicit(&_running, true, memory_order_release);
            result = AudioOutputUnitStart(_unit);
        }
        if (result != noErr) {
            atomic_store(&_status, result);
            [self closeUnit];
            return NO;
        }
        return YES;
    }
}

- (void)stopCapture {
    @synchronized (self) {
        [self closeUnit];
    }
}

- (void)closeUnit {
    atomic_store_explicit(&_running, false, memory_order_release);
    if (_unit) {
        AudioOutputUnitStop(_unit);
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    // Audio unit is stopped, so resetting all playback indices is race-free.
    atomic_store_explicit(&_playbackWrite, 0, memory_order_release);
    atomic_store_explicit(&_playbackRead, 0, memory_order_release);
    atomic_store_explicit(&_playbackClearTo, 0, memory_order_release);
    _hasUpsampleSample = NO;
    _lastUpsampleSample = 0;
    _wave = (Waveform){0};
    atomic_store(&_snapshot, 0);
    memset(_renderScratch, 0, sizeof(_renderScratch));
}

- (void)enqueuePlaybackPCM24k:(NSData *)pcm24kData {
    NSUInteger inputCount = pcm24kData.length / sizeof(int16_t);
    if (inputCount == 0) return;
    const int16_t *src = (const int16_t *)pcm24kData.bytes;

    // 2x linear upsample 24 kHz -> 48 kHz directly into the SPSC playback ring buffer.
    @synchronized (self) {
        uint64_t writeIdx = atomic_load_explicit(&_playbackWrite, memory_order_relaxed);
        uint64_t readIdx = atomic_load_explicit(&_playbackRead, memory_order_acquire);
        uint64_t clearTo = atomic_load_explicit(&_playbackClearTo, memory_order_relaxed);
        uint64_t effectiveRead = (clearTo > readIdx) ? clearTo : readIdx;
        uint64_t freeSpace = SkydivePlaybackRingCapacity - (writeIdx - effectiveRead);

        for (NSUInteger i = 0; i < inputCount && freeSpace >= 2; i++) {
            int16_t current = src[i];
            int16_t prev = _hasUpsampleSample ? _lastUpsampleSample : current;
            int16_t mid = (int16_t)(((int32_t)prev + (int32_t)current) / 2);
            _lastUpsampleSample = current;
            _hasUpsampleSample = YES;

            _playbackRing[writeIdx & SkydivePlaybackRingMask] = mid;
            writeIdx++;
            _playbackRing[writeIdx & SkydivePlaybackRingMask] = current;
            writeIdx++;
            freeSpace -= 2;
        }
        atomic_store_explicit(&_playbackWrite, writeIdx, memory_order_release);
    }
}

- (void)clearPlayback {
    @synchronized (self) {
        uint64_t w = atomic_load_explicit(&_playbackWrite, memory_order_relaxed);
        atomic_store_explicit(&_playbackClearTo, w, memory_order_release);
        _hasUpsampleSample = NO;
        _lastUpsampleSample = 0;
    }
}

- (double)sampleRate { return (double)SkydiveRate; }
- (uint64_t)waveformSnapshot { return atomic_load_explicit(&_snapshot, memory_order_relaxed); }
- (NSUInteger)inputFrames { return atomic_load_explicit(&_received, memory_order_relaxed); }
- (NSUInteger)deliveredFrames { return atomic_load_explicit(&_sent, memory_order_relaxed); }
- (BOOL)hasSignal { return atomic_load_explicit(&_signal, memory_order_relaxed); }
- (int32_t)lastStatus { return atomic_load_explicit(&_status, memory_order_relaxed); }
- (BOOL)isPlayingAudio {
    uint64_t w = atomic_load_explicit(&_playbackWrite, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&_playbackRead, memory_order_acquire);
    uint64_t c = atomic_load_explicit(&_playbackClearTo, memory_order_acquire);
    uint64_t effectiveRead = (c > r) ? c : r;
    return w > effectiveRead;
}

@end
