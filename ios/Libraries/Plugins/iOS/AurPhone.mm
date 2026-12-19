// AurPhone.mm — iPhone side of AurFX: pick media, decode sound to WAV, add sound to an export, save to Photos.
// Compiled with ARC (AurFXiOSBuild sets -fobjc-arc). C# side: AurFXPhone.cs
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <Speech/Speech.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>

extern "C" void UnitySendMessage(const char* obj, const char* method, const char* msg);

// ---------------------------------------------------------------- the fingers on the screen, straight from iOS
// Read before anything else (Unity, its lists, a gesture) gets to see or cancel the touch, so a drag lasts until the finger lifts.
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdio.h>
// export log (Documents/AuraFX_export_log.txt): written only while an export runs
extern "C" void AurExpLog(const char* fmt, ...);
extern "C" UIView* UnityGetGLView();
static NSMutableArray<UITouch*>* gFingers; static int gPress = 0, gCut = 0, gSwap = 0;
static void AurSeeTouches(UIWindow* w, UIEvent* e)
{
    UIView* v = UnityGetGLView();
    if (e.type != UIEventTypeTouches || !v || w != v.window) return;
    for (UITouch* t in e.allTouches)
    {
        BOOL mine = [gFingers indexOfObjectIdenticalTo:t] != NSNotFound;
        if (t.phase == UITouchPhaseBegan)
        {
            if (!mine && (t.view == v || [t.view isDescendantOfView:v])) { if (gFingers.count == 0) gPress++; [gFingers addObject:t]; }
        }
        else if (mine && (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled))
        {
            if (t.phase == UITouchPhaseCancelled) gCut++;
            if (gFingers.count > 1 && gFingers[0] == t) gSwap++;   // another finger is now the first one
            [gFingers removeObjectIdenticalTo:t];
        }
    }
}
static void AurTouchSetup()
{
    gFingers = [NSMutableArray new];
    Method m = class_getInstanceMethod([UIWindow class], @selector(sendEvent:));
    __block void (*was)(id, SEL, UIEvent*) = (void (*)(id, SEL, UIEvent*))method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(UIWindow* w, UIEvent* e) { AurSeeTouches(w, e); was(w, @selector(sendEvent:), e); }));
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
        usingBlock:^(NSNotification* n) { [gFingers removeAllObjects]; }];
}
// down?, x, y (0-1 from the top left), press number, how many, 2nd x, 2nd y, touches iOS cut short
extern "C" void AurTouchPoll(float* b)
{
    static float last[2] = { 0, 0 };
    if (!gFingers) AurTouchSetup();
    UIView* v = UnityGetGLView(); CGSize s = v ? v.bounds.size : CGSizeMake(1, 1);
    NSUInteger n = gFingers.count;
    if (n > 0) { CGPoint p = [gFingers[0] locationInView:v]; last[0] = p.x / MAX(1, s.width); last[1] = p.y / MAX(1, s.height); }
    b[0] = n > 0; b[1] = last[0]; b[2] = last[1]; b[3] = gPress; b[4] = n; b[7] = gCut; b[8] = gSwap;
    if (n > 1) { CGPoint p = [gFingers[1] locationInView:v]; b[5] = p.x / MAX(1, s.width); b[6] = p.y / MAX(1, s.height); }
}

static NSString* Str(const char* s) { return s ? [NSString stringWithUTF8String:s] : @""; }

static void Send(NSString* go, NSString* method, NSString* msg)
{
    NSString* m = msg ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{ UnitySendMessage(go.UTF8String, method.UTF8String, m.UTF8String); });
}

static void SendJson(NSString* go, NSString* method, NSDictionary* d)
{
    NSData* j = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    Send(go, method, j ? [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding] : @"{}");
}

// projects hold file:// addresses, sample clips plain paths
static NSURL* FileUrl(NSString* s)
{
    if ([s hasPrefix:@"file://"])
    {
        NSURL* u = [NSURL URLWithString:s];
        return u ?: [NSURL fileURLWithPath:[s substringFromIndex:7]];
    }
    return [NSURL fileURLWithPath:s];
}

static UIViewController* TopController()
{
    UIWindow* win = nil;
    for (UIScene* sc in [UIApplication sharedApplication].connectedScenes)
    {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)sc).windows) if (w.isKeyWindow || !win) win = w;
    }
    UIViewController* vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

// ---------------------------------------------------------------- download card
// One card at the top of the screen that stays up for the whole download (YouTube, links, the speech model,
// iCloud Photos): a title, a detail line, a live bar with percent, MB, speed and time left. The text wraps
// inside the card (it never runs past the background). Touches pass through while it works; a failed
// download stays a few seconds and can be tapped away. Every call is safe from any thread.
@interface AurHudBar : UIView
@property (nonatomic) double frac;   // < 0: still working, size unknown (a sliding segment)
@property (nonatomic, strong) UIView* fill;
@end
@implementation AurHudBar
- (instancetype)initWithFrame:(CGRect)f
{
    if ((self = [super initWithFrame:f]))
    {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        self.layer.cornerRadius = 3; self.clipsToBounds = YES;
        _fill = [UIView new]; _fill.layer.cornerRadius = 3;
        _fill.backgroundColor = [UIColor colorWithRed:0.62 green:0.45 blue:1.0 alpha:1];
        [self addSubview:_fill];
        _frac = -1;
    }
    return self;
}
- (void)setFrac:(double)f
{
    BOOL wasRunning = _frac < 0;
    _frac = f;
    if (f >= 0 && wasRunning) [_fill.layer removeAnimationForKey:@"run"];
    [self setNeedsLayout];
    if (f >= 0 && !wasRunning) [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut animations:^{ [self layoutIfNeeded]; } completion:nil];
}
- (void)layoutSubviews
{
    [super layoutSubviews];
    CGSize s = self.bounds.size;
    if (s.width <= 0) return;
    if (_frac >= 0) { _fill.frame = CGRectMake(0, 0, s.width * MIN(1.0, MAX(0.0, _frac)), s.height); return; }
    _fill.frame = CGRectMake(0, 0, s.width * 0.3, s.height);
    if (![_fill.layer animationForKey:@"run"])
    {
        CABasicAnimation* a = [CABasicAnimation animationWithKeyPath:@"position.x"];
        a.fromValue = @(-s.width * 0.15); a.toValue = @(s.width * 1.15);
        a.duration = 1.15; a.repeatCount = HUGE_VALF;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_fill.layer addAnimation:a forKey:@"run"];
    }
}
@end

static UIView* gHud; static UILabel *gHudTitle, *gHudDetail, *gHudPct; static AurHudBar* gHudBar;
static UIActivityIndicatorView* gHudSpin; static UIImageView* gHudIcon;
static NSString* gHudKey; static double gHudLastT, gHudSpeed; static long long gHudLastPos, gHudShown;
static int gHudGen;   // bumps on every show, so an old hide timer leaves a new download alone

static UIWindow* HudWindow(void)
{
    UIWindow* win = nil;
    for (UIScene* sc in [UIApplication sharedApplication].connectedScenes)
    {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)sc).windows) if (w.isKeyWindow || !win) win = w;
    }
    return win;
}

static void HudBuild(void)   // main thread
{
    UIWindow* win = HudWindow();
    if (!win) return;
    if (gHud && gHud.window == win) { [win bringSubviewToFront:gHud]; return; }
    [gHud removeFromSuperview];
    UIView* card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.shadowColor = UIColor.blackColor.CGColor; card.layer.shadowOpacity = 0.35;
    card.layer.shadowRadius = 18; card.layer.shadowOffset = CGSizeMake(0, 6);
    card.userInteractionEnabled = NO;
    UIVisualEffectView* blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.layer.cornerRadius = 18; blur.layer.cornerCurve = kCACornerCurveContinuous; blur.clipsToBounds = YES;
    blur.layer.borderWidth = 0.5; blur.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.12].CGColor;
    [card addSubview:blur];
    UIView* c = blur.contentView;

    gHudSpin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    gHudSpin.color = UIColor.whiteColor; gHudSpin.translatesAutoresizingMaskIntoConstraints = NO;
    gHudIcon = [UIImageView new]; gHudIcon.translatesAutoresizingMaskIntoConstraints = NO;
    gHudIcon.contentMode = UIViewContentModeScaleAspectFit; gHudIcon.hidden = YES;
    gHudTitle = [UILabel new]; gHudTitle.translatesAutoresizingMaskIntoConstraints = NO;
    gHudTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]; gHudTitle.textColor = UIColor.whiteColor;
    gHudTitle.numberOfLines = 2; gHudTitle.lineBreakMode = NSLineBreakByWordWrapping;
    gHudPct = [UILabel new]; gHudPct.translatesAutoresizingMaskIntoConstraints = NO;
    gHudPct.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold]; gHudPct.textColor = UIColor.whiteColor;
    gHudPct.textAlignment = NSTextAlignmentRight;
    [gHudPct setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [gHudPct setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [gHudTitle setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    gHudDetail = [UILabel new]; gHudDetail.translatesAutoresizingMaskIntoConstraints = NO;
    gHudDetail.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightRegular];
    gHudDetail.textColor = [UIColor colorWithWhite:1 alpha:0.72];
    gHudDetail.numberOfLines = 4; gHudDetail.lineBreakMode = NSLineBreakByWordWrapping;
    gHudBar = [AurHudBar new]; gHudBar.translatesAutoresizingMaskIntoConstraints = NO;
    for (UIView* v in @[gHudSpin, gHudIcon, gHudTitle, gHudPct, gHudDetail, gHudBar]) [c addSubview:v];

    UILayoutGuide* safe = win.safeAreaLayoutGuide;
    NSLayoutConstraint* wide = [card.widthAnchor constraintEqualToAnchor:win.widthAnchor constant:-24];
    wide.priority = UILayoutPriorityDefaultHigh;
    [win addSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [card.centerXAnchor constraintEqualToAnchor:win.centerXAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:440], wide,
        [blur.topAnchor constraintEqualToAnchor:card.topAnchor], [blur.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [blur.leadingAnchor constraintEqualToAnchor:card.leadingAnchor], [blur.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [gHudSpin.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:16],
        [gHudSpin.centerYAnchor constraintEqualToAnchor:gHudTitle.firstBaselineAnchor constant:-5],
        [gHudSpin.widthAnchor constraintEqualToConstant:22], [gHudSpin.heightAnchor constraintEqualToConstant:22],
        [gHudIcon.centerXAnchor constraintEqualToAnchor:gHudSpin.centerXAnchor], [gHudIcon.centerYAnchor constraintEqualToAnchor:gHudSpin.centerYAnchor],
        [gHudIcon.widthAnchor constraintEqualToConstant:22], [gHudIcon.heightAnchor constraintEqualToConstant:22],
        [gHudTitle.topAnchor constraintEqualToAnchor:c.topAnchor constant:14],
        [gHudTitle.leadingAnchor constraintEqualToAnchor:gHudSpin.trailingAnchor constant:12],
        [gHudPct.leadingAnchor constraintGreaterThanOrEqualToAnchor:gHudTitle.trailingAnchor constant:10],
        [gHudPct.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-16],
        [gHudPct.firstBaselineAnchor constraintEqualToAnchor:gHudTitle.firstBaselineAnchor],
        [gHudDetail.topAnchor constraintEqualToAnchor:gHudTitle.bottomAnchor constant:3],
        [gHudDetail.leadingAnchor constraintEqualToAnchor:gHudTitle.leadingAnchor],
        [gHudDetail.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-16],
        [gHudBar.topAnchor constraintEqualToAnchor:gHudDetail.bottomAnchor constant:10],
        [gHudBar.leadingAnchor constraintEqualToAnchor:gHudTitle.leadingAnchor],
        [gHudBar.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-16],
        [gHudBar.heightAnchor constraintEqualToConstant:6],
        [gHudBar.bottomAnchor constraintEqualToAnchor:c.bottomAnchor constant:-15],
    ]];
    card.alpha = 0; card.transform = CGAffineTransformMakeTranslation(0, -24);
    gHud = card;
}

@interface AurHudTap : NSObject
- (void)tapped;
@end
static void HudHideNow(int gen);
@implementation AurHudTap
- (void)tapped { HudHideNow(gHudGen); }
@end
static AurHudTap* gHudTapper;

static void HudShowCard(void)   // main thread
{
    [gHud.layer removeAllAnimations];
    if (gHud.alpha < 1)
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.4
            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
            animations:^{ gHud.alpha = 1; gHud.transform = CGAffineTransformIdentity; } completion:nil];
}

static void HudHideNow(int gen)   // main thread
{
    if (!gHud || gen != gHudGen) return;
    UIView* card = gHud;
    card.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        card.alpha = 0; card.transform = CGAffineTransformMakeTranslation(0, -24);
    } completion:nil];
    gHudKey = nil;
}

static void HudSet(NSString* title, NSString* detail, double frac, NSString* pct, int state)   // main thread; state 0 working, 1 done, 2 failed
{
    HudBuild();
    if (!gHud) return;
    gHudTitle.text = title ?: @"";
    gHudDetail.text = detail ?: @"";
    gHudDetail.hidden = detail.length == 0;
    gHudPct.text = pct ?: @"";
    if (state == 0) { gHudIcon.hidden = YES; gHudSpin.hidden = NO; [gHudSpin startAnimating]; }
    else
    {
        [gHudSpin stopAnimating]; gHudSpin.hidden = YES; gHudIcon.hidden = NO;
        UIImageSymbolConfiguration* cf = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
        gHudIcon.image = [UIImage systemImageNamed:state == 1 ? @"checkmark.circle.fill" : @"exclamationmark.triangle.fill" withConfiguration:cf];
        gHudIcon.tintColor = state == 1 ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
    }
    gHudBar.fill.backgroundColor = state == 2 ? [UIColor systemOrangeColor] : state == 1 ? [UIColor systemGreenColor]
                                             : [UIColor colorWithRed:0.62 green:0.45 blue:1.0 alpha:1];
    gHudBar.frac = frac;
    gHud.userInteractionEnabled = state == 2;   // a failure can be tapped away; while working, touches pass through
    if (state == 2)
    {
        if (!gHudTapper) gHudTapper = [AurHudTap new];
        for (UIGestureRecognizer* g in gHud.gestureRecognizers.copy) [gHud removeGestureRecognizer:g];
        [gHud addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:gHudTapper action:@selector(tapped)]];
    }
    [gHud.superview bringSubviewToFront:gHud];
    HudShowCard();
}

static NSString* HudMB(long long b) { return b >= (1ll << 30) ? [NSString stringWithFormat:@"%.2f GB", b / 1073741824.0] : [NSString stringWithFormat:@"%.1f MB", b / 1048576.0]; }

// still working, no size known: a title and what is happening
static void HudStatus(NSString* title, NSString* detail)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![gHudKey isEqualToString:title]) { gHudKey = title; gHudSpeed = 0; gHudLastT = 0; gHudShown = 0; }
        gHudGen++;
        HudSet(title, detail, -1, @"", 0);
    });
}

// bytes so far of total (total <= 0: unknown); works out the speed and time left
static void HudBytes(NSString* title, long long pos, long long total, NSString* note)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        double now = CACurrentMediaTime();
        if (![gHudKey isEqualToString:title]) { gHudKey = title; gHudSpeed = 0; gHudLastT = 0; gHudShown = 0; }
        long long p = MAX(pos, gHudShown);   // never runs backwards
        if (total > 0) p = MIN(p, total);
        if (gHudLastT <= 0) { gHudLastT = now; gHudLastPos = p; }
        else if (now - gHudLastT >= 0.5)
        {
            double inst = (p - gHudLastPos) / (now - gHudLastT);
            gHudSpeed = gHudSpeed <= 0 ? inst : 0.75 * gHudSpeed + 0.25 * inst;
            gHudLastT = now; gHudLastPos = p;
        }
        gHudShown = p;
        gHudGen++;
        NSMutableString* d = [NSMutableString string];
        [d appendString:total > 0 ? [NSString stringWithFormat:@"%@ of %@", HudMB(p), HudMB(total)] : HudMB(p)];
        if (gHudSpeed > 1024) [d appendFormat:@"  ·  %@/s", HudMB((long long)gHudSpeed)];
        if (total > 0 && gHudSpeed > 1024 && p < total)
        {
            int left = (int)ceil((total - p) / gHudSpeed);
            if (left < 60) [d appendFormat:@"  ·  %d s left", MAX(1, left)];
            else if (left < 3600) [d appendFormat:@"  ·  %d min %02d s left", left / 60, left % 60];
            else [d appendFormat:@"  ·  %d h %02d min left", left / 3600, (left / 60) % 60];
        }
        if (note.length) [d appendFormat:@"\n%@", note];
        double f = total > 0 ? (double)p / total : -1;
        HudSet(title, d, f, total > 0 ? [NSString stringWithFormat:@"%d%%", (int)floor(f * 100)] : @"", 0);
    });
}

