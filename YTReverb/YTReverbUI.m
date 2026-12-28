// YTReverbUI.m - floating 🎛️ button + Reverb & Pitch panel for YTReverb.
// Reused from instreverblib/InstagramReverbUI.m: pass-through overlay window, draggable button, the panel with
// enable switch and Pitch / Reverb / Room sliders with +/- steppers, Reset. Dropped (Instagram-only): volume bar,
// cache cleaner, 1440p / perf pills, image toggle. New: 16-band EQ (bar strip to pick a band, Freq and Gain rows),
// 3 EQ presets, status bar + rotation follow YouTube, button position is remembered, panel and button stay on screen.
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "YTReverb.h"

#define ACCENT_COLOR [UIColor colorWithRed:(29.0f / 255.0f) green:(185.0f / 255.0f) blue:(84.0f / 255.0f) alpha:1.0f]
static NSString *const kButtonCenterKey = @"YTReverb.ButtonCenter";

static UIImage *CreateCompactThumb(CGFloat diameter) {
    CGFloat canvasSize = diameter + 4.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(canvasSize, canvasSize), NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.0f), 1.5f, [UIColor colorWithWhite:0 alpha:0.30f].CGColor);
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(2.0f, 2.0f, diameter, diameter));
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

static UIButton *CreateTinyStepButton(NSString *title) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:0.95f alpha:1.0f] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:11.0f weight:UIFontWeightBold];
    btn.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.12f];
    btn.layer.cornerRadius = 3.5f;
    btn.layer.masksToBounds = YES;
    return btn;
}

// Frequencies are kept to readable values: 1 Hz below 1 kHz, 10 Hz below 10 kHz, 100 Hz above.
static float RoundFreq(float hz) {
    float step = hz < 1000.0f ? 1.0f : (hz < 10000.0f ? 10.0f : 100.0f);
    return roundf(hz / step) * step;
}

static NSString *FreqText(float hz) {
    if (hz < 1000.0f) return [NSString stringWithFormat:@"%.0f Hz", hz];
    return [NSString stringWithFormat:(hz < 10000.0f ? @"%.2f kHz" : @"%.1f kHz"), hz / 1000.0f];
}

static NSString *DBText(float dB) {
    return fabsf(dB) < 0.5f ? @"0 dB" : [NSString stringWithFormat:@"%+.0f dB", dB];
}

static CGPoint ClampCenter(CGPoint center, CGSize size, CGRect bounds, UIEdgeInsets margin) {
    CGFloat minX = size.width / 2.0f + margin.left, maxX = bounds.size.width - size.width / 2.0f - margin.right;
    CGFloat minY = size.height / 2.0f + margin.top, maxY = bounds.size.height - size.height / 2.0f - margin.bottom;
    return CGPointMake(MAX(minX, MIN(maxX, center.x)), MAX(minY, MIN(maxY, center.y)));
}

// ============================================================================
// Pass-through overlay window (never key; status bar and rotation follow YouTube's own top screen)
// ============================================================================
@interface YTRevOverlayWindow : UIWindow
@end

@implementation YTRevOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (!hitView || hitView == self || hitView == self.rootViewController.view) return nil;  // touch goes to YouTube
    return hitView;
}
- (BOOL)canBecomeKeyWindow {
    return NO;
}
@end

static UIViewController *AppTopViewController(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (!w.isKeyWindow || [w isKindOfClass:YTRevOverlayWindow.class]) continue;
            UIViewController *vc = w.rootViewController;
            for (int i = 0; i < 16 && vc.presentedViewController && !vc.presentedViewController.isBeingDismissed; i++)
                vc = vc.presentedViewController;
            return vc;
        }
    }
    return nil;
}

@interface YTRevOverlayViewController : UIViewController
@end

@implementation YTRevOverlayViewController
- (BOOL)shouldAutorotate {
    UIViewController *vc = AppTopViewController();
    return vc ? vc.shouldAutorotate : YES;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *vc = AppTopViewController();
    return vc ? vc.supportedInterfaceOrientations : UIInterfaceOrientationMaskAll;
}
- (BOOL)prefersStatusBarHidden {
    UIViewController *vc = AppTopViewController();
    for (int i = 0; i < 16 && vc.childViewControllerForStatusBarHidden; i++) vc = vc.childViewControllerForStatusBarHidden;
    return vc.prefersStatusBarHidden;
}
- (UIStatusBarStyle)preferredStatusBarStyle {
    UIViewController *vc = AppTopViewController();
    for (int i = 0; i < 16 && vc.childViewControllerForStatusBarStyle; i++) vc = vc.childViewControllerForStatusBarStyle;
    return vc ? vc.preferredStatusBarStyle : UIStatusBarStyleDefault;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    for (UIView *v in self.view.subviews)  // keep the button and panel on screen after rotation
        v.center = ClampCenter(v.center, v.bounds.size, self.view.bounds, UIEdgeInsetsMake(40, 6, 25, 6));
}
@end

// ============================================================================
// Floating draggable button
// ============================================================================
@interface YTRevFloatingButton : UIView
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, copy) void (^tapHandler)(void);
- (void)refreshAppearance;
@end

@implementation YTRevFloatingButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.layer.cornerRadius = frame.size.width / 2.0f;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 1.5f;
        self.accessibilityLabel = @"Reverb and pitch";
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;

        _blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
        _blurView.frame = self.bounds;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _blurView.userInteractionEnabled = NO;
        [self addSubview:_blurView];

        _label = [[UILabel alloc] initWithFrame:self.bounds];
        _label.text = @"🎛️";
        _label.font = [UIFont systemFontOfSize:22.0f];
        _label.textAlignment = NSTextAlignmentCenter;
        _label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _label.userInteractionEnabled = NO;
        [self addSubview:_label];

        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)]];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)]];
        [self refreshAppearance];
    }
    return self;
}

