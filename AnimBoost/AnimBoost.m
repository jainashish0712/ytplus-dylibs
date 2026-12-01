// AnimBoost: faster animations (like Android's animation scale) and forced 120Hz (or 60Hz) in ANY app, plus a small
// floating HUD to change both per app. Only Apple classes, no Substrate, no app-specific class names, so it works with
// any injector (LiveContainer: root "Tweaks" folder = every app, or one app's tweak folder).
//
// Settings, first valid value wins: HUD choice (saved per app) > AnimBoost.plist "Apps" entry for this bundle ID >
// AnimBoost.plist globals > built-in defaults. The plist is optional and read from the dylib's own folder.
// Every risky call is wrapped so a failure falls back to the app's normal behaviour.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>

#ifndef ANIM_SPEED
#define ANIM_SPEED 2.0f // default speed: 2x faster == Android "animation scale 0.5x"
#endif

// HUD speed choices (runtime, per app); 1x = off. Keep in sync with the segment titles in ABHUDView.
static const float kSpeeds[] = {1.0f, 1.25f, 1.5f, 2.0f, 3.0f, 4.0f};
static const NSInteger kSpeedCount = sizeof(kSpeeds) / sizeof(kSpeeds[0]);
static NSString *const kSpeedKey = @"AnimBoost.Speed", *const kRateKey = @"AnimBoost.RefreshRate",
                *const kShowKey = @"AnimBoost.ShowHUD", *const kPosKey = @"AnimBoost.HUDPosition";

static NSDictionary *gConfig;   // plist globals with this app's "Apps" entry merged over them
static BOOL gConfigFound;
static float gSpeed = ANIM_SPEED;
static int gRate = 120;         // 120 = forced screen maximum, 60 = forced 60. Never anything in between.
static BOOL gShowHUD = YES, gGameEngine;
static float gMaxFPS;           // screen maximum, read lazily on the main thread

#pragma mark - settings

static NSNumber *num(id value) { return [value isKindOfClass:NSNumber.class] ? value : nil; }

static NSString *dylibFolder(void) {
    Dl_info info;
    if (!dladdr((const void *)&dylibFolder, &info) || !info.dli_fname) return nil;
    return @(info.dli_fname).stringByDeletingLastPathComponent;
}

static NSDictionary *loadConfig(void) {
    NSString *folder = dylibFolder();
    NSDictionary *plist = folder ? [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"AnimBoost.plist"]] : nil;
    gConfigFound = [plist isKindOfClass:NSDictionary.class];
    if (!gConfigFound) return @{};
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"Speed", @"RefreshRate", @"ShowHUD", @"Enabled"])
        if (plist[key]) merged[key] = plist[key];
    NSDictionary *apps = plist[@"Apps"];
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier; // under LiveContainer: the guest app's ID
    NSDictionary *app = [apps isKindOfClass:NSDictionary.class] && bundleID ? apps[bundleID] : nil;
    if ([app isKindOfClass:NSDictionary.class]) [merged addEntriesFromDictionary:app];
    return merged;
}

static void resolveSettings(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    gSpeed = ANIM_SPEED;
    for (id value in @[[ud objectForKey:kSpeedKey] ?: NSNull.null, gConfig[@"Speed"] ?: NSNull.null]) {
        float speed = num(value).floatValue;
        if (num(value) && speed >= 0.25f && speed <= 10.0f) { gSpeed = speed; break; }
    }
    gRate = 120;
    for (id value in @[[ud objectForKey:kRateKey] ?: NSNull.null, gConfig[@"RefreshRate"] ?: NSNull.null]) {
        int rate = num(value).intValue;
        if (num(value) && (rate == 60 || rate == 120)) { gRate = rate; break; }
    }
    gShowHUD = YES;
    for (id value in @[[ud objectForKey:kShowKey] ?: NSNull.null, gConfig[@"ShowHUD"] ?: NSNull.null])
        if (num(value)) { gShowHUD = num(value).boolValue; break; }
}

#pragma mark - core: speed + forced refresh rate

// Hooks a method on exactly `cls` (adds an override if only a superclass has it). *orig is set before going live.
static void swizzle(Class cls, SEL sel, IMP hook, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *orig = method_getImplementation(m);
    if (!class_addMethod(cls, sel, hook, method_getTypeEncoding(m))) method_setImplementation(m, hook);
}