// a part of the work with its own percent (0..1)
static void HudFrac(NSString* title, double f, NSString* detail)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![gHudKey isEqualToString:title]) { gHudKey = title; gHudSpeed = 0; gHudLastT = 0; gHudShown = 0; }
        gHudGen++;
        HudSet(title, detail, MIN(1.0, MAX(0.0, f)), [NSString stringWithFormat:@"%d%%", (int)floor(MIN(1.0, MAX(0.0, f)) * 100)], 0);
    });
}

static void HudFinish(NSString* title, NSString* detail, BOOL ok)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        gHudKey = nil;
        int gen = ++gHudGen;
        HudSet(title, detail, ok ? 1.0 : (gHudBar && gHudBar.frac > 0 ? gHudBar.frac : 1.0), @"", ok ? 1 : 2);
        double wait = ok ? 1.6 : 5.0 + MIN(4.0, detail.length / 40.0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ HudHideNow(gen); });
    });
}
static void HudDone(NSString* title, NSString* detail) { HudFinish(title, detail, YES); }
static void HudFail(NSString* title, NSString* detail) { HudFinish(title, detail, NO); }
static void HudHide(void) { dispatch_async(dispatch_get_main_queue(), ^{ HudHideNow(gHudGen); }); }

// ---------------------------------------------------------------- one exact frame of a clip, newest request first
static double gStillBusy = 0; static int gStillSeq = 0, gStillGen = 0;   // export timing readout
@interface AurStill : NSObject
@property (atomic) int done, w, h;
@property (atomic) BOOL closed;
@property (atomic, strong) NSData* px;
@property (atomic) int ident;
- (instancetype)initWithUrl:(NSURL*)u side:(int)side;
- (void)ask:(double)t no:(int)no;
- (void)wake;
@end
@implementation AurStill
{
    AVAssetImageGenerator* gen; dispatch_queue_t q; double want; int wantNo; BOOL busy;
    // sequential reader: an export asks for frame after frame, and the image generator decodes from the
    // file's last full picture for every one of them (seconds per frame on long or 4K clips)
    NSURL* url; int side; double lastAsk; BOOL seqBroken;
    AVURLAsset* sAsset; AVMutableComposition* sComp; AVMutableVideoComposition* sVc; double sStart, sFps; int sw, sh;
    AVAssetReader* sRd; AVAssetReaderVideoCompositionOutput* sOut;
    NSData* curD; double curT; NSData* nextD; double nextT; BOOL sEnd; double gotT;
    NSData* oldD[2]; double oldT[2], oldN[2];
}
- (instancetype)initWithUrl:(NSURL*)u side:(int)side
{
    if ((self = [super init]))
    {
        gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:u options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }]];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(side, side);
        url = u; self->side = side; lastAsk = -100; for (int i = 0; i < 2; i++) oldT[i] = oldN[i] = -1;
        q = dispatch_queue_create("aurfx.still", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}
// back on screen: iOS may have stopped the decoder in the background, so the in-order reader starts over
- (void)wake
{
    dispatch_async(q, ^{
        @synchronized (self)
        {
            if (self->sRd) { [self->sRd cancelReading]; self->sRd = nil; self->sOut = nil; }
            self->curD = self->nextD = nil; self->curT = self->nextT = -1; self->sEnd = NO; self->seqBroken = NO;
        }
    });
}
- (void)ask:(double)t no:(int)no
{
    @synchronized (self)
    {
        want = t; wantNo = no;
        if (busy) return;
        // already decoded (the reader keeps the last few pictures): answer now, so the export
        // doesn't wait a frame for the background queue
        NSData* hit = nil;
        if (!seqBroken)
        {
            for (int i = 0; i < 2 && !hit; i++) if (oldD[i] && t >= oldT[i] - 1e-4 && t < oldN[i] - 1e-4) hit = oldD[i];
            if (!hit && curD && nextD && t >= curT - 1e-4 && t < nextT - 1e-4) hit = curD;
        }
        if (hit) AurExpLog("H %d t=%.4f no=%d\n", self.ident, t, no);
        if (hit) { lastAsk = t; self.px = hit; self.w = sw; self.h = sh; self.done = no; gStillSeq++; return; }
        busy = YES;
    }
    dispatch_async(q, ^{ [self work]; });
}
- (void)work
{
    int last = 0;
    while (true)
    {
        @autoreleasepool
        {
            double t; int no;
            @synchronized (self)
            {
                if (self.closed || wantNo == last) { busy = NO; return; }
                t = want; no = wantNo;
            }
            last = no;
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            // frame after frame (export, playback through a remap): read on through the file
            BOOL onward = t >= lastAsk - 1e-4 && t - lastAsk < 1.5;
            lastAsk = t;
            if (!seqBroken && (onward || [self seqHas:t]))
            {
                int qw = 0, qh = 0; NSData* d = [self seqAt:t w:&qw h:&qh];
                AurExpLog("S %d t=%.4f got=%.4f ok=%d onward=%d\n", self.ident, t, gotT, d != nil, onward);
                if (d) { [self store:d w:qw h:qh no:no]; gStillSeq++; gStillBusy += CFAbsoluteTimeGetCurrent() - t0; continue; }
            }
            CMTime at = CMTimeMakeWithSeconds(t, 60000);
            gen.requestedTimeToleranceBefore = kCMTimeZero; gen.requestedTimeToleranceAfter = kCMTimeZero;
            CMTime act = kCMTimeInvalid;
            CGImageRef img = [gen copyCGImageAtTime:at actualTime:&act error:NULL];
            if (!img)   // past the last frame: take the nearest one
            {
                gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
                img = [gen copyCGImageAtTime:at actualTime:&act error:NULL];
            }
            AurExpLog("G %d t=%.4f got=%.4f ok=%d broken=%d\n", self.ident, t, CMTIME_IS_VALID(act) ? CMTimeGetSeconds(act) : -1.0, img != NULL, seqBroken);
            [self keep:img no:no];
            if (img) CGImageRelease(img);
            gStillGen++; gStillBusy += CFAbsoluteTimeGetCurrent() - t0;
        }
    }
}
- (void)store:(NSData*)d w:(int)w h:(int)h no:(int)no
{
    @synchronized (self) { self.px = d; self.w = w; self.h = h; self.done = no; }
}
- (BOOL)seqOpen
{
    sAsset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    AVAssetTrack* t = [sAsset tracksWithMediaType:AVMediaTypeVideo].firstObject; if (!t) return NO;
    CGRect r = CGRectApplyAffineTransform(CGRectMake(0, 0, t.naturalSize.width, t.naturalSize.height), t.preferredTransform);
    if (r.size.width < 2 || r.size.height < 2) return NO;
    double k = MIN(1.0, side / MAX(r.size.width, r.size.height));
    sw = MAX(2, ((int)lround(r.size.width * k)) & ~1); sh = MAX(2, ((int)lround(r.size.height * k)) & ~1);
    sFps = t.nominalFrameRate > 1 ? t.nominalFrameRate : 30; sStart = CMTimeGetSeconds(t.timeRange.start);
    sComp = [AVMutableComposition composition];
    AVMutableCompositionTrack* ct = [sComp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![ct insertTimeRange:t.timeRange ofTrack:t atTime:kCMTimeZero error:NULL]) return NO;
    AVMutableVideoCompositionLayerInstruction* li = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:ct];
    CGAffineTransform m = CGAffineTransformConcat(t.preferredTransform, CGAffineTransformMakeTranslation(-r.origin.x, -r.origin.y));
    m = CGAffineTransformConcat(m, CGAffineTransformMakeScale(sw / r.size.width, sh / r.size.height));
    [li setTransform:m atTime:kCMTimeZero];
    AVMutableVideoCompositionInstruction* ins = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    ins.timeRange = CMTimeRangeMake(kCMTimeZero, sComp.duration); ins.layerInstructions = @[ li ];
    sVc = [AVMutableVideoComposition videoComposition];
    sVc.renderSize = CGSizeMake(sw, sh); sVc.frameDuration = CMTimeMake(1000, (int32_t)lround(sFps * 1000)); sVc.instructions = @[ ins ];
    sVc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2; sVc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2; sVc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
    return YES;
}
// a reader from a little before t to the end of the clip
- (BOOL)seqStart:(double)t
{
    if (sRd) { [sRd cancelReading]; sRd = nil; sOut = nil; }
    curD = nextD = nil; curT = nextT = -1; sEnd = NO;
    if (!sComp && ![self seqOpen]) { seqBroken = YES; return NO; }
    NSError* why = nil;
    sRd = [AVAssetReader assetReaderWithAsset:sComp error:&why];
    sOut = [AVAssetReaderVideoCompositionOutput assetReaderVideoCompositionOutputWithVideoTracks:[sComp tracksWithMediaType:AVMediaTypeVideo]
        videoSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
    sOut.videoComposition = sVc; sOut.alwaysCopiesSampleData = NO;
    if (!sRd || ![sRd canAddOutput:sOut]) { sRd = nil; seqBroken = YES; return NO; }
    [sRd addOutput:sOut];
    double from = MAX(0.0, t - sStart - 2.0 / sFps);
    CMTime f = CMTimeMakeWithSeconds(from, 600000);
    if (CMTIME_COMPARE_INLINE(f, <, sComp.duration)) sRd.timeRange = CMTimeRangeMake(f, CMTimeSubtract(sComp.duration, f));
    if (![sRd startReading]) { sRd = nil; seqBroken = YES; return NO; }
    return YES;
}
// the next picture from the reader into nextD / nextT; NO at the end of the clip
- (BOOL)seqRead
{
    if (!sRd || sEnd) return NO;
    CMSampleBufferRef sb = [sOut copyNextSampleBuffer];
    if (!sb) { sEnd = YES; if (sRd.status == AVAssetReaderStatusFailed) seqBroken = YES; return NO; }
    double at = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) + sStart;
    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb); NSMutableData* d = nil;
    if (pb && CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess)
    {
        int iw = (int)CVPixelBufferGetWidth(pb), ih = (int)CVPixelBufferGetHeight(pb); size_t row = CVPixelBufferGetBytesPerRow(pb);
        const uint8_t* src = (const uint8_t*)CVPixelBufferGetBaseAddress(pb);
        if (src && iw == sw && ih == sh)
        {
            d = [NSMutableData dataWithLength:(NSUInteger)iw * ih * 4]; uint8_t* dst = (uint8_t*)d.mutableBytes;
            for (int y = 0; y < ih; y++) memcpy(dst + (size_t)(ih - 1 - y) * iw * 4, src + y * row, (size_t)iw * 4);   // bottom row first
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    }
    CFRelease(sb);
    if (!d) { seqBroken = YES; return NO; }
    nextD = d; nextT = at;
    return YES;
}
- (void)seqRemember
{
    if (!curD) return;
    for (int i = 1; i > 0; i--) { oldD[i] = oldD[i - 1]; oldT[i] = oldT[i - 1]; oldN[i] = oldN[i - 1]; }
    oldD[0] = curD; oldT[0] = curT; oldN[0] = nextT >= 0 ? nextT : 1e9;
}
- (BOOL)seqHas:(double)t
{
    for (int i = 0; i < 2; i++) if (oldD[i] && t >= oldT[i] - 1e-4 && t < oldN[i] - 1e-4) return YES;
    return curD && t >= curT - 1e-4 && (nextT < 0 || t < nextT - 1e-4);
}
// the picture on screen at t: the last one that starts at or before t
- (NSData*)seqAt:(double)t w:(int*)ow h:(int*)oh
{
    *ow = sw; *oh = sh;
    for (int i = 0; i < 2; i++) if (oldD[i] && t >= oldT[i] - 1e-4 && t < oldN[i] - 1e-4) { gotT = oldT[i]; return oldD[i]; }
    if (!sRd || (curD && t < curT - 1e-4) || (!curD && nextD && t < nextT - 1e-4) || (curD && t - curT > 1.5))
        if (![self seqStart:t]) return nil;
    while (true)
    {
        if (!nextD && ![self seqRead]) break;            // end of clip: the last picture stays up
        if (nextT > t + 1e-4) break;                     // that one is still to come
        [self seqRemember]; curD = nextD; curT = nextT; nextD = nil; nextT = -1;
        if (self.closed) return nil;
    }
    *ow = sw; *oh = sh;
    gotT = curD ? curT : nextT;
    return curD ?: nextD;   // nothing before t in the file: its first picture
}
// raw BGRA, bottom row first (the way Unity stores pictures), colours untouched
- (void)keep:(CGImageRef)img no:(int)no
{
    NSMutableData* d = nil; int iw = 0, ih = 0;
    if (img)
    {
        iw = (int)CGImageGetWidth(img); ih = (int)CGImageGetHeight(img);
        d = [NSMutableData dataWithLength:(NSUInteger)iw * ih * 4];
        const CGBitmapInfo fmt = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
        CGColorSpaceRef own = CGImageGetColorSpace(img), srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = own && CGColorSpaceGetModel(own) == kCGColorSpaceModelRGB ? CGBitmapContextCreate(d.mutableBytes, iw, ih, 8, iw * 4, own, fmt) : NULL;
        if (!c) c = CGBitmapContextCreate(d.mutableBytes, iw, ih, 8, iw * 4, srgb, fmt);
        if (c)
        {
            CGContextTranslateCTM(c, 0, ih); CGContextScaleCTM(c, 1, -1);
            CGContextDrawImage(c, CGRectMake(0, 0, iw, ih), img);
            CGContextRelease(c);
        }
        else d = nil;
        CGColorSpaceRelease(srgb);
    }
    @synchronized (self)
    {
        if (d) { self.px = d; self.w = iw; self.h = ih; }
        self.done = d ? no : -no;
    }
}
@end
static NSMutableDictionary<NSNumber*, AurStill*>* gStills;

