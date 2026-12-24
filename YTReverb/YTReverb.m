// YTReverb.m - reverb + pitch shift for YouTube (Apple frameworks only, no Substrate).
//
// Reused from instreverblib/InstagramReverb.m:
//   - the DSP (Schroeder-Moorer reverb + time-domain pitch shifter, per-stream instances, smoothing), unchanged
//     except: the always-on output soft clip (faint intermodulation buzz) is now a transparent limiter, the pitch
//     shifter reads its delay line with a 16-point windowed sinc instead of linear interpolation (background hiss)
//     and fades in/out instead of switching hard at 0 st (click), and switching processing back on starts clean
//   - AudioQueue processing tap, AVPlayerItem MTAudioProcessingTap, AudioUnit render-callback wrapper, GOT patcher
// New for YouTube:
//   - AVSampleBufferAudioRenderer path: YouTube's own player hands audio to Apple as CMSampleBuffers. Each buffer is
//     decoded here to float PCM (AudioConverter: AAC, Opus, any PCM), processed, and enqueued instead of the original,
//     with the same timestamp. If anything fails for a format, that format passes through untouched (fallback).
//   - the AudioUnit wrapper really processes audio (the Instagram one only forwarded), float formats only
//   - GOT patching is limited to the app's own images (never system libraries, never this dylib)
//   - AVPlayerItem tracks load asynchronously (the old synchronous call could block the main thread)
//   - 16-band EQ on the final mix (movable bands, auto headroom) with 3 presets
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
// DSP (verbatim from InstagramReverb.m except the output stage and the pitch read / fade, see ProcessSampleStereo)
// ============================================================================
#define COMB_COUNT 4
#define ALLPASS_COUNT 2
#define PITCH_BUF_SIZE 4096
#define PITCH_BUF_MASK (PITCH_BUF_SIZE - 1)
#define PITCH_FADE_STEP (1.0f / 512.0f)  // direct <-> shifted crossfade, per sample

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
    double b0, b1, b2, a1, a2;                     // normalized peaking-filter coefficients
    double x1L, x2L, y1L, y2L, x1R, x2R, y1R, y2R; // direct form I state (double: low bands at 48 kHz need it)
    float gain, freq;                              // what the coefficients are for (glide toward the targets)
    bool active;                                   // gain != 0 dB and the band is below 0.45 x sample rate
} EQBand;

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
    float pitchMix;       // 0 = direct input, 1 = shifted; fades so switching pitch on/off (0 st) doesn't click

    float limEnv;         // output limiter: held peak level
    int limHold;          // samples left before limEnv may fall

    EQBand eq[YTREVERB_EQ_BANDS];
    bool eqOn;            // at least one band active (all flat = the EQ stage is skipped, audio bit-exact)
    bool eqDirty;         // sample rate changed: recompute every band
    bool eqStarted;       // first EQSync done (the headroom gain starts at its target, not at 1)
    int eqTick;           // samples until the next EQSync
    float eqPre;          // auto headroom: mix is lowered by half the biggest boost (target, set every EQSync)
    float eqPreCur;       // ...applied smoothed per sample: a stepped gain ticks (-55 dB measured vs -98 dB)
    float eqX1L, eqX2L, eqX1R, eqX2R;  // last two samples entering the EQ (seed for a band that switches on)
    float sampleRate;     // stream rate, reported by each audio path (44100 until then)
    float targetEQGain[YTREVERB_EQ_BANDS];  // g_dsp only: the user's values, read by every stream each buffer
    float targetEQFreq[YTREVERB_EQ_BANDS];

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
        float h = 0.5f * (1.0f - cosf(2.0f * (float)M_PI * (float)k / (float)HANN_SIZE));
        float h1 = 1.0f - h;
        // Equal-power crossfade without slope cusps: w0(off0)^2 + w1(off1)^2 == 1 at every sample.
        g_hann[k] = h / sqrtf(h * h + h1 * h1);
    }
}

static inline float HannLookup(float off) {
    int i = (int)off;
    if (i < 0) i = 0;
    if (i > HANN_SIZE - 1) i = HANN_SIZE - 1;
    float frac = off - (float)i;
    return g_hann[i] + frac * (g_hann[i + 1] - g_hann[i]);
}

// Pitch-shifter delay-line read. The Instagram code used linear interpolation between two samples. The read position
// slides by (1 - ratio) per sample, so the fraction sweeps 0..1 about every 44 samples at -0.4 st, and linear
// interpolation's error (which grows with frequency) is re-modulated at ~1 kHz: fizz around every high frequency,
// heard as background hiss (8 kHz: -25 dB, 12 kHz: -16 dB relative to the tone). A 16-point Kaiser-windowed sinc
// (beta 8, 256 phases, linear between phases) measured -81..-93 dB for 4-15 kHz tones; reading 8 samples further
// back means every point is already written. Cost: 16 MACs per channel per tap.
#define SINC_TAPS 16
#define SINC_HALF (SINC_TAPS / 2)
#define SINC_PHASES 256
static float g_sinc[SINC_PHASES + 1][SINC_TAPS];  // row p: weights for reading at fraction p/SINC_PHASES