static float maxFPS(void) {
    if (gMaxFPS == 0 && NSThread.isMainThread) gMaxFPS = UIScreen.mainScreen.maximumFramesPerSecond;
    return gMaxFPS;
}

// Exactly one rate, no adaptive range: forced screen maximum (120 on ProMotion) or forced 60.
static CAFrameRateRange targetRange(void) API_AVAILABLE(ios(15.0)) {
    float rate = gRate == 60 ? 60 : maxFPS();
    return CAFrameRateRangeMake(rate, rate, rate);
}

static NSArray<UIWindow *> *appWindows(void) {
    NSMutableArray *windows = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class]) [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    return windows;
}

// Speeds up a window's whole Core Animation clock (also scales delays, keeps spring physics). timeOffset keeps the
// window's local time continuous: changing speed on a live window otherwise jumps its clock, and lowering the speed
// would push running animations (spinners) into the "future" so they stop.
static void setWindowSpeed(UIWindow *window, float speed) {
    CALayer *layer = window.layer;
    if (layer.speed == speed) return;
    CFTimeInterval parentNow = CACurrentMediaTime(); // shortcut: assumes the window layer has no timed ancestor (UIKit windows don't)
    CFTimeInterval localNow = [layer convertTime:parentNow fromLayer:nil];
    layer.speed = speed;
    layer.timeOffset = localNow - (parentNow - layer.beginTime) * speed;
}
static void applySpeed(void) {
    for (UIWindow *window in appWindows()) setWindowSpeed(window, gSpeed);
}

static void (*orig_addAnimation)(CALayer *, SEL, CAAnimation *, NSString *);
static void hook_addAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
    if (@available(iOS 15.0, *)) {
        if (anim && maxFPS() > 60 && CAFrameRateRangeIsEqualToRange(anim.preferredFrameRateRange, CAFrameRateRangeDefault)) {
            @try {
                // Copy: animations taken from -animationForKey: are read-only and throw on mutation.
                CAAnimation *copy = [anim copy];
                copy.preferredFrameRateRange = targetRange();
                anim = copy;
            } @catch (NSException *e) {
                // unusual animation subclass: add it unchanged (system frame rate)
            }
        }
    }
    orig_addAnimation(self, _cmd, anim, key);
}

// Frame-by-frame apps (Flutter, React Native, custom drawing): same forced rate, only when the app chose none.
// Skipped in game engines, whose per-frame game logic could otherwise run 2x fast.
static void (*orig_linkAdd)(CADisplayLink *, SEL, NSRunLoop *, NSRunLoopMode);
static void hook_linkAdd(CADisplayLink *self, SEL _cmd, NSRunLoop *runLoop, NSRunLoopMode mode) {
    if (@available(iOS 15.0, *)) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        BOOL appChoseNothing = self.preferredFramesPerSecond == 0
            && CAFrameRateRangeIsEqualToRange(self.preferredFrameRateRange, CAFrameRateRangeDefault);
#pragma clang diagnostic pop
        if (!gGameEngine && appChoseNothing && maxFPS() > 60) {
            @try {
                self.preferredFrameRateRange = targetRange();
            } @catch (NSException *e) {
                // keep the system rate
            }
        }
    }
    orig_linkAdd(self, _cmd, runLoop, mode);
}

#pragma mark - HUD

