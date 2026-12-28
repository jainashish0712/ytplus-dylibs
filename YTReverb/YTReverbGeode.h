// YTReverbGeode.h - C bridge to Geode (FabFilter Pro-R style reverb ported from taurusspottweak).
#ifndef YTREVERB_GEODE_H
#define YTREVERB_GEODE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct YTRGeode YTRGeode;

YTRGeode *YTRGeodeCreate(double rate, float spaceSec, float decayPct);
void YTRGeodeSet(YTRGeode *r, float spaceSec, float decayPct);
void YTRGeodeSetSampleRate(YTRGeode *r, double rate);
void YTRGeodeReset(YTRGeode *r);
void YTRGeodeRun(YTRGeode *r, const float *inL, const float *inR, float *outL, float *outR, uint32_t frames);
void YTRGeodeFree(YTRGeode *r);

#ifdef __cplusplus
}
#endif

#endif