static double BesselI0(double x) {
    double sum = 1.0, term = 1.0, q = x * x / 4.0;
    for (int k = 1; k < 50; ++k) {
        term *= q / ((double)k * (double)k);
        sum += term;
        if (term < 1e-12 * sum) break;
    }
    return sum;
}

static void InitSincTable(void) {
    const double beta = 8.0;
    for (int p = 0; p <= SINC_PHASES; ++p) {
        double fr = (double)p / SINC_PHASES, h[SINC_TAPS], sum = 0.0;
        for (int t = 0; t < SINC_TAPS; ++t) {
            double d = (double)(t - (SINC_HALF - 1)) - fr;  // point t sits at k-7..k+8, the read position at k+fr
            double r = d / SINC_HALF;
            double win = BesselI0(beta * sqrt(fmax(0.0, 1.0 - r * r))) / BesselI0(beta);
            double s = fabs(d) < 1e-12 ? 1.0 : sin(M_PI * d) / (M_PI * d);
            h[t] = s * win;
            sum += h[t];
        }
        for (int t = 0; t < SINC_TAPS; ++t) g_sinc[p][t] = (float)(h[t] / sum);  // unity gain at every fraction
    }
}

// Reads both channels at (newest sample - SINC_HALF - off), off in [0, 1024). Whole and fractional parts are split
// so the fraction keeps full float precision. Indices are masked into the buffer.
static inline void SincRead(const ReverbDSP *dsp, float off, float *outL, float *outR) {
    int io = (int)off;
    float fr = 1.0f - (off - (float)io);                 // read at k + fr, fr in (0, 1]
    int k = dsp->pitchWriteIdx - SINC_HALF - 1 - io;
    float pf = fr * (float)SINC_PHASES;
    int p = (int)pf;
    if (p > SINC_PHASES - 1) p = SINC_PHASES - 1;
    if (p < 0) p = 0;
    float a = pf - (float)p;
    const float *c0 = g_sinc[p], *c1 = g_sinc[p + 1];
    int base = k - (SINC_HALF - 1);
    float sL = 0.0f, sR = 0.0f;
    for (int t = 0; t < SINC_TAPS; ++t) {
        float c = c0[t] + a * (c1[t] - c0[t]);
        int i = (base + t) & PITCH_BUF_MASK;
        sL += c * dsp->pitchBufL[i];
        sR += c * dsp->pitchBufR[i];
    }
    *outL = sL;
    *outR = sR;
}

// Final clamp; NaN becomes silence (fminf/fmaxf would turn it into full-scale DC).
static inline float Clamp1(float v) {
    return v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : (isnan(v) ? 0.0f : v));
}

// ============================================================================
// 16-band EQ: peaking filters (RBJ Audio EQ Cookbook) on the final mix, before the limiter.
// ============================================================================
static const float kEQDefaultFreq[YTREVERB_EQ_BANDS] = {25, 38, 59, 91, 140, 215, 330, 510,
                                                        785, 1200, 1900, 2900, 4400, 6800, 10400, 16000};
#define EQ_Q 2.3              // bandwidth ~0.62 octave = the default band spacing
#define EQ_MAX_DB 12.0f
#define EQ_FREQ_MIN 20.0f
#define EQ_FREQ_MAX 18000.0f
#define EQ_GAP 1.0594631f     // neighbouring bands stay at least 1/12 octave apart (and in order)
// The bands follow the user's values every 8 samples, gliding 1 dB and 1/6 octave per 1024 samples (~45 dB/s,
// ~9 octaves/s). Updating once per audio buffer left -45 dB clicks on a preset switch (all 16 bands changing gain
// and frequency at once); every 32 samples -64 dB, every 8 samples -72 dB. Coefficients are only recomputed for
// bands that are moving, so the cost is ~2% of a core for the ~0.5 s a glide lasts.
#define EQ_SYNC_FRAMES 8
#define EQ_GLIDE_DB (1.0f / 128.0f)   // per sync
#define EQ_GLIDE_RATIO 1.0009029f     // per sync: 2^(1/768)

static void EQComputeBand(ReverbDSP *dsp, int i) {
    EQBand *b = &dsp->eq[i];
    // A band that glided back to 0 dB stays on (exactly unity gain) until its state has settled, see EQSync.
    bool on = b->freq < 0.45f * dsp->sampleRate && (b->gain != 0.0f || b->active);
    if (on && !b->active) {
        // Seed the state as if the band had been running at 0 dB (output = input), so switching on doesn't click:
        // its input is the output of the nearest active band below it, or the EQ input.
        double x1L = dsp->eqX1L, x2L = dsp->eqX2L, x1R = dsp->eqX1R, x2R = dsp->eqX2R;
        for (int j = i - 1; j >= 0; --j) {
            if (!dsp->eq[j].active) continue;
            x1L = dsp->eq[j].y1L; x2L = dsp->eq[j].y2L; x1R = dsp->eq[j].y1R; x2R = dsp->eq[j].y2R;
            break;
        }
        b->x1L = b->y1L = x1L; b->x2L = b->y2L = x2L;
        b->x1R = b->y1R = x1R; b->x2R = b->y2R = x2R;
    }
    b->active = on;
    if (!on) return;
    double A = pow(10.0, b->gain / 40.0);
    double w0 = 2.0 * M_PI * b->freq / dsp->sampleRate;
    double alpha = sin(w0) / (2.0 * EQ_Q), c = cos(w0), a0 = 1.0 + alpha / A;
    b->b0 = (1.0 + alpha * A) / a0;
    b->b1 = (-2.0 * c) / a0;
    b->b2 = (1.0 - alpha * A) / a0;
    b->a1 = b->b1;
    b->a2 = (1.0 - alpha / A) / a0;
}

