// YTAnimBoost: faster animations (like Android's animation scale) + 120Hz animation hints + faster touch response.
// This file only touches Apple classes, so it does not depend on YouTube class names (ad blocking is in YTNoAds.m).
#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#ifndef ANIM_SPEED
#define ANIM_SPEED 2.0f // 2x faster == Android "animation scale 0.5x"
#endif

#ifndef DOUBLE_TAP_WINDOW
#define DOUBLE_TAP_WINDOW 0.2 // max seconds a single tap waits for a possible 2nd tap (only ever lowered, never raised)
#endif

static float gMaxFPS = 0; // set on main thread when the first window appears; 0 = unknown yet
static void (*orig_addAnimation)(CALayer *, SEL, CAAnimation *, NSString *);
// YES when this dylib owns speed + refresh rate. Decided one run-loop turn after launch: if AnimBoost.dylib (the
// any-app tweak) is loaded it has set ANIMBOOST_CORE in its constructor and owns them, so nothing is applied twice.
static BOOL gIsCore;

// Hooks a method on exactly `cls`: adds an override if only a superclass implements it, so the
// superclass (and its other subclasses) are left alone. *orig is set before the hook goes live.
static void swizzle(Class cls, SEL sel, IMP hook, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *orig = method_getImplementation(m);
    if (!class_addMethod(cls, sel, hook, method_getTypeEncoding(m))) method_setImplementation(m, hook);
}

// ---- Faster touch response: removes the two standard iOS waits behind sub-500ms tap delays ----
// 1) A scroll view holds a touch ~150ms before its content sees it (to tell a tap from a scroll), so cells and
//    buttons in feeds highlight late. Off everywhere: a drag still cancels the touch (canCancelContentTouches).
static void (*orig_setDelaysContentTouches)(UIScrollView *, SEL, BOOL);
static void hook_setDelaysContentTouches(UIScrollView *self, SEL _cmd, BOOL delays) {
    orig_setDelaysContentTouches(self, _cmd, NO);
}
static void (*orig_scrollMoveToWindow)(UIScrollView *, SEL);
static void hook_scrollMoveToWindow(UIScrollView *self, SEL _cmd) {
    orig_scrollMoveToWindow(self, _cmd);
    if (self.window && self.delaysContentTouches) self.delaysContentTouches = NO; // the YES default is not set via the setter
}

// 2) A single tap that must wait for a double-tap recognizer to fail fires only after the double-tap window
//    closes. Shorten that window on every double-tap recognizer: single taps fire sooner, and double taps still
//    work when the second tap comes within DOUBLE_TAP_WINDOW. Uses UIKit's private (KVC) tap-interval property,
//    only where the recognizer responds to it.
static unsigned gDoubleTapsShortened;
static void (*orig_setTapsRequired)(UITapGestureRecognizer *, SEL, NSUInteger);
static void hook_setTapsRequired(UITapGestureRecognizer *self, SEL _cmd, NSUInteger taps) {
    orig_setTapsRequired(self, _cmd, taps);
    if (taps < 2 || ![self respondsToSelector:NSSelectorFromString(@"maximumIntervalBetweenSuccessiveTaps")]
                 || ![self respondsToSelector:NSSelectorFromString(@"setMaximumIntervalBetweenSuccessiveTaps:")]) return;
    @try {
        double current = [[self valueForKey:@"maximumIntervalBetweenSuccessiveTaps"] doubleValue];
        if (current > DOUBLE_TAP_WINDOW) {
            [self setValue:@(DOUBLE_TAP_WINDOW) forKey:@"maximumIntervalBetweenSuccessiveTaps"];
            gDoubleTapsShortened++;
        }
    } @catch (NSException *e) {
        // private property changed type/behaviour on this iOS: keep the system window (fix 3 still covers the miniplayer)
    }
}

