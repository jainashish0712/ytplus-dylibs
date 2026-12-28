// YTReverb.h - C API between the YTReverb audio engine (YTReverb.m) and its HUD (YTReverbUI.m).
// Every setter saves its value (EQ changes into the selected EQ preset); all of it is restored on the next launch.
#import <Foundation/Foundation.h>
#include <stdbool.h>

#define YTREVERB_EQ_BANDS 16
#define YTREVERB_PRESETS 3

void YTReverb_SetEnabled(bool enabled);           // master switch (off = audio untouched)
bool YTReverb_IsEnabled(void);
void YTReverb_SetPitch(float semitones);          // -4 ... +4, tempo unchanged
float YTReverb_GetPitch(void);
void YTReverb_SetWetDry(float wet, float dry);    // 0 ... 1; DSP uses equal-power cos/sin Mix from wet (dry kept for API compat)
float YTReverb_GetWet(void);
void YTReverb_SetSpace(float seconds);            // 0.3 ... 8.0 s (Geode / FabFilter Pro-R Space)
float YTReverb_GetSpace(void);
void YTReverb_SetDecayRate(float percent);        // 25 ... 400 % (Geode / FabFilter Pro-R Decay Rate)
float YTReverb_GetDecayRate(void);
void YTReverb_SetPreamp(float dB);                // -12 ... +12 dB, smoothed before lookahead peak limiter
float YTReverb_GetPreamp(void);

// EQ: 16 peaking bands on the final mix. Default bands 25 Hz ... 16 kHz, all 0 dB (= audio untouched).
void YTReverb_SetEQGain(int band, float dB);      // -12 ... +12
float YTReverb_GetEQGain(int band);
void YTReverb_SetEQFreq(int band, float hz);      // clamped to YTReverb_GetEQFreqRange
float YTReverb_GetEQFreq(int band);
void YTReverb_GetEQFreqRange(int band, float *minHz, float *maxHz);  // between its neighbours (1/12 octave gap), 20 Hz ... 18 kHz
void YTReverb_FlatEQ(void);                       // every band of the selected EQ preset to 0 dB (frequencies kept)

// EQ presets: each keeps the 16 band frequencies and gains, and starts flat (= EQ off, the default).
// Selecting one loads it; later EQ changes save into it. Pitch, mix, space, decay and preamp are not part of a preset.
void YTReverb_SelectPreset(int index);            // 0 ... YTREVERB_PRESETS - 1
int YTReverb_GetPreset(void);
void YTReverb_ResetDefaults(void);                // pitch -0.4, mix 35%, space 1.2 s, decay 100%, preamp 0 dB, processing on,
                                                  // and selects EQ preset 1 as saved (its bands are not changed)

// Impulse response (.irs / .wav / .flac): runs independently in parallel with Geode reverb when enabled and loaded.
// Persists in Documents/YTReverb/ and defaults to enabled on launch once imported.
bool YTReverb_ImportIR(NSString *sourcePath, NSString **errorOut);
void YTReverb_ClearIR(void);
void YTReverb_SetIREnabled(bool enabled);
bool YTReverb_IsIREnabled(void);
NSString *YTReverb_GetIRName(void);               // nil when no IR is imported
NSString *YTReverb_GetIRStatus(void);             // live status / error / block count / wet peak
