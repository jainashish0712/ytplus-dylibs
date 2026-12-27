// YTPlayerGestures: landscape-only brightness (left) and volume (right) edge-swipe gestures for YouTube.
// Plain Objective-C runtime hooks (no Substrate), matching YTLite v6.0 behavior with safe fallbacks.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <objc/message.h>

typedef NS_ENUM(NSInteger, YTABSideZone) {
    YTABSideZoneNone = 0,
    YTABSideZoneBrightness = 1, // Left rectangle
    YTABSideZoneVolume = 2,     // Right rectangle
};

static const CGFloat kEdgeInsetPt = 16.0;
static const CGFloat kMaxZoneOuterPt = 200.0;
static const CGFloat kZoneWidthRatio = 0.24;
static const CGFloat kBrightnessSensitivity = -0.008;
static const CGFloat kVolumeSensitivity = -0.005;

static BOOL gOverlayHooked;
static unsigned gConflictHooksInstalled;
static unsigned gBrightnessGestures;
static unsigned gVolumeGestures;
static BOOL gUsedFallbackSlider;

static void swizzleMethod(Class cls, SEL sel, IMP hook, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (orig) *orig = method_getImplementation(m);
    if (!class_addMethod(cls, sel, hook, method_getTypeEncoding(m))) {
        method_setImplementation(m, hook);
    }
}

static BOOL isLandscapePlayerView(UIView *view) {
    if (!view || !view.window) return NO;
    CGSize boundsSize = view.bounds.size;
    CGSize windowSize = view.window.bounds.size;
    if (boundsSize.width <= 0 || boundsSize.height <= 0 || windowSize.width <= 0) return NO;
    if (boundsSize.width < windowSize.width * 0.8) return NO; // Exclude miniplayer / small embeds

    UIWindowScene *scene = view.window.windowScene;
    if (scene) return UIInterfaceOrientationIsLandscape(scene.interfaceOrientation);
    return windowSize.width > windowSize.height;
}

static YTABSideZone sideZoneForPointInView(CGPoint pt, UIView *view) {
    if (!isLandscapePlayerView(view)) return YTABSideZoneNone;

    CGFloat w = view.bounds.size.width;
    CGFloat h = view.bounds.size.height;
    CGFloat zoneOuter = MIN(kMaxZoneOuterPt, w * kZoneWidthRatio);
    if (zoneOuter <= kEdgeInsetPt + 20.0) return YTABSideZoneNone;

    UIEdgeInsets safe = view.safeAreaInsets;
    CGFloat topLimit = MAX(56.0, safe.top + 44.0);
    CGFloat bottomLimit = h - MAX(64.0, safe.bottom + 48.0);
    if (pt.y < topLimit || pt.y > bottomLimit) return YTABSideZoneNone;

    if (pt.x >= kEdgeInsetPt && pt.x <= zoneOuter) return YTABSideZoneBrightness;
    if (pt.x >= w - zoneOuter && pt.x <= w - kEdgeInsetPt) return YTABSideZoneVolume;
    return YTABSideZoneNone;
}

static UIScreen *screenForView(UIView *view) {
    return view.window.windowScene.screen ?: UIScreen.mainScreen;
}

static CGFloat clamp01(CGFloat value) {
    if (value < 0.0) return 0.0;
    if (value > 1.0) return 1.0;
    return value;
}

#pragma mark - Volume HUD suppression + setter

// Implements MPVolumeDisplaying selectors so MPVolumeHUDController suppresses the system volume HUD while dragging.
@interface YTABVolumeHUD : NSObject
@property (nonatomic, strong) id volumeController;
@property (nonatomic, weak) UIWindowScene *windowScene;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong) MPVolumeView *fallbackVolumeView;
@property (nonatomic, weak) UISlider *fallbackSlider;
@end

@implementation YTABVolumeHUD

- (instancetype)init {
    self = [super init];
    if (self) {
        Class ctrlCls = NSClassFromString(@"MPVolumeController");
        if (ctrlCls && [ctrlCls instancesRespondToSelector:NSSelectorFromString(@"setVolumeValue:")]) {
            @try {
                _volumeController = [[ctrlCls alloc] init];
            } @catch (NSException *e) {
                _volumeController = nil;
            }
        }
    }
    return self;
}

- (BOOL)isOnScreenForVolumeDisplay {
    return _active;
}