- (void)refreshAppearance {  // green ring = processing on, grey = off
    self.layer.borderColor = (YTReverb_IsEnabled() ? ACCENT_COLOR : [UIColor colorWithWhite:0.6f alpha:1.0f]).CGColor;
    self.accessibilityValue = YTReverb_IsEnabled() ? @"On" : @"Off";
}

- (void)handleTap:(UITapGestureRecognizer *)tap {
    if (self.tapHandler) self.tapHandler();
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *superview = self.superview;
    if (!superview) return;
    CGPoint t = [pan translationInView:superview];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        self.center = ClampCenter(CGPointMake(self.center.x + t.x, self.center.y + t.y), self.bounds.size, superview.bounds,
                                  UIEdgeInsetsMake(40, 8, 40, 8));
        [pan setTranslation:CGPointZero inView:superview];
    } else if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(self.center) forKey:kButtonCenterKey];
    }
}

@end

// ============================================================================
// EQ bar strip: one bar per band (up = boost, down = cut). Tap a bar or slide across to pick the band to edit.
// ============================================================================
@interface YTRevEQStrip : UIView
@property (nonatomic, assign) NSInteger selectedBand;
@property (nonatomic, copy) void (^bandPicked)(NSInteger band);
- (void)reload;
@end

@implementation YTRevEQStrip {
    NSArray<UIAccessibilityElement *> *_axBars;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.06f];
        self.layer.cornerRadius = 3.0f;
        self.contentMode = UIViewContentModeRedraw;
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTouch:)]];
        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleTouch:)]];
    }
    return self;
}

- (void)handleTouch:(UIGestureRecognizer *)g {
    CGFloat w = self.bounds.size.width / YTREVERB_EQ_BANDS;
    if (w <= 0) return;
    NSInteger band = MAX(0, MIN(YTREVERB_EQ_BANDS - 1, (NSInteger)floor([g locationInView:self].x / w)));
    if (band == self.selectedBand) return;
    self.selectedBand = band;
    [self reload];
    if (self.bandPicked) self.bandPicked(band);
}

- (void)reload {
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat w = self.bounds.size.width / YTREVERB_EQ_BANDS, mid = self.bounds.size.height / 2.0f;
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.10f].CGColor);
    CGContextFillRect(ctx, CGRectMake(self.selectedBand * w, 0, w, self.bounds.size.height));
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.25f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, mid - 0.25f, self.bounds.size.width, 0.5f));
    for (int i = 0; i < YTREVERB_EQ_BANDS; i++) {
        float g = YTReverb_GetEQGain(i);
        CGFloat h = MAX(1.0f, fabsf(g) / 12.0f * (mid - 1.0f));
        UIColor *c = i == self.selectedBand ? ACCENT_COLOR : [UIColor colorWithWhite:1.0f alpha:0.55f];
        CGContextSetFillColorWithColor(ctx, c.CGColor);
        CGContextFillRect(ctx, CGRectMake(i * w + 1.5f, g >= 0 ? mid - h : mid, MAX(1.0f, w - 3.0f), h));
    }
}

- (BOOL)isAccessibilityElement {
    return NO;
}

// Created once and updated on every query: rebuilding the elements would make VoiceOver lose its place.
- (NSArray *)accessibilityElements {
    if (!_axBars) {
        NSMutableArray *bars = [NSMutableArray array];
        for (int i = 0; i < YTREVERB_EQ_BANDS; i++)
            [bars addObject:[[UIAccessibilityElement alloc] initWithAccessibilityContainer:self]];
        _axBars = bars;
    }
    CGFloat w = self.bounds.size.width / YTREVERB_EQ_BANDS;
    for (int i = 0; i < YTREVERB_EQ_BANDS; i++) {
        UIAccessibilityElement *e = _axBars[i];
        e.accessibilityFrameInContainerSpace = CGRectMake(i * w, 0, w, self.bounds.size.height);
        e.accessibilityLabel = [NSString stringWithFormat:@"Band %d, %@", i + 1, FreqText(YTReverb_GetEQFreq(i))];
        e.accessibilityValue = DBText(YTReverb_GetEQGain(i));
        e.accessibilityTraits = UIAccessibilityTraitButton | (i == self.selectedBand ? UIAccessibilityTraitSelected : 0);
    }
    return _axBars;
}

@end

// ============================================================================
// Reverb & Pitch panel
// ============================================================================
@interface YTRevHUDView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *contentContainer;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *closeBtn;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UIView *separator;

@property (nonatomic, strong) UILabel *pitchTitleLabel;
@property (nonatomic, strong) UIButton *pitchMinusBtn;
@property (nonatomic, strong) UIButton *pitchPlusBtn;
@property (nonatomic, strong) UILabel *pitchValLabel;
@property (nonatomic, strong) UISlider *pitchSlider;

@property (nonatomic, strong) UILabel *mixTitleLabel;
@property (nonatomic, strong) UIButton *mixMinusBtn;
@property (nonatomic, strong) UIButton *mixPlusBtn;
@property (nonatomic, strong) UILabel *mixValLabel;
@property (nonatomic, strong) UISlider *mixSlider;

@property (nonatomic, strong) UILabel *roomTitleLabel;
@property (nonatomic, strong) UIButton *roomMinusBtn;
@property (nonatomic, strong) UIButton *roomPlusBtn;
@property (nonatomic, strong) UILabel *roomValLabel;
@property (nonatomic, strong) UISlider *roomSlider;

@property (nonatomic, strong) UILabel *distTitleLabel;
@property (nonatomic, strong) UIButton *distMinusBtn;
@property (nonatomic, strong) UIButton *distPlusBtn;
@property (nonatomic, strong) UILabel *distValLabel;
@property (nonatomic, strong) UISlider *distSlider;

@property (nonatomic, strong) UILabel *preampTitleLabel;
@property (nonatomic, strong) UIButton *preampMinusBtn;
@property (nonatomic, strong) UIButton *preampPlusBtn;
@property (nonatomic, strong) UILabel *preampValLabel;
@property (nonatomic, strong) UISlider *preampSlider;

