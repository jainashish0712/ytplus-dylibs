// YTReverbGeode.mm - Geode reverb bridge (ported directly from jainashish0712/taurusspottweak SGDSPReverb.mm).
// Exposes FabFilter Pro-R's Space (0.3..8.0 s) and Decay Rate (25..400%); remaining params use AudioEffectsSettings defaults.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "geode/GeodeEngine.hpp"
#pragma clang diagnostic pop
#include <cmath>
#include <new>
#include "YTReverbGeode.h"

using namespace geode;

namespace {

// Maps decay seconds (0.3..8.0 s) to Geode's normalized room position (0..1), matching SGDSPReverb.mm.
float spacePosition(double seconds) {
    float lo = 0.0f, hi = 1.0f;
    for (int i = 0; i < 32; ++i) {
        float mid = 0.5f * (lo + hi);
        if (spaceAt(mid).decayS < seconds) lo = mid;
        else hi = mid;
    }
    return 0.5f * (lo + hi);
}

void applySpaceDecay(Engine &e, float spaceSec, float decayPct) {
    e.p[kSpace] = spacePosition(clampf(spaceSec, 0.3f, 8.0f));
    e.p[kDecayRate] = clampf(decayPct, kDecayMin, kDecayMax);
}

} // namespace

struct YTRGeode {
    Engine engine;
    double rate;
};

YTRGeode *YTRGeodeCreate(double rate, float spaceSec, float decayPct) {
    try {
        YTRGeode *r = new YTRGeode();
        r->rate = rate >= 8000.0 ? rate : 44100.0;
        r->engine.setSampleRate((float)r->rate);
        float *p = r->engine.p;
        // Defaults from taurusspottweak AudioEffectsSettings.m (Modern style, no post-EQ since YTReverb has its own 16-band EQ).
        p[kBrightness] = 50.0f;
        p[kCharacter] = 20.0f;
        p[kDistance] = 20.0f;
        p[kWidth] = 100.0f;
        p[kMix] = 100.0f;  // pure wet out; YTReverb handles parallel IR / equal-power Mix
        p[kOutput] = 0.0f;
        p[kAlgorithm] = kModern;
        p[kThickness] = 0.0f;
        p[kPredelay] = 0.0f;
        p[kPredelaySync] = 0.0f;
        p[kDucking] = 0.0f;
        p[kAutoGate] = 0.0f;
        p[kGateHold] = 150.0f;
        p[kFreeze] = 0.0f;
        applySpaceDecay(r->engine, spaceSec, decayPct);
        r->engine.reset();
        return r;
    } catch (...) {
        return nullptr;
    }
}

void YTRGeodeSet(YTRGeode *r, float spaceSec, float decayPct) {
    if (!r) return;
    applySpaceDecay(r->engine, spaceSec, decayPct);
}

void YTRGeodeSetSampleRate(YTRGeode *r, double rate) {
    if (!r || rate < 8000.0 || rate > 384000.0 || std::fabs(rate - r->rate) < 1.0) return;
    r->rate = rate;
    r->engine.setSampleRate((float)rate);
}

void YTRGeodeReset(YTRGeode *r) {
    if (r) r->engine.reset();
}

void YTRGeodeRun(YTRGeode *r, const float *inL, const float *inR, float *outL, float *outR, uint32_t frames) {
    if (!r || !frames) return;
    r->engine.process(inL, inR, outL, outR, frames);
}

void YTRGeodeFree(YTRGeode *r) {
    delete r;
}