- (UIWindowScene *)windowSceneForVolumeDisplay {
    if (_windowScene) return _windowScene;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

- (NSString *)volumeAudioCategory {
    SEL sel = @selector(volumeAudioCategory);
    if (_volumeController && [_volumeController respondsToSelector:sel]) {
        @try {
            return ((NSString *(*)(id, SEL))objc_msgSend)(_volumeController, sel) ?: @"Audio/Video";
        } @catch (NSException *e) {}
    }
    return @"Audio/Video";
}

- (void)addToControllerWithWindowScene:(UIWindowScene *)scene {
    _windowScene = scene;
    _active = YES;
    Class hudCls = NSClassFromString(@"MPVolumeHUDController");
    SEL sharedSel = @selector(sharedInstance);
    SEL addSel = NSSelectorFromString(@"addVolumeDisplay:");
    if (hudCls && [hudCls respondsToSelector:sharedSel]) {
        @try {
            id hud = ((id (*)(id, SEL))objc_msgSend)(hudCls, sharedSel);
            if (hud && [hud respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(hud, addSel, self);
            }
        } @catch (NSException *e) {}
    }
}

- (void)removeFromController {
    _active = NO;
    Class hudCls = NSClassFromString(@"MPVolumeHUDController");
    SEL sharedSel = @selector(sharedInstance);
    SEL removeSel = NSSelectorFromString(@"removeVolumeDisplay:");
    if (hudCls && [hudCls respondsToSelector:sharedSel]) {
        @try {
            id hud = ((id (*)(id, SEL))objc_msgSend)(hudCls, sharedSel);
            if (hud && [hud respondsToSelector:removeSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(hud, removeSel, self);
            }
        } @catch (NSException *e) {}
    }
    if (_fallbackVolumeView) {
        [_fallbackVolumeView removeFromSuperview];
        _fallbackVolumeView = nil;
        _fallbackSlider = nil;
    }
}

- (float)currentVolume {
    SEL valSel = NSSelectorFromString(@"volumeValue");
    if (_volumeController && [_volumeController respondsToSelector:valSel]) {
        @try {
            float v = ((float (*)(id, SEL))objc_msgSend)(_volumeController, valSel);
            if (v >= 0.0f && v <= 1.0f) return v;
        } @catch (NSException *e) {}
    }
    return AVAudioSession.sharedInstance.outputVolume;
}

- (void)ensureFallbackSliderInWindow:(UIWindow *)window {
    if (_fallbackSlider || !window) return;
    MPVolumeView *vv = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 1, 1)];
    vv.alpha = 0.0001;
    vv.userInteractionEnabled = NO;
    [window addSubview:vv];
    _fallbackVolumeView = vv;
    for (UIView *sub in vv.subviews) {
        if ([sub isKindOfClass:UISlider.class]) {
            _fallbackSlider = (UISlider *)sub;
            break;
        }
    }
    gUsedFallbackSlider = YES;
}

- (void)setVolumeLevel:(float)level inWindow:(UIWindow *)window {
    float clamped = (float)clamp01(level);
    SEL setSel = NSSelectorFromString(@"setVolumeValue:");
    if (_volumeController && [_volumeController respondsToSelector:setSel]) {
        @try {
            ((void (*)(id, SEL, float))objc_msgSend)(_volumeController, setSel, clamped);
            return;
        } @catch (NSException *e) {}
    }
    [self ensureFallbackSliderInWindow:window];
    if (_fallbackSlider) {
        [_fallbackSlider setValue:clamped animated:NO];
    }
}

@end

#pragma mark - Floating pill toast HUD

@interface YTABPlayerToast : UIView
+ (instancetype)sharedToast;
@property (nonatomic, assign) NSUInteger animToken;
@property (nonatomic, strong) YTABVolumeHUD *volumeHUD;
- (void)showInView:(UIView *)hostView zone:(YTABSideZone)zone value:(CGFloat)value;
- (void)updateValue:(CGFloat)value;
- (void)hide;
@end

@implementation YTABPlayerToast {
    UIVisualEffectView *_pill;
    UIImageView *_iconView;
    UILabel *_titleLabel;
    UILabel *_percentLabel;
    UIView *_trackView;
    UIView *_fillView;
    NSLayoutConstraint *_fillWidth;
    NSLayoutConstraint *_topConstraint;
    NSLayoutConstraint *_centerXConstraint;
    YTABSideZone _zone;
}

+ (instancetype)sharedToast {
    static YTABPlayerToast *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[YTABPlayerToast alloc] initWithFrame:CGRectZero]; });
    return shared;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    _volumeHUD = [YTABVolumeHUD new];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.userInteractionEnabled = NO;
    self.alpha = 0.0;

    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOffset = CGSizeMake(0, 3);
    self.layer.shadowRadius = 8.0;
    self.layer.shadowOpacity = 0.22f;

    _pill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    _pill.translatesAutoresizingMaskIntoConstraints = NO;
    _pill.clipsToBounds = YES;
    _pill.layer.cornerRadius = 20.0;
    _pill.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_pill];

    UIView *content = _pill.contentView;

    _iconView = [UIImageView new];
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = UIColor.whiteColor;
    [content addSubview:_iconView];

    _titleLabel = [UILabel new];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    [content addSubview:_titleLabel];

    _percentLabel = [UILabel new];
    _percentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    _percentLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    _percentLabel.textAlignment = NSTextAlignmentRight;
    [content addSubview:_percentLabel];

    _trackView = [UIView new];
    _trackView.translatesAutoresizingMaskIntoConstraints = NO;
    _trackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    _trackView.layer.cornerRadius = 1.5;
    _trackView.clipsToBounds = YES;
    [content addSubview:_trackView];

    _fillView = [UIView new];
    _fillView.translatesAutoresizingMaskIntoConstraints = NO;
    _fillView.backgroundColor = UIColor.whiteColor;
    _fillView.layer.cornerRadius = 1.5;
    [_trackView addSubview:_fillView];

    _fillWidth = [_fillView.widthAnchor constraintEqualToConstant:0.0];

    [NSLayoutConstraint activateConstraints:@[
        [_pill.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_pill.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_pill.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_pill.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_pill.widthAnchor constraintGreaterThanOrEqualToConstant:186.0],
        [_pill.heightAnchor constraintEqualToConstant:44.0],

        [_iconView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14.0],
        [_iconView.centerYAnchor constraintEqualToAnchor:content.centerYAnchor constant:-3.0],
        [_iconView.widthAnchor constraintEqualToConstant:18.0],
        [_iconView.heightAnchor constraintEqualToConstant:18.0],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:8.0],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_iconView.centerYAnchor],

        [_percentLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:12.0],
        [_percentLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14.0],
        [_percentLabel.centerYAnchor constraintEqualToAnchor:_iconView.centerYAnchor],
        [_percentLabel.widthAnchor constraintGreaterThanOrEqualToConstant:36.0],

        [_trackView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14.0],
        [_trackView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14.0],
        [_trackView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-7.0],
        [_trackView.heightAnchor constraintEqualToConstant:3.0],

        [_fillView.leadingAnchor constraintEqualToAnchor:_trackView.leadingAnchor],
        [_fillView.topAnchor constraintEqualToAnchor:_trackView.topAnchor],
        [_fillView.bottomAnchor constraintEqualToAnchor:_trackView.bottomAnchor],
        _fillWidth,
    ]];

    return self;
}