// 3) Miniplayer: tapping it to expand waits until the player's double-tap (seek) recognizer gives up. When a touch
//    starts in the miniplayer, every double-tap recognizer on that touch is failed at once, so the single tap fires
//    on finger-up. "In the miniplayer" = the recognizer's view is drawn narrower than 60% of the window, or (fallback,
//    for a recognizer on a full-width container) the touched view sits inside a view whose class name contains
//    "Player" that is drawn 80pt..60% of the window wide. A full-width player is never that small, so it keeps
//    double-tap-to-seek. "Double-tap" = numberOfTapsRequired >= 2, or a custom recognizer whose class name contains
//    "DoubleTap" and that another recognizer waits for. Pan/drag and long-press are never touched (miniplayer drags).
static NSHashTable<UIGestureRecognizer *> *gWaitedOn; // recognizers others must wait for (main thread only)
static unsigned gMiniDoubleTapsFailed;
static void (*orig_requireToFail)(UIGestureRecognizer *, SEL, UIGestureRecognizer *);
static void hook_requireToFail(UIGestureRecognizer *self, SEL _cmd, UIGestureRecognizer *other) {
    if (other && NSThread.isMainThread) [gWaitedOn addObject:other];
    orig_requireToFail(self, _cmd, other);
}
static BOOL isDoubleTapRecognizer(UIGestureRecognizer *gr) {
    if ([gr respondsToSelector:@selector(numberOfTapsRequired)] && ((UITapGestureRecognizer *)gr).numberOfTapsRequired >= 2)
        return YES;
    return [gWaitedOn containsObject:gr]
        && [NSStringFromClass(gr.class) rangeOfString:@"DoubleTap" options:NSCaseInsensitiveSearch].location != NSNotFound;
}
static CGFloat drawnWidth(UIView *view) { return [view convertRect:view.bounds toView:nil].size.width; }
static BOOL insideSmallPlayer(UIView *view, UIWindow *window) {
    for (int depth = 0; view && view != window && depth < 25; depth++, view = view.superview) {
        if ([NSStringFromClass(view.class) rangeOfString:@"Player"].location == NSNotFound) continue;
        CGFloat width = drawnWidth(view);
        if (width >= 80 && width < window.bounds.size.width * 0.6) return YES;
    }
    return NO;
}
static void (*orig_sendEventFast)(UIApplication *, SEL, UIEvent *);
static void hook_sendEventFast(UIApplication *self, SEL _cmd, UIEvent *event) {
    orig_sendEventFast(self, _cmd, event); // recognizers have received touchesBegan now
    if (event.type != UIEventTypeTouches || event.allTouches.count != 1) return;
    UITouch *touch = event.allTouches.anyObject;
    UIWindow *window = touch.window;
    if (touch.phase != UITouchPhaseBegan || !window) return;
    int smallPlayer = -1; // computed once per touch, only if a double-tap recognizer is found
    for (UIGestureRecognizer *gr in touch.gestureRecognizers) {
        if (gr.state != UIGestureRecognizerStatePossible || !gr.view.window || !isDoubleTapRecognizer(gr)) continue;
        BOOL small = drawnWidth(gr.view) < window.bounds.size.width * 0.6;
        if (!small) {
            if (smallPlayer < 0) smallPlayer = insideSmallPlayer(touch.view, window);
            small = smallPlayer;
        }
        if (!small) continue;
        @try {
            gr.state = UIGestureRecognizerStateFailed;
            gMiniDoubleTapsFailed++;
        } @catch (NSException *e) {
            // UIKit refused the state change: fall back to the (shortened) system double-tap wait
        }
    }
}