// Every EQ_SYNC_FRAMES samples (from ProcessSampleStereo): glide each band toward the user's values, recompute
// what changed. Reads the g_dsp targets lock-free like DSPSyncParams.
static void EQSync(ReverbDSP *dsp) {
    float maxBoost = 0.0f;
    bool any = false;
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
        EQBand *b = &dsp->eq[i];
        float tg = g_dsp.targetEQGain[i], tf = g_dsp.targetEQFreq[i];
        if (!isfinite(tg)) tg = 0.0f;
        tg = fmaxf(-EQ_MAX_DB, fminf(EQ_MAX_DB, tg));
        if (!isfinite(tf) || tf < EQ_FREQ_MIN || tf > EQ_FREQ_MAX) tf = kEQDefaultFreq[i];
        float g = b->gain + fmaxf(-EQ_GLIDE_DB, fminf(EQ_GLIDE_DB, tg - b->gain));
        float f = b->freq;
        if (!(f >= EQ_FREQ_MIN)) f = tf;
        else if (tf > f * EQ_GLIDE_RATIO) f *= EQ_GLIDE_RATIO;
        else if (tf < f / EQ_GLIDE_RATIO) f /= EQ_GLIDE_RATIO;
        else f = tf;
        if (g != b->gain || f != b->freq || dsp->eqDirty) {
            b->gain = g;
            b->freq = f;
            EQComputeBand(dsp, i);
        }
        // At 0 dB, output minus input decays on its own (it no longer depends on the input). Dropping the band only
        // once that is below 1e-6 (-120 dBFS) avoids a step; from then on the audio is bit-exact again.
        if (b->active && b->gain == 0.0f && fabs(b->y1L - b->x1L) < 1e-6 && fabs(b->y2L - b->x2L) < 1e-6 &&
            fabs(b->y1R - b->x1R) < 1e-6 && fabs(b->y2R - b->x2R) < 1e-6)
            b->active = false;
        if (b->active) {
            any = true;
            maxBoost = fmaxf(maxBoost, b->gain);
        }
    }
    dsp->eqDirty = false;
    // Halve the pre-headroom cut so boosting one band doesn't drop the rest of the mix by the full boost;
    // the transparent peak limiter below catches remaining peaks while flat EQ stays exact 1.0.
    dsp->eqPre = powf(10.0f, (-0.5f * maxBoost) / 20.0f);
    if (!dsp->eqStarted) {  // new stream: no fade from 1 (a boosted preset would start ~11 ms too loud)
        dsp->eqPreCur = dsp->eqPre;
        dsp->eqStarted = true;
    }
    dsp->eqOn = any || fabsf(dsp->eqPreCur - 1.0f) > 1e-5f;  // stay on until the headroom gain is back at 1
}

static inline double EQBiquad(const EQBand *b, double x, double *x1, double *x2, double *y1, double *y2) {
    double y = b->b0 * x + b->b1 * *x1 + b->b2 * *x2 - b->a1 * *y1 - b->a2 * *y2;
    *x2 = *x1; *x1 = x;
    *y2 = *y1; *y1 = y;
    return y;
}

static inline void DSPSetSampleRate(ReverbDSP *dsp, double rate) {
    if (dsp && isfinite(rate) && rate >= 8000.0 && rate <= 384000.0 && (float)rate != dsp->sampleRate) {
        dsp->sampleRate = (float)rate;
        dsp->eqDirty = true;
        dsp->eqTick = 0;  // recompute on the next sample
    }
}