@property (nonatomic, strong) UILabel *eqTitleLabel;
@property (nonatomic, strong) UIButton *flatBtn;
@property (nonatomic, strong) YTRevEQStrip *eqStrip;

@property (nonatomic, strong) UILabel *freqTitleLabel;
@property (nonatomic, strong) UIButton *freqMinusBtn;
@property (nonatomic, strong) UIButton *freqPlusBtn;
@property (nonatomic, strong) UILabel *freqValLabel;
@property (nonatomic, strong) UISlider *freqSlider;

@property (nonatomic, strong) UILabel *gainTitleLabel;
@property (nonatomic, strong) UIButton *gainMinusBtn;
@property (nonatomic, strong) UIButton *gainPlusBtn;
@property (nonatomic, strong) UILabel *gainValLabel;
@property (nonatomic, strong) UISlider *gainSlider;

@property (nonatomic, strong) UILabel *presetTitleLabel;
@property (nonatomic, strong) UISegmentedControl *presetControl;

@property (nonatomic, strong) UIButton *irToggleBtn;
@property (nonatomic, strong) UIButton *irImportBtn;
@property (nonatomic, strong) UIButton *irClearBtn;
@property (nonatomic, strong) UILabel *irStatusLabel;

@property (nonatomic, strong) UIButton *resetBtn;
@property (nonatomic, copy) void (^closeHandler)(void);
@property (nonatomic, copy) void (^enabledChanged)(void);
@property (nonatomic, copy) void (^importIRHandler)(void);

+ (CGFloat)preferredHeight;
- (void)refreshValues;
- (void)refreshIRStatus;
@end

@implementation YTRevHUDView

static const CGFloat kRowH = 14.0f, kSliderH = 14.0f, kRowSpacing = 2.0f, kBlockGap = 4.0f, kStripH = 22.0f,
                     kPresetH = 18.0f, kIRH = 20.0f, kIRStatusH = 12.0f, kResetH = 20.0f;

- (UILabel *)rowLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:9.0f weight:UIFontWeightMedium];
    l.textColor = [UIColor whiteColor];
    [_contentContainer addSubview:l];
    return l;
}

- (UILabel *)valueLabel {
    UILabel *l = [[UILabel alloc] init];
    l.textAlignment = NSTextAlignmentRight;
    l.font = [UIFont systemFontOfSize:8.5f weight:UIFontWeightRegular];
    l.textColor = [UIColor colorWithWhite:0.85f alpha:1.0f];
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.75f;
    [_contentContainer addSubview:l];
    return l;
}

- (UIButton *)stepButton:(NSString *)title action:(SEL)action label:(NSString *)axLabel {
    UIButton *b = CreateTinyStepButton(title);
    b.accessibilityLabel = axLabel;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [_contentContainer addSubview:b];
    return b;
}