#if YTAB_DIAG
// Diagnostic build (-DYTAB_DIAG=1): an on-screen panel showing what actually happens inside YouTube,
// so it can be checked from screenshots without a Mac console.
#import <dlfcn.h>
#import <mach-o/dyld.h>
NSString *YTNoAdsStatus(void); // YTNoAds.m
NSString *YTPlayerGesturesStatus(void); // YTPlayerGestures.m
static NSCountedSet *gAnimCallers, *gLinkCallers; // image (binary) name of whoever added the animation / display link
static double gAnimDurSum, gAnimDurMax;           // guarded by @synchronized(gAnimCallers)
static double gSelfTest = -1;                     // seconds a 1.0s probe animation really took; -1 = not run yet
static NSHashTable<UIWindow *> *gWindows;
static UILabel *gPanel;

// Cached per call site: dladdr on every animation would add main-thread lag of its own.
static NSString *imageOf(void *addr) {
    static NSMutableDictionary<NSNumber *, NSString *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    @synchronized(cache) { // always the innermost lock taken, so no lock-order cycle
        NSNumber *key = @((uintptr_t)addr);
        NSString *name = cache[key];
        if (!name) {
            Dl_info info;
            name = (dladdr(addr, &info) && info.dli_fname) ? @(info.dli_fname).lastPathComponent : @"?";
            cache[key] = name;
        }
        return name;
    }
}

// On-screen proof of what is loaded in this process (LiveContainer shows no tweak list at runtime).
static NSString *loadedImages(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *want in @[@"TweakLoader", @"CydiaSubstrate", @"YTLite.dylib", @"YouTubeX.dylib", @"YouChooseQuality.dylib"]) {
        BOOL found = NO;
        for (uint32_t i = 0; i < _dyld_image_count() && !found; i++) {
            const char *name = _dyld_get_image_name(i);
            found = name && strstr(name, want.UTF8String);
        }
        [out addObject:[NSString stringWithFormat:@"%@ %@", [want stringByDeletingPathExtension], found ? @"yes" : @"NO"]];
    }
    return [out componentsJoinedByString:@", "];
}

// Do the YouTube classes that YouTube-X / YouChooseQuality hook exist in THIS YouTube version?
static NSString *missingClasses(NSArray<NSString *> *names) {
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *n in names) if (!NSClassFromString(n)) [missing addObject:n];
    return missing.count ? [NSString stringWithFormat:@"%lu/%lu, missing %@", (unsigned long)(names.count - missing.count),
                                                      (unsigned long)names.count, [missing componentsJoinedByString:@" "]]
                         : [NSString stringWithFormat:@"%lu/%lu", (unsigned long)names.count, (unsigned long)names.count];
}

static NSString *top3(NSCountedSet *s) {
    NSArray *keys = [s.allObjects sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [@([s countForObject:b]) compare:@([s countForObject:a])];
    }];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in [keys subarrayWithRange:NSMakeRange(0, MIN(3, keys.count))])
        [parts addObject:[NSString stringWithFormat:@"%@ x%lu", k, (unsigned long)[s countForObject:k]]];
    return parts.count ? [parts componentsJoinedByString:@", "] : @"none";
}

// ---- Touch latency analysis: generic UIKit hooks, no YouTube class names ----
// shortcut: single-finger touches, timed on the main thread from when the app receives the touch
// (hardware-to-app delivery is not measurable in-process); enough to tell which stage is slow.
static CFTimeInterval gDownAt, gUpAt, gReactDown, gReactUp, gActionAt, gWorstAction;
static __weak UIView *gTouchView;
static NSString *gActionBy = @"-", *gWorstBy = @"-";
static NSCountedSet *gTapWaits; // views whose recognizer must wait for a double-tap recognizer to fail

static NSString *msBetween(CFTimeInterval from, CFTimeInterval to) {
    return (from > 0 && to >= from) ? [NSString stringWithFormat:@"%.0fms", (to - from) * 1000] : @"-";
}

