// YTReverb.m - reverb + pitch shift for YouTube (Apple frameworks only, no Substrate).
//
// Reused from instreverblib/InstagramReverb.m:
//   - the DSP (Schroeder-Moorer reverb + time-domain pitch shifter, per-stream instances, smoothing)
//   - AudioQueue processing tap, AVPlayerItem MTAudioProcessingTap, AudioUnit render-callback wrapper, GOT patcher
// New for YouTube:
//   - AVSampleBufferAudioRenderer path: YouTube's own player hands audio to Apple as CMSampleBuffers. Each buffer is
//     decoded here to float PCM (AudioConverter: AAC, Opus, any PCM), processed, and enqueued instead of the original,
//     with the same timestamp. If anything fails for a format, that format passes through untouched (fallback).
//   - the AudioUnit wrapper really processes audio (the Instagram one only forwarded), float formats only
//   - GOT patching is limited to the app's own images (never system libraries, never this dylib)
//   - AVPlayerItem tracks load asynchronously (the old synchronous call could block the main thread)
//   - settings persist; per-path counters feed the HUD status so the first test shows which path YouTube uses
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MediaToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdatomic.h>
#import <os/lock.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import "YTReverb.h"

// ============================================================================
// DSP (verbatim from InstagramReverb.m unless noted)
// ============================================================================
#define COMB_COUNT 4
#define ALLPASS_COUNT 2
#define PITCH_BUF_SIZE 4096
#define PITCH_BUF_MASK (PITCH_BUF_SIZE - 1)

static const int kCombLengthsL[COMB_COUNT] = {1116, 1188, 1277, 1356};
static const int kCombLengthsR[COMB_COUNT] = {1139, 1211, 1300, 1379};
static const int kAllpassLengthsL[ALLPASS_COUNT] = {556, 441};
static const int kAllpassLengthsR[ALLPASS_COUNT] = {579, 464};

typedef struct {
    float buffer[1600];
    int bufSize;
    int bufIdx;
    float store;
} CombFilter;

typedef struct {
    float buffer[600];
    int bufSize;
    int bufIdx;
} AllpassFilter;

typedef struct {
    pthread_mutex_t lock;

    CombFilter combL[COMB_COUNT];
    CombFilter combR[COMB_COUNT];
    AllpassFilter allpassL[ALLPASS_COUNT];
    AllpassFilter allpassR[ALLPASS_COUNT];

    float pitchBufL[PITCH_BUF_SIZE];
    float pitchBufR[PITCH_BUF_SIZE];
    int pitchWriteIdx;
    float pitchPhase;

    float semitones;
    float targetSemitones;
    float pitchRatio;
    float targetPitchRatio;

    float roomSize;
    float damping;
    float wet;
    float dry;

    float targetRoomSize;
    float targetWet;
    float targetDry;

    bool enabled;
} ReverbDSP;

// Shared user parameters written by the public setters; audio runs through per-stream instances.
static ReverbDSP g_dsp;

static inline float SoftClip(float x) {
    if (x > 3.0f) return 1.0f;
    if (x < -3.0f) return -1.0f;
    return x * (27.0f + x * x) / (27.0f + 9.0f * x * x);
}

static inline float ProcessComb(CombFilter *cf, float input, float feedback, float damp) {
    float output = cf->buffer[cf->bufIdx];
    cf->store = (output * (1.0f - damp)) + (cf->store * damp);
    cf->buffer[cf->bufIdx] = input + (cf->store * feedback);
    if (++cf->bufIdx >= cf->bufSize) cf->bufIdx = 0;
    return output;
}

static inline float ProcessAllpass(AllpassFilter *af, float input) {
    float bufOut = af->buffer[af->bufIdx];
    float output = -input + bufOut;
    af->buffer[af->bufIdx] = input + (bufOut * 0.5f);
    if (++af->bufIdx >= af->bufSize) af->bufIdx = 0;
    return output;
}

#define HANN_SIZE 1024
static float g_hann[HANN_SIZE + 1];

static void InitHannTable(void) {
    for (int k = 0; k <= HANN_SIZE; ++k) {
        g_hann[k] = 0.5f * (1.0f - cosf(2.0f * (float)M_PI * (float)k / (float)HANN_SIZE));
    }
}

static inline float HannLookup(float off) {
    int i = (int)off;
    if (i < 0) i = 0;
    if (i > HANN_SIZE - 1) i = HANN_SIZE - 1;
    float frac = off - (float)i;
    return g_hann[i] + frac * (g_hann[i + 1] - g_hann[i]);
}