- (UISlider *)sliderFrom:(float)min to:(float)max action:(SEL)action thumb:(UIImage *)thumb label:(NSString *)axLabel {
    UISlider *s = [[UISlider alloc] init];
    s.minimumValue = min;
    s.maximumValue = max;
    s.minimumTrackTintColor = ACCENT_COLOR;
    s.accessibilityLabel = axLabel;
    [s setThumbImage:thumb forState:UIControlStateNormal];
    [s setThumbImage:thumb forState:UIControlStateHighlighted];
    [s addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [_contentContainer addSubview:s];
    return s;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.layer.cornerRadius = 12.0f;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0.5f;
        self.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.18f].CGColor;
        self.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.62f];

        _blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
        _blurView.frame = self.bounds;
        _blurView.alpha = 0.50f;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _blurView.userInteractionEnabled = NO;
        [self addSubview:_blurView];

        _contentContainer = [[UIView alloc] initWithFrame:self.bounds];
        _contentContainer.backgroundColor = [UIColor clearColor];
        _contentContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_contentContainer];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.text = @"Reverb & Pitch";
        _titleLabel.font = [UIFont boldSystemFontOfSize:10.5f];
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.adjustsFontSizeToFitWidth = YES;
        _titleLabel.minimumScaleFactor = 0.8f;
        [_contentContainer addSubview:_titleLabel];

        _closeBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        [_closeBtn setTitle:@"✕" forState:UIControlStateNormal];
        _closeBtn.accessibilityLabel = @"Close";
        _closeBtn.titleLabel.font = [UIFont systemFontOfSize:13.0f weight:UIFontWeightMedium];
        [_closeBtn setTitleColor:[UIColor colorWithWhite:0.75f alpha:1.0f] forState:UIControlStateNormal];
        [_closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
        [_contentContainer addSubview:_closeBtn];

        _enableSwitch = [[UISwitch alloc] init];
        _enableSwitch.onTintColor = ACCENT_COLOR;
        _enableSwitch.accessibilityLabel = @"Reverb and pitch on";
        _enableSwitch.transform = CGAffineTransformMakeScale(0.55f, 0.55f);
        [_enableSwitch addTarget:self action:@selector(enableToggled:) forControlEvents:UIControlEventValueChanged];
        [_contentContainer addSubview:_enableSwitch];

        _separator = [[UIView alloc] init];
        _separator.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.12f];
        [_contentContainer addSubview:_separator];

        UIImage *thumb = CreateCompactThumb(10.0f);

        // Pitch: -4.0 ... +4.0 semitones in 0.2 steps
        _pitchTitleLabel = [self rowLabel:@"Pitch"];
        _pitchMinusBtn = [self stepButton:@"-" action:@selector(pitchMinusTapped) label:@"Pitch down"];
        _pitchPlusBtn = [self stepButton:@"+" action:@selector(pitchPlusTapped) label:@"Pitch up"];
        _pitchValLabel = [self valueLabel];
        _pitchSlider = [self sliderFrom:-4.0f to:4.0f action:@selector(pitchChanged:) thumb:thumb label:@"Pitch"];

        // Mix: 0 ... 100% equal-power (FabFilter Pro-R / taurusspottweak style) in 8% steps
        _mixTitleLabel = [self rowLabel:@"Mix"];
        _mixMinusBtn = [self stepButton:@"-" action:@selector(mixMinusTapped) label:@"Less mix"];
        _mixPlusBtn = [self stepButton:@"+" action:@selector(mixPlusTapped) label:@"More mix"];
        _mixValLabel = [self valueLabel];
        _mixSlider = [self sliderFrom:0.0f to:1.0f action:@selector(mixChanged:) thumb:thumb label:@"Mix"];

        // Space: 0.3 ... 8.0 s (Geode / FabFilter Pro-R Space) in 0.1 s steps
        _roomTitleLabel = [self rowLabel:@"Space"];
        _roomMinusBtn = [self stepButton:@"-" action:@selector(roomMinusTapped) label:@"Smaller space"];
        _roomPlusBtn = [self stepButton:@"+" action:@selector(roomPlusTapped) label:@"Larger space"];
        _roomValLabel = [self valueLabel];
        _roomSlider = [self sliderFrom:0.3f to:8.0f action:@selector(roomChanged:) thumb:thumb label:@"Space"];

        // Decay rate: 25 ... 400% (Geode / FabFilter Pro-R Decay Rate) in 10% steps
        _distTitleLabel = [self rowLabel:@"Decay"];
        _distMinusBtn = [self stepButton:@"-" action:@selector(distMinusTapped) label:@"Shorter decay"];
        _distPlusBtn = [self stepButton:@"+" action:@selector(distPlusTapped) label:@"Longer decay"];
        _distValLabel = [self valueLabel];
        _distSlider = [self sliderFrom:25.0f to:400.0f action:@selector(distChanged:) thumb:thumb label:@"Decay rate"];

        // Preamp: -12 ... +12 dB in 0.5 dB steps (matching taurusspottweak SGKeyDSPPostGain)
        _preampTitleLabel = [self rowLabel:@"Preamp"];
        _preampMinusBtn = [self stepButton:@"-" action:@selector(preampMinusTapped) label:@"Lower preamp"];
        _preampPlusBtn = [self stepButton:@"+" action:@selector(preampPlusTapped) label:@"Raise preamp"];
        _preampValLabel = [self valueLabel];
        _preampSlider = [self sliderFrom:-12.0f to:12.0f action:@selector(preampChanged:) thumb:thumb label:@"Preamp"];

        // EQ: strip picks the band; Freq moves it 1/12 octave per tap (between its neighbours), Gain 1 dB per tap
        _eqTitleLabel = [self rowLabel:@"EQ"];
        _flatBtn = [self stepButton:@"Flat" action:@selector(flatTapped) label:@"Flat EQ"];
        _eqStrip = [[YTRevEQStrip alloc] init];
        __weak typeof(self) weakSelf = self;
        _eqStrip.bandPicked = ^(NSInteger band) {
            [weakSelf showBand];
        };
        [_contentContainer addSubview:_eqStrip];

        _freqTitleLabel = [self rowLabel:@"Freq"];
        _freqMinusBtn = [self stepButton:@"-" action:@selector(freqMinusTapped) label:@"Lower frequency"];
        _freqPlusBtn = [self stepButton:@"+" action:@selector(freqPlusTapped) label:@"Higher frequency"];
        _freqValLabel = [self valueLabel];
        _freqSlider = [self sliderFrom:log2f(20.0f) to:log2f(18000.0f) action:@selector(freqChanged:) thumb:thumb label:@"Band frequency"];
        _freqSlider.minimumTrackTintColor = [UIColor colorWithWhite:1.0f alpha:0.35f];  // a position, not an amount

        _gainTitleLabel = [self rowLabel:@"Gain"];
        _gainMinusBtn = [self stepButton:@"-" action:@selector(gainMinusTapped) label:@"Cut band"];
        _gainPlusBtn = [self stepButton:@"+" action:@selector(gainPlusTapped) label:@"Boost band"];
        _gainValLabel = [self valueLabel];
        _gainSlider = [self sliderFrom:-12.0f to:12.0f action:@selector(gainChanged:) thumb:thumb label:@"Band gain"];

        // EQ presets: each keeps the band frequencies and gains; EQ changes are saved into the selected one
        _presetTitleLabel = [self rowLabel:@"Preset"];
        _presetControl = [[UISegmentedControl alloc] initWithItems:@[@"1", @"2", @"3"]];
        _presetControl.accessibilityLabel = @"EQ preset";
        _presetControl.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.08f];
        _presetControl.selectedSegmentTintColor = ACCENT_COLOR;
        UIFont *segFont = [UIFont systemFontOfSize:9.0f weight:UIFontWeightSemibold];
        [_presetControl setTitleTextAttributes:@{NSFontAttributeName: segFont, NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85f alpha:1.0f]}
                                      forState:UIControlStateNormal];
        [_presetControl setTitleTextAttributes:@{NSFontAttributeName: segFont, NSForegroundColorAttributeName: UIColor.whiteColor}
                                      forState:UIControlStateSelected];
        [_presetControl addTarget:self action:@selector(presetChanged:) forControlEvents:UIControlEventValueChanged];
        [_contentContainer addSubview:_presetControl];

        _irToggleBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _irToggleBtn.titleLabel.font = [UIFont systemFontOfSize:8.5f weight:UIFontWeightBold];
        _irToggleBtn.layer.cornerRadius = 4.0f;
        _irToggleBtn.accessibilityLabel = @"Impulse response enabled by default";
        [_irToggleBtn addTarget:self action:@selector(irToggleTapped) forControlEvents:UIControlEventTouchUpInside];
        [_contentContainer addSubview:_irToggleBtn];

        _irImportBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _irImportBtn.titleLabel.font = [UIFont systemFontOfSize:8.5f weight:UIFontWeightMedium];
        _irImportBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [_irImportBtn setTitleColor:[UIColor colorWithWhite:0.90f alpha:1.0f] forState:UIControlStateNormal];
        _irImportBtn.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.08f];
        _irImportBtn.layer.cornerRadius = 4.0f;
        _irImportBtn.accessibilityLabel = @"Import IRS impulse response";
        [_irImportBtn addTarget:self action:@selector(irImportTapped) forControlEvents:UIControlEventTouchUpInside];
        [_contentContainer addSubview:_irImportBtn];

        _irClearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_irClearBtn setTitle:@"✕" forState:UIControlStateNormal];
        [_irClearBtn setTitleColor:[UIColor colorWithWhite:0.80f alpha:1.0f] forState:UIControlStateNormal];
        _irClearBtn.titleLabel.font = [UIFont systemFontOfSize:9.0f weight:UIFontWeightSemibold];
        _irClearBtn.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.08f];
        _irClearBtn.layer.cornerRadius = 4.0f;
        _irClearBtn.accessibilityLabel = @"Clear impulse response";
        [_irClearBtn addTarget:self action:@selector(irClearTapped) forControlEvents:UIControlEventTouchUpInside];
        [_contentContainer addSubview:_irClearBtn];

        _irStatusLabel = [[UILabel alloc] init];
        _irStatusLabel.font = [UIFont monospacedDigitSystemFontOfSize:7.5f weight:UIFontWeightRegular];
        _irStatusLabel.textColor = [UIColor colorWithWhite:0.75f alpha:1.0f];
        _irStatusLabel.adjustsFontSizeToFitWidth = YES;
        _irStatusLabel.minimumScaleFactor = 0.65f;
        _irStatusLabel.textAlignment = NSTextAlignmentLeft;
        [_contentContainer addSubview:_irStatusLabel];

        _resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_resetBtn setTitle:@"Reset" forState:UIControlStateNormal];
        _resetBtn.accessibilityHint = @"Pitch, mix, space, decay and preamp to defaults, processing on, EQ preset 1";
        [_resetBtn setTitleColor:[UIColor colorWithWhite:0.75f alpha:1.0f] forState:UIControlStateNormal];
        _resetBtn.titleLabel.font = [UIFont systemFontOfSize:8.5f weight:UIFontWeightMedium];
        _resetBtn.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.07f];
        _resetBtn.layer.cornerRadius = 4.5f;
        [_resetBtn addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
        [_contentContainer addSubview:_resetBtn];

        UIPanGestureRecognizer *hudPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        hudPan.delegate = self;
        [self addGestureRecognizer:hudPan];

        [self refreshValues];
    }
    return self;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // Panel drag only from empty areas: never from a control (sliders, segments) or the EQ strip (it has its own slide)
    for (UIView *v = touch.view; v && v != self; v = v.superview)
        if ([v isKindOfClass:UIControl.class] || v == _eqStrip) return NO;
    return YES;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *superview = self.superview;
    if (!superview) return;
    CGPoint t = [pan translationInView:superview];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        self.center = ClampCenter(CGPointMake(self.center.x + t.x, self.center.y + t.y), self.bounds.size, superview.bounds,
                                  UIEdgeInsetsMake(35, 6, 25, 6));
        [pan setTranslation:CGPointZero inView:superview];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _blurView.frame = self.bounds;
    _contentContainer.frame = self.bounds;

    CGFloat pad = 8.0f;
    CGFloat w = self.bounds.size.width - pad * 2.0f;
    CGFloat hudWidth = self.bounds.size.width;
    __block CGFloat y = 7.0f;  // advanced by the layRows block below
    CGFloat headerH = 20.0f, centerX = hudWidth / 2.0f;

    _closeBtn.frame = CGRectMake(centerX - 10.0f, y, 20.0f, headerH);
    _titleLabel.frame = CGRectMake(pad, y, (centerX - 12.0f) - pad, headerH);
    _enableSwitch.center = CGPointMake(hudWidth - pad - 18.0f, y + headerH / 2.0f);
    y += headerH + 3.0f;
    _separator.frame = CGRectMake(pad, y, w, 0.5f);
    y += 4.5f;

    CGFloat rowH = kRowH, sliderH = kSliderH, rowSpacing = kRowSpacing, blockGap = kBlockGap;
    CGFloat labelW = 38.0f, btnW = 14.0f, btnH = 13.0f, btnGap = 2.5f;
    CGFloat minusX = pad + labelW + 1.0f, plusX = minusX + btnW + btnGap, valX = plusX + btnW + 3.0f;
    CGFloat valW = (pad + w) - valX;

    void (^layRows)(NSArray<NSArray<UIView *> *> *) = ^(NSArray<NSArray<UIView *> *> *rows) {
        for (NSArray<UIView *> *r in rows) {
            r[0].frame = CGRectMake(pad, y, labelW, rowH);
            r[1].frame = CGRectMake(minusX, y + 0.5f, btnW, btnH);
            r[2].frame = CGRectMake(plusX, y + 0.5f, btnW, btnH);
            r[3].frame = CGRectMake(valX, y, valW, rowH);
            y += rowH + rowSpacing;
            r[4].frame = CGRectMake(pad, y, w, sliderH);
            y += sliderH + blockGap;
        }
    };
    layRows(@[
        @[_pitchTitleLabel, _pitchMinusBtn, _pitchPlusBtn, _pitchValLabel, _pitchSlider],
        @[_mixTitleLabel, _mixMinusBtn, _mixPlusBtn, _mixValLabel, _mixSlider],
        @[_roomTitleLabel, _roomMinusBtn, _roomPlusBtn, _roomValLabel, _roomSlider],
        @[_distTitleLabel, _distMinusBtn, _distPlusBtn, _distValLabel, _distSlider],
        @[_preampTitleLabel, _preampMinusBtn, _preampPlusBtn, _preampValLabel, _preampSlider],
    ]);

    _eqTitleLabel.frame = CGRectMake(pad, y, labelW, rowH);
    _flatBtn.frame = CGRectMake(pad + w - 30.0f, y + 0.5f, 30.0f, btnH);
    y += rowH + rowSpacing;
    _eqStrip.frame = CGRectMake(pad, y, w, kStripH);
    y += kStripH + blockGap;
    layRows(@[
        @[_freqTitleLabel, _freqMinusBtn, _freqPlusBtn, _freqValLabel, _freqSlider],
        @[_gainTitleLabel, _gainMinusBtn, _gainPlusBtn, _gainValLabel, _gainSlider],
    ]);

    y += 1.0f;
    _presetTitleLabel.frame = CGRectMake(pad, y, labelW, kPresetH);
    _presetControl.frame = CGRectMake(pad + labelW + 1.0f, y, w - labelW - 1.0f, kPresetH);
    y += kPresetH + 4.0f;
    CGFloat irToggleW = 40.0f, irClearW = 20.0f, irGap = 3.0f;
    _irToggleBtn.frame = CGRectMake(pad, y, irToggleW, kIRH);
    _irClearBtn.frame = CGRectMake(pad + w - irClearW, y, irClearW, kIRH);
    _irImportBtn.frame = CGRectMake(pad + irToggleW + irGap, y, w - irToggleW - irClearW - irGap * 2.0f, kIRH);
    y += kIRH + 2.0f;
    _irStatusLabel.frame = CGRectMake(pad, y, w, kIRStatusH);
    y += kIRStatusH + 3.0f;
    _resetBtn.frame = CGRectMake(pad, y, w, kResetH);
}