// Is this animated layer part of what the finger touched (the view, inside it, or one of its containers)?
static BOOL layerRelatedToTouch(CALayer *layer) {
    UIView *touched = gTouchView;
    if (!touched) return NO;
    for (int i = 0; layer && i < 12; i++, layer = layer.superlayer) {
        if ([layer.delegate isKindOfClass:UIView.class]) {
            UIView *v = (UIView *)layer.delegate;
            return v != touched.window && ([v isDescendantOfView:touched] || [touched isDescendantOfView:v]);
        }
    }
    return NO;
}

static void noteAction(NSString *by) {
    gActionAt = CACurrentMediaTime();
    gActionBy = by;
    if (gActionAt - gUpAt > gWorstAction) {
        gWorstAction = gActionAt - gUpAt;
        gWorstBy = by;
    }
}

static void (*orig_sendEvent)(UIApplication *, SEL, UIEvent *);
static void hook_sendEvent(UIApplication *self, SEL _cmd, UIEvent *event) {
    NSSet<UITouch *> *touches = event.type == UIEventTypeTouches ? event.allTouches : nil;
    if (touches.count == 1) {
        UITouch *t = touches.anyObject;
        if (t.phase == UITouchPhaseBegan) {
            gDownAt = CACurrentMediaTime();
            gUpAt = gReactDown = gReactUp = gActionAt = 0;
            gTouchView = t.view;
            gActionBy = @"-";
        } else if (t.phase == UITouchPhaseEnded && gDownAt > 0 && gUpAt == 0) {
            gUpAt = CACurrentMediaTime();
        }
    }
    orig_sendEvent(self, _cmd, event);
}

static void (*orig_setState)(UIGestureRecognizer *, SEL, UIGestureRecognizerState);
static void hook_setState(UIGestureRecognizer *self, SEL _cmd, UIGestureRecognizerState state) {
    orig_setState(self, _cmd, state);
    if (state == UIGestureRecognizerStateEnded && gUpAt > 0 && gActionAt == 0 && NSThread.isMainThread)
        noteAction([NSString stringWithFormat:@"%@ on %@", NSStringFromClass(self.class), NSStringFromClass(self.view.class)]);
}

static void (*orig_sendAction)(UIControl *, SEL, SEL, id, UIEvent *);
static void hook_sendAction(UIControl *self, SEL _cmd, SEL action, id target, UIEvent *event) {
    if (gUpAt > 0 && gActionAt == 0 && NSThread.isMainThread) noteAction(NSStringFromClass(self.class));
    orig_sendAction(self, _cmd, action, target, event);
}

static void (*orig_requireFail)(UIGestureRecognizer *, SEL, UIGestureRecognizer *);
static void hook_requireFail(UIGestureRecognizer *self, SEL _cmd, UIGestureRecognizer *other) {
    if ([other isKindOfClass:UITapGestureRecognizer.class] && ((UITapGestureRecognizer *)other).numberOfTapsRequired >= 2) {
        UIView *v = self.view ?: other.view;
        @synchronized(gTapWaits) { [gTapWaits addObject:v ? NSStringFromClass(v.class) : @"(unattached)"]; }
    }
    orig_requireFail(self, _cmd, other);
}

// ---- Video formats YouTube offers for the current video (the quality YouChooseQuality can pick from) ----
@protocol YTABFormat <NSObject>
- (NSString *)qualityLabel;
@end
static NSString *gFormats = @"(open a video)";
static void (*orig_onFormats)(id, SEL, NSArray *);
static void hook_onFormats(id self, SEL _cmd, NSArray *formats) {
    orig_onFormats(self, _cmd, formats);
    NSMutableOrderedSet *labels = [NSMutableOrderedSet orderedSet];
    for (id f in formats)
        if ([f respondsToSelector:@selector(qualityLabel)]) [labels addObject:[(id<YTABFormat>)f qualityLabel] ?: @"?"];
    NSString *s = labels.count ? [labels.array componentsJoinedByString:@" "] : @"none";
    dispatch_async(dispatch_get_main_queue(), ^{ gFormats = s; });
}