static inline void ProcessSampleStereo(ReverbDSP *dsp, float inL, float inR, float *outL, float *outR) {
    dsp->roomSize += 0.005f * (dsp->targetRoomSize - dsp->roomSize);
    dsp->wet += 0.005f * (dsp->targetWet - dsp->wet);
    dsp->dry += 0.005f * (dsp->targetDry - dsp->dry);

    if (fabsf(dsp->targetPitchRatio - dsp->pitchRatio) > 0.0001f) {
        dsp->pitchRatio += 0.002f * (dsp->targetPitchRatio - dsp->pitchRatio);
        dsp->semitones += 0.002f * (dsp->targetSemitones - dsp->semitones);
    }

    float pInL = inL;
    float pInR = inR;

    if (fabsf(dsp->pitchRatio - 1.0f) > 0.005f) {
        dsp->pitchBufL[dsp->pitchWriteIdx] = inL;
        dsp->pitchBufR[dsp->pitchWriteIdx] = inR;

        float windowSize = 1024.0f;
        float halfWindow = windowSize * 0.5f;

        float off0 = dsp->pitchPhase;
        float off1 = dsp->pitchPhase + halfWindow;
        if (off1 >= windowSize) off1 -= windowSize;

        float w0 = HannLookup(off0);
        float w1 = 1.0f - w0;

        float readIdx0 = (float)dsp->pitchWriteIdx - off0;
        float readIdx1 = (float)dsp->pitchWriteIdx - off1;

        while (readIdx0 < 0.0f) readIdx0 += (float)PITCH_BUF_SIZE;
        while (readIdx1 < 0.0f) readIdx1 += (float)PITCH_BUF_SIZE;

        int i0_0 = (int)readIdx0 & PITCH_BUF_MASK;
        int i0_1 = (i0_0 + 1) & PITCH_BUF_MASK;
        float frac0 = readIdx0 - (float)((int)readIdx0);

        int i1_0 = (int)readIdx1 & PITCH_BUF_MASK;
        int i1_1 = (i1_0 + 1) & PITCH_BUF_MASK;
        float frac1 = readIdx1 - (float)((int)readIdx1);

        float sL0 = dsp->pitchBufL[i0_0] + frac0 * (dsp->pitchBufL[i0_1] - dsp->pitchBufL[i0_0]);
        float sR0 = dsp->pitchBufR[i0_0] + frac0 * (dsp->pitchBufR[i0_1] - dsp->pitchBufR[i0_0]);

        float sL1 = dsp->pitchBufL[i1_0] + frac1 * (dsp->pitchBufL[i1_1] - dsp->pitchBufL[i1_0]);
        float sR1 = dsp->pitchBufR[i1_0] + frac1 * (dsp->pitchBufR[i1_1] - dsp->pitchBufR[i1_0]);

        pInL = (sL0 * w0) + (sL1 * w1);
        pInR = (sR0 * w0) + (sR1 * w1);

        dsp->pitchPhase += (1.0f - dsp->pitchRatio);
        while (dsp->pitchPhase >= windowSize) dsp->pitchPhase -= windowSize;
        while (dsp->pitchPhase < 0.0f) dsp->pitchPhase += windowSize;

        dsp->pitchWriteIdx = (dsp->pitchWriteIdx + 1) & PITCH_BUF_MASK;
    }

    float combInL = pInL * 0.20f;
    float combInR = pInR * 0.20f;
    float combSumL = 0.0f;
    float combSumR = 0.0f;
    for (int i = 0; i < COMB_COUNT; ++i) {
        combSumL += ProcessComb(&dsp->combL[i], combInL, dsp->roomSize, dsp->damping);
        combSumR += ProcessComb(&dsp->combR[i], combInR, dsp->roomSize, dsp->damping);
    }

    float revL = combSumL;
    float revR = combSumR;
    for (int i = 0; i < ALLPASS_COUNT; ++i) {
        revL = ProcessAllpass(&dsp->allpassL[i], revL);
        revR = ProcessAllpass(&dsp->allpassR[i], revR);
    }

    float wetL = (revL * 0.85f) + (revR * 0.15f);
    float wetR = (revR * 0.85f) + (revL * 0.15f);

    *outL = SoftClip((pInL * dsp->dry) + (wetL * dsp->wet));
    *outR = SoftClip((pInR * dsp->dry) + (wetR * dsp->wet));
}

// Float32 buffers: interleaved (1 buffer) or non-interleaved (2+ buffers, first two used).
static inline void ProcessAudioBufferList(ReverbDSP *dsp, UInt32 inNumberFrames, AudioBufferList *ioData) {
    if (!dsp || !ioData || inNumberFrames == 0 || !dsp->enabled) return;

    if (ioData->mNumberBuffers >= 2) {
        float *bufL = (float *)ioData->mBuffers[0].mData;
        float *bufR = (float *)ioData->mBuffers[1].mData;
        if (!bufL || !bufR) return;
        for (UInt32 frame = 0; frame < inNumberFrames; ++frame) {
            float outL = 0.0f, outR = 0.0f;
            ProcessSampleStereo(dsp, bufL[frame], bufR[frame], &outL, &outR);
            bufL[frame] = outL;
            bufR[frame] = outR;
        }
    } else if (ioData->mNumberBuffers == 1) {
        float *buf = (float *)ioData->mBuffers[0].mData;
        if (!buf) return;
        UInt32 channels = ioData->mBuffers[0].mNumberChannels;
        if (channels == 0) channels = ioData->mBuffers[0].mDataByteSize / (inNumberFrames * sizeof(float));
        if (channels >= 2) {
            for (UInt32 frame = 0; frame < inNumberFrames; ++frame) {
                UInt32 idxL = frame * channels;
                float outL = 0.0f, outR = 0.0f;
                ProcessSampleStereo(dsp, buf[idxL], buf[idxL + 1], &outL, &outR);
                buf[idxL] = outL;
                buf[idxL + 1] = outR;
            }
        } else {
            for (UInt32 frame = 0; frame < inNumberFrames; ++frame) {
                float outL = 0.0f, outR = 0.0f;
                ProcessSampleStereo(dsp, buf[frame], buf[frame], &outL, &outR);
                buf[frame] = (outL + outR) * 0.5f;
            }
        }
    }
}

static ReverbDSP *DSPCreateInstance(void) {
    ReverbDSP *dsp = (ReverbDSP *)calloc(1, sizeof(ReverbDSP));  // ~93 KB, zeroed = silent delay lines
    if (!dsp) return NULL;
    for (int i = 0; i < COMB_COUNT; ++i) {
        dsp->combL[i].bufSize = kCombLengthsL[i];
        dsp->combR[i].bufSize = kCombLengthsR[i];
    }
    for (int i = 0; i < ALLPASS_COUNT; ++i) {
        dsp->allpassL[i].bufSize = kAllpassLengthsL[i];
        dsp->allpassR[i].bufSize = kAllpassLengthsR[i];
    }
    dsp->damping = g_dsp.damping;
    dsp->roomSize = dsp->targetRoomSize = g_dsp.targetRoomSize;
    dsp->wet = dsp->targetWet = g_dsp.targetWet;
    dsp->dry = dsp->targetDry = g_dsp.targetDry;
    dsp->semitones = dsp->targetSemitones = g_dsp.targetSemitones;
    dsp->pitchRatio = dsp->targetPitchRatio = g_dsp.targetPitchRatio;
    dsp->enabled = g_dsp.enabled;
    return dsp;
}

// Lock-free on purpose (may run on a real-time thread): aligned 32-bit reads can't tear on arm64.
static inline void DSPSyncParams(ReverbDSP *dsp) {
    dsp->targetRoomSize = g_dsp.targetRoomSize;
    dsp->targetWet = g_dsp.targetWet;
    dsp->targetDry = g_dsp.targetDry;
    dsp->targetSemitones = g_dsp.targetSemitones;
    dsp->targetPitchRatio = g_dsp.targetPitchRatio;
    dsp->damping = g_dsp.damping;
    dsp->enabled = g_dsp.enabled;
}

static void DSPDestroyInstance(ReverbDSP *dsp) {
    free(dsp);
}