// ---------------------------------------------------------------- every frame around the playhead, small, ready before it is needed
static int gReelCount = 0;
@interface AurReel : NSObject
@property (atomic) BOOL closed;
@property (atomic) int rolling;   // 1 = playing forwards, -1 = backwards, 0 = standing still or being dragged
@property (atomic) int w, h;
- (instancetype)initWithUrl:(NSURL*)u fps:(double)fps side:(int)side;
- (void)want:(int)frame of:(int)frames;
- (int)find:(int)frame within:(int)n;
- (NSData*)frame:(int)f;
- (NSString*)info;
@end
@implementation AurReel
{
    NSURL* url; double fps; int side, center, total, dir, fails;
    BOOL busy, opened, broken;
    dispatch_queue_t q;
    NSMutableDictionary<NSNumber*, NSData*>* have; NSMutableIndexSet* none;   // none = frames the file doesn't have
    AVMutableComposition* comp; AVMutableVideoComposition* vc;
    AVURLAsset* src; AVAssetTrack* track; int turn; BOOL plain; int got, filled, fillFails; BOOL filling; double dryAt; AVAssetImageGenerator* gen; NSString* trouble;   // plain = the simple reader, for files the first one can't manage
}
- (instancetype)initWithUrl:(NSURL*)u fps:(double)f side:(int)sd
{
    if ((self = [super init]))
    {
        url = u; fps = f > 1 ? f : 30; side = sd; dir = 1; have = [NSMutableDictionary new]; none = [NSMutableIndexSet new];
        q = dispatch_queue_create("aurfx.reel", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}
- (void)want:(int)frame of:(int)frames
{
    @synchronized (self)
    {
        if (frame != center) dir = frame > center ? 1 : -1;
        center = frame; total = frames;
        // the reader brings nothing: fetch the frames ahead with the same tool that shows a paused clip
        BOOL lean = got == 0 && filled > 0, need = lean ? [self ahead:16] >= 0 : [self missing:center];
        if (!need) dryAt = 0; else if (dryAt == 0) dryAt = CFAbsoluteTimeGetCurrent();
        if (need && !filling && fillFails < 3 && self.w > 0 && (lean || CFAbsoluteTimeGetCurrent() - dryAt > 0.5))
        {
            filling = YES; dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [self fill]; });
        }
        if (busy || broken) return;
        busy = YES;
    }
    dispatch_async(q, ^{ [self work]; });
}
- (int)find:(int)frame within:(int)n
{
    @synchronized (self)
    {
        for (int d = 0; d <= n; d++)
        {
            if (have[@(frame - d)]) return frame - d;
            if (have[@(frame + d)]) return frame + d;
        }
    }
    return -1;
}
- (NSData*)frame:(int)f { @synchronized (self) { return have[@(f)]; } }
- (NSString*)info { @synchronized (self) { return [NSString stringWithFormat:@"got %d filled %d have %d none %d busy %d broken %d plain %d fails %d rolling %d center %d err %@", got, filled, (int)have.count, (int)none.count, busy, broken, plain, fails, self.rolling, center, trouble ?: @"-"]; } }
- (BOOL)missing:(int)f { return !have[@(f)] && !(f >= 0 && [none containsIndex:f]); }
- (int)ahead:(int)n   // the first frame that's missing from the playhead on, -1 = none
{
    int way = self.rolling < 0 ? -1 : 1;
    for (int d = 0; d < n; d++) { int f = center + way * d; if (f < 0 || f >= total) break; if ([self missing:f]) return f; }
    return -1;
}
- (void)fill
{
    if (!gen)
    {
        gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }]];
        gen.appliesPreferredTrackTransform = YES; gen.maximumSize = CGSizeMake(side, side);
        gen.requestedTimeToleranceBefore = kCMTimeZero; gen.requestedTimeToleranceAfter = kCMTimeZero;
    }
    while (true)
    {
        @autoreleasepool
        {
            NSMutableArray<NSValue*>* times = [NSMutableArray new];
            @synchronized (self)
            {
                int f = self.closed || fillFails >= 3 || (got > 0 && ![self missing:center]) ? -1 : [self ahead:MIN(40, [self room] / 2)];
                if (f < 0) { filling = NO; return; }
                if (self.rolling < 0) f = MAX(0, f - 9);
                for (int i = f; i < f + 10 && i < total; i++) if ([self missing:i]) [times addObject:[NSValue valueWithCMTime:CMTimeMakeWithSeconds((i + 0.3) / fps, 600000)]];
            }
            dispatch_semaphore_t sem = dispatch_semaphore_create(0); __block int left = (int)times.count, good = 0; __block BOOL cut = NO;
            AVAssetImageGenerator* g = gen;
            [g generateCGImagesAsynchronouslyForTimes:times completionHandler:^(CMTime asked, CGImageRef img, CMTime at, AVAssetImageGeneratorResult r, NSError* e)
            {
                int f = (int)lround(CMTimeGetSeconds(asked) * self->fps - 0.3); BOOL end, gone;
                NSData* d = r == AVAssetImageGeneratorSucceeded && img ? [self drawn:img] : nil;
                if (d) [self put:d as:f];
                @synchronized (self)
                {
                    if (d) { self->got--; self->filled++; good++; }
                    else if (r == AVAssetImageGeneratorFailed) [self->none addIndex:f];
                    gone = !cut && r != AVAssetImageGeneratorCancelled && (self.closed || abs(f - self->center) > 60);
                    if (gone) cut = YES;
                    end = --left == 0;
                }
                if (end) dispatch_semaphore_signal(sem); else if (gone) [g cancelAllCGImageGeneration];
            }];
            BOOL late = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))) != 0;
            if (late) [g cancelAllCGImageGeneration];
            @synchronized (self) { if (good > 0) fillFails = 0; else if (late || !cut) fillFails++; }
        }
    }
}
- (NSData*)drawn:(CGImageRef)img   // raw BGRA, bottom row first, colours untouched
{
    int ow = self.w, oh = self.h; NSMutableData* d = [NSMutableData dataWithLength:(NSUInteger)ow * oh * 4];
    const CGBitmapInfo fmt = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
    CGColorSpaceRef own = CGImageGetColorSpace(img), srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = own && CGColorSpaceGetModel(own) == kCGColorSpaceModelRGB ? CGBitmapContextCreate(d.mutableBytes, ow, oh, 8, ow * 4, own, fmt) : NULL;
    if (!c) c = CGBitmapContextCreate(d.mutableBytes, ow, oh, 8, ow * 4, srgb, fmt);
    CGColorSpaceRelease(srgb);
    if (!c) return nil;
    CGContextTranslateCTM(c, 0, oh); CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, CGRectMake(0, 0, ow, oh), img); CGContextRelease(c);
    return d;
}
- (int)room
{
    long one = (long)self.w * self.h * 4; int open = MAX(1, gReelCount);
    return (int)MAX(24, MIN(240, 140L * 1024 * 1024 / MAX(1L, one) / open));
}
- (void)work
{
    if (!opened) { opened = YES; if (![self open]) { @synchronized (self) { broken = YES; busy = NO; } return; } }
    while (true)
    {
        @autoreleasepool
        {
            int a, b;
            @synchronized (self)
            {
                if (self.closed || broken || ![self nextFrom:&a to:&b]) { busy = NO; return; }
            }
            [self decode:a to:b];
        }
    }
}
// the missing stretch closest to the playhead
- (BOOL)nextFrom:(int*)pa to:(int*)pb
{
    int n = [self room] - 1, lead = n * 6 / 10, lag = n - lead;
    int lo = MAX(0, center - (dir > 0 ? lag : lead)), hi = MIN(total - 1, center + (dir > 0 ? lead : lag));
    for (int d = 0; d <= n; d++)
        for (int side2 = 0; side2 < 2; side2++)
        {
            int m = center + (side2 == 0 ? dir : -dir) * d;
            if ((self.rolling > 0 && m < center) || (self.rolling < 0 && m > center)) continue;   // already passed
            if (m < lo || m > hi || ![self missing:m]) continue;
            int a = m, b = m;
            if (m >= center) { while (b < hi && b - a < 23 && [self missing:b + 1]) b++; }
            else { while (a > lo && b - a < (self.rolling < 0 ? 40 : 15) && [self missing:a - 1]) a--; }
            *pa = a; *pb = b; return YES;
        }
    return NO;
}
- (BOOL)open
{
    AVURLAsset* asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    AVAssetTrack* t = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject; if (!t) return NO;
    CGRect r = CGRectApplyAffineTransform(CGRectMake(0, 0, t.naturalSize.width, t.naturalSize.height), t.preferredTransform);
    if (r.size.width < 2 || r.size.height < 2) return NO;
    src = asset; track = t;
    turn = (((int)lround(atan2(t.preferredTransform.b, t.preferredTransform.a) * 180.0 / M_PI) % 360) + 360) % 360;
    double k = MIN(1.0, side / MAX(r.size.width, r.size.height));
    int rw = MAX(2, ((int)lround(r.size.width * k)) & ~1), rh = MAX(2, ((int)lround(r.size.height * k)) & ~1);
    // start a third of a frame in, so a rounding error never picks the frame before
    CMTime off = CMTimeMakeWithSeconds(0.3 / fps, 600000), dur = CMTimeSubtract(t.timeRange.duration, off);
    comp = [AVMutableComposition composition];
    AVMutableCompositionTrack* ct = [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![ct insertTimeRange:CMTimeRangeMake(CMTimeAdd(t.timeRange.start, off), dur) ofTrack:t atTime:kCMTimeZero error:NULL]) return NO;
    AVMutableVideoCompositionLayerInstruction* li = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:ct];
    CGAffineTransform m = CGAffineTransformConcat(t.preferredTransform, CGAffineTransformMakeTranslation(-r.origin.x, -r.origin.y));
    m = CGAffineTransformConcat(m, CGAffineTransformMakeScale(rw / r.size.width, rh / r.size.height));
    [li setTransform:m atTime:kCMTimeZero];
    AVMutableVideoCompositionInstruction* ins = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    ins.timeRange = CMTimeRangeMake(kCMTimeZero, comp.duration); ins.layerInstructions = @[ li ];
    vc = [AVMutableVideoComposition videoComposition];
    vc.renderSize = CGSizeMake(rw, rh); vc.frameDuration = CMTimeMake(1000, (int32_t)lround(fps * 1000)); vc.instructions = @[ ins ];
    vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2; vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2; vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
    self.w = rw; self.h = rh;
    return YES;
}
- (void)decode:(int)a to:(int)b
{
    // playing: one reader runs on through the file, a little ahead of the playhead. Starting a new one for every
    // stretch costs a jump back to the file's last full picture each time, and playback outruns that.
    BOOL roll = NO;
    @synchronized (self) { if (self.rolling > 0 && a >= center) { roll = YES; b = MAX(b, total - 1); } }
    if (plain) { [self simple:a to:b roll:roll]; return; }
    NSError* why = nil;
    AVAssetReader* rd = [AVAssetReader assetReaderWithAsset:comp error:&why];
    AVAssetReaderVideoCompositionOutput* out = [AVAssetReaderVideoCompositionOutput assetReaderVideoCompositionOutputWithVideoTracks:[comp tracksWithMediaType:AVMediaTypeVideo]
        videoSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
    out.videoComposition = vc; out.alwaysCopiesSampleData = NO;
    BOOL ok = rd && [rd canAddOutput:out], gone = NO;
    NSMutableIndexSet* made = [NSMutableIndexSet new];
    if (ok)
    {
        [rd addOutput:out];
        CMTime from = CMTimeMake((int64_t)a * 1000, vc.frameDuration.timescale), len = CMTimeMake((int64_t)(b - a + 1) * 1000, vc.frameDuration.timescale), left = CMTimeSubtract(comp.duration, from);
        if (CMTIME_COMPARE_INLINE(left, >, kCMTimeZero)) len = CMTimeMinimum(len, left);   // never past the end
        rd.timeRange = CMTimeRangeMake(from, len);
        ok = [rd startReading];
    }
    while (ok)
    {
        @autoreleasepool
        {
            CMSampleBufferRef sb = [out copyNextSampleBuffer]; if (!sb) break;
            int f = (int)lround(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * fps);
            CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            if (pb && f >= 0) { [self keep:pb as:f]; [made addIndex:f]; }
            CFRelease(sb);
            if (roll)
            {
                while (true)
                {
                    BOOL full;
                    @synchronized (self)
                    {
                        int lead = ([self room] - 1) * 6 / 10;
                        gone = [self passed:a at:f made:made];
                        full = f > center + lead - 2;
                    }
                    if (gone || !full) break;
                    [NSThread sleepForTimeInterval:0.004];
                }
            }
            else
            @synchronized (self) { gone = self.closed || ((center < a - 3 || center > b + 3) && center < total && [self missing:center]); }
        }
        if (gone) { [rd cancelReading]; break; }
    }
    if (gone) return;
    BOOL done = ok && rd.status == AVAssetReaderStatusCompleted;
    @synchronized (self)
    {
        if (done) { fails = 0; for (int i = a; i <= b; i++) if (![made containsIndex:i]) [none addIndex:i]; }
        else { fails++; trouble = [NSString stringWithFormat:@"status %d made %d %@ %@", rd ? (int)rd.status : -1, (int)made.count, why, rd.error]; if (fails >= 2) { plain = YES; fails = 0; } }
    }
    if (!done) [NSThread sleepForTimeInterval:0.2];
}
// playing: should the running reader give up, because the playhead has gone somewhere else?
- (BOOL)passed:(int)a at:(int)f made:(NSIndexSet*)made
{
    return self.closed || self.rolling <= 0 || (center < a - 3 && [self missing:center]) || (center >= 0 && [made containsIndex:center] && [self missing:center]) || (center > f + 120 && center < total && [self missing:center]);
}
// straight from the file, turned and shrunk by hand: fewer things that can go wrong
- (void)simple:(int)a to:(int)b roll:(BOOL)roll
{
    NSError* why = nil;
    AVAssetReader* rd = [AVAssetReader assetReaderWithAsset:src error:&why];
    AVAssetReaderTrackOutput* out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
    out.alwaysCopiesSampleData = NO;
    BOOL ok = rd && [rd canAddOutput:out], gone = NO; NSData* last = nil; int lastF = a;
    NSMutableIndexSet* made = [NSMutableIndexSet new];
    if (ok)
    {
        [rd addOutput:out];
        rd.timeRange = CMTimeRangeMake(CMTimeAdd(track.timeRange.start, CMTimeMakeWithSeconds(MAX(0.0, (a - 1) / fps), 600000)), CMTimeMakeWithSeconds((b - a + 3) / fps, 600000));
        ok = [rd startReading];
    }
    while (ok)
    {
        @autoreleasepool
        {
            CMSampleBufferRef sb = [out copyNextSampleBuffer]; if (!sb) break;
            CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            double at = CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sb), track.timeRange.start));
            NSData* d = pb ? [self turned:pb] : nil; CFRelease(sb);
            if (!d) continue;
            int f = (int)ceil(at * fps - 0.3 - 1e-6);
            if (last) for (int g = lastF; g < f && g <= b; g++) { [self put:last as:g]; [made addIndex:g]; }   // the last picture stays up until this one
            last = d; lastF = MAX(a, f);
            if (f >= a && f <= b) { [self put:d as:f]; [made addIndex:f]; }
            while (true)
            {
                BOOL full = NO;
                @synchronized (self)
                {
                    if (roll) { gone = [self passed:a at:lastF made:made]; full = lastF > center + ([self room] - 1) * 6 / 10 - 2; }
                    else gone = self.closed || ((center < a - 3 || center > b + 3) && center < total && [self missing:center]);
                }
                if (gone || !full) break;
                [NSThread sleepForTimeInterval:0.004];
            }
        }
        if (gone) { [rd cancelReading]; break; }
    }
    if (gone) return;
    BOOL done = ok && rd.status == AVAssetReaderStatusCompleted;
    @synchronized (self)
    {
        if (done) { fails = 0; for (int i = a; i <= b; i++) if (![made containsIndex:i]) [none addIndex:i]; }
        else { fails++; trouble = [NSString stringWithFormat:@"simple status %d made %d %@ %@", rd ? (int)rd.status : -1, (int)made.count, why, rd.error]; if (fails >= 4) broken = YES; }
    }
    if (!done) [NSThread sleepForTimeInterval:0.2];
}
- (NSData*)turned:(CVImageBufferRef)pb
{
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;
    int iw = (int)CVPixelBufferGetWidth(pb), ih = (int)CVPixelBufferGetHeight(pb), ow = self.w, oh = self.h; size_t row = CVPixelBufferGetBytesPerRow(pb);
    const uint8_t* from = (const uint8_t*)CVPixelBufferGetBaseAddress(pb); NSMutableData* d = nil;
    if (from && iw > 0 && ih > 0)
    {
        d = [NSMutableData dataWithLength:(NSUInteger)ow * oh * 4]; uint32_t* dst = (uint32_t*)d.mutableBytes;
        for (int y = 0; y < oh; y++)
        {
            uint32_t* line = dst + (size_t)(oh - 1 - y) * ow;   // bottom row first
            for (int x = 0; x < ow; x++)
            {
                int sx, sy;
                if (turn == 90) { sx = (int)((int64_t)y * iw / oh); sy = ih - 1 - (int)((int64_t)x * ih / ow); }
                else if (turn == 270) { sx = iw - 1 - (int)((int64_t)y * iw / oh); sy = (int)((int64_t)x * ih / ow); }
                else if (turn == 180) { sx = iw - 1 - (int)((int64_t)x * iw / ow); sy = ih - 1 - (int)((int64_t)y * ih / oh); }
                else { sx = (int)((int64_t)x * iw / ow); sy = (int)((int64_t)y * ih / oh); }
                line[x] = ((const uint32_t*)(from + (size_t)sy * row))[sx];
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return d;
}
- (void)keep:(CVImageBufferRef)pb as:(int)f
{
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    int iw = (int)CVPixelBufferGetWidth(pb), ih = (int)CVPixelBufferGetHeight(pb); size_t row = CVPixelBufferGetBytesPerRow(pb);
    const uint8_t* src = (const uint8_t*)CVPixelBufferGetBaseAddress(pb);
    NSMutableData* d = nil;
    if (src && iw == self.w && ih == self.h)
    {
        d = [NSMutableData dataWithLength:(NSUInteger)iw * ih * 4]; uint8_t* dst = (uint8_t*)d.mutableBytes;
        for (int y = 0; y < ih; y++) memcpy(dst + (size_t)(ih - 1 - y) * iw * 4, src + y * row, (size_t)iw * 4);
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (!d) { @synchronized (self) { trouble = [NSString stringWithFormat:@"odd picture %dx%d", iw, ih]; plain = YES; } return; }
    [self put:d as:f];
}
- (void)put:(NSData*)d as:(int)f
{
    @synchronized (self)
    {
        have[@(f)] = d; got++;
        int room = [self room], lead = (room - 1) * 6 / 10, lag = room - 1 - lead;
        int lo = center - (dir > 0 ? lag : lead), hi = center + (dir > 0 ? lead : lag);
        while ((int)have.count > room)   // forget frames outside the window first, then the farthest
        {
            NSNumber* far = nil; int fd = -1;
            for (NSNumber* k in have) { int v = k.intValue, dd = abs(v - center) + (v < lo || v > hi ? 1000000 : 0); if (dd > fd) { fd = dd; far = k; } }
            if (!far) break;
            [have removeObjectForKey:far];
        }
    }
}
@end
static NSMutableDictionary<NSNumber*, AurReel*>* gReels;

// ---------------------------------------------------------------- picking
@interface AurPicker : NSObject <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString* go;
@property (nonatomic, copy) NSString* dir;
@end

@implementation AurPicker

- (NSURL*)slot:(NSString*)ext
{
    NSString* key = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [NSURL fileURLWithPath:[self.dir stringByAppendingPathComponent:[key stringByAppendingPathExtension:ext.length ? ext.lowercaseString : @"dat"]]];
}

- (void)fail:(NSString*)why { Send(self.go, @"OnPhonePick", why); }

// photos are redrawn upright as JPEG (iPhone photos are HEIC with a rotation tag, which Unity can't read)
- (void)take:(NSURL*)src name:(NSString*)name image:(BOOL)image
{
    NSString* ext = src.pathExtension.lowercaseString;
    NSURL* dst = nil;
    NSError* err = nil;
    if (image && ![ext isEqualToString:@"png"])
    {
        UIImage* im = [UIImage imageWithContentsOfFile:src.path];
        if (!im) { [self fail:@"Couldn't read that photo"]; return; }
        CGSize sz = CGSizeMake(im.size.width * im.scale, im.size.height * im.scale);
        CGFloat big = MAX(sz.width, sz.height);
        if (big > 4096) sz = CGSizeMake(round(sz.width * 4096 / big), round(sz.height * 4096 / big));
        UIGraphicsImageRendererFormat* f = [UIGraphicsImageRendererFormat preferredFormat];
        f.scale = 1; f.opaque = YES; f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer* r = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:f];
        NSData* jpg = [r JPEGDataWithCompressionQuality:0.95 actions:^(UIGraphicsImageRendererContext* c) { [im drawInRect:CGRectMake(0, 0, sz.width, sz.height)]; }];
        dst = [self slot:@"jpg"]; ext = @"jpg";
        if (![jpg writeToURL:dst options:NSDataWritingAtomic error:&err]) dst = nil;
    }
    else
    {
        dst = [self slot:ext];
        if (![[NSFileManager defaultManager] copyItemAtURL:src toURL:dst error:&err]) dst = nil;
    }
    if (!dst) { [self fail:[@"Couldn't copy that file: " stringByAppendingString:err.localizedDescription ?: @"unknown"]]; return; }

    UTType* t = [UTType typeWithFilenameExtension:ext];
    NSString* kind = image ? @"image/" : [t conformsToType:UTTypeMovie] ? @"video/" : [t conformsToType:UTTypeAudio] ? @"audio/" : @"";
    NSString* base = name.length ? name.stringByDeletingPathExtension : @"Clip";
    SendJson(self.go, @"OnWebFilePicked", @{ @"url": [@"file://" stringByAppendingString:dst.path], @"name": [base stringByAppendingPathExtension:ext] ?: base, @"type": kind, @"size": @0 });
}

- (void)picker:(PHPickerViewController*)picker didFinishPicking:(NSArray<PHPickerResult*>*)results
{
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    NSItemProvider* p = results.firstObject.itemProvider;
    BOOL movie = [p hasItemConformingToTypeIdentifier:UTTypeMovie.identifier];
    NSString* name = p.suggestedName;
    // the progress card only shows when it takes a moment (an iCloud download, a long video)
    __block BOOL fin = NO, shown = NO, ok = NO;
    NSProgress* pr = [p loadFileRepresentationForTypeIdentifier:(movie ? UTTypeMovie : UTTypeImage).identifier completionHandler:^(NSURL* url, NSError* e)
    {
        // the file is only there until this block returns
        if (!url) { fin = YES; [self fail:[@"Couldn't get it from Photos: " stringByAppendingString:e.localizedDescription ?: @"unknown"]]; return; }
        @autoreleasepool { [self take:url name:name image:!movie]; }
        ok = YES; fin = YES;
    }];
    __block int ticks = 0;
    __block dispatch_source_t tm = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(tm, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), 250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(tm, ^{
        if (fin)
        {
            dispatch_source_cancel(tm); tm = nil;
            if (shown) { if (ok) HudDone(movie ? @"Video ready" : @"Photo ready", @"Adding it to your project…"); else HudHide(); }
            return;
        }
        if (++ticks < 3) return;
        shown = YES;
        double f = pr ? pr.fractionCompleted : -1;
        if (f > 0 && f < 1) HudFrac(@"Getting it from Photos", f, @"Downloading from iCloud…");
        else HudStatus(@"Getting it from Photos", movie ? @"Copying the video into AuraFX…" : @"Copying the photo into AuraFX…");
    });
    dispatch_resume(tm);
}

- (void)documentPicker:(UIDocumentPickerViewController*)c didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls
{
    NSURL* u = urls.firstObject; if (!u) return;
    BOOL img = [[UTType typeWithFilenameExtension:u.pathExtension] conformsToType:UTTypeImage];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { [self take:u name:u.lastPathComponent image:img]; } });
}
@end

static AurPicker* gPicker;   // the system pickers don't keep their delegate alive

// ---------------------------------------------------------------- sound → WAV
static NSString* WriteWav(NSURL* src, NSURL* dst)   // nil when it worked, else what went wrong
{
    AVURLAsset* a = [AVURLAsset URLAssetWithURL:src options:nil];
    AVAssetTrack* tr = [a tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!tr) return @"no audio track";
    NSError* err = nil;
    AVAssetReader* rd = [AVAssetReader assetReaderWithAsset:a error:&err];
    if (!rd) return err.localizedDescription ?: @"can't read it";
    const uint32_t rate = 44100; const uint16_t ch = 2;
    AVAssetReaderTrackOutput* o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tr outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @(ch),
        AVLinearPCMBitDepthKey: @16, AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO }];
    if (![rd canAddOutput:o]) return @"can't decode it";
    [rd addOutput:o];
    if (![rd startReading]) return rd.error.localizedDescription ?: @"can't decode it";

    [[NSFileManager defaultManager] createDirectoryAtURL:dst.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    FILE* f = fopen(dst.path.UTF8String, "wb");
    if (!f) return @"no space";
    unsigned char head[44] = { 0 };
    fwrite(head, 1, 44, f);
    uint32_t total = 0; bool ok = true;
    while (ok)
    {
        @autoreleasepool
        {
            CMSampleBufferRef sb = [o copyNextSampleBuffer];
            if (!sb) break;
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
            size_t n = bb ? CMBlockBufferGetDataLength(bb) : 0;
            if (n)
            {
                NSMutableData* d = [NSMutableData dataWithLength:n];
                CMBlockBufferCopyDataBytes(bb, 0, n, d.mutableBytes);
                if (fwrite(d.bytes, 1, n, f) != n) ok = false;
                total += (uint32_t)n;
            }
            CFRelease(sb);
        }
    }
    uint32_t riff = 36 + total, sixteen = 16, bps = rate * ch * 2; uint16_t pcm = 1, align = ch * 2, bits = 16;
    memcpy(head, "RIFF", 4); memcpy(head + 4, &riff, 4); memcpy(head + 8, "WAVEfmt ", 8); memcpy(head + 16, &sixteen, 4);
    memcpy(head + 20, &pcm, 2); memcpy(head + 22, &ch, 2); memcpy(head + 24, &rate, 4); memcpy(head + 28, &bps, 4);
    memcpy(head + 32, &align, 2); memcpy(head + 34, &bits, 2); memcpy(head + 36, "data", 4); memcpy(head + 40, &total, 4);
    fseek(f, 0, SEEK_SET); fwrite(head, 1, 44, f); fclose(f);
    if (ok && total > 0 && rd.status == AVAssetReaderStatusCompleted) return nil;
    [[NSFileManager defaultManager] removeItemAtURL:dst error:nil];
    return !ok ? @"no space" : rd.error.localizedDescription ?: @"it has no sound";
}