static inline void ProcessSampleStereo(ReverbDSP *dsp, float inL, float inR, float *outL, float *outR) {
    if (dsp->eqTick-- <= 0) {
        dsp->eqTick = EQ_SYNC_FRAMES - 1;
        EQSync(dsp);
    }
    dsp->roomSize += 0.005f * (dsp->targetRoomSize - dsp->roomSize);
    dsp->wet += 0.005f * (dsp->targetWet - dsp->wet);
    dsp->dry += 0.005f * (dsp->targetDry - dsp->dry);

    if (fabsf(dsp->targetPitchRatio - dsp->pitchRatio) > 0.0001f) {
        dsp->pitchRatio += 0.002f * (dsp->targetPitchRatio - dsp->pitchRatio);
        dsp->semitones += 0.002f * (dsp->targetSemitones - dsp->semitones);
    }

    float pInL = inL;
    float pInR = inR;

    // History is written even while pitch is off (0 semitones), so switching it on doesn't replay stale audio.
    dsp->pitchBufL[dsp->pitchWriteIdx] = inL;
    dsp->pitchBufR[dsp->pitchWriteIdx] = inR;

    // The Instagram code switched hard between the direct input and the shifter's read (8 to 1040 samples back) when
    // the ratio crossed 1 +- 0.005: a click on every move to or from 0 st (e.g. Reset from 0 st). Now the shifter
    // keeps running while it fades in or out over 512 samples (~11 ms); at 0 st after the fade it's bypassed as before.
    if (fabsf(dsp->targetPitchRatio - 1.0f) > 0.005f) dsp->pitchMix = fminf(1.0f, dsp->pitchMix + PITCH_FADE_STEP);
    else if (dsp->pitchMix > 0.0f) dsp->pitchMix = fmaxf(0.0f, dsp->pitchMix - PITCH_FADE_STEP);
    if (dsp->pitchMix > 0.0f) {
        float windowSize = 1024.0f;
        float halfWindow = windowSize * 0.5f;

        float off0 = dsp->pitchPhase;
        float off1 = dsp->pitchPhase + halfWindow;
        if (off1 >= windowSize) off1 -= windowSize;

        float w0 = HannLookup(off0);
        float w1 = HannLookup(off1);

        float sL0, sR0, sL1, sR1;
        SincRead(dsp, off0, &sL0, &sR0);
        SincRead(dsp, off1, &sL1, &sR1);

        pInL = (sL0 * w0) + (sL1 * w1);
        pInR = (sR0 * w0) + (sR1 * w1);
        if (dsp->pitchMix < 1.0f) {
            pInL = inL + dsp->pitchMix * (pInL - inL);
            pInR = inR + dsp->pitchMix * (pInR - inR);
        }

        dsp->pitchPhase += (1.0f - dsp->pitchRatio);
        while (dsp->pitchPhase >= windowSize) dsp->pitchPhase -= windowSize;
        while (dsp->pitchPhase < 0.0f) dsp->pitchPhase += windowSize;
    }
    dsp->pitchWriteIdx = (dsp->pitchWriteIdx + 1) & PITCH_BUF_MASK;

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

    // Normalize for uncorrelated dry/wet power while keeping the exact dry:wet ratio
    // (+2.64 dB at the default 65/35 split, exact 1.0 at 100% dry or 100% wet).
    float mixEnergy = (dsp->dry * dsp->dry) + (dsp->wet * dsp->wet);
    float mixNorm = mixEnergy > 1e-6f ? 1.0f / sqrtf(mixEnergy) : 1.0f;
    float oL = ((pInL * dsp->dry) + (wetL * dsp->wet)) * mixNorm;
    float oR = ((pInR * dsp->dry) + (wetR * dsp->wet)) * mixNorm;

    // EQ: only active bands run; with every band at 0 dB this whole block is skipped.
    float eqInL = oL, eqInR = oR;
    if (dsp->eqOn) {
        double l = oL, r = oR;
        for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
            EQBand *b = &dsp->eq[i];
            if (!b->active) continue;
            l = EQBiquad(b, l, &b->x1L, &b->x2L, &b->y1L, &b->y2L);
            r = EQBiquad(b, r, &b->x1R, &b->x2R, &b->y1R, &b->y2R);
        }
        dsp->eqPreCur += 0.002f * (dsp->eqPre - dsp->eqPreCur);  // ~11 ms at 44.1 kHz
        oL = (float)(l * dsp->eqPreCur);
        oR = (float)(r * dsp->eqPreCur);
    }
    dsp->eqX2L = dsp->eqX1L; dsp->eqX1L = eqInL;
    dsp->eqX2R = dsp->eqX1R; dsp->eqX1R = eqInR;

    // Output stage. The Instagram code ran every sample through a soft clip, x(27+x^2)/(27+9x^2), which bends quiet
    // samples too: on loud music at default settings that added intermodulation at -39 dB in the 10-200 Hz band
    // around the music (vs -61 dB without it) - the faint background buzz. This limiter is exactly transparent while
    // the mix stays under 0.98 (at default settings, full-scale music, noise and drums peaked at 0.59-0.75 in tests,
    // so it never acted). When it does act, the gain is held while the signal stays loud (no per-cycle ripple on
    // bass) and recovers over ~0.2 s.
    float peak = fmaxf(fabsf(oL), fabsf(oR));
    if (peak > dsp->limEnv) dsp->limEnv = peak;
    if (peak > dsp->limEnv * 0.9f) dsp->limHold = 2048;
    else if (dsp->limHold > 0) dsp->limHold--;
    else dsp->limEnv *= 0.9999f;
    float g = 1.0f;
    if (dsp->limEnv > 0.98f) g = 0.98f / dsp->limEnv;
    *outL = Clamp1(oL * g);
    *outR = Clamp1(oR * g);
}