// ============================================================================
// Diagnostics shown in the HUD
// ============================================================================
enum { kPathRenderer, kPathAVPlayer, kPathAudioQueue, kPathAudioUnit, kPathCount };
static _Atomic uint64_t g_processed[kPathCount];       // buffers that went through the DSP, per path
static _Atomic uint64_t g_rendererIn, g_rendererPassed; // renderer buffers seen / passed through untouched
static _Atomic uint64_t g_itemsSeen, g_itemsTapped, g_queuesTapped, g_auCallbacks, g_auNonFloat, g_engineStarts;
static NSMutableDictionary<NSString *, NSString *> *g_notes;
static os_unfair_lock g_notesLock = OS_UNFAIR_LOCK_INIT;

static void SetNote(NSString *key, NSString *value) {  // never call from a real-time audio thread
    os_unfair_lock_lock(&g_notesLock);
    if (!g_notes) g_notes = [NSMutableDictionary dictionary];
    g_notes[key] = value;
    os_unfair_lock_unlock(&g_notesLock);
}

static NSString *FormatName(const AudioStreamBasicDescription *a) {
    if (!a) return @"unknown";
    NSString *kind;
    if (a->mFormatID == kAudioFormatLinearPCM) {
        kind = [NSString stringWithFormat:@"PCM %u-bit %s", (unsigned)a->mBitsPerChannel,
                (a->mFormatFlags & kAudioFormatFlagIsFloat) ? "float" : "int"];
    } else {
        UInt32 f = a->mFormatID;
        char c[5] = {(char)(f >> 24), (char)(f >> 16), (char)(f >> 8), (char)f, 0};
        for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) c[i] = '?';
        kind = [NSString stringWithFormat:@"'%s'", c];
    }
    return [NSString stringWithFormat:@"%@ %.1fkHz %uch", kind, a->mSampleRate / 1000.0, (unsigned)a->mChannelsPerFrame];
}

NSString *YTReverb_StatusText(void) {
    NSMutableString *s = [NSMutableString string];
    uint64_t rIn = atomic_load(&g_rendererIn), rDone = atomic_load(&g_processed[kPathRenderer]);
    [s appendFormat:@"Player: %llu bufs, %llu processed, %llu untouched", rIn, rDone, atomic_load(&g_rendererPassed)];
    os_unfair_lock_lock(&g_notesLock);
    NSString *fmt = g_notes[@"format"], *skip = g_notes[@"skip"], *aq = g_notes[@"queue"];
    os_unfair_lock_unlock(&g_notesLock);
    if (fmt) [s appendFormat:@"\n  format: %@", fmt];
    if (skip) [s appendFormat:@"\n  untouched because: %@", skip];
    [s appendFormat:@"\nAVPlayer: %llu items, %llu tapped, %llu bufs", atomic_load(&g_itemsSeen),
                    atomic_load(&g_itemsTapped), atomic_load(&g_processed[kPathAVPlayer])];
    [s appendFormat:@"\nAudioQueue: %llu taps, %llu bufs%@%@", atomic_load(&g_queuesTapped),
                    atomic_load(&g_processed[kPathAudioQueue]), aq ? @" · " : @"", aq ?: @""];
    [s appendFormat:@"\nAudioUnit: %llu calls, %llu bufs, %llu non-float", atomic_load(&g_auCallbacks),
                    atomic_load(&g_processed[kPathAudioUnit]), atomic_load(&g_auNonFloat)];
    [s appendFormat:@"\nAVAudioEngine starts: %llu (not processed)", atomic_load(&g_engineStarts)];
    if (!rIn && !atomic_load(&g_itemsSeen) && !atomic_load(&g_queuesTapped) && !atomic_load(&g_auCallbacks))
        [s appendString:@"\nNo audio seen yet - play a video"];
    return s;
}

// Swizzle helper: overrides an inherited method on `cls` itself instead of changing the superclass.
static BOOL Hook(Class cls, SEL sel, IMP imp, IMP *orig) {
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) return NO;
    *orig = method_getImplementation(m);
    if (!class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) method_setImplementation(m, imp);
    return YES;
}

// ============================================================================
// PATH 1 (new): AVSampleBufferAudioRenderer - decode to float PCM, process, enqueue instead of the original
// ============================================================================
#define kChunkFrames 4096
static const OSStatus kNoMoreInput = 0x79747221;  // input proc "this buffer is used up" (not an error)

@interface YTRStream : NSObject {
@public
    CMFormatDescriptionRef srcFmt;   // format the converter was built for
    AudioConverterRef conv;
    CMFormatDescriptionRef outFmt;   // float32 interleaved, same rate/channels
    AudioStreamBasicDescription outASBD;
    ReverbDSP *dsp;
    float *scratch;                  // kChunkFrames * 2 floats
    BOOL failed;                     // srcFmt can't be processed: pass it through until the format changes
    int emptyRuns;                   // consecutive buffers that decoded to nothing
}
- (void)resetConverter;
@end

@implementation YTRStream
- (void)resetConverter {
    if (conv) { AudioConverterDispose(conv); conv = NULL; }
    if (srcFmt) { CFRelease(srcFmt); srcFmt = NULL; }
    if (outFmt) { CFRelease(outFmt); outFmt = NULL; }
    failed = NO;
    emptyRuns = 0;
}
- (void)dealloc {
    [self resetConverter];
    DSPDestroyInstance(dsp);
    free(scratch);
}
@end