// ---------------------------------------------------------------- what is said (Auto Captions)
static bool NoWords(NSError* e) { return e && [e.domain isEqualToString:@"kAFAssistantErrorDomain"] && (e.code == 1110 || e.code == 203); }

// one stretch of sound: its words with times (seconds inside the stretch)
static NSArray* HearPart(SFSpeechRecognizer* rec, AVAudioPCMBuffer* buf, BOOL device, NSError* __strong * out)
{
    SFSpeechAudioBufferRecognitionRequest* rq = [SFSpeechAudioBufferRecognitionRequest new];
    rq.shouldReportPartialResults = YES; rq.taskHint = SFSpeechRecognitionTaskHintDictation; rq.requiresOnDeviceRecognition = device;
    if (@available(iOS 16.0, *)) rq.addsPunctuation = YES;
    NSMutableArray* got = [NSMutableArray array]; dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block double upto = -1; __block BOOL fin = NO; __block NSError* why = nil; __block NSString* draft = @"";
    SFSpeechRecognitionTask* task = [rec recognitionTaskWithRequest:rq resultHandler:^(SFSpeechRecognitionResult* r, NSError* err)
    {
        @synchronized (got)
        {
            if (fin) return;
            if (r)
            {
                // the phone starts a fresh text after every pause: keep each finished piece as it comes
                BOOL settled = r.isFinal;
                if (@available(iOS 14.5, *)) { if (r.speechRecognitionMetadata) settled = YES; }
                NSArray<SFTranscriptionSegment*>* segs = r.bestTranscription.segments;
                if (r.bestTranscription.formattedString.length > draft.length) draft = r.bestTranscription.formattedString;
                if (settled && segs.count && (segs.count == 1 || segs.lastObject.timestamp > 0))
                {
                    double top = upto;
                    for (SFTranscriptionSegment* s in segs)
                    {
                        if (s.timestamp <= upto + 0.001 || s.substring.length == 0) continue;
                        [got addObject:@{ @"t": @(s.timestamp), @"d": @(s.duration), @"w": s.substring }];
                        top = MAX(top, (double)s.timestamp);
                    }
                    upto = top;
                }
            }
            if (err || r.isFinal) { fin = YES; why = err; dispatch_semaphore_signal(sem); }
        }
    }];
    [rq appendAudioPCMBuffer:buf]; [rq endAudio];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)))) [task cancel];
    @synchronized (got)
    {
        fin = YES;
        if (got.count == 0 && draft.length)   // words but no times: spread them out
        {
            NSArray* ws = [draft componentsSeparatedByString:@" "]; double len = buf.frameLength / buf.format.sampleRate / MAX((NSUInteger)1, ws.count);
            for (NSUInteger i = 0; i < ws.count; i++) [got addObject:@{ @"t": @(i * len), @"d": @(len), @"w": ws[i] }];
        }
        *out = got.count || NoWords(why) ? nil : why;
        return [got copy];
    }
}