// Same metrics as layoutSubviews: header, 7 slider rows (pitch, mix, space, decay, preamp, freq, gain), EQ label + strip, presets, IR row + status, reset.
+ (CGFloat)preferredHeight {
    return 7.0f + 20.0f + 3.0f + 4.5f + 7.0f * (kRowH + kRowSpacing + kSliderH + kBlockGap) +
           (kRowH + kRowSpacing + kStripH + kBlockGap) + 1.0f + kPresetH + 4.0f + kIRH + 2.0f + kIRStatusH + 3.0f + kResetH + 7.0f;
}

- (void)showPitch:(float)p {
    self.pitchSlider.value = p;
    self.pitchValLabel.text = fabsf(p) < 0.01f ? @"0.0 st" : [NSString stringWithFormat:@"%+0.1f st", p];
    self.pitchSlider.accessibilityValue = [NSString stringWithFormat:@"%@ semitones", fabsf(p) < 0.01f ? @"0" :
                                           [NSString stringWithFormat:@"%+0.1f", p]];
}

- (void)showWet:(float)wet {
    self.mixSlider.value = wet;
    self.mixValLabel.text = [NSString stringWithFormat:@"%.0f%%", wet * 100.0f];
    self.mixSlider.accessibilityValue = [NSString stringWithFormat:@"%.0f percent", wet * 100.0f];
}