static BOOL StreamPrepare(YTRStream *s, CMFormatDescriptionRef fmt) {
    if (s->srcFmt && CMFormatDescriptionEqual(s->srcFmt, fmt)) return !s->failed;
    [s resetConverter];
    s->srcFmt = (CMFormatDescriptionRef)CFRetain(fmt);

    const AudioStreamBasicDescription *src = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    NSString *name = FormatName(src);
    SetNote(@"format", name);
    if (!src || src->mChannelsPerFrame == 0 || src->mChannelsPerFrame > 2 || src->mSampleRate <= 0) {
        s->failed = YES;
        SetNote(@"skip", [name stringByAppendingString:@" (only mono/stereo is processed)"]);
        return NO;
    }

    AudioStreamBasicDescription out = {0};
    out.mSampleRate = src->mSampleRate;
    out.mFormatID = kAudioFormatLinearPCM;
    out.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    out.mChannelsPerFrame = src->mChannelsPerFrame;
    out.mBitsPerChannel = 32;
    out.mBytesPerFrame = out.mBytesPerPacket = 4 * out.mChannelsPerFrame;
    out.mFramesPerPacket = 1;

    OSStatus st = AudioConverterNew(src, &out, &s->conv);
    if (st == noErr && src->mFormatID != kAudioFormatLinearPCM) {
        size_t cookieSize = 0;
        const void *cookie = CMAudioFormatDescriptionGetMagicCookie(fmt, &cookieSize);
        if (cookie && cookieSize)
            st = AudioConverterSetProperty(s->conv, kAudioConverterDecompressionMagicCookie, (UInt32)cookieSize, cookie);
    }
    if (st == noErr) st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &out, 0, NULL, 0, NULL, NULL, &s->outFmt);
    if (!s->scratch) s->scratch = (float *)malloc(kChunkFrames * 2 * sizeof(float));
    if (!s->dsp) s->dsp = DSPCreateInstance();
    if (st != noErr || !s->scratch || !s->dsp) {
        s->failed = YES;
        SetNote(@"skip", [NSString stringWithFormat:@"%@: converter error %d", name, (int)st]);
        return NO;
    }
    s->outASBD = out;
    return YES;
}

typedef struct {
    const AudioBufferList *abl;                 // PCM input
    const void *data;                           // compressed input
    UInt32 size;
    const AudioStreamPacketDescription *descs;
    UInt32 packets;
    UInt32 channels;
    bool used;
} YTRInput;

static OSStatus YTRInputProc(AudioConverterRef c, UInt32 *ioPackets, AudioBufferList *io,
                             AudioStreamPacketDescription **outDescs, void *ud) {
    YTRInput *in = (YTRInput *)ud;
    if (in->used || in->packets == 0) {
        *ioPackets = 0;
        return kNoMoreInput;
    }
    in->used = true;
    if (in->abl) {
        UInt32 n = MIN(io->mNumberBuffers, in->abl->mNumberBuffers);
        for (UInt32 i = 0; i < n; i++) io->mBuffers[i] = in->abl->mBuffers[i];
        io->mNumberBuffers = n;
    } else {
        io->mNumberBuffers = 1;
        io->mBuffers[0].mData = (void *)in->data;
        io->mBuffers[0].mDataByteSize = in->size;
        io->mBuffers[0].mNumberChannels = in->channels;
        if (outDescs) *outDescs = (AudioStreamPacketDescription *)in->descs;
    }
    *ioPackets = in->packets;
    return noErr;
}

// Returns a +1 processed buffer, or NULL. NULL with *drop == NO means "enqueue the original" (fallback).
static CMSampleBufferRef StreamProcess(YTRStream *s, CMSampleBufferRef sb, BOOL *drop) {
    *drop = NO;
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
    CMItemCount samples = CMSampleBufferGetNumSamples(sb);
    if (!fmt || samples <= 0 || !CMSampleBufferDataIsReady(sb) || CMFormatDescriptionGetMediaType(fmt) != kCMMediaType_Audio)
        return NULL;
    if (!StreamPrepare(s, fmt)) return NULL;

    const AudioStreamBasicDescription *src = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (CMGetAttachment(sb, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, NULL)) AudioConverterReset(s->conv);

    YTRInput in = {0};
    in.channels = src->mChannelsPerFrame;
    in.packets = (UInt32)samples;
    AudioBufferList *abl = NULL;
    CMBlockBufferRef retained = NULL;
    void *copy = NULL;

    if (src->mFormatID == kAudioFormatLinearPCM) {
        uint32_t flags = kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment;
        size_t ablSize = 0;
        if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, &ablSize, NULL, 0, NULL, NULL, flags, NULL) != noErr || !ablSize)
            return NULL;
        abl = (AudioBufferList *)malloc(ablSize);
        if (!abl || CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, NULL, abl, ablSize, NULL, NULL, flags, &retained) != noErr) {
            free(abl);
            return NULL;
        }
        in.abl = abl;
    } else {
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
        size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
        const AudioStreamPacketDescription *descs = NULL;
        size_t descBytes = 0;
        if (!len || CMSampleBufferGetAudioStreamPacketDescriptionsPtr(sb, &descs, &descBytes) != noErr || !descs || !descBytes)
            return NULL;
        char *ptr = NULL;
        if (CMBlockBufferIsRangeContiguous(bb, 0, len) &&
            CMBlockBufferGetDataPointer(bb, 0, NULL, NULL, &ptr) == kCMBlockBufferNoErr && ptr) {
            in.data = ptr;
        } else {
            copy = malloc(len);
            if (!copy || CMBlockBufferCopyDataBytes(bb, 0, len, copy) != kCMBlockBufferNoErr) {
                free(copy);
                return NULL;
            }
            in.data = copy;
        }
        in.size = (UInt32)len;
        in.descs = descs;
        in.packets = (UInt32)(descBytes / sizeof(AudioStreamPacketDescription));
    }

    // Pull everything this buffer decodes to, kChunkFrames at a time.
    NSMutableData *pcm = [NSMutableData data];
    UInt32 bpf = s->outASBD.mBytesPerFrame;
    OSStatus st = noErr;
    for (int guard = 0; guard < 1024; guard++) {
        UInt32 frames = kChunkFrames;
        AudioBufferList out;
        out.mNumberBuffers = 1;
        out.mBuffers[0].mNumberChannels = s->outASBD.mChannelsPerFrame;
        out.mBuffers[0].mDataByteSize = frames * bpf;
        out.mBuffers[0].mData = s->scratch;
        st = AudioConverterFillComplexBuffer(s->conv, YTRInputProc, &in, &frames, &out, NULL);
        if (frames) [pcm appendBytes:s->scratch length:(NSUInteger)frames * bpf];
        if (st != noErr || frames == 0) break;
    }
    free(abl);
    free(copy);
    if (retained) CFRelease(retained);

    if (st != noErr && st != kNoMoreInput) {
        s->failed = YES;  // pass this format through from now on (until it changes)
        SetNote(@"skip", [NSString stringWithFormat:@"%@: decode error %d", FormatName(src), (int)st]);
        return NULL;
    }
    UInt32 outFrames = (UInt32)(pcm.length / bpf);
    if (!outFrames) {
        if (++s->emptyRuns > 8) {  // a decoder that never outputs must not mute the video: give up on this format
            s->failed = YES;
            SetNote(@"skip", [FormatName(src) stringByAppendingString:@": decoder produced no audio"]);
            return NULL;
        }
        *drop = YES;  // decoder still priming: nothing to play yet (enqueuing the original would mix formats)
        return NULL;
    }
    s->emptyRuns = 0;

    DSPSyncParams(s->dsp);
    ProcessAudioBufferList(s->dsp, outFrames, &(AudioBufferList){1, {{s->outASBD.mChannelsPerFrame, (UInt32)pcm.length, pcm.mutableBytes}}});

    CMBlockBufferRef obb = NULL;
    CMSampleBufferRef osb = NULL;
    st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, pcm.length, kCFAllocatorDefault, NULL, 0, pcm.length,
                                            kCMBlockBufferAssureMemoryNowFlag, &obb);
    if (st == noErr) st = CMBlockBufferReplaceDataBytes(pcm.bytes, obb, 0, pcm.length);
    if (st == noErr)
        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, obb, s->outFmt, outFrames,
                                                                  CMSampleBufferGetPresentationTimeStamp(sb), NULL, &osb);
    if (obb) CFRelease(obb);
    if (st != noErr || !osb) {
        if (osb) CFRelease(osb);
        s->failed = YES;
        SetNote(@"skip", [NSString stringWithFormat:@"%@: buffer error %d", FormatName(src), (int)st]);
        return NULL;
    }
    CMPropagateAttachments(sb, osb);  // keeps trim (encoder priming) and discontinuity markers
    return osb;
}