- (UIImage *)iconForZone:(YTABSideZone)zone percent:(double)pct {
    NSString *name = nil;
    if (zone == YTABSideZoneBrightness) {
        if (pct < 33.4) name = @"sun.min";
        else if (pct < 66.7) name = @"sun.max";
        else name = @"sun.max.fill";
    } else {
        if (pct < 1.0) name = @"speaker.slash.fill";
        else if (pct < 33.4) name = @"speaker.wave.1.fill";
        else if (pct < 66.7) name = @"speaker.wave.2.fill";
        else name = @"speaker.wave.3.fill";
    }
    return [UIImage systemImageNamed:name];
}

- (void)applyVisualValue:(CGFloat)value {
    CGFloat clamped = clamp01(value);
    double pct = round(clamped * 100.0);
    _iconView.image = [self iconForZone:_zone percent:pct];
    _titleLabel.text = (_zone == YTABSideZoneBrightness) ? @"Brightness" : @"Volume";
    _percentLabel.text = [NSString stringWithFormat:@"%.0f%%", pct];

    CGFloat trackW = _trackView.bounds.size.width;
    if (trackW <= 0) trackW = 158.0;
    _fillWidth.constant = trackW * clamped;
}

- (void)showInView:(UIView *)hostView zone:(YTABSideZone)zone value:(CGFloat)value {
    UIWindow *window = hostView.window;
    if (!window) return;

    _animToken++;
    _zone = zone;
    [self.layer removeAllAnimations];

    if (_topConstraint) _topConstraint.active = NO;
    if (_centerXConstraint) _centerXConstraint.active = NO;
    if (self.superview != window) {
        [self removeFromSuperview];
        [window addSubview:self];
    }
    [window bringSubviewToFront:self];

    _topConstraint = [self.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:14.0];
    _centerXConstraint = [self.centerXAnchor constraintEqualToAnchor:window.centerXAnchor];
    _topConstraint.active = YES;
    _centerXConstraint.active = YES;
    [window layoutIfNeeded];

    if (zone == YTABSideZoneVolume) {
        [_volumeHUD addToControllerWithWindowScene:window.windowScene];
    }

    [self applyVisualValue:value];
    [self layoutIfNeeded];

    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 1.0;
    } completion:nil];
}