- (void)showRoom:(float)seconds {
    self.roomSlider.value = seconds;
    self.roomValLabel.text = [NSString stringWithFormat:@"%.1f s", seconds];
    self.roomSlider.accessibilityValue = [NSString stringWithFormat:@"%.1f seconds", seconds];
}

- (void)showDist:(float)percent {
    self.distSlider.value = percent;
    self.distValLabel.text = [NSString stringWithFormat:@"%.0f%%", percent];
    self.distSlider.accessibilityValue = [NSString stringWithFormat:@"%.0f percent", percent];
}

- (void)showPreamp:(float)dB {
    self.preampSlider.value = dB;
    self.preampValLabel.text = fabsf(dB) < 0.05f ? @"0.0 dB" : [NSString stringWithFormat:@"%+0.1f dB", dB];
    self.preampSlider.accessibilityValue = [NSString stringWithFormat:@"%@ decibels", fabsf(dB) < 0.05f ? @"0" :
                                            [NSString stringWithFormat:@"%+0.1f", dB]];
}

- (void)refreshIRStatus {
    NSString *status = YTReverb_GetIRStatus() ?: @"";
    _irStatusLabel.text = status;
    _irStatusLabel.textColor = [status hasPrefix:@"ERR"] ? [UIColor colorWithRed:1.0f green:0.45f blue:0.45f alpha:1.0f]
                             : [status hasPrefix:@"OK "] ? ACCENT_COLOR
                             : [UIColor colorWithWhite:0.75f alpha:1.0f];
}

