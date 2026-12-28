// YTReverbConvolver.h - partitioned FFT convolver for .irs / .wav / .flac impulse responses.
// Ported from jainashish0712/taurusspottweak SGDSPConvolver (Accelerate vDSP + ExtAudioFile, no extra deps).
#ifndef YTREVERB_CONVOLVER_H
#define YTREVERB_CONVOLVER_H

#include <stdbool.h>
#include <stddef.h>

#define YTR_CONV_BLOCK 1024
#define YTR_CONV_MAX_FRAMES (1 << 19)  // ~10.9 s at 48 kHz

typedef struct YTRConvolver YTRConvolver;

typedef struct {
    float *responses[4];
    int paths;
    size_t length;
} YTRImpulse;

bool YTRReadImpulse(const char *path, double rate, YTRImpulse *impulse, char *error, size_t errorSize);
void YTRFreeImpulse(YTRImpulse *impulse);

YTRConvolver *YTRConvolverCreate(const float *const *responses, int paths, size_t length);
void YTRConvolverFree(YTRConvolver *convolver);
void YTRConvolverProcess(YTRConvolver *convolver, float *left, float *right);

#endif