// Float32 buffers: interleaved (1 buffer) or non-interleaved (2+ buffers, first two used). The frame count is capped
// by each buffer's byte size, so a short buffer is never read or written past its end.
static inline void ProcessAudioBufferList(ReverbDSP *dsp, UInt32 inNumberFrames, AudioBufferList *ioData) {
    if (!dsp || !ioData || inNumberFrames == 0 || !dsp->enabled) return;

    if (ioData->mNumberBuffers >= 2) {
        float *bufL = (float *)ioData->mBuffers[0].mData;
        float *bufR = (float *)ioData->mBuffers[1].mData;
        if (!bufL || !bufR) return;
        inNumberFrames = MIN(inNumberFrames, (UInt32)(MIN(ioData->mBuffers[0].mDataByteSize, ioData->mBuffers[1].mDataByteSize) / sizeof(float)));
        for (UInt32 frame = 0; frame < inNumberFrames; ++frame) {
            float outL = 0.0f, outR = 0.0f;
            ProcessSampleStereo(dsp, bufL[frame], bufR[frame], &outL, &outR);
            bufL[frame] = outL;
            bufR[frame] = outR;
        }
    } else if (ioData->mNumberBuffers == 1) {
        float *buf = (float *)ioData->mBuffers[0].mData;
        if (!buf) return;
        UInt32 bytes = ioData->mBuffers[0].mDataByteSize;
        UInt32 channels = ioData->mBuffers[0].mNumberChannels;
        if (channels == 0) channels = (UInt32)(bytes / (inNumberFrames * sizeof(float)));
        if (channels == 0) return;  // less than one sample per frame: not the float32 layout this expects
        inNumberFrames = MIN(inNumberFrames, (UInt32)(bytes / (channels * sizeof(float))));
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
    dsp->pitchMix = fabsf(dsp->targetPitchRatio - 1.0f) > 0.005f ? 1.0f : 0.0f;  // a new stream starts shifted, as before
    dsp->enabled = g_dsp.enabled;
    dsp->sampleRate = 44100.0f;
    dsp->eqPre = dsp->eqPreCur = 1.0f;
    dsp->eqDirty = true;  // the first sample's EQSync computes the bands (already at the user's values: no glide)
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
        dsp->eq[i].gain = g_dsp.targetEQGain[i];
        dsp->eq[i].freq = g_dsp.targetEQFreq[i];
    }
    return dsp;
}

// Processing switched back on: forget the audio from before it was switched off (the pitch taps would replay up to
// 23 ms of it, the reverb its old tail). Same state as a fresh instance after a seek; buffer sizes are kept.
static void DSPClearHistory(ReverbDSP *dsp) {
    for (int i = 0; i < COMB_COUNT; ++i) {
        memset(dsp->combL[i].buffer, 0, sizeof(dsp->combL[i].buffer));
        memset(dsp->combR[i].buffer, 0, sizeof(dsp->combR[i].buffer));
        dsp->combL[i].store = dsp->combR[i].store = 0.0f;
    }
    for (int i = 0; i < ALLPASS_COUNT; ++i) {
        memset(dsp->allpassL[i].buffer, 0, sizeof(dsp->allpassL[i].buffer));
        memset(dsp->allpassR[i].buffer, 0, sizeof(dsp->allpassR[i].buffer));
    }
    memset(dsp->pitchBufL, 0, sizeof(dsp->pitchBufL));
    memset(dsp->pitchBufR, 0, sizeof(dsp->pitchBufR));
    dsp->limEnv = 0.0f;
    dsp->limHold = 0;
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) dsp->eq[i].active = false;  // re-seeded from silence below
    dsp->eqX1L = dsp->eqX2L = dsp->eqX1R = dsp->eqX2R = 0.0f;
    dsp->eqDirty = true;
    dsp->eqTick = 0;
}

// Lock-free on purpose (may run on a real-time thread): aligned 32-bit reads can't tear on arm64.
// Called for every buffer, also while processing is off, so the instance sees the off -> on switch.
static inline void DSPSyncParams(ReverbDSP *dsp) {
    dsp->targetRoomSize = g_dsp.targetRoomSize;
    dsp->targetWet = g_dsp.targetWet;
    dsp->targetDry = g_dsp.targetDry;
    dsp->targetSemitones = g_dsp.targetSemitones;
    dsp->targetPitchRatio = g_dsp.targetPitchRatio;
    dsp->damping = g_dsp.damping;
    bool on = g_dsp.enabled;
    if (on && !dsp->enabled) DSPClearHistory(dsp);
    dsp->enabled = on;
}