- (void)showIR {
    NSString *name = YTReverb_GetIRName();
    BOOL hasIR = name.length > 0;
    BOOL on = YTReverb_IsIREnabled();
    [_irToggleBtn setTitle:(on ? @"IR On" : @"IR Off") forState:UIControlStateNormal];
    [_irToggleBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _irToggleBtn.backgroundColor = (hasIR && on) ? ACCENT_COLOR : [UIColor colorWithWhite:1.0f alpha:on ? 0.16f : 0.08f];
    _irToggleBtn.accessibilityValue = on ? @"On" : @"Off";
    [_irImportBtn setTitle:(hasIR ? name : @"Import .irs") forState:UIControlStateNormal];
    _irClearBtn.enabled = hasIR;
    _irClearBtn.alpha = hasIR ? 1.0f : 0.35f;
    [self refreshIRStatus];
}

// Selected band -> Freq and Gain rows (the Freq slider spans only where this band may move: between its neighbours).
- (void)showBand {
    int b = (int)self.eqStrip.selectedBand;
    float f = YTReverb_GetEQFreq(b), g = YTReverb_GetEQGain(b), lo = 20.0f, hi = 18000.0f;
    YTReverb_GetEQFreqRange(b, &lo, &hi);
    self.freqSlider.minimumValue = log2f(lo);
    self.freqSlider.maximumValue = log2f(hi);
    self.freqSlider.value = log2f(f);
    self.freqValLabel.text = FreqText(f);
    self.freqSlider.accessibilityLabel = [NSString stringWithFormat:@"Band %d frequency", b + 1];
    self.freqSlider.accessibilityValue = FreqText(f);
    self.gainSlider.value = g;
    self.gainValLabel.text = DBText(g);
    self.gainSlider.accessibilityLabel = [NSString stringWithFormat:@"Band %d gain", b + 1];
    self.gainSlider.accessibilityValue = DBText(g);
    [self.eqStrip reload];
}

- (void)refreshValues {
    self.enableSwitch.on = YTReverb_IsEnabled();
    self.presetControl.selectedSegmentIndex = YTReverb_GetPreset();
    [self showPitch:YTReverb_GetPitch()];
    [self showWet:YTReverb_GetWet()];
    [self showRoom:YTReverb_GetSpace()];
    [self showDist:YTReverb_GetDecayRate()];
    [self showPreamp:YTReverb_GetPreamp()];
    [self showIR];
    [self showBand];
}

- (void)irToggleTapped {
    YTReverb_SetIREnabled(!YTReverb_IsIREnabled());
    [self showIR];
}

- (void)irImportTapped {
    if (self.importIRHandler) self.importIRHandler();
}

- (void)irClearTapped {
    YTReverb_ClearIR();
    [self showIR];
}

- (void)enableToggled:(UISwitch *)sender {
    YTReverb_SetEnabled(sender.on);
    if (self.enabledChanged) self.enabledChanged();
}

- (void)pitchStep:(float)delta {
    float next = fmaxf(-4.0f, fminf(4.0f, roundf((YTReverb_GetPitch() + delta) / 0.2f) * 0.2f));
    YTReverb_SetPitch(next);
    [self showPitch:next];
}
- (void)pitchMinusTapped { [self pitchStep:-0.2f]; }
- (void)pitchPlusTapped { [self pitchStep:0.2f]; }
- (void)pitchChanged:(UISlider *)sender {
    float v = roundf(sender.value / 0.2f) * 0.2f;
    YTReverb_SetPitch(v);
    [self showPitch:v];
}

- (void)mixStep:(float)delta {
    float wet = roundf(fmaxf(0.0f, fminf(1.0f, YTReverb_GetWet() + delta)) * 100.0f) / 100.0f;
    YTReverb_SetWetDry(wet, 1.0f - wet);
    [self showWet:wet];
}
- (void)mixMinusTapped { [self mixStep:-0.08f]; }
- (void)mixPlusTapped { [self mixStep:0.08f]; }
- (void)mixChanged:(UISlider *)sender {
    YTReverb_SetWetDry(sender.value, 1.0f - sender.value);
    [self showWet:sender.value];
}

- (void)roomStep:(float)delta {
    float s = roundf(fmaxf(0.3f, fminf(8.0f, YTReverb_GetSpace() + delta)) * 10.0f) / 10.0f;
    YTReverb_SetSpace(s);
    [self showRoom:s];
}
- (void)roomMinusTapped { [self roomStep:-0.1f]; }
- (void)roomPlusTapped { [self roomStep:0.1f]; }
- (void)roomChanged:(UISlider *)sender {
    float s = roundf(sender.value * 10.0f) / 10.0f;
    YTReverb_SetSpace(s);
    [self showRoom:s];
}

- (void)distStep:(float)delta {
    float d = roundf(fmaxf(25.0f, fminf(400.0f, YTReverb_GetDecayRate() + delta)));
    YTReverb_SetDecayRate(d);
    [self showDist:d];
}
- (void)distMinusTapped { [self distStep:-10.0f]; }
- (void)distPlusTapped { [self distStep:10.0f]; }
- (void)distChanged:(UISlider *)sender {
    float d = roundf(sender.value);
    YTReverb_SetDecayRate(d);
    [self showDist:d];
}

- (void)preampStep:(float)delta {
    float db = roundf(fmaxf(-12.0f, fminf(12.0f, YTReverb_GetPreamp() + delta)) * 2.0f) * 0.5f;
    YTReverb_SetPreamp(db);
    [self showPreamp:db];
}
- (void)preampMinusTapped { [self preampStep:-0.5f]; }
- (void)preampPlusTapped { [self preampStep:0.5f]; }
- (void)preampChanged:(UISlider *)sender {
    float db = roundf(sender.value * 2.0f) * 0.5f;
    YTReverb_SetPreamp(db);
    [self showPreamp:db];
}

- (void)freqStep:(int)direction {
    int b = (int)self.eqStrip.selectedBand;
    YTReverb_SetEQFreq(b, RoundFreq(YTReverb_GetEQFreq(b) * powf(2.0f, direction / 12.0f)));  // 1/12 octave
    [self showBand];
}
- (void)freqMinusTapped { [self freqStep:-1]; }
- (void)freqPlusTapped { [self freqStep:1]; }
- (void)freqChanged:(UISlider *)sender {
    int b = (int)self.eqStrip.selectedBand;
    YTReverb_SetEQFreq(b, RoundFreq(exp2f(sender.value)));
    float f = YTReverb_GetEQFreq(b);
    self.freqValLabel.text = FreqText(f);  // the slider keeps the finger's position while dragging
    self.freqSlider.accessibilityValue = FreqText(f);
    [self.eqStrip reload];
}

- (void)gainSet:(float)dB {
    int b = (int)self.eqStrip.selectedBand;
    YTReverb_SetEQGain(b, roundf(fmaxf(-12.0f, fminf(12.0f, dB))));
    [self showBand];
}
- (void)gainMinusTapped { [self gainSet:YTReverb_GetEQGain((int)self.eqStrip.selectedBand) - 1.0f]; }
- (void)gainPlusTapped { [self gainSet:YTReverb_GetEQGain((int)self.eqStrip.selectedBand) + 1.0f]; }
- (void)gainChanged:(UISlider *)sender {
    int b = (int)self.eqStrip.selectedBand;
    YTReverb_SetEQGain(b, roundf(sender.value));
    float g = YTReverb_GetEQGain(b);
    self.gainValLabel.text = DBText(g);
    self.gainSlider.accessibilityValue = DBText(g);
    [self.eqStrip reload];
}

- (void)flatTapped {
    YTReverb_FlatEQ();
    [self showBand];
}

- (void)presetChanged:(UISegmentedControl *)sender {
    YTReverb_SelectPreset((int)sender.selectedSegmentIndex);
    [self refreshValues];
}

- (void)resetTapped {
    YTReverb_ResetDefaults();  // pitch, reverb, room to defaults; EQ preset 1 selected as saved
    [self refreshValues];
    if (self.enabledChanged) self.enabledChanged();
}

- (void)closeTapped {
    if (self.closeHandler) self.closeHandler();
}

@end

// ============================================================================
// Manager
// ============================================================================
@interface YTRevHUDManager : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, strong) YTRevOverlayWindow *overlayWindow;
@property (nonatomic, strong) YTRevFloatingButton *floatingButton;
@property (nonatomic, strong) YTRevHUDView *hudView;
@property (nonatomic, assign) BOOL isHUDVisible;
@property (nonatomic, strong) NSTimer *irTimer;
+ (instancetype)sharedManager;
- (void)startOverlay;
@end