static const char kStreamKey = 0;
static os_unfair_lock g_streamLock = OS_UNFAIR_LOCK_INIT;  // own lock: never @synchronized on YouTube's renderer
static void (*orig_enqueue)(id, SEL, CMSampleBufferRef);
static void (*orig_flush)(id, SEL);
static void (*orig_flushFrom)(id, SEL, CMTime, id);

static YTRStream *StreamFor(id renderer, BOOL create) {
    os_unfair_lock_lock(&g_streamLock);
    YTRStream *s = objc_getAssociatedObject(renderer, &kStreamKey);
    if (!s && create) {
        s = [YTRStream new];
        objc_setAssociatedObject(renderer, &kStreamKey, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&g_streamLock);
    return s;
}

static void hook_enqueue(id self, SEL _cmd, CMSampleBufferRef sb) {
    CMSampleBufferRef processed = NULL;
    BOOL drop = NO;
    if (sb) {
        atomic_fetch_add(&g_rendererIn, 1);
        @autoreleasepool {
            @try {
                YTRStream *s = StreamFor(self, YES);
                @synchronized (s) {
                    processed = StreamProcess(s, sb, &drop);
                }
            } @catch (__unused NSException *e) {
                processed = NULL;
                drop = NO;
            }
        }
    }
    if (processed) {
        atomic_fetch_add(&g_processed[kPathRenderer], 1);
        orig_enqueue(self, _cmd, processed);
        CFRelease(processed);
    } else if (!drop) {
        if (sb) atomic_fetch_add(&g_rendererPassed, 1);
        orig_enqueue(self, _cmd, sb);
    }
}

// Seek / new video: restart decoding and drop the old reverb tail.
static void StreamReset(id renderer) {
    @try {
        YTRStream *s = StreamFor(renderer, NO);
        if (!s) return;
        @synchronized (s) {
            if (s->conv) AudioConverterReset(s->conv);
            DSPDestroyInstance(s->dsp);
            s->dsp = DSPCreateInstance();
        }
    } @catch (__unused NSException *e) {
    }
}

static void hook_flush(id self, SEL _cmd) {
    orig_flush(self, _cmd);
    StreamReset(self);
}

static void hook_flushFrom(id self, SEL _cmd, CMTime t, id handler) {
    orig_flushFrom(self, _cmd, t, handler);
    StreamReset(self);
}

// ============================================================================
// PATH 2 (reused): AVPlayerItem + MTAudioProcessingTap (AVPlayer-based playback; Apple doesn't support it for HLS)
// ============================================================================
static void MyMTTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames, MTAudioProcessingTapFlags flags,
                           AudioBufferList *bufferListInOut, CMItemCount *numberFramesOut, MTAudioProcessingTapFlags *flagsOut) {
    OSStatus err = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, NULL, numberFramesOut);
    ReverbDSP *dsp = (ReverbDSP *)MTAudioProcessingTapGetStorage(tap);
    if (dsp && err == noErr && bufferListInOut && g_dsp.enabled) {
        CMItemCount frames = numberFramesOut ? *numberFramesOut : numberFrames;
        if (frames > 0 && bufferListInOut->mNumberBuffers > 0 && bufferListInOut->mBuffers[0].mData) {
            DSPSyncParams(dsp);
            ProcessAudioBufferList(dsp, (UInt32)frames, bufferListInOut);
            atomic_fetch_add(&g_processed[kPathAVPlayer], 1);
        }
    }
}

static void MyMTTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    *tapStorageOut = DSPCreateInstance();
}

static void MyMTTapFinalize(MTAudioProcessingTapRef tap) {
    DSPDestroyInstance((ReverbDSP *)MTAudioProcessingTapGetStorage(tap));
}

static void AttachAudioMix(AVPlayerItem *item) {
    atomic_fetch_add(&g_itemsSeen, 1);
    AVAsset *asset = item.asset;
    if (!asset) return;
    __weak AVPlayerItem *weakItem = item;
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            AVPlayerItem *it = weakItem;
            if (!it || it.audioMix) return;
            if ([asset statusOfValueForKey:@"tracks" error:NULL] != AVKeyValueStatusLoaded) return;
            NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
            if (tracks.count == 0) return;

            MTAudioProcessingTapCallbacks callbacks = {0};
            callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
            callbacks.init = MyMTTapInit;
            callbacks.finalize = MyMTTapFinalize;
            callbacks.process = MyMTTapProcess;
            MTAudioProcessingTapRef tap = NULL;
            if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) != noErr || !tap)
                return;
            NSMutableArray *params = [NSMutableArray array];
            for (AVAssetTrack *track in tracks) {
                AVMutableAudioMixInputParameters *p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                p.audioTapProcessor = tap;
                [params addObject:p];
            }
            AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
            mix.inputParameters = params;
            it.audioMix = mix;
            CFRelease(tap);
            atomic_fetch_add(&g_itemsTapped, 1);
        });
    }];
}

