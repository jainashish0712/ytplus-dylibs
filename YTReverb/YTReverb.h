// YTReverb.h - C API between the YTReverb audio engine (YTReverb.m) and its HUD (YTReverbUI.m).
// Same parameters as instreverblib/InstagramReverb.h. Every setter is saved and restored on the next launch.
#import <Foundation/Foundation.h>
#include <stdbool.h>

void YTReverb_SetEnabled(bool enabled);           // master switch (off = audio untouched)
bool YTReverb_IsEnabled(void);
void YTReverb_SetPitch(float semitones);          // -4 ... +4, tempo unchanged
float YTReverb_GetPitch(void);
void YTReverb_SetWetDry(float wet, float dry);    // 0 ... 1 each (the HUD always passes dry = 1 - wet)
float YTReverb_GetWet(void);
void YTReverb_SetRoomSize(float roomSize);        // 0.10 ... 0.98
float YTReverb_GetRoomSize(void);
void YTReverb_ResetDefaults(void);                // pitch -0.4, wet 35%, room 0.65, on

// Multi-line text for the HUD: which audio path YouTube uses, its format, and how many buffers were processed.
NSString *YTReverb_StatusText(void);