- (void)updateValue:(CGFloat)value {
    [self applyVisualValue:value];
    [self layoutIfNeeded];
}

- (void)hide {
    NSUInteger token = ++_animToken;
    __weak YTABPlayerToast *weakSelf = self;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        __strong YTABPlayerToast *strongSelf = weakSelf;
        if (strongSelf) strongSelf.alpha = 0.0;
    } completion:^(BOOL finished) {
        __strong YTABPlayerToast *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.animToken != token) return;
        [strongSelf removeFromSuperview];
        [strongSelf.volumeHUD removeFromController];
    }];
}

@end

#pragma mark - Gesture recognizer & YouTube hooks

@interface YTABSidePanGestureRecognizer : UIPanGestureRecognizer
@end
@implementation YTABSidePanGestureRecognizer
@end

@interface YTABPlayerGestureCoordinator : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)sharedCoordinator;
@end

@implementation YTABPlayerGestureCoordinator {
    YTABSideZone _activeZone;
    CGFloat _startValue;
}

+ (instancetype)sharedCoordinator {
    static YTABPlayerGestureCoordinator *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [YTABPlayerGestureCoordinator new]; });
    return shared;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (![gestureRecognizer isKindOfClass:YTABSidePanGestureRecognizer.class]) return YES;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    UIView *view = pan.view;
    CGPoint loc = [pan locationInView:view];
    if (sideZoneForPointInView(loc, view) == YTABSideZoneNone) return NO;

    CGPoint vel = [pan velocityInView:view];
    return fabs(vel.y) > fabs(vel.x);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if (otherGestureRecognizer == gestureRecognizer) return NO;
    if (![otherGestureRecognizer isKindOfClass:UIPanGestureRecognizer.class]) return NO;
    UIView *view = gestureRecognizer.view;
    if (!view || !otherGestureRecognizer.view || otherGestureRecognizer.view.window != view.window) return NO;
    CGPoint loc = [gestureRecognizer locationInView:view];
    return sideZoneForPointInView(loc, view) != YTABSideZoneNone;
}

- (void)handleSidePan:(YTABSidePanGestureRecognizer *)pan {
    UIView *view = pan.view;
    if (!view) return;
    YTABPlayerToast *toast = [YTABPlayerToast sharedToast];

    if (pan.state == UIGestureRecognizerStateBegan) {
        CGPoint loc = [pan locationInView:view];
        _activeZone = sideZoneForPointInView(loc, view);
        if (_activeZone == YTABSideZoneNone) return;

        if (_activeZone == YTABSideZoneBrightness) {
            _startValue = screenForView(view).brightness;
            gBrightnessGestures++;
        } else {
            _startValue = [[toast volumeHUD] currentVolume];
            gVolumeGestures++;
        }
        [toast showInView:view zone:_activeZone value:_startValue];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (_activeZone == YTABSideZoneNone) return;
        if (!isLandscapePlayerView(view)) {
            [toast hide];
            _activeZone = YTABSideZoneNone;
            return;
        }
        CGPoint tr = [pan translationInView:view];
        if (_activeZone == YTABSideZoneBrightness) {
            CGFloat val = clamp01(_startValue + tr.y * kBrightnessSensitivity);
            screenForView(view).brightness = val;
            [toast updateValue:val];
        } else {
            CGFloat val = clamp01(_startValue + tr.y * kVolumeSensitivity);
            [[toast volumeHUD] setVolumeLevel:(float)val inWindow:view.window];
            [toast updateValue:val];
        }
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        if (_activeZone != YTABSideZoneNone) {
            [toast hide];
            _activeZone = YTABSideZoneNone;
        }
    }
}

@end

// Conflict hooks for YouTube's built-in vertical / fullscreen-exit pan delegates so edge swipes stay responsive.
static NSMutableDictionary<NSString *, NSValue *> *gOrigShouldBeginByClass;