// Measures what this app can really get: a display link asking for the screen maximum, counted for 1s.
@interface ABFPSProbe : NSObject
- (void)runThen:(void (^)(double fps))done;
@end
@implementation ABFPSProbe {
    CADisplayLink *_link;
    NSInteger _frames;
    CFTimeInterval _start;
    void (^_done)(double);
}
- (void)runThen:(void (^)(double))done {
    if (_link) return;
    if (@available(iOS 15.0, *)) {
        _done = [done copy];
        _frames = 0;
        float rate = maxFPS() > 0 ? maxFPS() : 120;
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = CAFrameRateRangeMake(rate, rate, rate); // explicit, so hook_linkAdd leaves it alone
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else {
        done(-1);
    }
}
- (void)tick:(CADisplayLink *)link {
    if (_frames++ == 0) { _start = link.timestamp; return; }
    CFTimeInterval elapsed = link.timestamp - _start;
    if (elapsed < 1.0) return;
    [_link invalidate]; // the display link retains its target; invalidate breaks the cycle
    _link = nil;
    void (^done)(double) = _done;
    _done = nil;
    if (done) done((_frames - 1) / elapsed);
}
@end

static NSString *gProbeResult = @"not measured yet";

static NSString *statusText(void) {
    NSString *host = @(_dyld_get_image_name(0) ?: "").stringByDeletingLastPathComponent; // the real process app
    id hostKey = [NSBundle bundleWithPath:host].infoDictionary[@"CADisableMinimumFrameDurationOnPhone"];
    return [NSString stringWithFormat:@"120Hz check: %@\nplist key in %@: %@ · Low Power: %@\n%@ · config %@%@",
            gProbeResult, host.lastPathComponent, hostKey ? @"yes" : @"MISSING (no 120Hz)",
            NSProcessInfo.processInfo.lowPowerModeEnabled ? @"ON (caps 60)" : @"off",
            NSBundle.mainBundle.bundleIdentifier ?: @"?", gConfigFound ? @"loaded" : @"not found (defaults)",
            gGameEngine ? @"\ngame engine: display links left alone" : @""];
}

@interface ABHUDView : UIView <UIGestureRecognizerDelegate>
- (void)expand;
@end
static ABHUDView *gHUD;

@implementation ABHUDView {
    UIView *_pill, *_panel;
    UILabel *_pillLabel, *_status;
    UISegmentedControl *_speedControl, *_rateControl;
    BOOL _expanded, _dragging;
    CGPoint _position; // pill centre as a fraction of the safe area: x 0 = left edge, 1 = right edge
    ABFPSProbe *_probe;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = UIColor.clearColor;
    _probe = [ABFPSProbe new];
    NSArray *saved = [NSUserDefaults.standardUserDefaults arrayForKey:kPosKey];
    _position = saved.count == 2 && num(saved[0]) && num(saved[1])
        ? CGPointMake([saved[0] doubleValue] < 0.5 ? 0 : 1, fmin(fmax([saved[1] doubleValue], 0), 1))
        : CGPointMake(1, 0.7);

    _pill = [UIView new];
    _pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _pill.layer.cornerRadius = 14;
    _pillLabel = [UILabel new];
    _pillLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    _pillLabel.textColor = UIColor.whiteColor;
    _pillLabel.textAlignment = NSTextAlignmentCenter;
    [_pill addSubview:_pillLabel];
    [_pill addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggle)]];
    [_pill addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    _pill.accessibilityLabel = @"AnimBoost";
    [self addSubview:_pill];

    _panel = [UIView new];
    _panel.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.94];
    _panel.layer.cornerRadius = 14;
    _panel.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _panel.hidden = YES;
    _speedControl = [[UISegmentedControl alloc] initWithItems:@[@"Off", @"1.25x", @"1.5x", @"2x", @"3x", @"4x"]];
    _speedControl.apportionsSegmentWidthsByContent = YES; // six titles fit the 280pt panel
    [_speedControl addTarget:self action:@selector(speedChanged) forControlEvents:UIControlEventValueChanged];
    _rateControl = [[UISegmentedControl alloc] initWithItems:@[@"60Hz", @"120Hz"]];
    [_rateControl addTarget:self action:@selector(rateChanged) forControlEvents:UIControlEventValueChanged];
    _status = [UILabel new];
    _status.numberOfLines = 0;
    _status.font = [UIFont systemFontOfSize:11];
    _status.textColor = UIColor.lightGrayColor;
    UIButton *hide = [UIButton buttonWithType:UIButtonTypeSystem];
    [hide setTitle:@"Hide HUD" forState:UIControlStateNormal];
    [hide addTarget:self action:@selector(hideTapped) forControlEvents:UIControlEventTouchUpInside];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"Reset" forState:UIControlStateNormal];
    [reset addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[hide, reset]];
    buttons.distribution = UIStackViewDistributionFillEqually;
    UILabel *title = [UILabel new];
    title.text = @"AnimBoost · speed / refresh rate";
    title.font = [UIFont boldSystemFontOfSize:13];
    title.textColor = UIColor.whiteColor;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, _speedControl, _rateControl, _status, buttons]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_panel.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor constant:-8],
        [stack.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor constant:-12],
    ]];
    [self addSubview:_panel];

    // While expanded, a tap anywhere outside the panel collapses it (and is not passed to the app).
    UITapGestureRecognizer *outside = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapse)];
    outside.delegate = self;
    [self addGestureRecognizer:outside];
    [self refresh];
    return self;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    return touch.view == self;
}

// Collapsed: only the pill takes touches; everything else falls through to the app.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return _expanded || CGRectContainsPoint(CGRectInset(_pill.frame, -6, -6), point);
}

