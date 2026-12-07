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
void YTReverb_SetWetDry(float wet, float dry);    // 0 ... 1 each (the HUD always passes dry = 1 - wet)
float YTReverb_GetWet(void);
void YTReverb_SetRoomSize(float roomSize);        // 0.10 ... 0.98
float YTReverb_GetRoomSize(void);

// EQ: 16 peaking bands on the final mix. Default bands 25 Hz ... 16 kHz, all 0 dB (= audio untouched).
void YTReverb_SetEQGain(int band, float dB);      // -12 ... +12
float YTReverb_GetEQGain(int band);
void YTReverb_SetEQFreq(int band, float hz);      // clamped to YTReverb_GetEQFreqRange
float YTReverb_GetEQFreq(int band);
void YTReverb_GetEQFreqRange(int band, float *minHz, float *maxHz);  // between its neighbours (1/12 octave gap), 20 Hz ... 18 kHz
void YTReverb_FlatEQ(void);                       // every band of the selected EQ preset to 0 dB (frequencies kept)

// EQ presets: each keeps the 16 band frequencies and gains, and starts flat (= EQ off, the default).
// Selecting one loads it; later EQ changes save into it. Pitch, reverb and room are not part of a preset.
void YTReverb_SelectPreset(int index);            // 0 ... YTREVERB_PRESETS - 1
int YTReverb_GetPreset(void);
void YTReverb_ResetDefaults(void);                // pitch -0.4, wet 35%, room 0.65, processing on, and selects EQ
                                                  // preset 1 as saved (its bands are not changed)