// ---------------------------------------------------------------- Whisper (Auto Captions)
// whisper.cpp (MIT) with the multilingual "small" model, on the phone: far better words than Apple's
// recognizer on edits and music, and a time for every word (DTW alignment heads). Built by the workflow
// into Libraries/whisper/libwhisper_all.a; the model is Data/Raw/AuraFX/whisper-small.bin.
#include "whisper/whisper.h"
#include <vector>
#include <string>
#include <algorithm>
static struct whisper_context* g_wctx = nullptr;
static bool g_wTried = false;
// The model isn't in the app (it would make the app ~190 MB bigger): it downloads once, the first time
// Auto Captions runs, into Application Support, in pieces that resume if the connection drops.
static NSString* const kWhisperModelUrl = @"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin";
static NSString* WhisperModelPath(void)
{
    NSString* bundled = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Data/Raw/AuraFX/whisper-small.bin"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:bundled]) return bundled;
    NSString* dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"AuraFX"];
    return [dir stringByAppendingPathComponent:@"whisper-small.bin"];
}
// Gets the model if it isn't on the phone yet. say() gets progress messages. nil = ready, else why not.
static volatile bool g_wDownloading = false;
extern "C" bool AurWhisperDownloading(void) { return g_wDownloading; }
struct AurWDFlag { AurWDFlag() { g_wDownloading = true; } ~AurWDFlag() { g_wDownloading = false; } };
static NSString* WhisperEnsureModel(void (^say)(NSString*))
{
    NSFileManager* fm = [NSFileManager defaultManager];
    NSString* path = WhisperModelPath();
    if ([fm fileExistsAtPath:path]) return nil;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSString* part = [path stringByAppendingString:@".part"];
    if (![fm fileExistsAtPath:part]) [fm createFileAtPath:part contents:nil attributes:nil];
    NSFileHandle* h = [NSFileHandle fileHandleForWritingAtPath:part];
    if (!h) return @"can't save the speech model";
    AurWDFlag busy;
    unsigned long long pos = [h seekToEndOfFile];
    long long total = -1;
    const unsigned long long chunk = 8ull << 20;
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 60;
    NSURLSession* ses = [NSURLSession sessionWithConfiguration:cfg];
    NSURL* url = [NSURL URLWithString:kWhisperModelUrl];
    CFAbsoluteTime lastSay = 0;
    int fails = 0;
    NSString* const hudT = @"Downloading the speech model";
    NSString* const hudN = @"For Auto Captions - only needed once";
    (void)say;
    HudBytes(hudT, (long long)pos, -1, pos > 0 ? @"Continuing where it stopped - only needed once" : hudN);
    while (total < 0 || (long long)pos < total)
    {
        NSMutableURLRequest* rq = [NSMutableURLRequest requestWithURL:url];
        [rq setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", pos, pos + chunk - 1] forHTTPHeaderField:@"Range"];
        __block NSData* got = nil; __block NSHTTPURLResponse* resp = nil; __block NSError* err = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        NSURLSessionDataTask* tk = [ses dataTaskWithRequest:rq completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) { got = d; resp = (NSHTTPURLResponse*)r; err = e; dispatch_semaphore_signal(sem); }];
        [tk resume];
        while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) != 0)
            HudBytes(hudT, (long long)pos + tk.countOfBytesReceived, total, hudN);
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? resp.statusCode : 0;
        if (code == 416 && total < 0) break;   // the .part already holds the whole file
        if (err || !(code == 206 || code == 200) || got.length == 0)
        {
            if (++fails > 12) { [h closeFile]; [ses invalidateAndCancel]; HudHide(); return [NSString stringWithFormat:@"the speech model download kept failing (%@)", err.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)code]]; }
            HudBytes(hudT, (long long)pos, total, [NSString stringWithFormat:@"Connection dropped, trying again (%d)…", fails]);
            [NSThread sleepForTimeInterval:MIN(20.0, 1.5 * fails)];
            continue;
        }
        fails = 0;
        if (code == 200) { [h truncateFileAtOffset:0]; pos = 0; }   // server ignored the range: it sent the whole file
        [h writeData:got];
        pos += got.length;
        if (code == 200) { total = (long long)pos; break; }
        NSString* cr = resp.allHeaderFields[@"Content-Range"];
        NSRange sl = [cr rangeOfString:@"/" options:NSBackwardsSearch];
        if (total < 0 && sl.location != NSNotFound) total = [[cr substringFromIndex:sl.location + 1] longLongValue];
        if (total <= 0 && got.length < chunk) { total = (long long)pos; break; }
        (void)lastSay;
        HudBytes(hudT, (long long)pos, total, hudN);
    }
    [h closeFile];
    [ses finishTasksAndInvalidate];
    // a real ggml model starts with the magic 0x67676d6c
    NSFileHandle* r = [NSFileHandle fileHandleForReadingAtPath:part];
    NSData* head = [r readDataOfLength:4]; [r closeFile];
    uint32_t magic = 0; if (head.length == 4) memcpy(&magic, head.bytes, 4);
    unsigned long long sz = [[fm attributesOfItemAtPath:part error:nil] fileSize];
    if (magic != 0x67676d6c || sz < (50ull << 20))
    {
        [fm removeItemAtPath:part error:nil];
        HudHide();
        return @"the speech model download was damaged; try Auto Captions again";
    }
    [fm removeItemAtPath:path error:nil];
    if (![fm moveItemAtPath:part toPath:path error:nil]) return @"can't save the speech model";
    NSURL* u = [NSURL fileURLWithPath:path];
    [u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    HudDone(@"Speech model ready", @"Auto Captions is making your captions now");
    return nil;
}
static struct whisper_context* WhisperCtx(void)
{
    if (g_wTried) return g_wctx;
    NSString* p = WhisperModelPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) { NSLog(@"[AurFX] whisper: no model at %@", p); return nullptr; }
    g_wTried = true;
    struct whisper_context_params cp = whisper_context_default_params();
    cp.use_gpu = true;
    cp.flash_attn = false;                       // DTW word times need it off
    cp.dtw_token_timestamps = true;
    cp.dtw_aheads_preset = WHISPER_AHEADS_SMALL;
    g_wctx = whisper_init_from_file_with_params(p.fileSystemRepresentation, cp);
    if (!g_wctx)
    {
        cp.use_gpu = false;                      // Metal refused: CPU still works
        g_wctx = whisper_init_from_file_with_params(p.fileSystemRepresentation, cp);
    }
    NSLog(@"[AurFX] whisper: model %@", g_wctx ? @"loaded" : @"failed to load");
    return g_wctx;
}
struct AurWhisperProg { void (^prog)(int); };
static void WhisperProgress(struct whisper_context*, struct whisper_state*, int p, void* u)
{
    AurWhisperProg* w = (AurWhisperProg*)u; if (w && w->prog) w->prog(MAX(0, MIN(99, p)));
}
static bool WhisperPunct(const std::string& s)
{
    if (s.empty()) return false;
    for (unsigned char ch : s) if (!(ch == '.' || ch == ',' || ch == '!' || ch == '?' || ch == ':' || ch == ';' || ch == '"' || ch == ')' || ch == '-' || ch == ' ')) return false;
    return true;   // only punctuation: it belongs to the word before
}
// words of the sound in [start, start+dur] of the wav at tmp (times in seconds of the file); nil when it worked
static NSString* HearWhisper(NSURL* tmp, double start, double dur, NSString* lang, NSMutableArray* words, void (^prog)(int))
{
    struct whisper_context* ctx = WhisperCtx();
    if (!ctx) return @"whisper unavailable";
    NSError* e = nil; AVAudioFile* f = [[AVAudioFile alloc] initForReading:tmp commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&e];
    if (!f) return e.localizedDescription ?: @"can't read the sound";
    const double sr = f.processingFormat.sampleRate; const int chs = (int)f.processingFormat.channelCount;
    int64_t a = (int64_t)(MAX(0.0, start) * sr), b = MIN((int64_t)f.length, (int64_t)((MAX(0.0, start) + dur) * sr));
    if (b - a < (int64_t)(sr * 0.3)) return nil;
    // mono at 16 kHz (a 3-tap smoothing then linear resampling; plenty for speech)
    std::vector<float> mono; mono.reserve((size_t)(b - a));
    f.framePosition = a;
    while ((int64_t)mono.size() < b - a)
    {
        @autoreleasepool
        {
            AVAudioFrameCount want = (AVAudioFrameCount)MIN((int64_t)(sr * 10), b - a - (int64_t)mono.size());
            AVAudioPCMBuffer* buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:f.processingFormat frameCapacity:want];
            if (!buf || ![f readIntoBuffer:buf frameCount:want error:nil] || buf.frameLength == 0) break;
            for (AVAudioFrameCount i = 0; i < buf.frameLength; i++) { float v = 0; for (int c = 0; c < chs; c++) v += buf.floatChannelData[c][i]; mono.push_back(v / chs); }
        }
    }
    if (mono.size() < 1000) return nil;
    std::vector<float> pcm; double step = sr / 16000.0; size_t n16 = (size_t)(mono.size() / step);
    pcm.resize(n16); float peak = 1e-6f;
    for (size_t i = 0; i < n16; i++)
    {
        double x = i * step; size_t k = (size_t)x; double fr = x - k;
        auto at = [&](size_t j) { j = std::min(j, mono.size() - 1); float s = mono[j]; if (j > 0) s += mono[j - 1]; else s += mono[j]; if (j + 1 < mono.size()) s += mono[j + 1]; else s += mono[j]; return s / 3.0f; };
        float v = (float)((1 - fr) * at(k) + fr * at(k + 1)); pcm[i] = v; peak = std::max(peak, fabsf(v));
    }
    if (peak > 1.0f) for (auto& v : pcm) v /= peak;   // clipped edit audio: bring it back to full scale
    struct whisper_full_params wp = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH);
    wp.beam_search.beam_size = 3;
    std::string lc = lang.length >= 2 ? [[lang substringToIndex:2] lowercaseString].UTF8String : "auto";
    if (whisper_lang_id(lc.c_str()) < 0) lc = "auto";
    wp.language = lc.c_str();
    wp.translate = false;
    wp.n_threads = (int)MAX(2, MIN(4, (int)NSProcessInfo.processInfo.activeProcessorCount - 2));
    wp.print_progress = false; wp.print_realtime = false; wp.print_timestamps = false; wp.print_special = false;
    wp.token_timestamps = true;
    wp.suppress_blank = true; wp.suppress_nst = true;
    wp.no_speech_thold = 0.6f;
    AurWhisperProg pr = { prog };
    wp.progress_callback = WhisperProgress; wp.progress_callback_user_data = &pr;
    double t0 = CFAbsoluteTimeGetCurrent();
    if (whisper_full(ctx, wp, pcm.data(), (int)pcm.size()) != 0) return @"whisper failed";
    const double base = a / sr;
    const whisper_token eot = whisper_token_eot(ctx);
    struct W { std::string w; double t; double e; };
    std::vector<W> out;
    int ns = whisper_full_n_segments(ctx);
    for (int s = 0; s < ns; s++)
    {
        // skip what is most likely not speech (music hallucinations): high no-speech, or very unsure words
        int nt = whisper_full_n_tokens(ctx, s); double lp = 0; int cnt = 0;
        for (int j = 0; j < nt; j++) { whisper_token_data td = whisper_full_get_token_data(ctx, s, j); if (td.id >= eot) continue; lp += td.plog; cnt++; }
        if (cnt == 0) continue;
        if (whisper_full_get_segment_no_speech_prob(ctx, s) > 0.6f && lp / cnt < -1.0) continue;
        if (lp / cnt < -1.6) continue;
        double segEnd = whisper_full_get_segment_t1(ctx, s) / 100.0;
        for (int j = 0; j < nt; j++)
        {
            whisper_token_data td = whisper_full_get_token_data(ctx, s, j);
            if (td.id >= eot) continue;
            const char* tx = whisper_full_get_token_text(ctx, s, j); if (!tx || !*tx) continue;
            std::string t = tx;
            double tt = td.t_dtw >= 0 ? td.t_dtw / 100.0 : td.t0 / 100.0;
            bool startsWord = t[0] == ' ' || out.empty();
            std::string core = t; while (!core.empty() && core[0] == ' ') core.erase(0, 1);
            if (core.empty()) continue;
            if (!startsWord || (WhisperPunct(core) && !out.empty())) { out.back().w += core; out.back().e = std::max(out.back().e, td.t1 / 100.0); continue; }
            out.push_back({ core, tt, std::min(segEnd, td.t1 / 100.0) });
        }
    }
    for (size_t i = 0; i < out.size(); i++)
    {
        double t = out[i].t, nx = i + 1 < out.size() ? out[i + 1].t : out[i].e + 0.4;
        double d = std::max(0.08, std::min(nx - t, 1.2));
        if (out[i].w.empty()) continue;
        NSString* w = [NSString stringWithUTF8String:out[i].w.c_str()]; if (!w) continue;
        [words addObject:@{ @"t": @(base + t), @"d": @(d), @"w": w }];
    }
    NSLog(@"[AurFX] whisper: %lu words in %.1f s for %.1f s of sound (%s)", (unsigned long)words.count, CFAbsoluteTimeGetCurrent() - t0, pcm.size() / 16000.0, lc.c_str());
    prog(100);
    return nil;
}

static NSString* HearAll(NSURL* src, NSURL* tmp, double start, double dur, NSString* lang, NSMutableArray* words, void (^prog)(int))
{
    // Whisper first; Apple's recognizer only if Whisper isn't there or fails
    if (WhisperCtx())
    {
        [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
        NSString* bad = WriteWav(src, tmp); if (bad) return bad;
        NSMutableArray* got = [NSMutableArray array];
        NSString* werr = HearWhisper(tmp, start, dur, lang, got, prog);
        if (werr == nil) { [words addObjectsFromArray:got]; [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil]; return @""; }
        NSLog(@"[AurFX] whisper: %@ - using Apple's recognizer", werr);
    }
    __block SFSpeechRecognizerAuthorizationStatus st = SFSpeechRecognizerAuthorizationStatusNotDetermined;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus s) { st = s; dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (st != SFSpeechRecognizerAuthorizationStatusAuthorized) return @"AuraFX isn't allowed to use speech recognition. Turn it on in Settings, AuraFX";
    SFSpeechRecognizer* rec = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:lang]];
    if (!rec) return @"this iPhone doesn't know that language";
    rec.queue = [NSOperationQueue new];

    [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
    NSString* bad = WriteWav(src, tmp); if (bad) return bad;
    NSError* e = nil; AVAudioFile* f = [[AVAudioFile alloc] initForReading:tmp commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&e];
    if (!f) return e.localizedDescription ?: @"can't read the sound";
    const double sr = f.processingFormat.sampleRate; const int chs = (int)f.processingFormat.channelCount;
    AVAudioFormat* mono = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sr channels:1];
    int64_t at = (int64_t)(MAX(0.0, start) * sr), first = at, end = MIN((int64_t)f.length, (int64_t)((MAX(0.0, start) + dur) * sr));
    BOOL device = rec.supportsOnDeviceRecognition; NSError* why = nil;
    while (at < end - (int64_t)(sr * 0.2))
    {
        @autoreleasepool
        {
            AVAudioFrameCount want = (AVAudioFrameCount)MIN((int64_t)(sr * 24), end - at);
            AVAudioPCMBuffer* b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:f.processingFormat frameCapacity:want];
            f.framePosition = at; if (!b || ![f readIntoBuffer:b frameCount:want error:nil] || b.frameLength == 0) break;
            AVAudioFrameCount n = b.frameLength, cut = n;
            AVAudioPCMBuffer* m = [[AVAudioPCMBuffer alloc] initWithPCMFormat:mono frameCapacity:n]; float* o = m.floatChannelData[0];
            for (AVAudioFrameCount i = 0; i < n; i++) { float v = 0; for (int c = 0; c < chs; c++) v += b.floatChannelData[c][i]; o[i] = v / chs; }
            if (at + n < end)   // cut where it is quietest, so no word is split
            {
                AVAudioFrameCount w = (AVAudioFrameCount)(sr * 0.2); double least = 1e30;
                for (AVAudioFrameCount p = (AVAudioFrameCount)(sr * 13); p + w < n; p += w / 4) { double q = 0; for (AVAudioFrameCount i = p; i < p + w; i += 4) q += o[i] * o[i]; if (q < least) { least = q; cut = p + w / 2; } }
            }
            m.frameLength = cut;
            NSError* err = nil; NSArray* got = HearPart(rec, m, device, &err);
            if (err && got.count == 0 && rec.supportsOnDeviceRecognition)
            {
                device = !device; err = nil;   // the phone's own model isn't ready: ask Apple's (or the other way round)
                got = HearPart(rec, m, device, &err);
            }
            if (err) why = err;
            for (NSDictionary* g in got) [words addObject:@{ @"t": @([g[@"t"] doubleValue] + at / sr), @"d": g[@"d"], @"w": g[@"w"] }];
            at += cut; prog((int)(100.0 * (at - first) / MAX((int64_t)1, end - first)));
        }
        if (why && words.count == 0 && at - first > (int64_t)(sr * 60)) break;   // a minute of nothing but errors
    }
    [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
    return words.count == 0 && why ? (why.localizedDescription ?: @"speech recognition failed") : @"";
}

// ---------------------------------------------------------------- sound into the finished video
static volatile int gMux = 0;   // 1 working · 2 done · 3 nothing to add · -1 failed