static void diagNoteAnim(CALayer *layer, CAAnimation *anim, void *caller) {
    @synchronized(gAnimCallers) {
        [gAnimCallers addObject:imageOf(caller)];
        gAnimDurSum += anim.duration;
        gAnimDurMax = MAX(gAnimDurMax, anim.duration);
    }
    BOOL waiting = gDownAt > 0 && (gReactDown == 0 || (gUpAt > 0 && gReactUp == 0));
    if (waiting && NSThread.isMainThread && layerRelatedToTouch(layer)) {
        CFTimeInterval now = CACurrentMediaTime();
        if (gReactDown == 0) gReactDown = now;
        if (gUpAt > 0 && gReactUp == 0) gReactUp = now;
    }
}

// Every CADisplayLink must be added to a run loop to tick: frame-by-frame animations that
// layer.speed cannot touch show up here.
static void (*orig_linkAdd)(CADisplayLink *, SEL, NSRunLoop *, NSRunLoopMode);
static void hook_linkAdd(CADisplayLink *self, SEL _cmd, NSRunLoop *rl, NSRunLoopMode mode) {
    @synchronized(gLinkCallers) { [gLinkCallers addObject:imageOf(__builtin_return_address(0))]; }
    orig_linkAdd(self, _cmd, rl, mode);
}

static UIWindow *diagKeyWindow(void) {
    for (UIWindow *w in gWindows) if (w.isKeyWindow) return w;
    return gWindows.anyObject;
}

// Measures, inside YouTube's process, how long a 1.0s Core Animation really takes. 0.5s at 2x == speed works.
static void diagSelfTest(void) {
    UIWindow *w = diagKeyWindow();
    if (!w) return;
    CALayer *probe = [CALayer layer];
    probe.frame = CGRectMake(0, 0, 1, 1);
    [w.layer addSublayer:probe];
    CFTimeInterval t0 = CACurrentMediaTime();
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{ gSelfTest = CACurrentMediaTime() - t0; [probe removeFromSuperlayer]; }];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
    a.fromValue = @0.0;
    a.toValue = @1.0;
    a.duration = 1.0;
    [probe addAnimation:a forKey:@"ytabProbe"];
    [CATransaction commit];
}