static BOOL hook_ytDelegateShouldBegin(id self, SEL _cmd, UIGestureRecognizer *gr) {
    Class cls = object_getClass(self);
    IMP orig = NULL;
    while (cls) {
        NSValue *v = gOrigShouldBeginByClass[NSStringFromClass(cls)];
        if (v) { orig = v.pointerValue; break; }
        cls = class_getSuperclass(cls);
    }

    if ([gr isKindOfClass:UIPanGestureRecognizer.class] && gr.view) {
        UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gr;
        CGPoint loc = [pan locationInView:pan.view];
        if (sideZoneForPointInView(loc, pan.view) != YTABSideZoneNone) {
            CGPoint vel = [pan velocityInView:pan.view];
            if (fabs(vel.y) > fabs(vel.x)) return NO;
        }
    }
    return orig ? ((BOOL (*)(id, SEL, id))orig)(self, _cmd, gr) : YES;
}

static void installConflictHookOnDelegate(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    NSString *name = NSStringFromClass(cls);
    if (!name || gOrigShouldBeginByClass[name]) return;
    SEL sel = @selector(gestureRecognizerShouldBegin:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)hook_ytDelegateShouldBegin) return;
    gOrigShouldBeginByClass[name] = [NSValue valueWithPointer:orig];
    if (!class_addMethod(cls, sel, (IMP)hook_ytDelegateShouldBegin, method_getTypeEncoding(m))) {
        method_setImplementation(m, (IMP)hook_ytDelegateShouldBegin);
    }
    gConflictHooksInstalled++;
}

static void installConflictHooksFromOverlayVC(UIViewController *overlayVC) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gOrigShouldBeginByClass = [NSMutableDictionary dictionary];
    });

    // Probe overlayVC and its parent player/watch controllers for YouTube's vertical pan / fullscreen-exit delegates.
    NSMutableArray *candidates = [NSMutableArray arrayWithObject:overlayVC];
    for (UIViewController *p = overlayVC.parentViewController; p; p = p.parentViewController) {
        [candidates addObject:p];
    }

    SEL vPanSel = NSSelectorFromString(@"verticalPanGestureRecognizerDelegate");
    SEL fsExitSel = NSSelectorFromString(@"fullscreenExitGestureRecognizer");
    for (id obj in candidates) {
        if ([obj respondsToSelector:vPanSel]) {
            @try {
                id del = ((id (*)(id, SEL))objc_msgSend)(obj, vPanSel);
                installConflictHookOnDelegate(del);
            } @catch (NSException *e) {}
        }
        if ([obj respondsToSelector:fsExitSel]) {
            @try {
                UIGestureRecognizer *gr = ((id (*)(id, SEL))objc_msgSend)(obj, fsExitSel);
                if ([gr isKindOfClass:UIGestureRecognizer.class]) {
                    installConflictHookOnDelegate(gr.delegate);
                }
            } @catch (NSException *e) {}
        }
    }
}

static void (*orig_overlayViewDidLoad)(UIViewController *, SEL);
static void hook_overlayViewDidLoad(UIViewController *self, SEL _cmd) {
    orig_overlayViewDidLoad(self, _cmd);
    if (!self.view) return;

    BOOL alreadyAttached = NO;
    for (UIGestureRecognizer *gr in self.view.gestureRecognizers) {
        if ([gr isKindOfClass:YTABSidePanGestureRecognizer.class]) {
            alreadyAttached = YES;
            break;
        }
    }
    if (!alreadyAttached) {
        YTABPlayerGestureCoordinator *coord = [YTABPlayerGestureCoordinator sharedCoordinator];
        YTABSidePanGestureRecognizer *pan = [[YTABSidePanGestureRecognizer alloc] initWithTarget:coord action:@selector(handleSidePan:)];
        pan.minimumNumberOfTouches = 1;
        pan.maximumNumberOfTouches = 1;
        pan.cancelsTouchesInView = YES;
        pan.delegate = coord;
        [self.view addGestureRecognizer:pan];
    }
    installConflictHooksFromOverlayVC(self);
}

void YTPlayerGesturesInit(void) {
    Class overlayVC = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    if (!overlayVC) return;
    swizzleMethod(overlayVC, @selector(viewDidLoad), (IMP)hook_overlayViewDidLoad, (IMP *)&orig_overlayViewDidLoad);
    gOverlayHooked = (orig_overlayViewDidLoad != NULL);
}

#if YTAB_DIAG
NSString *YTPlayerGesturesStatus(void) {
    return [NSString stringWithFormat:@"overlay %s, conflictHooks %u, bright %u, vol %u%s",
            gOverlayHooked ? "yes" : "NO", gConflictHooksInstalled,
            gBrightnessGestures, gVolumeGestures,
            gUsedFallbackSlider ? " (fallbackSlider)" : ""];
}
#endif