- (CGRect)usableArea {
    UIEdgeInsets safe = self.safeAreaInsets;
    return UIEdgeInsetsInsetRect(self.bounds, UIEdgeInsetsMake(safe.top + 4, safe.left + 4, safe.bottom + 4, safe.right + 4));
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect area = [self usableArea];
    CGSize pillSize = CGSizeMake(MAX(64, [_pillLabel sizeThatFits:CGSizeZero].width + 20), 28);
    if (!_dragging) {
        CGFloat x = _position.x < 0.5 ? CGRectGetMinX(area) + pillSize.width / 2 : CGRectGetMaxX(area) - pillSize.width / 2;
        CGFloat y = CGRectGetMinY(area) + pillSize.height / 2 + _position.y * MAX(0, area.size.height - pillSize.height);
        _pill.bounds = CGRectMake(0, 0, pillSize.width, pillSize.height);
        _pill.center = CGPointMake(x, y);
    }
    _pillLabel.frame = _pill.bounds;
    if (_expanded) {
        CGFloat width = MIN(280, area.size.width);
        CGFloat height = [_panel systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                                withHorizontalFittingPriority:UILayoutPriorityRequired
                                      verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
        CGFloat x = _position.x < 0.5 ? CGRectGetMinX(area) : CGRectGetMaxX(area) - width;
        CGFloat y = CGRectGetMaxY(_pill.frame) + 6;
        if (y + height > CGRectGetMaxY(area)) y = CGRectGetMinY(_pill.frame) - 6 - height;
        _panel.frame = CGRectMake(x, MAX(CGRectGetMinY(area), y), width, height);
    }
}

- (void)refresh {
    BOOL can120 = maxFPS() > 60;
    _pillLabel.text = [NSString stringWithFormat:@"%@ · %d", gSpeed == 1.0f ? @"Off" : [NSString stringWithFormat:@"%gx", gSpeed],
                       gRate == 60 || !can120 ? 60 : 120];
    NSInteger index = UISegmentedControlNoSegment; // a custom plist speed (e.g. 2.5) selects no segment
    for (NSInteger i = 0; i < kSpeedCount; i++)
        if (fabsf(kSpeeds[i] - gSpeed) < 0.01f) index = i;
    _speedControl.selectedSegmentIndex = index;
    _rateControl.selectedSegmentIndex = gRate == 60 ? 0 : 1;
    _rateControl.enabled = can120;
    _status.text = can120 ? statusText() : [@"This screen is 60Hz: refresh rate fixed.\n" stringByAppendingString:statusText()];
    [self setNeedsLayout];
}

- (void)toggle { _expanded ? [self collapse] : [self expand]; }

- (void)expand {
    _expanded = YES;
    _panel.hidden = NO;
    [self refresh];
    __weak ABHUDView *weakSelf = self;
    [_probe runThen:^(double fps) {
        gProbeResult = fps < 0 ? @"needs iOS 15"
            : [NSString stringWithFormat:@"%.0f fps (%@)", fps, fps > 90 ? @"120Hz unlocked" : @"capped at 60"];
        [weakSelf refresh];
    }];
}

- (void)collapse {
    _expanded = NO;
    _panel.hidden = YES;
    [self setNeedsLayout];
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    CGPoint point = [pan locationInView:self];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        if (_expanded) [self collapse];
        _dragging = YES;
        _pill.center = point;
        return;
    }
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled) return;
    _dragging = NO;
    CGRect area = [self usableArea];
    CGFloat travel = MAX(1, area.size.height - _pill.bounds.size.height);
    _position = CGPointMake(point.x < CGRectGetMidX(self.bounds) ? 0 : 1,
                            fmin(fmax((point.y - CGRectGetMinY(area) - _pill.bounds.size.height / 2) / travel, 0), 1));
    [NSUserDefaults.standardUserDefaults setObject:@[@(_position.x), @(_position.y)] forKey:kPosKey];
    [self setNeedsLayout];
    [UIView animateWithDuration:0.2 animations:^{ [self layoutIfNeeded]; }]; // snap to the nearest side edge
}

- (void)speedChanged {
    NSInteger i = _speedControl.selectedSegmentIndex;
    if (i < 0 || i >= kSpeedCount) return;
    gSpeed = kSpeeds[i];
    [NSUserDefaults.standardUserDefaults setFloat:gSpeed forKey:kSpeedKey];
    applySpeed();
    [self refresh];
}