static void DSPDestroyInstance(ReverbDSP *dsp) {
    free(dsp);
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
    CMTime nextPTS;                  // where the previous output buffer ended (sample-rate timescale)
    BOOL havePTS;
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
    havePTS = NO;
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
    if (!src || src->mChannelsPerFrame == 0 || src->mChannelsPerFrame > 2 || src->mSampleRate <= 0) {
        s->failed = YES;  // only mono/stereo is processed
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
    if (!s->dsp && !(s->dsp = DSPCreateInstance())) return NULL;  // StreamReset couldn't re-create it (out of memory)

    const AudioStreamBasicDescription *src = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (CMGetAttachment(sb, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, NULL)) {
        AudioConverterReset(s->conv);
        s->havePTS = NO;
    }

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
        s->failed = YES;  // decode error: pass this format through from now on (until it changes)
        return NULL;
    }
    UInt32 outFrames = (UInt32)(pcm.length / bpf);
    if (!outFrames) {
        if (++s->emptyRuns > 8) {  // a decoder that never outputs must not mute the video: give up on this format
            s->failed = YES;
            return NULL;
        }
        *drop = YES;  // decoder still priming: nothing to play yet (enqueuing the original would mix formats)
        return NULL;
    }
    s->emptyRuns = 0;

    DSPSetSampleRate(s->dsp, s->outASBD.mSampleRate);
    DSPSyncParams(s->dsp);
    ProcessAudioBufferList(s->dsp, outFrames, &(AudioBufferList){1, {{s->outASBD.mChannelsPerFrame, (UInt32)pcm.length, pcm.mutableBytes}}});

    // Safety net: butt each output buffer against the previous one when they're off by under 10 ms (rounded
    // timestamps, or a decoder returning a few frames more/less than the buffer spans), so the PCM stream never has
    // micro-gaps/overlaps (clicks at the buffer rate). Larger jumps are real (seek, new segment): use the original time.
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    int32_t rate = (int32_t)lround(s->outASBD.mSampleRate);
    if (CMTIME_IS_NUMERIC(pts) && rate > 0) {
        double off = s->havePTS ? CMTimeGetSeconds(CMTimeSubtract(pts, s->nextPTS)) : INFINITY;
        if (fabs(off) >= 0.01) s->nextPTS = CMTimeConvertScale(pts, rate, kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        pts = s->nextPTS;
        s->nextPTS.value += outFrames;
        s->havePTS = YES;
    } else {
        s->havePTS = NO;
    }

    CMBlockBufferRef obb = NULL;
    CMSampleBufferRef osb = NULL;
    st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, pcm.length, kCFAllocatorDefault, NULL, 0, pcm.length,
                                            kCMBlockBufferAssureMemoryNowFlag, &obb);
    if (st == noErr) st = CMBlockBufferReplaceDataBytes(pcm.bytes, obb, 0, pcm.length);
    if (st == noErr)
        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, obb, s->outFmt, outFrames,
                                                                  pts, NULL, &osb);
    if (obb) CFRelease(obb);
    if (st != noErr || !osb) {
        if (osb) CFRelease(osb);
        s->failed = YES;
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
        orig_enqueue(self, _cmd, processed);
        CFRelease(processed);
    } else if (!drop) {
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
            s->havePTS = NO;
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
    if (dsp && err == noErr && bufferListInOut) {  // ProcessAudioBufferList does nothing while processing is off
        CMItemCount frames = numberFramesOut ? *numberFramesOut : numberFrames;
        if (frames > 0 && bufferListInOut->mNumberBuffers > 0 && bufferListInOut->mBuffers[0].mData) {
            DSPSyncParams(dsp);
            ProcessAudioBufferList(dsp, (UInt32)frames, bufferListInOut);
        }
    }
}

static void MyMTTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    *tapStorageOut = DSPCreateInstance();
}

static void MyMTTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *format) {
    if (format) DSPSetSampleRate((ReverbDSP *)MTAudioProcessingTapGetStorage(tap), format->mSampleRate);
}

static void MyMTTapFinalize(MTAudioProcessingTapRef tap) {
    DSPDestroyInstance((ReverbDSP *)MTAudioProcessingTapGetStorage(tap));
}

static void AttachAudioMix(AVPlayerItem *item) {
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
            callbacks.prepare = MyMTTapPrepare;
            callbacks.finalize = MyMTTapFinalize;
            callbacks.process = MyMTTapProcess;
            // One tap (and so one DSP instance) per track: a shared tap would run two tracks' audio through one state.
            NSMutableArray *params = [NSMutableArray array];
            for (AVAssetTrack *track in tracks) {
                MTAudioProcessingTapRef tap = NULL;
                if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) != noErr || !tap)
                    continue;  // this track plays untouched
                AVMutableAudioMixInputParameters *p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                p.audioTapProcessor = tap;
                CFRelease(tap);  // the parameters retain it
                [params addObject:p];
            }
            if (params.count == 0) return;
            AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
            mix.inputParameters = params;
            it.audioMix = mix;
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
    if (dsp && status == noErr && outNumberFrames && *outNumberFrames > 0) {
        DSPSyncParams(dsp);
        ProcessAudioBufferList(dsp, *outNumberFrames, ioData);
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
        DSPDestroyInstance(dsp);  // not float32 (or no tap): this queue stays untouched
        dsp = NULL;
    } else {
        DSPSetSampleRate(dsp, fmt.mSampleRate);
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
    _Atomic int fmtState;  // 0 = check on the next render, 1 = float32 mono/stereo (processed), 2 = other (untouched)
} RenderCallbackWrapper;

static RenderCallbackWrapper sWrappers[MAX_WRAPPERS];
static int sWrapperCount = 0;
static pthread_mutex_t sWrapperLock = PTHREAD_MUTEX_INITIALIZER;