static bool Export(AVAssetExportSession* s, NSURL* to, AVFileType type)
{
    if (!s) return false;
    [[NSFileManager defaultManager] removeItemAtURL:to error:nil];
    s.outputURL = to; s.outputFileType = type;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [s exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (s.status != AVAssetExportSessionStatusCompleted) NSLog(@"[AurFX] sound: %@", s.error);
    return s.status == AVAssetExportSessionStatusCompleted;
}

static CMTime Sec(double s) { return CMTimeMakeWithSeconds(s, 44100); }

static int Mux(NSURL* video, NSDictionary* mix, NSURL* out)
{
    double total = [mix[@"dur"] doubleValue];
    AVMutableComposition* snd = [AVMutableComposition composition];
    NSMutableArray* params = [NSMutableArray array];
    for (NSDictionary* m in mix[@"src"])
    {
        double start = [m[@"start"] doubleValue], off = [m[@"offset"] doubleValue], dur = [m[@"dur"] doubleValue];
        double vol = [m[@"vol"] doubleValue], rate = [m[@"rate"] doubleValue];
        double fin = [m[@"fin"] doubleValue], fout = [m[@"fout"] doubleValue], s0 = start, e0 = start + dur;
        if (rate <= 0.01) rate = 1;
        if (start < 0) { off -= start * rate; dur += start; start = 0; }
        if (off < 0) off = 0;
        dur = MIN(dur, total - start);
        if (dur <= 0.01) continue;
        AVURLAsset* a = [AVURLAsset URLAssetWithURL:FileUrl(m[@"url"]) options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetTrack* tr = [a tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!tr) continue;
        double take = MIN(dur * rate, CMTimeGetSeconds(tr.timeRange.duration) - off);
        if (take <= 0.01) continue;
        AVMutableCompositionTrack* t = [snd addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        NSError* err = nil;
        CMTimeRange part = CMTimeRangeMake(CMTimeAdd(tr.timeRange.start, Sec(off)), Sec(take));
        if (![t insertTimeRange:part ofTrack:tr atTime:Sec(start) error:&err]) { NSLog(@"[AurFX] sound: %@", err); [snd removeTrack:t]; continue; }
        if (fabs(rate - 1) > 0.001) [t scaleTimeRange:CMTimeRangeMake(Sec(start), Sec(take)) toDuration:Sec(take / rate)];
        AVMutableAudioMixInputParameters* p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:t];
        [p setVolume:(float)vol atTime:kCMTimeZero];
        if (fin > 0.001 || fout > 0.001)
        {
            double (^G)(double) = ^double(double x) { double k = 1; if (fin > 0.001) k = MIN(k, MAX(0, (x - s0) / fin)); if (fout > 0.001) k = MIN(k, MAX(0, (e0 - x) / fout)); return vol * k; };
            [p setVolume:(float)G(MAX(0, s0)) atTime:kCMTimeZero];
            if (fin > 0.001) { double a = MAX(0, s0), b = s0 + fin; if (b > a) [p setVolumeRampFromStartVolume:(float)G(a) toEndVolume:(float)G(b) timeRange:CMTimeRangeMake(Sec(a), Sec(b - a))]; }
            if (fout > 0.001) { double a = MAX(MAX(0, e0 - fout), s0 + fin), b = e0; if (b > a) [p setVolumeRampFromStartVolume:(float)G(a) toEndVolume:(float)G(b) timeRange:CMTimeRangeMake(Sec(a), Sec(b - a))]; }
        }
        p.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmVarispeed;   // sped-up sound goes higher, like After Effects
        [params addObject:p];
    }
    if (params.count == 0) return 3;

    NSURL* m4a = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"aurfx_sound.m4a"]];
    AVMutableAudioMix* am = [AVMutableAudioMix audioMix]; am.inputParameters = params;
    AVAssetExportSession* s1 = [AVAssetExportSession exportSessionWithAsset:snd presetName:AVAssetExportPresetAppleM4A];
    s1.audioMix = am;
    if (!Export(s1, m4a, AVFileTypeAppleM4A)) return -1;

    AVURLAsset* va = [AVURLAsset URLAssetWithURL:video options:nil];
    AVURLAsset* sa = [AVURLAsset URLAssetWithURL:m4a options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    AVAssetTrack* vt = [va tracksWithMediaType:AVMediaTypeVideo].firstObject;
    AVAssetTrack* st = [sa tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!vt || !st) return -1;
    AVMutableComposition* all = [AVMutableComposition composition];
    AVMutableCompositionTrack* cv = [all addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableCompositionTrack* cs = [all addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![cv insertTimeRange:vt.timeRange ofTrack:vt atTime:kCMTimeZero error:nil]) return -1;
    CMTime len = CMTimeMinimum(vt.timeRange.duration, st.timeRange.duration);
    if (![cs insertTimeRange:CMTimeRangeMake(st.timeRange.start, len) ofTrack:st atTime:kCMTimeZero error:nil]) return -1;
    bool ok = Export([AVAssetExportSession exportSessionWithAsset:all presetName:AVAssetExportPresetPassthrough], out, AVFileTypeMPEG4);
    [[NSFileManager defaultManager] removeItemAtURL:m4a error:nil];
    return ok ? 2 : -1;
}

extern "C"
{
    // an editor is a media app: its sound plays even with the phone on silent (Unity's own setting doesn't)
    void AurPhoneSound()
    {
        AVAudioSession* s = [AVAudioSession sharedInstance]; NSError* e = nil;
        if (![s.category isEqualToString:AVAudioSessionCategoryPlayback]) [s setCategory:AVAudioSessionCategoryPlayback error:&e];
        if (!e) [s setActive:YES error:&e];
        if (e) NSLog(@"AurFX sound: %@", e.localizedDescription);
    }

    // one small tap of the phone's vibration
    void AurTick()
    {
        static UIImpactFeedbackGenerator* g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [g impactOccurred]; [g prepare];
    }

    // the phone's share sheet for one file: AirDrop, Messages, Save to Files...
    void AurPhoneShare(const char* go, const char* path)
    {
        NSURL* u = [NSURL fileURLWithPath:Str(path)];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController* top = TopController(); if (!top) return;
            UIActivityViewController* vc = [[UIActivityViewController alloc] initWithActivityItems:@[ u ] applicationActivities:nil];
            vc.popoverPresentationController.sourceView = top.view;   // an iPad needs to know where it points
            vc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
            vc.popoverPresentationController.permittedArrowDirections = (UIPopoverArrowDirection)0;
            [top presentViewController:vc animated:YES completion:nil];
        });
    }

    // photos: 1 = the Photos picker, 0 = Files
    void AurPhonePick(const char* go, const char* dir, int photos)
    {
        NSString* g = Str(go); NSString* d = Str(dir);
        dispatch_async(dispatch_get_main_queue(), ^{
            gPicker = [AurPicker new]; gPicker.go = g; gPicker.dir = d;
            UIViewController* top = TopController();
            if (!top) { [gPicker fail:@"Couldn't open the picker"]; return; }
            if (photos)
            {
                PHPickerConfiguration* c = [[PHPickerConfiguration alloc] init];
                c.selectionLimit = 1;
                c.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[[PHPickerFilter videosFilter], [PHPickerFilter imagesFilter]]];
                c.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCompatible;   // HDR clips arrive as normal video
                PHPickerViewController* vc = [[PHPickerViewController alloc] initWithConfiguration:c];
                vc.delegate = gPicker;
                [top presentViewController:vc animated:YES completion:nil];
            }
            else
            {
                UIDocumentPickerViewController* vc = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
                vc.delegate = gPicker;
                [top presentViewController:vc animated:YES completion:nil];
            }
        });
    }

    void AurPhoneWav(const char* go, const char* url, const char* dst, const char* tag)
    {
        NSString* g = Str(go); NSURL* u = FileUrl(Str(url)); NSURL* d = [NSURL fileURLWithPath:Str(dst)]; NSString* t = Str(tag);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString* err = WriteWav(u, d);
            SendJson(g, @"OnAudioProcessed", @{ @"tag": t, @"url": err ? @"" : [@"file://" stringByAppendingString:d.path], @"error": err ?: @"" });
        });
    }

    void AurPhoneSpeech(const char* go, const char* url, const char* tmp, double start, double dur, const char* lang, const char* tag)
    {
        NSString* g = Str(go); NSURL* u = FileUrl(Str(url)); NSURL* w = [NSURL fileURLWithPath:Str(tmp)]; NSString* la = Str(lang); NSString* t = Str(tag);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray* words = [NSMutableArray array];
            NSString* why = WhisperEnsureModel(^(NSString* m) { Send(g, @"OnPhonePick", m); });
            if (why) HudFail(@"Speech model didn't download", [why stringByAppendingString:@". Using Apple's speech recognition this time."]);
            NSString* err = HearAll(u, w, start, dur, la, words, ^(int p) { Send(g, @"OnSpeechProg", [NSString stringWithFormat:@"%d", p]); });
            SendJson(g, @"OnSpeech", @{ @"tag": t, @"error": err ?: @"", @"words": words });
        });
    }

    void AurPhoneMux(const char* video, const char* mixJson, const char* dst)
    {
        NSURL* v = [NSURL fileURLWithPath:Str(video)]; NSURL* o = [NSURL fileURLWithPath:Str(dst)];
        NSDictionary* mix = [NSJSONSerialization JSONObjectWithData:[Str(mixJson) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        gMux = 1;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { gMux = [mix isKindOfClass:[NSDictionary class]] ? Mux(v, mix, o) : -1; } });
    }
    int AurPhoneMuxState() { return gMux; }

    // ---- the frame under the playhead (VideoLayerSource.Scrub)
    void AurStillAsk(int ident, const char* url, double t, int longSide, int no)
    {
        if (!gStills)
        {
            gStills = [NSMutableDictionary new];
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* n) { for (AurStill* s in gStills.allValues) [s wake]; }];
        }
        AurStill* s = gStills[@(ident)];
        if (!s) { s = [[AurStill alloc] initWithUrl:FileUrl(Str(url)) side:longSide]; s.ident = ident; gStills[@(ident)] = s;
                  AurExpLog("O %d side=%d %s\n", ident, longSide, [[FileUrl(Str(url)) lastPathComponent] UTF8String]); }
        [s ask:t no:no];
    }
    double AurStillStat(int k) { return k == 0 ? gStillBusy : k == 1 ? gStillSeq : gStillGen; }
    void AurStillStatReset() { gStillBusy = 0; gStillSeq = gStillGen = 0; }
    int AurStillDone(int ident) { AurStill* s = gStills[@(ident)]; if (!s) return 0; @synchronized (s) { return s.done; } }
    int AurStillSize(int ident) { AurStill* s = gStills[@(ident)]; if (!s) return 0; @synchronized (s) { return (s.w << 16) | s.h; } }
    int AurStillCopy(int ident, unsigned char* dst, int len)
    {
        AurStill* s = gStills[@(ident)]; if (!s) return 0;
        @synchronized (s)
        {
            if (s.done <= 0 || !s.px || (int)s.px.length != len) return 0;
            memcpy(dst, s.px.bytes, len); return s.done;
        }
    }
    void AurReelWant(int ident, const char* url, int frame, int frames, double fps, int longSide)
    {
        if (!gReels) gReels = [NSMutableDictionary new];
        AurReel* r = gReels[@(ident)];
        if (!r) { r = [[AurReel alloc] initWithUrl:FileUrl(Str(url)) fps:fps side:longSide]; gReels[@(ident)] = r; gReelCount = (int)gReels.count; }
        [r want:frame of:frames];
    }
    int AurReelSize(int ident) { AurReel* r = gReels[@(ident)]; return r ? (r.w << 16) | r.h : 0; }
    int AurReelFind(int ident, int frame, int within) { AurReel* r = gReels[@(ident)]; return r ? [r find:frame within:within] : -1; }
    int AurReelCopy(int ident, int frame, unsigned char* dst, int len)
    {
        NSData* d = [gReels[@(ident)] frame:frame]; if (!d || (int)d.length != len) return 0;
        memcpy(dst, d.bytes, len); return 1;
    }
    char* AurReelInfo(int ident) { NSString* s = [gReels[@(ident)] info] ?: @"none"; return strdup(s.UTF8String); }
    void AurReelPlay(int ident, int way) { AurReel* r = gReels[@(ident)]; if (r) r.rolling = way; }
    void AurReelClose(int ident) { AurReel* r = gReels[@(ident)]; if (r) { r.closed = YES; [gReels removeObjectForKey:@(ident)]; gReelCount = (int)gReels.count; } }
    void AurStillClose(int ident) { AurStill* s = gStills[@(ident)]; if (s) { s.closed = YES; [gStills removeObjectForKey:@(ident)]; } }

    // adding only: the app never reads the photo library
    void AurPhoneSave(const char* go, const char* video)
    {
        NSString* g = Str(go); NSURL* u = [NSURL fileURLWithPath:Str(video)];
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus st)
        {
            if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) { Send(g, @"OnPhoneSaved", @"denied"); return; }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:u]; }
                completionHandler:^(BOOL ok, NSError* e) { Send(g, @"OnPhoneSaved", ok ? @"ok" : (e.localizedDescription ?: @"unknown error")); }];
        }];
    }
}

// ---------------------------------------------------------------- AurTwixLog / AurTwixMark
// Twixtor export diagnostics, into the export log
extern "C" void AurTwixLog(int mode, long long a, long long b, long long shown, float blend, long long id0, long long id1, int v0, int v1)
{
    AurExpLog("T mode=%d a=%lld b=%lld shown=%lld blend=%.3f slots=%lld,%lld use=%d,%d\n", mode, a, b, shown, blend, id0, id1, v0, v1);
}
extern "C" void AurTwixMark(int frame, int pass) { AurExpLog("M frame=%d pass=%d\n", frame, pass); }

// ---------------------------------------------------------------- export paused notification
// iOS suspends the app (and its GPU work) in the background, so an export can't keep going there.
// When the app is left during an export, post a notification that brings the person back; the
// export continues where it stopped. The notification is cleared when the app comes back.
static int gExpOn = 0; static float gExpProg = 0.0f; static BOOL gExpAsked = NO, gExpObs = NO;
static NSString* const kAurExpNote = @"aurfx.export.paused";
static void AurExpObserve()
{
    if (gExpObs) return;
    gExpObs = YES;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification* n) {
        if (!gExpOn) return;
        __block UIBackgroundTaskIdentifier bg = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
            [[UIApplication sharedApplication] endBackgroundTask:bg]; bg = UIBackgroundTaskInvalid; }];
        UNMutableNotificationContent* c = [UNMutableNotificationContent new];
        c.title = @"Export paused";
        int pct = (int)lroundf(fmaxf(0.0f, fminf(1.0f, gExpProg)) * 100.0f);
        c.body = pct > 0 && pct < 100
            ? [NSString stringWithFormat:@"Your export is paused at %d%%. Open AuraFX to keep going.", pct]
            : @"Open AuraFX to finish your export.";
        c.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest* r = [UNNotificationRequest requestWithIdentifier:kAurExpNote content:c
            trigger:[UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1 repeats:NO]];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:r withCompletionHandler:^(NSError* e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (bg != UIBackgroundTaskInvalid) { [[UIApplication sharedApplication] endBackgroundTask:bg]; bg = UIBackgroundTaskInvalid; } });
        }];
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification* n) {
        UNUserNotificationCenter* nc = [UNUserNotificationCenter currentNotificationCenter];
        [nc removePendingNotificationRequestsWithIdentifiers:@[ kAurExpNote ]];
        [nc removeDeliveredNotificationsWithIdentifiers:@[ kAurExpNote ]];
    }];
}
// called every frame: on = exporting, prog = 0..1
// The export log: Files > On My iPhone > AuraFX > AuraFX_export_log.txt, started fresh by each export,
// at most ~8 MB. It lists, per exported frame, which source frame each video asked for and got.
static FILE* gExpLogF = NULL; static long gExpLogN = 0;
static void AurExpLogOpen()
{
    NSString* dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    @synchronized ([NSFileManager class])   // the same lock as AurExpLog: a video thread may be writing
    {
        if (gExpLogF) { fclose(gExpLogF); gExpLogF = NULL; }
        gExpLogF = fopen([[dir stringByAppendingPathComponent:@"AuraFX_export_log.txt"] fileSystemRepresentation], "w");
        gExpLogN = 0;
        if (gExpLogF) fprintf(gExpLogF, "AuraFX export log, %s\n", [[NSDate date].description UTF8String]);
    }
}
extern "C" void AurExpLog(const char* fmt, ...)
{
    if (!gExpOn || !gExpLogF || gExpLogN > 120000) return;
    @synchronized ([NSFileManager class])
    {
        va_list ap; va_start(ap, fmt); vfprintf(gExpLogF, fmt, ap); va_end(ap);
        if (++gExpLogN % 50 == 0) fflush(gExpLogF);
    }
}
extern "C" void AurExportState(int on, float prog)
{
    if (on && !gExpOn)
    {
        AurExpObserve();
        if (!gExpAsked)
        {
            gExpAsked = YES;
            [[UNUserNotificationCenter currentNotificationCenter] requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                completionHandler:^(BOOL granted, NSError* e) {}];
        }
    }
    if (on && !gExpOn) AurExpLogOpen();
    if (!on && gExpOn && gExpLogF) fflush(gExpLogF);
    gExpOn = on; gExpProg = prog;
}

// ---------------------------------------------------------------- scene detection (AuraFX)
// Finds hard cuts in a video between two source times, on a background queue. Each frame is sampled on a
// 48x27 grid; a cut is a frame whose color histogram and pixel change both jump well above the recent
// level. AurScenesPoll returns -1 while running, then the number of cut times (source seconds).
static volatile int g_scState = 0;          // 0 idle, 1 running, 2 done
static volatile float g_scProgress = 0.0f;
static NSMutableArray<NSNumber*>* g_scCuts = nil;
extern "C" float AurScenesProgress(void) { return g_scProgress; }
extern "C" void AurScenesStart(const char* urlC, double from, double to)
{
    if (g_scState == 1 || !urlC) return;
    NSString* s = [NSString stringWithUTF8String:urlC];
    g_scState = 1; g_scProgress = 0; g_scCuts = [NSMutableArray array];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray<NSNumber*>* cuts = [NSMutableArray array];
            AVURLAsset* asset = [AVURLAsset URLAssetWithURL:FileUrl(s) options:nil];
            AVAssetTrack* tr = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
            NSError* why = nil;
            AVAssetReader* rd = tr ? [AVAssetReader assetReaderWithAsset:asset error:&why] : nil;
            AVAssetReaderTrackOutput* out = tr ? [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tr
                outputSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }] : nil;
            double dur = CMTimeGetSeconds(asset.duration);
            double a = MAX(0.0, from), b = (to > a && to < dur) ? to : dur;
            if (rd && out && [rd canAddOutput:out]) {
                out.alwaysCopiesSampleData = NO;
                [rd addOutput:out];
                rd.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(a, 600000), CMTimeMakeWithSeconds(b - a, 600000));
                if ([rd startReading]) {
                    const int GW = 48, GH = 27, N = GW * GH;
                    uint8_t prev[N * 3], cur[N * 3]; float hPrev[48], hCur[48];
                    bool have = false; double lastCut = a; float recent = 0.05f;
                    double lastT = a; float lastScore = 0;
                    CMSampleBufferRef sb;
                    while ((sb = [out copyNextSampleBuffer])) {
                        double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb));
                        CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
                        if (pb && CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                            const uint8_t* base = (const uint8_t*)CVPixelBufferGetBaseAddress(pb);
                            size_t bpr = CVPixelBufferGetBytesPerRow(pb), w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
                            memset(hCur, 0, sizeof(hCur));
                            for (int y = 0; y < GH; y++) for (int x = 0; x < GW; x++) {
                                const uint8_t* p = base + (size_t)((y + 0.5) * h / GH) * bpr + (size_t)((x + 0.5) * w / GW) * 4;
                                int k = (y * GW + x) * 3;
                                cur[k] = p[2]; cur[k + 1] = p[1]; cur[k + 2] = p[0];
                                hCur[p[2] >> 4] += 1; hCur[16 + (p[1] >> 4)] += 1; hCur[32 + (p[0] >> 4)] += 1;
                            }
                            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                            if (have) {
                                float hd = 0, pd = 0;
                                for (int i = 0; i < 48; i++) hd += fabsf(hCur[i] - hPrev[i]);
                                hd /= (float)(N * 3 * 2);            // 0..1
                                for (int i = 0; i < N * 3; i++) pd += abs((int)cur[i] - (int)prev[i]);
                                pd /= (float)(N * 3 * 255);          // 0..1
                                float score = 0.6f * hd + 0.4f * pd * 2.0f;
                                bool cut = score > 0.16f && score > recent * 4.0f && t - lastCut > 0.35;
                                if (cut) { [cuts addObject:@(t)]; lastCut = t; }
                                recent = recent * 0.85f + score * 0.15f;
                                lastScore = score;
                            }
                            memcpy(prev, cur, sizeof(cur)); memcpy(hPrev, hCur, sizeof(hCur)); have = true;
                        }
                        CFRelease(sb);
                        lastT = t;
                        if (b > a) g_scProgress = (float)((t - a) / (b - a));
                    }
                    (void)lastT; (void)lastScore;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ g_scCuts = cuts; g_scState = 2; });
        }
    });
}
extern "C" int AurScenesPoll(float* outTimes, int max)
{
    if (g_scState == 1) return -1;
    if (g_scState != 2) return -2;
    int n = 0;
    for (NSNumber* v in g_scCuts) { if (n >= max) break; outTimes[n++] = v.floatValue; }
    g_scState = 0; g_scCuts = nil;
    return n;
}