// 120Hz capability probe: a display link that asks for 80-120Hz for 1s and counts real callbacks.
// ~120 = this process may render at 120Hz (plist key honoured, no Low Power / Limit Frame Rate); ~60 = capped.
static NSString *gFPSLast = @"pending";
static double gFPSBest;
@interface YTABFPSProbe : NSObject
@end
@implementation YTABFPSProbe {
    CADisplayLink *_link;
    NSInteger _frames;
    CFTimeInterval _start;
}
- (void)start {
    if (_link) return;
    if (@available(iOS 15.0, *)) {
        _frames = 0;
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = CAFrameRateRangeMake(120, 120, 120); // forced 120, same as the tweak's hint
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else {
        gFPSLast = @"needs iOS 15";
    }
}
- (void)tick:(CADisplayLink *)link {
    if (_frames++ == 0) { _start = link.timestamp; return; }
    CFTimeInterval elapsed = link.timestamp - _start;
    if (elapsed < 1.0) return;
    double fps = (_frames - 1) / elapsed;
    gFPSBest = MAX(gFPSBest, fps);
    gFPSLast = [NSString stringWithFormat:@"%.0f fps", fps];
    [_link invalidate]; // the display link retains its target; invalidate breaks the cycle
    _link = nil;
}
@end
static YTABFPSProbe *gFPSProbe;

static void diagTick(void) {
    static unsigned ticks;
    static NSString *ytxClasses, *ycqClasses;
    if (++ticks % 10 == 5) [gFPSProbe start]; // every 10s, starting 5s after launch (launch work drops frames)
    if (!ytxClasses) {
        ytxClasses = missingClasses(@[@"YTIPlayerResponse", @"YTAdShieldUtils", @"YTDataUtils", @"YTLocalPlaybackController",
                                      @"YTReelInfinitePlaybackDataSource", @"YTWatchNextResponseViewController",
                                      @"YTMainAppVideoPlayerOverlayViewController", @"YTArraySectionViewModel",
                                      @"YTAdElementsCellExternallyManagedSlotAdapterImpl", @"YTInnerTubeCollectionViewController"]);
        ycqClasses = missingClasses(@[@"MLHAMPlayerItem", @"MLAVPlayer", @"MLQuickMenuVideoQualitySettingFormatConstraint",
                                      @"GCKNNetworkReachability", @"YTSettingsSectionItemManager", @"YTSettingsPickerViewController"]);
    }
    UIWindow *key = diagKeyWindow();
    if (!key) return;
    NSMutableArray *speeds = [NSMutableArray array];
    for (UIWindow *w in gWindows) [speeds addObject:[NSString stringWithFormat:@"%g", w.layer.speed]];
    NSUInteger nAnim; double avg, max; NSString *animBy, *linkBy, *tapWaits;
    @synchronized(gAnimCallers) {
        nAnim = 0;
        for (id k in gAnimCallers) nAnim += [gAnimCallers countForObject:k];
        avg = nAnim ? gAnimDurSum / nAnim : 0;
        max = gAnimDurMax;
        animBy = top3(gAnimCallers);
    }
    @synchronized(gLinkCallers) { linkBy = top3(gLinkCallers); }
    @synchronized(gTapWaits) { tapWaits = top3(gTapWaits); }
    NSString *host = @(_dyld_get_image_name(0) ?: "").stringByDeletingLastPathComponent; // main executable's .app
    NSString *test = gSelfTest < 0 ? @"pending" : [NSString stringWithFormat:@"%.2fs (effective %.1fx)", gSelfTest, 1.0 / gSelfTest];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;

    if (!gPanel) {
        gPanel = [UILabel new];
        gPanel.numberOfLines = 0;
        gPanel.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
        gPanel.textColor = UIColor.whiteColor;
        gPanel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75]; // UILabel ignores touches: taps pass through
    }
    if (gPanel.superview != key) [key addSubview:gPanel];
    [key bringSubviewToFront:gPanel];
    gPanel.text = [NSString stringWithFormat:
        @"YTAnimBoost DIAG (screenshot me)  iOS %@  build speed %.2f\n"
         "window layer.speed: %@   self-test 1.0s anim took: %@\n"
         "CA anims: %lu avg %.2fs max %.2fs by: %@\n"
         "display links started by: %@\n"
         "loaded: %@\n"
         "bundles in app: YTLite %@, YouChooseQuality %@\n"
         "YouTube-X targets: %@\n"
         "YouChooseQuality targets: %@  on=%d wifi=%ld cell=%ld\n"
         "formats offered: %@\n"
         "120Hz probe: last %@  best %.0f fps  (~120 = unlocked, ~60 = capped)\n"
         "maxFPS %.0f  plistKey app=%@ host(%@)=%@  lowPower %d  speed/120Hz owner: %@\n"
         "LAST TOUCH: down->reaction %@  up->reaction %@  up->action %@ via %@\n"
         "worst up->action: %.0fms via %@\n"
         "taps waiting for a double-tap: %@\n"
         "touch fixes: scroll delay off, double-tap window %.2fs on %u, miniplayer double-taps skipped %u\n"
         "side gestures: %@\n"
         "ads: %@",
        UIDevice.currentDevice.systemVersion, ANIM_SPEED,
        [speeds componentsJoinedByString:@", "], test,
        (unsigned long)nAnim, avg, max, animBy, linkBy,
        loadedImages(),
        [NSBundle.mainBundle pathForResource:@"YTLite" ofType:@"bundle"] ? @"yes" : @"NO",
        [NSBundle.mainBundle pathForResource:@"YouChooseQuality" ofType:@"bundle"] ? @"yes" : @"NO",
        ytxClasses, ycqClasses, [ud boolForKey:@"YCQ-Enabled"],
        (long)[ud integerForKey:@"YCQ-Quality-0"], (long)[ud integerForKey:@"YCQ-Quality-1"],
        gFormats, gFPSLast, gFPSBest,
        // Under LiveContainer mainBundle is the guest YouTube app; the real process plist is LiveContainer's (image 0).
        gMaxFPS, [NSBundle.mainBundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"] ?: @"missing",
        host.lastPathComponent, [NSBundle bundleWithPath:host].infoDictionary[@"CADisableMinimumFrameDurationOnPhone"] ?: @"missing",
        NSProcessInfo.processInfo.lowPowerModeEnabled,
        @(getenv("ANIMBOOST_CORE") ?: "undecided"),
        msBetween(gDownAt, gReactDown), msBetween(gUpAt, gReactUp), msBetween(gUpAt, gActionAt), gActionBy,
        gWorstAction * 1000, gWorstBy, tapWaits,
        DOUBLE_TAP_WINDOW, gDoubleTapsShortened, gMiniDoubleTapsFailed, YTPlayerGesturesStatus(), YTNoAdsStatus()];
    CGFloat width = key.bounds.size.width - 16;
    CGFloat height = [gPanel sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height;
    // Bottom, above the tab bar, away from the top bar (search, cast).
    gPanel.frame = CGRectMake(8, key.bounds.size.height - key.safeAreaInsets.bottom - 56 - height, width, height);
}

static void diagWindow(UIWindow *window) {
    [gWindows addObject:window];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTimer *t = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) { diagTick(); }];
        [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes]; // keep updating while scrolling
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ diagSelfTest(); });
    });
}