static id (*orig_itemInitAsset)(id, SEL, AVAsset *, NSArray *);
static id hook_itemInitAsset(id self, SEL _cmd, AVAsset *asset, NSArray *keys) {
    id item = orig_itemInitAsset(self, _cmd, asset, keys);
    if (item) {
        @try { AttachAudioMix(item); } @catch (__unused NSException *e) {}
    }
    return item;
}

static id (*orig_itemInitURL)(id, SEL, NSURL *);
static id hook_itemInitURL(id self, SEL _cmd, NSURL *url) {
    id item = orig_itemInitURL(self, _cmd, url);
    if (item) {
        @try { AttachAudioMix(item); } @catch (__unused NSException *e) {}
    }
    return item;
}

// Diagnostic only: shows in the HUD if YouTube plays through AVAudioEngine (not processed yet).
static BOOL (*orig_engineStart)(id, SEL, NSError **);
static BOOL hook_engineStart(id self, SEL _cmd, NSError **error) {
    atomic_fetch_add(&g_engineStarts, 1);
    return orig_engineStart(self, _cmd, error);
}

// ============================================================================
// PATH 3 (reused): AudioQueue processing tap (queues the app creates itself)
// ============================================================================
#define MAX_TRACKED_AQS 64
typedef struct {
    AudioQueueRef aq;
    AudioQueueProcessingTapRef tap;
    ReverbDSP *dsp;
    bool active;  // true also for queues whose tap was refused (so we don't retry on every enqueue)
} TrackedAQ;

static TrackedAQ g_trackedAQs[MAX_TRACKED_AQS];
static pthread_mutex_t g_aqMutex = PTHREAD_MUTEX_INITIALIZER;

static void MyAQTapCallback(void *inClientData, AudioQueueProcessingTapRef inAQTap, UInt32 inNumberFrames,
                            AudioTimeStamp *ioTimeStamp, AudioQueueProcessingTapFlags *ioFlags,
                            UInt32 *outNumberFrames, AudioBufferList *ioData) {
    if (!inAQTap || !ioData) return;
    OSStatus status = AudioQueueProcessingTapGetSourceAudio(inAQTap, inNumberFrames, ioTimeStamp, ioFlags, outNumberFrames, ioData);
    ReverbDSP *dsp = (ReverbDSP *)inClientData;
    if (dsp && status == noErr && outNumberFrames && *outNumberFrames > 0 && g_dsp.enabled) {
        DSPSyncParams(dsp);
        ProcessAudioBufferList(dsp, *outNumberFrames, ioData);
        atomic_fetch_add(&g_processed[kPathAudioQueue], 1);
    }
}

static void EnsureAudioQueueTapped(AudioQueueRef inAQ) {
    if (!inAQ) return;
    pthread_mutex_lock(&g_aqMutex);
    for (int i = 0; i < MAX_TRACKED_AQS; ++i) {
        if (g_trackedAQs[i].active && g_trackedAQs[i].aq == inAQ) {
            pthread_mutex_unlock(&g_aqMutex);
            return;
        }
    }
    pthread_mutex_unlock(&g_aqMutex);

    ReverbDSP *dsp = DSPCreateInstance();
    if (!dsp) return;
    UInt32 maxFrames = 0;
    AudioStreamBasicDescription fmt = {0};
    AudioQueueProcessingTapRef tap = NULL;
    OSStatus err = AudioQueueProcessingTapNew(inAQ, MyAQTapCallback, dsp, kAudioQueueProcessingTap_PreEffects, &maxFrames, &fmt, &tap);
    BOOL usable = err == noErr && tap && (fmt.mFormatFlags & kAudioFormatFlagIsFloat) && fmt.mBitsPerChannel == 32;
    if (tap && !usable) {
        AudioQueueProcessingTapDispose(tap);
        tap = NULL;
    }
    if (!usable) {
        DSPDestroyInstance(dsp);
        dsp = NULL;
        SetNote(@"queue", err == noErr ? [@"not float: " stringByAppendingString:FormatName(&fmt)]
                                       : [NSString stringWithFormat:@"tap error %d", (int)err]);
    } else {
        atomic_fetch_add(&g_queuesTapped, 1);
    }

    pthread_mutex_lock(&g_aqMutex);
    int slot = -1;
    for (int i = 0; i < MAX_TRACKED_AQS; ++i) {
        if (!g_trackedAQs[i].active) { slot = i; break; }
    }
    if (slot >= 0) g_trackedAQs[slot] = (TrackedAQ){inAQ, tap, dsp, true};
    pthread_mutex_unlock(&g_aqMutex);
    // No free slot: the instance stays bound to its live tap and is never freed (rare overflow, as before).
}

static OSStatus MyAudioQueueStart(AudioQueueRef inAQ, const AudioTimeStamp *inStartTime) {
    EnsureAudioQueueTapped(inAQ);
    return AudioQueueStart(inAQ, inStartTime);
}

static OSStatus MyAudioQueueEnqueueBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer, UInt32 inNumPacketDescs,
                                          const AudioStreamPacketDescription *inPacketDescs) {
    EnsureAudioQueueTapped(inAQ);
    return AudioQueueEnqueueBuffer(inAQ, inBuffer, inNumPacketDescs, inPacketDescs);
}

static OSStatus MyAudioQueueEnqueueBufferWithParameters(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer, UInt32 inNumPacketDescs,
                                                        const AudioStreamPacketDescription *inPacketDescs, UInt32 inTrimFramesAtStart,
                                                        UInt32 inTrimFramesAtEnd, UInt32 inNumParamValues,
                                                        const AudioQueueParameterEvent *inParamValues,
                                                        const AudioTimeStamp *inStartTime, AudioTimeStamp *outActualStartTime) {
    EnsureAudioQueueTapped(inAQ);
    return AudioQueueEnqueueBufferWithParameters(inAQ, inBuffer, inNumPacketDescs, inPacketDescs, inTrimFramesAtStart, inTrimFramesAtEnd,
                                                 inNumParamValues, inParamValues, inStartTime, outActualStartTime);
}