static OSStatus WrappedRenderCallback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp,
                                      UInt32 inBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    RenderCallbackWrapper *w = (RenderCallbackWrapper *)inRefCon;
    if (!w || !w->origProc) return noErr;
    OSStatus st = w->origProc(w->origRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    if (st != noErr || !ioData || !w->dsp) return st;

    int fs = atomic_load(&w->fmtState);
    if (fs == 0) {  // once per callback registration and after each stream format change
        AudioStreamBasicDescription f = {0};
        UInt32 size = sizeof(f);
        BOOL ok = AudioUnitGetProperty(w->unit, kAudioUnitProperty_StreamFormat, w->scope, w->element, &f, &size) == noErr &&
                  f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat) &&
                  f.mBitsPerChannel == 32 && f.mChannelsPerFrame >= 1 && f.mChannelsPerFrame <= 2;
        fs = ok ? 1 : 2;
        if (ok) DSPSetSampleRate(w->dsp, f.mSampleRate);
        atomic_store(&w->fmtState, fs);
    }
    if (fs == 1) {
        DSPSyncParams(w->dsp);
        ProcessAudioBufferList(w->dsp, inNumberFrames, ioData);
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
    OSStatus st = AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
    if (inID == kAudioUnitProperty_StreamFormat) {
        // The app changed a format of this unit (after the set, so the re-check sees the new one): check it again
        // before processing, so e.g. a switch to Int16 is never processed as float.
        pthread_mutex_lock(&sWrapperLock);
        for (int i = 0; i < sWrapperCount; i++)
            if (sWrappers[i].unit == inUnit) atomic_store(&sWrappers[i].fmtState, 0);
        pthread_mutex_unlock(&sWrapperLock);
    }
    return st;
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
// Public API. Pitch, reverb mix, room and the on/off switch are saved as they change. The EQ has 3 presets
// (band frequencies + gains); every EQ change is saved into the selected one.
// Called on the main thread (HUD); audio threads only read the g_dsp targets.
// ============================================================================
static NSString *const kEnabledKey = @"YTReverb.Enabled", *const kPitchKey = @"YTReverb.Pitch",
                *const kWetKey = @"YTReverb.Wet", *const kRoomKey = @"YTReverb.Room",
                *const kPresetsKey = @"YTReverb.Presets", *const kPresetKey = @"YTReverb.Preset";
static const float kDefaultPitch = -0.4f, kDefaultWet = 0.35f, kDefaultRoom = 0.65f;

typedef struct {
    float eqFreq[YTREVERB_EQ_BANDS], eqGain[YTREVERB_EQ_BANDS];
} YTREQPreset;
static YTREQPreset g_presets[YTREVERB_PRESETS];
static int g_preset;  // selected, 0-based

static void FlatPreset(YTREQPreset *p) {  // the default EQ: off (every band 0 dB at the default frequencies)
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
        p->eqFreq[i] = kEQDefaultFreq[i];
        p->eqGain[i] = 0.0f;
    }
}

static float ClampF(float v, float lo, float hi, float fallback) {
    return isfinite(v) ? fmaxf(lo, fminf(hi, v)) : fallback;
}

static float NumberOr(id v, float fallback) {
    return [v isKindOfClass:NSNumber.class] && isfinite([v floatValue]) ? [v floatValue] : fallback;
}

// In range, in order, neighbours at least 1/12 octave apart (what YTReverb_SetEQFreq maintains).
static bool EQFreqsValid(const float *f) {
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
        if (!isfinite(f[i]) || f[i] < EQ_FREQ_MIN || f[i] > EQ_FREQ_MAX) return false;
        if (i > 0 && f[i] < f[i - 1] * EQ_GAP * 0.999f) return false;
    }
    return true;
}

static void SavePresets(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (int p = 0; p < YTREVERB_PRESETS; ++p) {
        NSMutableArray *f = [NSMutableArray array], *g = [NSMutableArray array];
        for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
            [f addObject:@(g_presets[p].eqFreq[i])];
            [g addObject:@(g_presets[p].eqGain[i])];
        }
        [all addObject:@{@"EQFreq": f, @"EQGain": g}];
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:all forKey:kPresetsKey];
    [d setInteger:g_preset forKey:kPresetKey];
}

// Anything missing or invalid falls back to flat: the frequencies of a preset as a set, the gains band by band.
static void LoadPresets(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (int p = 0; p < YTREVERB_PRESETS; ++p) FlatPreset(&g_presets[p]);
    id saved = [d objectForKey:kPresetsKey];
    NSArray *arr = [saved isKindOfClass:NSArray.class] ? saved : nil;
    for (int p = 0; p < YTREVERB_PRESETS && p < (int)arr.count; ++p) {
        NSDictionary *dict = [arr[p] isKindOfClass:NSDictionary.class] ? arr[p] : nil;
        NSArray *f = [dict[@"EQFreq"] isKindOfClass:NSArray.class] ? dict[@"EQFreq"] : nil;
        NSArray *g = [dict[@"EQGain"] isKindOfClass:NSArray.class] ? dict[@"EQGain"] : nil;
        YTREQPreset *pr = &g_presets[p];
        if (f.count == YTREVERB_EQ_BANDS) {
            float freqs[YTREVERB_EQ_BANDS];
            for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) freqs[i] = NumberOr(f[i], NAN);
            if (EQFreqsValid(freqs)) memcpy(pr->eqFreq, freqs, sizeof(freqs));
        }
        if (g.count == YTREVERB_EQ_BANDS)
            for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) pr->eqGain[i] = ClampF(NumberOr(g[i], 0.0f), -EQ_MAX_DB, EQ_MAX_DB, 0.0f);
    }
    NSInteger idx = [d integerForKey:kPresetKey];
    g_preset = (idx >= 0 && idx < YTREVERB_PRESETS) ? (int)idx : 0;
}