- (void)rateChanged {
    gRate = _rateControl.selectedSegmentIndex == 0 ? 60 : 120; // applies to animations/display links started from now on
    [NSUserDefaults.standardUserDefaults setInteger:gRate forKey:kRateKey];
    [self refresh];
}

- (void)hideTapped {
    gShowHUD = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kShowKey];
    [self collapse];
    [self removeFromSuperview];
}

- (void)resetTapped {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kSpeedKey];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kRateKey];
    resolveSettings();
    applySpeed();
    [self refresh];
}
@end

// The HUD lives in the app's own key window (no extra window: no status-bar, rotation or key-window side effects).
// Keyboard and text-effect windows are never used.
static UIWindow *hostWindow(void) {
    UIWindow *fallback = nil;
    for (UIWindow *window in appWindows()) {
        NSString *name = NSStringFromClass(window.class);
        if (window.hidden || window.windowLevel >= UIWindowLevelStatusBar || [name containsString:@"Keyboard"] || [name containsString:@"TextEffects"])
            continue;
        if (window.isKeyWindow) return window;
        if (!fallback) fallback = window;
    }
    return fallback;
}

static void attachHUD(void) {
    if (!gShowHUD) return;
    @try {
        UIWindow *window = hostWindow();
        if (!window) return;
        if (!gHUD) gHUD = [[ABHUDView alloc] initWithFrame:window.bounds];
        if (gHUD.superview != window) {
            gHUD.frame = window.bounds;
            [window addSubview:gHUD];
        } else if (window.subviews.lastObject != gHUD) {
            [window bringSubviewToFront:gHUD]; // stay above views the app adds later (presented screens)
        }
    } @catch (NSException *e) {
        // HUD trouble never affects the speed-up itself
    }
}

// A 3-finger long press anywhere brings a hidden HUD back. It never cancels or delays the app's touches.
@interface ABRestoreGesture : NSObject <UIGestureRecognizerDelegate>
@end
@implementation ABRestoreGesture
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
- (void)restore:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    gShowHUD = YES;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kShowKey];
    attachHUD();
    [gHUD expand];
}
@end
static ABRestoreGesture *gRestore;

static void addRestoreGesture(UIWindow *window) {
    static char key;
    if (objc_getAssociatedObject(window, &key)) return;
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:gRestore action:@selector(restore:)];
    press.numberOfTouchesRequired = 3;
    press.minimumPressDuration = 0.8;
    press.cancelsTouchesInView = NO;
    press.delaysTouchesBegan = NO;
    press.delaysTouchesEnded = NO;
    press.delegate = gRestore;
    [window addGestureRecognizer:press];
    objc_setAssociatedObject(window, &key, press, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void startHUDTimer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { attachHUD(); }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
        dispatch_async(dispatch_get_main_queue(), ^{ attachHUD(); });
    });
}

#pragma mark - start

__attribute__((constructor)) static void AnimBoostInit(void) {
    @try {
        gConfig = loadConfig();
    } @catch (NSException *e) {
        gConfig = @{}; // unreadable config: built-in defaults
    }
    NSNumber *enabled = num(gConfig[@"Enabled"]);
    if (enabled && !enabled.boolValue) return; // per-app off switch in AnimBoost.plist: install nothing at all
    resolveSettings();
    setenv("ANIMBOOST_CORE", "AnimBoost", 1); // YTAnimBoost sees this and leaves speed/refresh rate to AnimBoost

    for (uint32_t i = 0; i < _dyld_image_count() && !gGameEngine; i++) {
        const char *name = _dyld_get_image_name(i);
        gGameEngine = name && (strstr(name, "UnityFramework") || strstr(name, "libgodot") || strstr(name, "Unreal") || strstr(name, "cocos2d"));
    }

    gRestore = [ABRestoreGesture new];
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        UIWindow *window = note.object;
        if (![window isKindOfClass:UIWindow.class]) return;
        setWindowSpeed(window, gSpeed);
        maxFPS();
        @try {
            addRestoreGesture(window);
        } @catch (NSException *e) {
        }
        startHUDTimer();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        attachHUD();
    }];

    swizzle(CALayer.class, @selector(addAnimation:forKey:), (IMP)hook_addAnimation, (IMP *)&orig_addAnimation);
    swizzle(CADisplayLink.class, @selector(addToRunLoop:forMode:), (IMP)hook_linkAdd, (IMP *)&orig_linkAdd);
}