static OSStatus MyAudioQueueDispose(AudioQueueRef inAQ, Boolean inImmediate) {
    ReverbDSP *dspToFree = NULL;
    pthread_mutex_lock(&g_aqMutex);
    for (int i = 0; inAQ && i < MAX_TRACKED_AQS; ++i) {
        if (g_trackedAQs[i].active && g_trackedAQs[i].aq == inAQ) {
            if (g_trackedAQs[i].tap) AudioQueueProcessingTapDispose(g_trackedAQs[i].tap);
            dspToFree = g_trackedAQs[i].dsp;
            memset(&g_trackedAQs[i], 0, sizeof(TrackedAQ));
            break;
        }
    }
    pthread_mutex_unlock(&g_aqMutex);
    if (dspToFree) {
        // Deferred free: a render callback may still be finishing when the tap is disposed.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            DSPDestroyInstance(dspToFree);
        });
    }
    return AudioQueueDispose(inAQ, inImmediate);
}

// ============================================================================
// PATH 4 (reused, now processing): AudioUnit render callbacks the app installs
// ============================================================================
#define MAX_WRAPPERS 32
typedef struct {
    AURenderCallback origProc;
    void *origRefCon;
    AudioUnit unit;
    AudioUnitScope scope;
    AudioUnitElement element;
    ReverbDSP *dsp;
    _Atomic int fmtState;  // 0 = not checked yet, 1 = float32 mono/stereo (processed), 2 = other (untouched)
} RenderCallbackWrapper;

static RenderCallbackWrapper sWrappers[MAX_WRAPPERS];
static int sWrapperCount = 0;
static pthread_mutex_t sWrapperLock = PTHREAD_MUTEX_INITIALIZER;

static OSStatus WrappedRenderCallback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp,
                                      UInt32 inBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    RenderCallbackWrapper *w = (RenderCallbackWrapper *)inRefCon;
    if (!w || !w->origProc) return noErr;
    OSStatus st = w->origProc(w->origRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    atomic_fetch_add(&g_auCallbacks, 1);
    if (st != noErr || !ioData || !w->dsp || !g_dsp.enabled) return st;

    int fs = atomic_load(&w->fmtState);
    if (fs == 0) {  // once per callback registration
        AudioStreamBasicDescription f = {0};
        UInt32 size = sizeof(f);
        BOOL ok = AudioUnitGetProperty(w->unit, kAudioUnitProperty_StreamFormat, w->scope, w->element, &f, &size) == noErr &&
                  f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat) &&
                  f.mBitsPerChannel == 32 && f.mChannelsPerFrame >= 1 && f.mChannelsPerFrame <= 2;
        fs = ok ? 1 : 2;
        if (!ok) atomic_fetch_add(&g_auNonFloat, 1);
        atomic_store(&w->fmtState, fs);
    }
    if (fs == 1) {
        DSPSyncParams(w->dsp);
        ProcessAudioBufferList(w->dsp, inNumberFrames, ioData);
        atomic_fetch_add(&g_processed[kPathAudioUnit], 1);
    }
    return st;
}

static OSStatus MyAudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                                       AudioUnitElement inElement, const void *inData, UInt32 inDataSize) {
    if (inID == kAudioUnitProperty_SetRenderCallback && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *orig = (const AURenderCallbackStruct *)inData;
        if (orig->inputProc && orig->inputProc != WrappedRenderCallback) {
            ReverbDSP *dsp = DSPCreateInstance();  // allocated here, never on the render thread
            pthread_mutex_lock(&sWrapperLock);
            int idx = -1;
            for (int i = 0; i < sWrapperCount; i++) {
                RenderCallbackWrapper *w = &sWrappers[i];
                if (w->origProc == orig->inputProc && w->origRefCon == orig->inputProcRefCon && w->unit == inUnit &&
                    w->scope == inScope && w->element == inElement) {
                    idx = i;
                    break;
                }
            }
            if (idx == -1 && sWrapperCount < MAX_WRAPPERS && dsp) {
                idx = sWrapperCount++;
                RenderCallbackWrapper *w = &sWrappers[idx];
                w->origProc = orig->inputProc;
                w->origRefCon = orig->inputProcRefCon;
                w->unit = inUnit;
                w->scope = inScope;
                w->element = inElement;
                w->dsp = dsp;
                dsp = NULL;
            }
            if (idx >= 0) atomic_store(&sWrappers[idx].fmtState, 0);  // re-check the format on (re)registration
            pthread_mutex_unlock(&sWrapperLock);
            DSPDestroyInstance(dsp);  // unused (reused wrapper or table full)

            if (idx >= 0) {
                AURenderCallbackStruct wrapped = {WrappedRenderCallback, &sWrappers[idx]};
                return AudioUnitSetProperty(inUnit, inID, inScope, inElement, &wrapped, sizeof(wrapped));
            }
        }
    }
    return AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

// ============================================================================
// GOT patcher (reused): redirects the app's own calls to the C functions above.
// Only images inside the app bundle are patched - never system libraries, never this dylib.
// ============================================================================
typedef struct {
    uintptr_t real;
    uintptr_t repl;
} GOTHook;
static GOTHook g_gotHooks[6];
static int g_gotHookCount;
static char g_appDir[512];   // "/<App>.app/"
static char g_selfPath[1024];

static void PatchImage(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (!header || header->magic != MH_MAGIC_64 || !dladdr(header, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, g_appDir) || strcmp(info.dli_fname, g_selfPath) == 0) return;

    uintptr_t cur = (uintptr_t)header + sizeof(struct mach_header_64);
    for (uint32_t c = 0; c < header->ncmds; c++) {
        const struct segment_command_64 *seg = (const struct segment_command_64 *)cur;
        if (seg->cmd == LC_SEGMENT_64 && (strcmp(seg->segname, "__DATA_CONST") == 0 || strcmp(seg->segname, "__DATA") == 0 ||
                                          strcmp(seg->segname, "__AUTH_CONST") == 0)) {
            const struct section_64 *sect = (const struct section_64 *)(cur + sizeof(struct segment_command_64));
            for (uint32_t s = 0; s < seg->nsects; s++, sect++) {
                if (strcmp(sect->sectname, "__got") != 0 && strcmp(sect->sectname, "__auth_got") != 0 &&
                    strcmp(sect->sectname, "__nl_symbol_ptr") != 0 && strcmp(sect->sectname, "__la_symbol_ptr") != 0)
                    continue;
                uintptr_t *slots = (uintptr_t *)((uintptr_t)slide + sect->addr);
                size_t count = (size_t)sect->size / sizeof(uintptr_t);
                for (size_t k = 0; k < count; k++) {
                    uintptr_t val = slots[k] & 0x0000007fffffffffULL;  // strip pointer-auth bits
                    for (int h = 0; h < g_gotHookCount; h++) {
                        if (val != g_gotHooks[h].real) continue;
                        if (vm_protect(mach_task_self(), (vm_address_t)&slots[k], sizeof(uintptr_t), false,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS)
                            slots[k] = g_gotHooks[h].repl;
                        break;
                    }
                }
            }
        }
        cur += seg->cmdsize;
    }
}

static void AddGOTHook(void *real, void *repl) {
    if (real && g_gotHookCount < (int)(sizeof(g_gotHooks) / sizeof(g_gotHooks[0])))
        g_gotHooks[g_gotHookCount++] = (GOTHook){(uintptr_t)real & 0x0000007fffffffffULL, (uintptr_t)repl};
}

// ============================================================================
// Public API (persists every change)
// ============================================================================
static NSString *const kEnabledKey = @"YTReverb.Enabled", *const kPitchKey = @"YTReverb.Pitch",
                *const kWetKey = @"YTReverb.Wet", *const kRoomKey = @"YTReverb.Room";

void YTReverb_SetEnabled(bool enabled) {
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.enabled = enabled;
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kEnabledKey];
}

bool YTReverb_IsEnabled(void) {
    return g_dsp.enabled;
}

void YTReverb_SetPitch(float semitones) {
    if (!isfinite(semitones)) semitones = 0.0f;
    semitones = fmaxf(-4.0f, fminf(4.0f, semitones));
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetSemitones = semitones;
    g_dsp.targetPitchRatio = powf(2.0f, semitones / 12.0f);
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setFloat:semitones forKey:kPitchKey];
}