// ---------------------------------------------------------------- AuraFX AI beats
// Runs the on-device "Beat This!" model (AurBeatNet.h) on mono 22050 Hz audio. Called from the
// beat detector's background task. Returns the beat count (0 if the model is missing or fails).
#include "AurBeatNet.h"
#include <mutex>
static aurbeat::Net* g_beatNet = nullptr;
static bool g_beatNetTried = false;
static std::mutex g_beatNetLock;
extern "C" int AurBeatAI(const float* y, int n, float* beats, int maxBeats, float* downs, int maxDowns, int* nDowns)
{
    if (nDowns) *nDowns = 0;
    if (y == nullptr || n <= 0) return 0;
    std::lock_guard<std::mutex> lock(g_beatNetLock);
    if (!g_beatNetTried)
    {
        g_beatNetTried = true;
        @autoreleasepool
        {
            NSString* p = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Data/Raw/AuraFX/beatnet.bin"];
            aurbeat::Net* net = new aurbeat::Net();
            if (net->load([p fileSystemRepresentation])) g_beatNet = net;
            else { delete net; NSLog(@"AuraFX: AI beat model not found at %@", p); }
        }
    }
    if (g_beatNet == nullptr) return 0;
    std::vector<float> b, d;
    double t0 = CFAbsoluteTimeGetCurrent();
    if (!g_beatNet->run(y, n, b, d)) return 0;
    NSLog(@"AuraFX: AI beats %d (downbeats %d) for %.1f s of audio in %.2f s", (int)b.size(), (int)d.size(), n / 22050.0, CFAbsoluteTimeGetCurrent() - t0);
    int nb = std::min((int)b.size(), maxBeats);
    for (int i = 0; i < nb; i++) beats[i] = b[i];
    int nd = std::min((int)d.size(), maxDowns);
    for (int i = 0; i < nd; i++) downs[i] = d[i];
    if (nDowns) *nDowns = nd;
    return nb;
}

// ---------------------------------------------------------------- hits (Mark Beats > Every hit)
// AurHits.h: the hits an edit is cut to (new bass notes with an attack, the drop, gaps filled), tuned on a real edit.
// Fills out with the fewer, normal and more lists one after another; counts[0..2] = their sizes. Returns the total.
#include "AurHits.h"
extern "C" int AurHits(const float* y, int n, float* out, int maxOut, int* counts)
{
    counts[0] = counts[1] = counts[2] = 0;
    if (y == nullptr || n < 22050 * 2 || out == nullptr || maxOut <= 0) return 0;
    double t0 = CFAbsoluteTimeGetCurrent();
    aurhits::Rises R = aurhits::rises(y, n, 22050);
    int w = 0;
    for (int d = 0; d < 3; d++)
    {
        std::vector<float> h = aurhits::pick(R, y, n, 22050, d);
        int c = std::min((int)h.size(), maxOut - w);
        for (int i = 0; i < c; i++) out[w + i] = h[i];
        counts[d] = c; w += c;
    }
    NSLog(@"AuraFX: hits %d / %d / %d for %.1f s of audio in %.2f s", counts[0], counts[1], counts[2], n / 22050.0, CFAbsoluteTimeGetCurrent() - t0);
    return w;
}

// ---------------------------------------------------------------- import from a link
// "From a link…" in Add Layer: takes the link on the clipboard. A link straight to a video file (mp4, mov,
// m4v, webm, or an HLS .m3u8 stream) is downloaded as it is. For a web page, the video the page itself
// publishes for link previews and players is used: og:video / twitter:player:stream meta tags, a <video> or
// <source> tag, or schema.org "contentUrl". No log-ins and nothing hidden behind them: sites that don't
// publish a file (YouTube, and TikTok or Instagram for most posts) get a message saying how to bring the
// video in with From Phone instead.
static NSString* const kAurLinkUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
static volatile int gLinkBusy = 0;

static NSString* LinkUnescape(NSString* s)
{
    NSMutableString* m = [s mutableCopy];
    NSDictionary* r = @{ @"\\u0026": @"&", @"\\u002F": @"/", @"\\u002f": @"/", @"\\/": @"/", @"&amp;": @"&", @"&#38;": @"&", @"&quot;": @"\"", @"&#x2F;": @"/", @"&#47;": @"/" };
    for (NSString* k in r) [m replaceOccurrencesOfString:k withString:r[k] options:0 range:NSMakeRange(0, m.length)];
    return [m stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSArray<NSURL*>* LinkFindVideos(NSString* html, NSURL* base)
{
    NSArray* pats = @[
        @"<meta[^>]+(?:property|name)\\s*=\\s*[\"'](?:og:video:secure_url|og:video:url|og:video|twitter:player:stream)[\"'][^>]*?content\\s*=\\s*[\"']([^\"']+)[\"']",
        @"<meta[^>]+content\\s*=\\s*[\"']([^\"']+)[\"'][^>]*?(?:property|name)\\s*=\\s*[\"'](?:og:video:secure_url|og:video:url|og:video|twitter:player:stream)[\"']",
        @"<video[^>]+src\\s*=\\s*[\"']([^\"']+)[\"']",
        @"<source[^>]+src\\s*=\\s*[\"']([^\"']+)[\"']",
        @"\"contentUrl\"\\s*:\\s*\"([^\"]+)\"",
    ];
    NSMutableArray<NSURL*>* out = [NSMutableArray array];
    NSMutableSet* seen = [NSMutableSet set];
    for (NSString* p in pats)
    {
        NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:p options:NSRegularExpressionCaseInsensitive error:nil];
        for (NSTextCheckingResult* m in [re matchesInString:html options:0 range:NSMakeRange(0, html.length)])
        {
            if (m.numberOfRanges < 2 || [m rangeAtIndex:1].location == NSNotFound) continue;
            NSString* s = LinkUnescape([html substringWithRange:[m rangeAtIndex:1]]);
            if ([s hasPrefix:@"blob:"] || [s hasPrefix:@"data:"]) continue;
            NSURL* u = [NSURL URLWithString:s relativeToURL:base].absoluteURL;
            if (!u || !([u.scheme isEqualToString:@"https"] || [u.scheme isEqualToString:@"http"])) continue;
            NSString* ext = u.pathExtension.lowercaseString;
            if ([@[@"jpg", @"jpeg", @"png", @"webp", @"gif", @"svg", @"js", @"css", @"html", @"htm", @"php"] containsObject:ext]) continue;
            if ([seen containsObject:u.absoluteString]) continue;
            [seen addObject:u.absoluteString]; [out addObject:u];
        }
    }
    // plain files first (mp4/mov/m4v), then streams, then anything else
    [out sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
        int (^rank)(NSURL*) = ^int(NSURL* u) { NSString* e = u.pathExtension.lowercaseString; return [@[@"mp4", @"mov", @"m4v"] containsObject:e] ? 0 : [e isEqualToString:@"m3u8"] ? 1 : 2; };
        int x = rank(a), y = rank(b); return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
    return out;
}

static NSURLSession* LinkSession(void)
{
    static NSURLSession* s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration* c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        c.HTTPAdditionalHeaders = @{ @"User-Agent": kAurLinkUA, @"Accept-Language": @"en-US,en;q=0.9" };
        c.timeoutIntervalForRequest = 30; c.timeoutIntervalForResource = 60 * 30;
        s = [NSURLSession sessionWithConfiguration:c];
    });
    return s;
}

// the first bytes of the page (up to 3 MB); also says what the link really is
static NSData* LinkPeek(NSURL* u, NSString** mime, NSURL** finalUrl, NSString** err)
{
    __block NSData* got = nil; __block NSURLResponse* resp = nil; __block NSError* e = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest* rq = [NSMutableURLRequest requestWithURL:u];
    [rq setValue:@"bytes=0-3145727" forHTTPHeaderField:@"Range"];
    [[LinkSession() dataTaskWithRequest:rq completionHandler:^(NSData* d, NSURLResponse* r, NSError* x) { got = d; resp = r; e = x; dispatch_semaphore_signal(sem); }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC));
    if (e || !resp) { *err = e.localizedDescription ?: @"the site didn't answer"; return nil; }
    NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)resp).statusCode : 200;
    if (code >= 400) { *err = [NSString stringWithFormat:@"the site said no (%ld)", (long)code]; return nil; }
    *mime = resp.MIMEType.lowercaseString ?: @""; *finalUrl = resp.URL ?: u;
    return got;
}

static NSString* LinkDownload(NSURL* u, NSURL* referer, NSString* go, NSURL* dst)
{
    __block NSURL* tmp = nil; __block NSURLResponse* resp = nil; __block NSError* e = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest* rq = [NSMutableURLRequest requestWithURL:u];
    if (referer) [rq setValue:referer.absoluteString forHTTPHeaderField:@"Referer"];
    NSURLSessionDownloadTask* t = [LinkSession() downloadTaskWithRequest:rq completionHandler:^(NSURL* l, NSURLResponse* r, NSError* x) {
        if (l) { NSURL* keep = [dst URLByAppendingPathExtension:@"part"]; [[NSFileManager defaultManager] removeItemAtURL:keep error:nil];
                 if ([[NSFileManager defaultManager] moveItemAtURL:l toURL:keep error:nil]) tmp = keep; }
        resp = r; e = x; dispatch_semaphore_signal(sem);
    }];
    [t resume];
    HudBytes(@"Downloading the video", 0, -1, nil);
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) != 0)
        HudBytes(@"Downloading the video", t.countOfBytesReceived, t.countOfBytesExpectedToReceive, nil);
    NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)resp).statusCode : 200;
    if (e || !tmp || code >= 400) { if (tmp) [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
        return e.localizedDescription ?: (code >= 400 ? [NSString stringWithFormat:@"the site said no (%ld)", (long)code] : @"the download failed"); }
    [[NSFileManager defaultManager] removeItemAtURL:dst error:nil];
    if (![[NSFileManager defaultManager] moveItemAtURL:tmp toURL:dst error:nil]) return @"couldn't keep the file";
    return nil;
}

static NSString* LinkStream(NSURL* u, NSURL* dst)   // an HLS stream, copied into one mp4 file
{
    AVURLAsset* a = [AVURLAsset URLAssetWithURL:u options:@{ @"AVURLAssetHTTPHeaderFieldsKey": @{ @"User-Agent": kAurLinkUA } }];
    AVAssetExportSession* x = [AVAssetExportSession exportSessionWithAsset:a presetName:AVAssetExportPresetHighestQuality];
    if (!x) return @"can't read that stream";
    [[NSFileManager defaultManager] removeItemAtURL:dst error:nil];
    x.outputURL = dst; x.outputFileType = AVFileTypeMPEG4; x.shouldOptimizeForNetworkUse = YES;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [x exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC)) != 0)
        HudFrac(@"Saving the video stream", x.progress, @"Copying the stream into one video file");
    return x.status == AVAssetExportSessionStatusCompleted ? nil : (x.error.localizedDescription ?: @"the stream couldn't be saved");
}

static NSString* LinkSiteHelp(NSString* host)
{
    host = host.lowercaseString;
    if ([host hasSuffix:@"youtube.com"] || [host isEqualToString:@"youtu.be"])
        return @"Couldn't read that YouTube link. Copy it again from YouTube (Share \u203A Copy link)";
    if ([host hasSuffix:@"tiktok.com"])
        return @"TikTok didn't share a video file for this link. In TikTok tap Share \u203A Save video, then add it with From Phone…";
    if ([host hasSuffix:@"instagram.com"])
        return @"Instagram only shows this video to its own app. Save it to your phone first, then add it with From Phone…";
    if ([host hasSuffix:@"twitter.com"] || [host hasSuffix:@"x.com"])
        return @"X didn't share a video file for this link. Save the video to your phone first, then add it with From Phone…";
    return @"That page doesn't share a video file AuraFX can download. Save the video to your phone first, then add it with From Phone…";
}

// YouTube links go through YouTubeKit (AurYouTube.swift)
typedef void (*AurYTCallback)(int32_t kind, const char* text);
extern "C" void AurYTFetch(const char* link, const char* dir, AurYTCallback cb);
static NSString* gYTGo = nil;
static void AurYTDone(int32_t kind, const char* textC)
{
    NSString* text = textC ? [NSString stringWithUTF8String:textC] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString* go = gYTGo;
        if (!go) return;
        if (kind == 0)
        {
            // "\x01label\tbytes\ttotal" is download progress; anything else is a step ("Finding the YouTube video…")
            if ([text hasPrefix:@"\x01"])
            {
                NSArray* f = [[text substringFromIndex:1] componentsSeparatedByString:@"\t"];
                if (f.count >= 3) { HudBytes(f[0], [f[1] longLongValue], [f[2] longLongValue], nil); return; }
            }
            HudStatus(@"YouTube video", text);
            return;
        }
        gLinkBusy = 0;
        if (kind == 2 || text.length == 0) { HudFail(@"Couldn't get the YouTube video", text.length ? text : @"Something went wrong, try the link again"); return; }
        HudDone(@"YouTube video downloaded", @"Adding it to your project…");
        SendJson(go, @"OnWebFilePicked", @{ @"url": [@"file://" stringByAppendingString:text], @"name": @"YouTube video.mp4", @"type": @"video/", @"size": @0 });
    });
}