// Selected EQ preset -> the targets every audio stream follows (the bands glide there, no clicks).
static void ApplyPreset(void) {
    const YTREQPreset *p = &g_presets[g_preset];
    pthread_mutex_lock(&g_dsp.lock);
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) {
        g_dsp.targetEQFreq[i] = p->eqFreq[i];
        g_dsp.targetEQGain[i] = p->eqGain[i];
    }
    pthread_mutex_unlock(&g_dsp.lock);
}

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
    semitones = ClampF(semitones, -4.0f, 4.0f, kDefaultPitch);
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
    wet = ClampF(wet, 0.0f, 1.0f, kDefaultWet);
    dry = ClampF(dry, 0.0f, 1.0f, 1.0f - wet);
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetWet = wet;
    g_dsp.targetDry = dry;
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setFloat:wet forKey:kWetKey];  // restored with dry = 1 - wet, as the HUD sets it
}

float YTReverb_GetWet(void) {
    return g_dsp.targetWet;
}

void YTReverb_SetRoomSize(float roomSize) {
    roomSize = ClampF(roomSize, 0.10f, 0.98f, kDefaultRoom);
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetRoomSize = roomSize;
    pthread_mutex_unlock(&g_dsp.lock);
    [NSUserDefaults.standardUserDefaults setFloat:roomSize forKey:kRoomKey];
}

float YTReverb_GetRoomSize(void) {
    return g_dsp.targetRoomSize;
}

void YTReverb_SetEQGain(int band, float dB) {
    if (band < 0 || band >= YTREVERB_EQ_BANDS) return;
    dB = ClampF(dB, -EQ_MAX_DB, EQ_MAX_DB, 0.0f);
    g_presets[g_preset].eqGain[band] = dB;
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetEQGain[band] = dB;
    pthread_mutex_unlock(&g_dsp.lock);
    SavePresets();
}

float YTReverb_GetEQGain(int band) {
    return (band >= 0 && band < YTREVERB_EQ_BANDS) ? g_presets[g_preset].eqGain[band] : 0.0f;
}

void YTReverb_GetEQFreqRange(int band, float *minHz, float *maxHz) {
    float lo = EQ_FREQ_MIN, hi = EQ_FREQ_MAX;
    if (band >= 0 && band < YTREVERB_EQ_BANDS) {
        const float *f = g_presets[g_preset].eqFreq;
        if (band > 0) lo = f[band - 1] * EQ_GAP;
        if (band < YTREVERB_EQ_BANDS - 1) hi = f[band + 1] / EQ_GAP;
    }
    if (minHz) *minHz = lo;
    if (maxHz) *maxHz = hi;
}

void YTReverb_SetEQFreq(int band, float hz) {
    if (band < 0 || band >= YTREVERB_EQ_BANDS) return;
    float lo, hi;
    YTReverb_GetEQFreqRange(band, &lo, &hi);
    hz = ClampF(hz, lo, hi, g_presets[g_preset].eqFreq[band]);
    g_presets[g_preset].eqFreq[band] = hz;
    pthread_mutex_lock(&g_dsp.lock);
    g_dsp.targetEQFreq[band] = hz;
    pthread_mutex_unlock(&g_dsp.lock);
    SavePresets();
}

float YTReverb_GetEQFreq(int band) {
    return (band >= 0 && band < YTREVERB_EQ_BANDS) ? g_presets[g_preset].eqFreq[band] : 0.0f;
}

void YTReverb_FlatEQ(void) {
    for (int i = 0; i < YTREVERB_EQ_BANDS; ++i) g_presets[g_preset].eqGain[i] = 0.0f;
    ApplyPreset();
    SavePresets();
}

void YTReverb_SelectPreset(int index) {
    if (index < 0 || index >= YTREVERB_PRESETS) return;
    g_preset = index;
    ApplyPreset();
    SavePresets();
}

int YTReverb_GetPreset(void) {
    return g_preset;
}

// Pitch, reverb and room back to the defaults, processing on, and EQ preset 1 selected as it is saved: Reset never
// erases a preset (the default EQ is flat, which is what every preset starts as and what Flat gives).
void YTReverb_ResetDefaults(void) {
    YTReverb_SetPitch(kDefaultPitch);
    YTReverb_SetWetDry(kDefaultWet, 1.0f - kDefaultWet);
    YTReverb_SetRoomSize(kDefaultRoom);
    YTReverb_SelectPreset(0);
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
        InitSincTable();

        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        [d registerDefaults:@{kEnabledKey: @YES}];
        YTReverb_SetPitch(NumberOr([d objectForKey:kPitchKey], kDefaultPitch));  // the setters clamp and re-save
        float wet = ClampF(NumberOr([d objectForKey:kWetKey], kDefaultWet), 0.0f, 1.0f, kDefaultWet);
        YTReverb_SetWetDry(wet, 1.0f - wet);
        YTReverb_SetRoomSize(NumberOr([d objectForKey:kRoomKey], kDefaultRoom));
        LoadPresets();
        ApplyPreset();
        SavePresets();  // keeps the repaired values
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