float YTReverb_GetPitch(void) {
    return g_dsp.targetSemitones;
}

void YTReverb_SetWetDry(float wet, float dry) {
    if (!isfinite(wet)) wet = 0.0f;
    if (!isfinite(dry)) dry = 1.0f;
    wet = fmaxf(0.0f, fminf(1.0f, wet));
    dry = fmaxf(0.0f, fminf(1.0f, dry));
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetWet = wet;
    g_dsp.targetDry = dry;
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setFloat:wet forKey:kWetKey];
}

float YTReverb_GetWet(void) {
    return g_dsp.targetWet;
}

void YTReverb_SetRoomSize(float roomSize) {
    if (!isfinite(roomSize)) roomSize = 0.65f;
    roomSize = fmaxf(0.10f, fminf(0.98f, roomSize));
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetRoomSize = roomSize;
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setFloat:roomSize forKey:kRoomKey];
}

float YTReverb_GetRoomSize(void) {
    return g_dsp.targetRoomSize;
}

void YTReverb_ResetDefaults(void) {
    YTReverb_SetPitch(-0.4f);
    YTReverb_SetRoomSize(0.65f);
    YTReverb_SetWetDry(0.35f, 0.65f);
    YTReverb_SetEnabled(true);
}

// ============================================================================
// Constructor
// ============================================================================
__attribute__((constructor)) static void YTReverbInit(void) {
    @autoreleasepool {
        memset(&g_dsp, 0, sizeof(g_dsp));
        pthread_mutex_init(&g_dsp.lock, NULL);
        g_dsp.damping = 0.25f;
        InitHannTable();  // must precede any audio processing

        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        [d registerDefaults:@{kEnabledKey: @YES, kPitchKey: @(-0.4f), kWetKey: @0.35f, kRoomKey: @0.65f}];
        YTReverb_SetPitch([d floatForKey:kPitchKey]);
        YTReverb_SetRoomSize([d floatForKey:kRoomKey]);
        float wet = [d floatForKey:kWetKey];
        YTReverb_SetWetDry(wet, 1.0f - wet);
        YTReverb_SetEnabled([d boolForKey:kEnabledKey]);
        // Start the smoothed values at their targets (no ramp from 0 on the first stream).
        g_dsp.roomSize = g_dsp.targetRoomSize;
        g_dsp.wet = g_dsp.targetWet;
        g_dsp.dry = g_dsp.targetDry;
        g_dsp.semitones = g_dsp.targetSemitones;
        g_dsp.pitchRatio = g_dsp.targetPitchRatio;

        // Objective-C paths (each is skipped if its class/method doesn't exist).
        Class renderer = NSClassFromString(@"AVSampleBufferAudioRenderer");
        Hook(renderer, @selector(enqueueSampleBuffer:), (IMP)hook_enqueue, (IMP *)&orig_enqueue);
        Hook(renderer, @selector(flush), (IMP)hook_flush, (IMP *)&orig_flush);
        Hook(renderer, @selector(flushFromSourceTime:completionHandler:), (IMP)hook_flushFrom, (IMP *)&orig_flushFrom);
        Class item = NSClassFromString(@"AVPlayerItem");
        Hook(item, @selector(initWithAsset:automaticallyLoadedAssetKeys:), (IMP)hook_itemInitAsset, (IMP *)&orig_itemInitAsset);
        Hook(item, @selector(initWithURL:), (IMP)hook_itemInitURL, (IMP *)&orig_itemInitURL);
        Hook(NSClassFromString(@"AVAudioEngine"), @selector(startAndReturnError:), (IMP)hook_engineStart, (IMP *)&orig_engineStart);

        // C paths: only the app's own images, including ones loaded later (the callback also runs for loaded ones).
        NSString *appName = NSBundle.mainBundle.bundlePath.lastPathComponent;
        Dl_info self_info;
        if (appName.length && dladdr((const void *)YTReverbInit, &self_info) && self_info.dli_fname) {
            snprintf(g_appDir, sizeof(g_appDir), "/%s/", appName.UTF8String);
            snprintf(g_selfPath, sizeof(g_selfPath), "%s", self_info.dli_fname);
            AddGOTHook((void *)AudioQueueStart, (void *)MyAudioQueueStart);
            AddGOTHook((void *)AudioQueueEnqueueBuffer, (void *)MyAudioQueueEnqueueBuffer);
            AddGOTHook((void *)AudioQueueEnqueueBufferWithParameters, (void *)MyAudioQueueEnqueueBufferWithParameters);
            AddGOTHook((void *)AudioQueueDispose, (void *)MyAudioQueueDispose);
            AddGOTHook((void *)AudioUnitSetProperty, (void *)MyAudioUnitSetProperty);
            _dyld_register_func_for_add_image(PatchImage);
        }
    }
}
