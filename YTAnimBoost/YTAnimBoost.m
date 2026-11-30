// YTAnimBoost: faster animations (like Android's animation scale) + 120Hz animation hints.
// Only touches Apple classes, so it does not depend on YouTube class names.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#ifndef ANIM_SPEED
#define ANIM_SPEED 2.0f // 2x faster == Android "animation scale 0.5x"
#endif

static float gMaxFPS = 0; // set on main thread when the first window appears; 0 = unknown yet
static void (*orig_addAnimation)(CALayer *, SEL, CAAnimation *, NSString *);

static void hook_addAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
    if (@available(iOS 15.0, *)) {
        float max = gMaxFPS;
        if (anim && max > 60 && CAFrameRateRangeIsEqualToRange(anim.preferredFrameRateRange, CAFrameRateRangeDefault)) {
            // Copy: animations taken from -animationForKey: are read-only and throw on mutation.
            // Core Animation copies the animation on add anyway, so identity is never preserved.
            anim = [anim copy];
            anim.preferredFrameRateRange = CAFrameRateRangeMake(80, max, max);
        }
    }
    orig_addAnimation(self, _cmd, anim, key);
}

__attribute__((constructor)) static void YTAnimBoostInit(void) {
    // Speed up each window's Core Animation clock instead of hooking -[CAAnimation setDuration:]:
    // this also scales delays and keeps spring physics intact (shortened springs snap).
    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        UIWindow *window = note.object;
        window.layer.speed = ANIM_SPEED;
        if (gMaxFPS == 0) {
            gMaxFPS = window.screen.maximumFramesPerSecond;
            NSLog(@"[YTAnimBoost] speed=%.2f maxFPS=%.0f CADisableMinimumFrameDurationOnPhone=%@ (must be 1 for >60Hz)",
                  ANIM_SPEED, gMaxFPS, [NSBundle.mainBundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"] ?: @"missing");
        }
    }];

    if (@available(iOS 15.0, *)) {
        Method m = class_getInstanceMethod([CALayer class], @selector(addAnimation:forKey:));
        orig_addAnimation = (void (*)(CALayer *, SEL, CAAnimation *, NSString *))method_getImplementation(m); // assign before swapping so no caller sees NULL
        method_setImplementation(m, (IMP)hook_addAnimation);
    }
}