static void diagInit(void) {
    gAnimCallers = [NSCountedSet new];
    gLinkCallers = [NSCountedSet new];
    gTapWaits = [NSCountedSet new];
    gWindows = [NSHashTable weakObjectsHashTable];
    gFPSProbe = [YTABFPSProbe new];
    swizzle(CADisplayLink.class, @selector(addToRunLoop:forMode:), (IMP)hook_linkAdd, (IMP *)&orig_linkAdd);
    swizzle(UIApplication.class, @selector(sendEvent:), (IMP)hook_sendEvent, (IMP *)&orig_sendEvent);
    swizzle(UIGestureRecognizer.class, @selector(setState:), (IMP)hook_setState, (IMP *)&orig_setState);
    swizzle(UIGestureRecognizer.class, @selector(requireGestureRecognizerToFail:), (IMP)hook_requireFail, (IMP *)&orig_requireFail);
    swizzle(UIControl.class, @selector(sendAction:to:forEvent:), (IMP)hook_sendAction, (IMP *)&orig_sendAction);
    Class item = NSClassFromString(@"MLHAMPlayerItem"); // YouTube class: optional, reported on the panel if missing
    if (item) swizzle(item, @selector(onSelectableVideoFormats:), (IMP)hook_onFormats, (IMP *)&orig_onFormats);
    if (!orig_onFormats) gFormats = @"(MLHAMPlayerItem onSelectableVideoFormats: not found)";
}
#endif

static void hook_addAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
#if YTAB_DIAG
    if (anim) diagNoteAnim(self, anim, __builtin_return_address(0));
#endif
    if (@available(iOS 15.0, *)) {
        float max = gMaxFPS;
        if (gIsCore && anim && max > 60 && CAFrameRateRangeIsEqualToRange(anim.preferredFrameRateRange, CAFrameRateRangeDefault)) {
            // Copy: animations taken from -animationForKey: are read-only and throw on mutation.
            // Core Animation copies the animation on add anyway, so identity is never preserved.
            @try {
                CAAnimation *fast = [anim copy];
                fast.preferredFrameRateRange = CAFrameRateRangeMake(max, max, max); // forced 120Hz, no adaptive range
                anim = fast;
            } @catch (NSException *e) {
                // unusual animation subclass refused the copy/hint: add it unchanged (default frame rate)
            }
        }
    }
    orig_addAnimation(self, _cmd, anim, key);
}