// first http(s) link in some text (TikTok's "Copy link" can come with words around it)
static NSURL* LinkIn(NSString* s)
{
    if (s.length == 0) return nil;
    NSDataDetector* dd = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil];
    for (NSTextCheckingResult* m in [dd matchesInString:s options:0 range:NSMakeRange(0, s.length)])
        if ([m.URL.scheme isEqualToString:@"https"] || [m.URL.scheme isEqualToString:@"http"]) return m.URL;
    return nil;
}
static void AurLinkStart(NSString* go, NSString* dir, NSURL* link);
// iOS only hands over what another app copied if paste is allowed (the "Allow Paste" prompt, or
// Settings > AuraFX > Paste from Other Apps). When it isn't, the clipboard reads as empty - so ask for the
// link in a box instead: pasting into it yourself never needs that permission.
static void AurLinkAsk(NSString* go, NSString* dir)
{
    UIViewController* top = TopController();
    if (!top) { Send(go, @"OnPhonePick", @"Copy a video link first (in the app: Share \u203A Copy link), then tap From a link… again"); return; }
    UIAlertController* a = [UIAlertController alertControllerWithTitle:@"Video link"
        message:@"Tap the box, then Paste (in TikTok, YouTube, Instagram: Share \u203A Copy link)" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField* f) {
        f.placeholder = @"https://…"; f.keyboardType = UIKeyboardTypeURL;
        f.autocorrectionType = UITextAutocorrectionTypeNo; f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController* wa = a;
    [a addAction:[UIAlertAction actionWithTitle:@"Get video" style:UIAlertActionStyleDefault handler:^(UIAlertAction* x) {
        NSURL* l = LinkIn(wa.textFields.firstObject.text);
        if (!l) { Send(go, @"OnPhonePick", @"That doesn't look like a link - copy it again (Share \u203A Copy link)"); return; }
        AurLinkStart(go, dir, l);
    }]];
    a.preferredAction = a.actions.lastObject;
    [top presentViewController:a animated:YES completion:nil];
}
extern "C" void AurPhoneLink(const char* goC, const char* dirC)
{
    NSString* go = Str(goC); NSString* dir = Str(dirC);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gLinkBusy) { Send(go, @"OnPhonePick", @"Still getting the last link…"); return; }
        UIPasteboard* pb = [UIPasteboard generalPasteboard];
        NSURL* link = pb.hasURLs ? pb.URL : nil;
        if (link && !([link.scheme isEqualToString:@"https"] || [link.scheme isEqualToString:@"http"])) link = nil;
        if (!link && pb.hasStrings) link = LinkIn(pb.string);
        if (!link) { AurLinkAsk(go, dir); return; }
        AurLinkStart(go, dir, link);
    });
}
// main thread
static void AurLinkStart(NSString* go, NSString* dir, NSURL* link)
{
    {
        if (gLinkBusy) { HudStatus(gHudKey ?: @"Downloading", @"Still getting the last link - this one has to wait"); return; }
        NSString* h = link.host.lowercaseString ?: @"";
        if ([h hasSuffix:@"youtube.com"] || [h isEqualToString:@"youtu.be"])
        {
            // YouTubeKit stops the whole app if its resource bundle is missing - check first
            NSString* app = [NSBundle mainBundle].bundlePath;
            NSFileManager* fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:[app stringByAppendingPathComponent:@"YouTubeKit_YouTubeKit.bundle"]] &&
                ![fm fileExistsAtPath:[app stringByAppendingPathComponent:@"Frameworks/UnityFramework.framework/YouTubeKit_YouTubeKit.bundle"]])
            { Send(go, @"OnPhonePick", @"YouTube links don't work in this build (a part is missing). Save the video to your phone and add it with From Phone…"); return; }
            gLinkBusy = 1;
            gYTGo = go;
            HudStatus(@"YouTube video", @"Finding the video…");
            AurYTFetch(link.absoluteString.UTF8String, dir.UTF8String, AurYTDone);
            return;
        }
        gLinkBusy = 1;
        HudStatus(@"Video from a link", [@"Looking for the video on " stringByAppendingString:[h stringByReplacingOccurrencesOfString:@"www." withString:@""]]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool {
            NSString* fail = nil; NSURL* video = nil; NSURL* page = nil; BOOL stream = NO;
            NSString* mime = nil; NSURL* fin = nil;
            NSData* d = LinkPeek(link, &mime, &fin, &fail);
            NSString* ext = (fin ?: link).pathExtension.lowercaseString;
            if (d)
            {
                if ([mime hasPrefix:@"video/"] || [@[@"mp4", @"mov", @"m4v"] containsObject:ext]) video = fin ?: link;
                else if ([mime containsString:@"mpegurl"] || [ext isEqualToString:@"m3u8"]) { video = fin ?: link; stream = YES; }
                else
                {
                    NSString* html = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding] ?: @"";
                    page = fin ?: link;
                    NSArray<NSURL*>* found = LinkFindVideos(html, page);
                    for (NSURL* v in found)
                    {
                        if ([v.pathExtension.lowercaseString isEqualToString:@"m3u8"]) { video = v; stream = YES; break; }
                        NSString* m2 = nil; NSURL* f2 = nil; NSString* e2 = nil;
                        // a quick look, so a player page (not a file) isn't downloaded as the video
                        NSData* p2 = LinkPeek(v, &m2, &f2, &e2);
                        if (p2 && ([m2 hasPrefix:@"video/"] || [m2 isEqualToString:@"application/octet-stream"] || [m2 isEqualToString:@"binary/octet-stream"])) { video = f2 ?: v; break; }
                        if (p2 && [m2 containsString:@"mpegurl"]) { video = f2 ?: v; stream = YES; break; }
                    }
                    if (!video) fail = LinkSiteHelp(page.host ?: @"");
                }
            }
            else fail = [@"Couldn't open that link: " stringByAppendingString:fail ?: @"unknown"];
            NSURL* dst = nil;
            if (video)
            {
                [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString* key = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
                NSString* vext = stream ? @"mp4" : ([@[@"mp4", @"mov", @"m4v"] containsObject:video.pathExtension.lowercaseString] ? video.pathExtension.lowercaseString : @"mp4");
                dst = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:[key stringByAppendingPathExtension:vext]]];
                if (stream) HudStatus(@"Video from a link", @"Saving the video stream…");
                NSString* why = stream ? LinkStream(video, dst) : LinkDownload(video, page, go, dst);
                if (why) { fail = [@"Couldn't download the video: " stringByAppendingString:why]; dst = nil; }
                else if ([AVURLAsset URLAssetWithURL:dst options:nil].tracks.count == 0)
                { fail = @"That link didn't give a video AuraFX can play"; [[NSFileManager defaultManager] removeItemAtURL:dst error:nil]; dst = nil; }
            }
            gLinkBusy = 0;
            if (!dst) { HudFail(@"Couldn't get the video", fail ?: @"That link didn't give a video"); return; }
            HudDone(@"Video downloaded", @"Adding it to your project…");
            NSString* name = page.host ?: link.host ?: @"Link";
            name = [[name stringByReplacingOccurrencesOfString:@"www." withString:@""] stringByAppendingString:@" video"];
            SendJson(go, @"OnWebFilePicked", @{ @"url": [@"file://" stringByAppendingString:dst.path], @"name": [name stringByAppendingPathExtension:dst.pathExtension] ?: name, @"type": @"video/", @"size": @0 });
        } });
    }
}

// ---------------------------------------------------------------------------------------------------------------
// AuraFX: audio loudness for expressions ("audio", audioAt(t)), like AE's Convert Audio to Keyframes.
// AurAmpBuild runs when an audio layer's clip is read (AudioLayerSource.BuildPeaks) and keeps an RMS envelope at
// 60 values a second, scaled so the loudest moment of the clip is 1. AurAmpTick (C#, every frame) places the
// layers in the comp; AurAmpAt(t) returns the loudest audible layer at comp time t, with a short release so a hit
// falls off smoothly like AE's keyframes.
#include <map>
#include <mutex>
#include <vector>
namespace {
	struct AurAmpEnv { std::vector<float> v; };
	struct AurAmpPlaceRec { const void* src; float in, out, off, vol; };
	std::mutex g_ampLock;
	std::map<const void*, AurAmpEnv> g_ampEnv;
	std::vector<AurAmpPlaceRec> g_ampPlace;
	const float kAmpRate = 60.0f;
}
extern "C" void AurAmpBuild(const void* src, const float* pcm, int frames, int channels, int freq)
{
	if (src == NULL || pcm == NULL || frames <= 0 || channels <= 0 || freq <= 0) return;
	int win = (int)(freq / kAmpRate); if (win < 1) win = 1;
	int n = frames / win + 1;
	std::vector<float> env((size_t)n, 0.0f);
	float top = 0.0f;
	for (int i = 0; i < n; i++)
	{
		long a = (long)i * win, b = a + win; if (b > frames) b = frames;
		double sum = 0.0; long cnt = 0;
		for (long k = a; k < b; k++)
		{
			float m = 0.0f;
			for (int ch = 0; ch < channels; ch++) m += pcm[k * channels + ch];
			m /= (float)channels;
			sum += (double)m * m; cnt++;
		}
		float r = cnt > 0 ? (float)sqrt(sum / (double)cnt) : 0.0f;
		env[(size_t)i] = r; if (r > top) top = r;
	}
	// release: let a hit fall off over ~0.15 s instead of dropping in one frame
	float rel = expf(-1.0f / (0.15f * kAmpRate)), hold = 0.0f;
	for (int i = 0; i < n; i++) { hold = env[(size_t)i] > hold * rel ? env[(size_t)i] : hold * rel; env[(size_t)i] = hold; }
	if (top > 1e-6f) for (auto& x : env) x = x / top > 1.0f ? 1.0f : x / top;
	std::lock_guard<std::mutex> g(g_ampLock);
	g_ampEnv[src].v.swap(env);
}
extern "C" void AurAmpPlaceBegin(void)
{
	std::lock_guard<std::mutex> g(g_ampLock);
	g_ampPlace.clear();
}
extern "C" void AurAmpPlace(const void* src, float in, float out, float offset, float volume)
{
	std::lock_guard<std::mutex> g(g_ampLock);
	g_ampPlace.push_back({ src, in, out, offset, volume });
}
extern "C" float AurAmpAt(float t)
{
	std::lock_guard<std::mutex> g(g_ampLock);
	float best = 0.0f;
	for (const auto& p : g_ampPlace)
	{
		if (t < p.in || (p.out > p.in && t > p.out)) continue;
		auto it = g_ampEnv.find(p.src);
		if (it == g_ampEnv.end() || it->second.v.empty()) continue;
		const std::vector<float>& v = it->second.v;
		float x = (t - p.in + p.off) * kAmpRate;
		if (x < 0.0f) continue;
		size_t i0 = (size_t)x; if (i0 >= v.size()) continue;
		size_t i1 = i0 + 1 < v.size() ? i0 + 1 : i0;
		float f = x - (float)i0;
		float a = (v[i0] + (v[i1] - v[i0]) * f) * (p.vol > 0.0f ? (p.vol < 1.0f ? p.vol : 1.0f) : 0.0f);
		if (a > best) best = a;
	}
	return best;
}

// AuraFX: Replace Clip - length in seconds of a local video file ("file://..." or a path), 0 if unknown
#import <AVFoundation/AVFoundation.h>
extern "C" double AurClipDuration(const char* url)
{
    if (url == NULL || !*url) return 0.0;
    @autoreleasepool {
        NSString* s = [NSString stringWithUTF8String:url];
        if (s == nil) return 0.0;
        NSURL* u = [s hasPrefix:@"file://"] ? [NSURL URLWithString:s] : [NSURL fileURLWithPath:s];
        if (u == nil) u = [NSURL fileURLWithPath:[s hasPrefix:@"file://"] ? [s substringFromIndex:7] : s];
        AVURLAsset* a = [AVURLAsset URLAssetWithURL:u options:nil];
        double d = CMTimeGetSeconds(a.duration);
        return (isfinite(d) && d > 0.0) ? d : 0.0;
    }
}

// AuraFX: Pick the part filmstrip. Makes n frames of a clip (from t0 to t1 s) side by side in one JPEG (each th px tall,
// 3:5 cells), on a background queue; AurClipStripDone(gen) says when it's there.
static volatile int g_aurStripGen = 0;   // the newest request
static volatile int g_aurStripOk = 0;    // gen of the newest finished request (negative = it failed)
extern "C" int AurClipStrip(const char* url, int n, int th, const char* outPath, double t0, double t1)
{
    if (url == NULL || !*url || outPath == NULL || n < 1 || th < 8) return 0;
    int gen = ++g_aurStripGen;
    NSString* s = [NSString stringWithUTF8String:url];
    NSString* out = [NSString stringWithUTF8String:outPath];
    if (s == nil || out == nil) return 0;
    // one serial queue: a request replaced before it starts is skipped at once, and the opened clip is kept
    // between requests (opening it and loading its tracks each time was most of the wait)
    static dispatch_queue_t q = dispatch_queue_create("aur.strip", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_async(q, ^{
        @autoreleasepool {
            if (gen != g_aurStripGen) return;   // already replaced
            static NSString* s_url = nil;
            static AVURLAsset* s_asset = nil;
            static double s_dur = 0.0;
            static BOOL s_hasVideo = NO;
            BOOL ok = NO;
            if (s_asset == nil || ![s_url isEqualToString:s])
            {
                NSURL* u = [s hasPrefix:@"file://"] ? [NSURL URLWithString:s] : [NSURL fileURLWithPath:s];
                if (u == nil) u = [NSURL fileURLWithPath:[s hasPrefix:@"file://"] ? [s substringFromIndex:7] : s];
                s_asset = [AVURLAsset URLAssetWithURL:u options:nil];
                s_url = [s copy];
                s_dur = CMTimeGetSeconds(s_asset.duration);
                s_hasVideo = [s_asset tracksWithMediaType:AVMediaTypeVideo].firstObject != nil;
            }
            AVURLAsset* a = s_asset;
            double dur = s_dur;
            // the range to show (the panel's zoomed view); the whole clip if it's empty
            double a0 = t0, a1 = t1;
            if (!(a1 > a0) || !isfinite(a0) || !isfinite(a1)) { a0 = 0.0; a1 = dur; }
            if (a0 < 0.0) a0 = 0.0;
            if (isfinite(dur) && a1 > dur) a1 = dur;
            if (s_hasVideo && isfinite(dur) && dur > 0.0 && a1 > a0)
            {
                // cells are 3:5 (about what each one gets on the panel's strip); frames are cropped to fill them
                int tw = (int)lround(th * 0.6); if (tw < 8) tw = 8;
                AVAssetImageGenerator* g = [AVAssetImageGenerator assetImageGeneratorWithAsset:a];
                g.appliesPreferredTrackTransform = YES;
                g.maximumSize = CGSizeMake(th * 1.6, th * 1.6);
                CMTime tol = CMTimeMakeWithSeconds((a1 - a0) / (n * 2.0), 600);
                g.requestedTimeToleranceBefore = tol; g.requestedTimeToleranceAfter = tol;
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef ctx = CGBitmapContextCreate(NULL, tw * n, th, 8, 0, cs, kCGImageAlphaNoneSkipLast);
                CGColorSpaceRelease(cs);
                if (ctx != NULL)
                {
                    CGContextSetRGBFillColor(ctx, 0.05, 0.05, 0.05, 1);
                    CGContextFillRect(ctx, CGRectMake(0, 0, tw * n, th));
                    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                    // all the times in one go: the decoder runs through them in order instead of seeking afresh
                    NSMutableArray<NSValue*>* times = [NSMutableArray arrayWithCapacity:n];
                    for (int i = 0; i < n; i++)
                        [times addObject:[NSValue valueWithCMTime:CMTimeMakeWithSeconds(a0 + (a1 - a0) * (i + 0.5) / n, 600)]];
                    __block int got = 0, left = n;
                    __block BOOL cancelled = NO;
                    dispatch_semaphore_t done = dispatch_semaphore_create(0);
                    NSObject* lock = [NSObject new];
                    [g generateCGImagesAsynchronouslyForTimes:times completionHandler:^(CMTime req, CGImageRef im, CMTime act, AVAssetImageGeneratorResult res, NSError* err) {
                        @synchronized (lock) {
                            if (gen != g_aurStripGen && !cancelled) { cancelled = YES; [g cancelAllCGImageGeneration]; }
                            if (res == AVAssetImageGeneratorSucceeded && im != NULL && !cancelled)
                            {
                                // which cell: the requested time's place in the range
                                int i = (int)floor((CMTimeGetSeconds(req) - a0) / (a1 - a0) * n);
                                if (i < 0) i = 0;
                                if (i >= n) i = n - 1;
                                // fill the cell (crop the long side), like a timeline thumbnail
                                double iw = CGImageGetWidth(im), ih = CGImageGetHeight(im);
                                double sc = fmax(tw / iw, th / ih);
                                double dw = iw * sc, dh = ih * sc;
                                CGContextSaveGState(ctx);
                                CGContextClipToRect(ctx, CGRectMake(i * tw, 0, tw, th));
                                CGContextDrawImage(ctx, CGRectMake(i * tw + (tw - dw) / 2, (th - dh) / 2, dw, dh), im);
                                CGContextRestoreGState(ctx);
                                got++;
                            }
                            if (--left == 0) dispatch_semaphore_signal(done);
                        }
                    }];
                    // a stuck decoder can't hold the queue for good
                    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC))) != 0)
                    {
                        @synchronized (lock) { cancelled = YES; }
                        [g cancelAllCGImageGeneration];
                        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
                    }
                    CGImageRef all = NULL;
                    @synchronized (lock) { all = (got > 0 && !cancelled) ? CGBitmapContextCreateImage(ctx) : NULL; cancelled = YES; }   // a late callback draws nothing
                    if (all != NULL)
                    {
                        NSData* jpg = UIImageJPEGRepresentation([UIImage imageWithCGImage:all], 0.8);
                        CGImageRelease(all);
                        ok = jpg != nil && [jpg writeToFile:out atomically:YES];
                    }
                    CGContextRelease(ctx);
                }
            }
            if (gen == g_aurStripGen) g_aurStripOk = ok ? gen : -gen;
        }
    });
    return gen;
}
// 1 = the strip for this request is written, -1 = it failed (or a newer one replaced it), 0 = still working
extern "C" int AurClipStripDone(int gen)
{
    if (gen <= 0) return -1;
    if (gen != g_aurStripGen) return -1;
    if (g_aurStripOk == gen) return 1;
    if (g_aurStripOk == -gen) return -1;
    return 0;
}