@implementation YTRevHUDManager

+ (instancetype)sharedManager {
    static YTRevHUDManager *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[YTRevHUDManager alloc] init];
    });
    return shared;
}

- (UIWindowScene *)findActiveWindowScene {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:UIWindowScene.class])
            return (UIWindowScene *)scene;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    return nil;
}

- (void)startOverlay {
    UIWindowScene *scene = [self findActiveWindowScene];
    if (!scene) return;  // no scene yet: try again on the next activation
    if (!self.overlayWindow) {
        self.overlayWindow = [[YTRevOverlayWindow alloc] initWithWindowScene:scene];
        self.overlayWindow.windowLevel = UIWindowLevelNormal + 1000.0f;  // above the player and sheets
        self.overlayWindow.backgroundColor = [UIColor clearColor];
        self.overlayWindow.rootViewController = [[YTRevOverlayViewController alloc] init];
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
    }
    self.overlayWindow.hidden = NO;

    UIView *container = self.overlayWindow.rootViewController.view;
    if (!container) return;

    if (!self.floatingButton) {
        CGFloat size = 44.0f;
        self.floatingButton = [[YTRevFloatingButton alloc] initWithFrame:CGRectMake(0, 0, size, size)];
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:kButtonCenterKey];
        // Default: right edge, a bit below the middle (clear of the tab bar and the miniplayer)
        CGPoint center = saved ? CGPointFromString(saved)
                               : CGPointMake(container.bounds.size.width - size / 2.0f - 12.0f, container.bounds.size.height * 0.58f);
        self.floatingButton.center = ClampCenter(center, self.floatingButton.bounds.size, container.bounds, UIEdgeInsetsMake(40, 8, 40, 8));
        __weak typeof(self) weakSelf = self;
        self.floatingButton.tapHandler = ^{
            [weakSelf toggleHUD];
        };
    }
    if (self.floatingButton.superview != container) [container addSubview:self.floatingButton];
    [container bringSubviewToFront:self.floatingButton];
}

- (void)toggleHUD {
    if (self.isHUDVisible) [self hideHUD];
    else [self showHUD];
}

- (void)showHUD {
    if (self.isHUDVisible) return;
    if (!self.overlayWindow) [self startOverlay];
    UIView *container = self.overlayWindow.rootViewController.view;
    if (!container) return;

    CGRect b = container.bounds;
    CGFloat hudW = 190.0f, hudH = [YTRevHUDView preferredHeight];
    CGRect frame = CGRectMake(b.size.width - hudW - 10.0f, b.size.height - hudH - 100.0f, hudW, hudH);
    if (!self.hudView) {
        self.hudView = [[YTRevHUDView alloc] initWithFrame:frame];
        __weak typeof(self) weakSelf = self;
        self.hudView.closeHandler = ^{
            [weakSelf hideHUD];
        };
        self.hudView.enabledChanged = ^{
            [weakSelf.floatingButton refreshAppearance];
        };
        self.hudView.importIRHandler = ^{
            [weakSelf presentIRPicker];
        };
    } else {
        // Reset scale transform before assigning frame; otherwise UIKit divides bounds by 0.85 on every reopen/IR import.
        self.hudView.transform = CGAffineTransformIdentity;
        self.hudView.frame = frame;
        [self.hudView refreshValues];
    }
    self.hudView.center = ClampCenter(self.hudView.center, frame.size, b, UIEdgeInsetsMake(35, 6, 25, 6));
    [container addSubview:self.hudView];
    [container bringSubviewToFront:self.hudView];

    self.hudView.alpha = 0.0f;
    self.hudView.transform = CGAffineTransformMakeScale(0.85f, 0.85f);
    self.isHUDVisible = YES;
    [self.hudView refreshIRStatus];
    [self.irTimer invalidate];
    __weak typeof(self) timerSelf = self;
    self.irTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        [timerSelf.hudView refreshIRStatus];
    }];
    [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.85f initialSpringVelocity:0.5f
                        options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.hudView.alpha = 1.0f;
        self.hudView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hideHUD {
    if (!self.isHUDVisible) return;
    self.isHUDVisible = NO;
    [self.irTimer invalidate];
    self.irTimer = nil;
    [UIView animateWithDuration:0.2 animations:^{
        self.hudView.alpha = 0.0f;
        self.hudView.transform = CGAffineTransformMakeScale(0.85f, 0.85f);
    } completion:^(BOOL finished) {
        if (!self.isHUDVisible) [self.hudView removeFromSuperview];  // not if it was reopened meanwhile
    }];
}

- (void)presentIRPicker {
    UIViewController *top = AppTopViewController();
    if (!top) return;
    [self hideHUD];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeAudio, UTTypeData] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [top presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *err = nil;
    BOOL ok = YTReverb_ImportIR(url.path, &err);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!ok) {
        UIViewController *top = AppTopViewController();
        if (top) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"IR import failed"
                                                                           message:(err ?: @"Could not load file.")
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [top presentViewController:alert animated:YES completion:nil];
        }
    }
    [self showHUD];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [self showHUD];
}

@end

__attribute__((constructor)) static void YTReverbUIInit(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [[YTRevHUDManager sharedManager] startOverlay];
    }];
}