void YTPlayerGesturesInit(void); // YTPlayerGestures.m

__attribute__((constructor)) static void YTAnimBoostInit(void) {
    // Default quality for YouChooseQuality (a separate dylib): enabled, 1440p60 or the closest format YouTube offers,
    // in all 5 of its scenarios (Wi-Fi, cellular, AirPlay Wi-Fi, AirPlay cellular, Low Power). These are only
    // fallbacks: anything picked in YouTube Settings > YouChooseQuality is stored and wins.
    NSMutableDictionary *ycq = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"YCQ-Enabled"];
    for (int scenario = 0; scenario < 5; scenario++) ycq[[NSString stringWithFormat:@"YCQ-Quality-%d", scenario]] = @144060;
    [NSUserDefaults.standardUserDefaults registerDefaults:ycq];

    swizzle(UIScrollView.class, @selector(setDelaysContentTouches:), (IMP)hook_setDelaysContentTouches, (IMP *)&orig_setDelaysContentTouches);
    swizzle(UIScrollView.class, @selector(didMoveToWindow), (IMP)hook_scrollMoveToWindow, (IMP *)&orig_scrollMoveToWindow);
    swizzle(UITapGestureRecognizer.class, @selector(setNumberOfTapsRequired:), (IMP)hook_setTapsRequired, (IMP *)&orig_setTapsRequired);
    gWaitedOn = [NSHashTable weakObjectsHashTable];
    swizzle(UIGestureRecognizer.class, @selector(requireGestureRecognizerToFail:), (IMP)hook_requireToFail, (IMP *)&orig_requireToFail);
    swizzle(UIApplication.class, @selector(sendEvent:), (IMP)hook_sendEventFast, (IMP *)&orig_sendEventFast);
    YTPlayerGesturesInit();
#if YTAB_DIAG
    diagInit();
#endif
    // Speed up each window's Core Animation clock instead of hooking -[CAAnimation setDuration:]:
    // this also scales delays and keeps spring physics intact (shortened springs snap).
    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        UIWindow *window = note.object;
        if (gIsCore) window.layer.speed = ANIM_SPEED;
#if YTAB_DIAG
        diagWindow(window);
#endif
        if (gMaxFPS == 0) {
            gMaxFPS = window.screen.maximumFramesPerSecond;
            NSLog(@"[YTAnimBoost] speed=%.2f maxFPS=%.0f CADisableMinimumFrameDurationOnPhone=%@ (must be 1 for >60Hz)",
                  ANIM_SPEED, gMaxFPS, [NSBundle.mainBundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"] ?: @"missing");
        }
    }];

    // Installed on every iOS version (the diag build counts through it); the 120Hz part inside is iOS 15+ only.
    Method m = class_getInstanceMethod([CALayer class], @selector(addAnimation:forKey:));
    orig_addAnimation = (void (*)(CALayer *, SEL, CAAnimation *, NSString *))method_getImplementation(m); // assign before swapping so no caller sees NULL
    method_setImplementation(m, (IMP)hook_addAnimation);

    // Own speed + refresh rate only if AnimBoost.dylib didn't claim them (its constructor runs before this block in
    // any load order). Windows that appeared before this decision get the speed here.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (getenv("ANIMBOOST_CORE")) return;
        setenv("ANIMBOOST_CORE", "YTAnimBoost", 1);
        gIsCore = YES;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if ([scene isKindOfClass:UIWindowScene.class])
                for (UIWindow *window in ((UIWindowScene *)scene).windows) window.layer.speed = ANIM_SPEED;
    });
}
