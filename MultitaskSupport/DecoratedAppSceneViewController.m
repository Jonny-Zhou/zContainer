#import "DecoratedAppSceneViewController.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "LCWindowSnapManager.h"
#import "../LiveContainer/Localization.h"
#import "utils.h"
#include <notify.h>

/// A window's look, as iPadOS 26.5's SpringBoard draws its windows:
/// continuous corners of 32 points, and in place of a border a faint rim and
/// a wide, soft shadow below, SBAppSwitcherPageShadowView's.
static const CGFloat LCWindowCornerRadius = 32.0;
/// A maximized window fills the screen edge to edge, so the screen's own
/// corners round it.
static const CGFloat LCMaximizedWindowCornerRadius = 0.0;
static const CGFloat LCWindowShadowOpacity = 0.35;
static const CGFloat LCWindowShadowRadius = 70.0;
static const CGFloat LCWindowShadowOffsetY = 35.0;
static const CGFloat LCWindowRimShadowOpacity = 0.15;
static const CGFloat LCWindowRimShadowRadius = 0.5;
/// In dark mode, SpringBoard also outlines a window's content with a point
/// of white at 15%; in light mode it doesn't.
static const CGFloat LCWindowDarkBorderWidth = 1.0;
static const CGFloat LCWindowDarkBorderAlpha = 0.15;
/// How much less than the status bar's height the window controls move
/// down over a window at the top of the screen: SpringBoard puts them 22
/// points lower under its 24-point status bar.
static const CGFloat LCControlsStatusBarClearance = 2.0;
/// The smallest window iPadOS 26.5 makes in its windowed mode
/// (SBSwitcherWindowingSettings' minimum window width and height). Smaller
/// where the screen is: on iPhone, or turned.
static const CGSize LCWindowMinimumSize = {375.0, 486.0};
/// The size a window opens at: the app gets an iPhone 8's screen under the
/// strip along the window's top.
static const CGSize LCWindowDefaultSize = {375.0, 711.0};
/// The strip along the top of a window, which drags it and holds iPadOS's
/// window controls, and which the app is told to keep clear. iPadOS drags a
/// window by its app's own toolbar, whose buttons it knows; zContainer can't
/// tell where an app's buttons are, so the app keeps this strip clear.
static const CGFloat LCWindowTopStripHeight = 44.0;
/// How long the window controls of a window filling the screen stay up once
/// shown: when the app opens, when the window takes the screen, and when
/// they're asked for again, by a tap on the clock's half of the status bar
/// or on the app's icon in the multitask dock. Each showing starts the
/// count over; when it runs out, they hide again.
static const NSTimeInterval LCFloatingControlsRevealDuration = 5.0;
/// The window controls' measurements, closed and open: where the capsule
/// goes from the window's top-leading corner, its size, and its dots' size,
/// spacing and inset from its leading end.
typedef struct {
    CGPoint closedOrigin;
    CGSize closedSize;
    CGFloat closedDot, closedPitch, closedInset;
    CGPoint openOrigin;
    CGSize openSize;
    CGFloat openDot, openPitch, openInset;
} LCControlsMetrics;
/// iPadOS 26.5's window controls (SystemUIWindowingKit's WindowControlsView):
/// a capsule 41 by 22 points, 21 points in from the window's top-leading
/// corner, with dots of 6 points 10.25 apart from 7.25 in; tapped, 116 by
/// 44, 10 points in, with buttons of 26 points 35.5 apart from 9.5 in. Both
/// are concentric with the window's 32-point corner.
static const LCControlsMetrics LCControlsPadMetrics = {
    {21.0, 21.0}, {41.0, 22.0}, 6.0, 10.25, 7.25,
    {10.0, 10.0}, {116.0, 44.0}, 26.0, 35.5, 9.5,
};
/// On iPhone, over an app filling its small screen or half of it, iPadOS's
/// open controls would take a third of the width. Open, they're 80 by 32
/// points there, with buttons of 18 points 24 apart from 7 in; closed, they
/// keep iPadOS's size. Both share a middle, 52 points in and 26 down.
static const LCControlsMetrics LCControlsPhoneMetrics = {
    {31.5, 15.0}, {41.0, 22.0}, 6.0, 10.25, 7.25,
    {12.0, 10.0}, {80.0, 32.0}, 18.0, 24.0, 7.0,
};

/// The window controls' measurements on this device.
static LCControlsMetrics LCControlsCurrentMetrics(void) {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? LCControlsPhoneMetrics : LCControlsPadMetrics;
}
/// How far beyond the capsule a touch still counts.
static const CGFloat LCWindowControlTouchSlop = 12.0;
/// How far past the window's bottom-right corner a touch still grabs the
/// resize handle. Fingers often land just outside the corner, where nothing
/// would take them.
static const CGFloat LCResizeHandleOuterSlop = 24.0;
/// How much of a tucked-away window stays on screen, as the tab that brings
/// it back.
static const CGFloat LCStashTabWidth = 30.0;
/// How fast a fling toward the side has to be to tuck the window away.
static const CGFloat LCStashFlingVelocity = 1100.0;
/// How much of a window has to be past the side, when it's let go, to tuck
/// it away.
static const CGFloat LCStashOffscreenShare = 0.45;
/// Space between a window brought back out and the side it comes from.
static const CGFloat LCStashReturnMargin = 6.0;
/// How long a window takes to go into the multitask dock or come back out.
static const NSTimeInterval LCDockAnimationDuration = 0.45;
/// How far into going into the dock a window starts to fade, and how far
/// into coming back out it has faded in.
static const CGFloat LCDockFadeShare = 0.35;
/// Posted with a window's controller as it's touched, so the other windows
/// close their window controls, as iPadOS's close when something else is
/// touched.
static NSNotificationName const LCWindowTouchedNotification = @"LCWindowTouchedNotification";

/// A window's outer view. It doesn't clip, so its shadow can show; the title
/// bar and the app clip themselves to the corners instead
/// (`updateCornerMasks`). It keeps the shadow's path in step with its size,
/// so the shadow isn't worked out from the app's pixels on every frame.
@interface LCWindowView : UIStackView
/// The resize handle, which also takes touches just past the window's
/// bottom-right corner.
@property(nonatomic, weak) UIView *resizeHandle;
/// The faint rim around the window, a shadow of half a point.
@property(nonatomic) CALayer *rimLayer;
@end

@implementation LCWindowView
- (void)layoutSubviews {
    [super layoutSubviews];
    CGPathRef outline = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:self.layer.cornerRadius].CGPath;
    self.layer.shadowPath = outline;
    if (!self.rimLayer) {
        CALayer *rim = [CALayer layer];
        rim.shadowColor = UIColor.blackColor.CGColor;
        rim.shadowOffset = CGSizeZero;
        rim.shadowRadius = LCWindowRimShadowRadius;
        [self.layer insertSublayer:rim atIndex:0];
        self.rimLayer = rim;
    }
    self.rimLayer.frame = self.bounds;
    self.rimLayer.shadowPath = outline;
    // The rim goes with the shadow: none while the window fills the screen.
    self.rimLayer.shadowOpacity = self.layer.shadowOpacity > 0 ? LCWindowRimShadowOpacity : 0;
}

/// The frame the window has without its transform, as it grows out of the
/// multitask dock or bounces as it comes to the front. UIKit leaves a
/// transformed view's frame undefined, and setting it then would size the
/// window for the transform, so it would end up the wrong size.
- (CGRect)frame {
    if (CGAffineTransformIsIdentity(self.transform)) {
        return super.frame;
    }
    CGSize size = self.bounds.size;
    CGPoint center = self.center;
    return CGRectMake(center.x - size.width / 2, center.y - size.height / 2, size.width, size.height);
}

- (void)setFrame:(CGRect)frame {
    if (CGAffineTransformIsIdentity(self.transform)) {
        super.frame = frame;
        return;
    }
    self.bounds = (CGRect){self.bounds.origin, frame.size};
    self.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
}

/// Where a touch grabs the resize handle: the handle itself, and as far
/// again past the window's right and bottom edges. Nowhere while the handle
/// doesn't show, as when the window fills the screen or a half of it.
- (CGRect)resizeGrabArea {
    UIView *handle = self.resizeHandle;
    if (!handle || handle.hidden || handle.alpha < 0.01 || !handle.userInteractionEnabled) {
        return CGRectNull;
    }
    CGRect area = handle.frame;
    area.size.width += LCResizeHandleOuterSlop;
    area.size.height += LCResizeHandleOuterSlop;
    return area;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return [super pointInside:point withEvent:event] || CGRectContainsPoint([self resizeGrabArea], point);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.hidden && self.alpha >= 0.01 && self.userInteractionEnabled && CGRectContainsPoint([self resizeGrabArea], point)) {
        return self.resizeHandle;
    }
    return [super hitTest:point withEvent:event];
}

/// The divider between two snapped windows shows only while both do, and
/// the multitask dock marks which windows show.
- (void)setHidden:(BOOL)hidden {
    BOOL changed = hidden != self.hidden;
    [super setHidden:hidden];
    if (changed) {
        [LCWindowSnapManager.shared windowVisibilityDidChange];
        [MultitaskDockManager.shared refreshWindowVisibility];
    }
}
@end

/// The outline SpringBoard draws over a window's content in dark mode, along
/// its rounded corners. Touches go through it.
@interface LCWindowBorderView : UIView
@end

@implementation LCWindowBorderView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    self.userInteractionEnabled = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:LCWindowDarkBorderAlpha].CGColor;
    [self updateBorder];
    if (@available(iOS 17.0, *)) {
        [self registerForTraitChanges:@[UITraitUserInterfaceStyle.class] withAction:@selector(updateBorder)];
    }
    return self;
}

- (void)updateBorder {
    self.layer.borderWidth = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? LCWindowDarkBorderWidth : 0;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-implementations"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    // Before iOS 17, which has trait change registration instead.
    if (@available(iOS 17.0, *)) {
        return;
    }
    [self updateBorder];
}
#pragma clang diagnostic pop
@end

/// iPadOS 26's window controls, as SystemUIWindowingKit's WindowControlsView
/// draws them over a window's top-leading corner: a small Liquid Glass
/// capsule holding three muted dots, which a tap opens into a bigger one with
/// three bright buttons, close, minimize and full screen. It stays open until
/// something else is touched, as iPadOS's does. The controller places it.
@interface LCWindowControlsCapsule : UIView
@property(nonatomic, readonly, getter=isExpanded) BOOL expanded;
@property(nonatomic, copy) void (^closeAction)(void);
@property(nonatomic, copy) void (^minimizeAction)(void);
@property(nonatomic, copy) void (^maximizeAction)(void);
/// Places the capsule for being open or closed, in the same animation.
@property(nonatomic, copy) void (^placement)(void);
- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated;
/// Names one of the buttons for VoiceOver: 0 close, 1 minimize, 2 full
/// screen.
- (void)setLabel:(NSString *)label ofButtonAtIndex:(NSInteger)index;
@end

@implementation LCWindowControlsCapsule {
    UIVisualEffectView *_glass;
    NSArray<UIButton *> *_dots;
    NSArray<UIColor *> *_closedColors;
    NSArray<UIColor *> *_openColors;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    UIVisualEffect *effect;
    if (@available(iOS 26.0, *)) {
        effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
    }
    _glass = [[UIVisualEffectView alloc] initWithEffect:effect];
    _glass.userInteractionEnabled = NO;
    if (@available(iOS 26.0, *)) {
        _glass.cornerConfiguration = [UICornerConfiguration capsuleConfiguration];
    } else {
        _glass.clipsToBounds = YES;
        _glass.layer.cornerCurve = kCACornerCurveContinuous;
    }
    [self addSubview:_glass];

    // Muted while closed and bright open, iPadOS's own colors.
    _closedColors = @[
        [UIColor colorWithRed:0.878 green:0.451 blue:0.400 alpha:1],
        [UIColor colorWithRed:0.933 green:0.761 blue:0.380 alpha:1],
        [UIColor colorWithRed:0.478 green:0.765 blue:0.380 alpha:1],
    ];
    _openColors = @[
        [UIColor colorWithRed:1.000 green:0.045 blue:0.096 alpha:1],
        [UIColor colorWithRed:1.000 green:0.790 blue:0.000 alpha:1],
        [UIColor colorWithRed:0.000 green:0.794 blue:0.281 alpha:1],
    ];
    NSArray *labels = @[@"Close", @"Minimize", @"Full Screen"];
    NSMutableArray *dots = [NSMutableArray array];
    for (NSInteger index = 0; index < 3; index++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.tag = index;
        dot.accessibilityLabel = labels[index];
        dot.layer.cornerCurve = kCACornerCurveContinuous;
        dot.userInteractionEnabled = NO;
        [dot addTarget:self action:@selector(dotTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:dot];
        [dots addObject:dot];
    }
    _dots = dots;
    // While closed, a tap anywhere on it opens it; open, the buttons take
    // their own taps.
    [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(capsuleTapped)]];
    self.accessibilityLabel = @"Window Controls";
    self.accessibilityHint = @"Shows the window's buttons.";
    [self updateDotColors];
    return self;
}

- (void)setLabel:(NSString *)label ofButtonAtIndex:(NSInteger)index {
    _dots[index].accessibilityLabel = label;
}

// Closed, it's one button to VoiceOver, which opens it; open, its three.
- (BOOL)isAccessibilityElement {
    return !_expanded;
}

- (UIAccessibilityTraits)accessibilityTraits {
    return UIAccessibilityTraitButton;
}

- (NSArray *)accessibilityElements {
    return _expanded ? _dots : nil;
}

- (BOOL)accessibilityActivate {
    [self setExpanded:YES animated:YES];
    return YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _glass.frame = self.bounds;
    if (@available(iOS 26.0, *)) {
    } else {
        _glass.layer.cornerRadius = self.bounds.size.height / 2;
    }
    LCControlsMetrics metrics = LCControlsCurrentMetrics();
    CGFloat side = _expanded ? metrics.openDot : metrics.closedDot;
    CGFloat pitch = _expanded ? metrics.openPitch : metrics.closedPitch;
    CGFloat inset = _expanded ? metrics.openInset : metrics.closedInset;
    BOOL rightToLeft = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    for (UIButton *dot in _dots) {
        CGFloat x = inset + dot.tag * pitch;
        if (rightToLeft) {
            x = self.bounds.size.width - x - side;
        }
        dot.frame = CGRectMake(x, (self.bounds.size.height - side) / 2, side, side);
        dot.layer.cornerRadius = side / 2;
    }
}

- (void)updateDotColors {
    for (UIButton *dot in _dots) {
        dot.backgroundColor = (_expanded ? _openColors : _closedColors)[dot.tag];
    }
}

/// Takes touches a little past its edges, as the dots are small.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -LCWindowControlTouchSlop, -LCWindowControlTouchSlop), point);
}

/// Open, a touch anywhere on or near it goes to the nearest button, as the
/// buttons are small and close together, iPhone's smaller still.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!_expanded || self.hidden || self.alpha < 0.01 || !self.userInteractionEnabled || ![self pointInside:point withEvent:event]) {
        return [super hitTest:point withEvent:event];
    }
    UIButton *nearest = nil;
    CGFloat nearestDistance = CGFLOAT_MAX;
    for (UIButton *dot in _dots) {
        CGFloat distance = hypot(point.x - dot.center.x, point.y - dot.center.y);
        if (distance < nearestDistance) {
            nearestDistance = distance;
            nearest = dot;
        }
    }
    return nearest ?: [super hitTest:point withEvent:event];
}

- (void)capsuleTapped {
    if (!_expanded) {
        [self setExpanded:YES animated:YES];
    }
}

- (void)dotTapped:(UIButton *)dot {
    void (^action)(void) = dot.tag == 0 ? self.closeAction : dot.tag == 1 ? self.minimizeAction : self.maximizeAction;
    [self setExpanded:NO animated:YES];
    if (action) {
        action();
    }
}

- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    if (_expanded == expanded) {
        return;
    }
    _expanded = expanded;
    for (UIButton *dot in _dots) {
        dot.userInteractionEnabled = expanded;
    }
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, expanded ? _dots.firstObject : self);
    void (^changes)(void) = ^{
        [self updateDotColors];
        if (self.placement) {
            self.placement();
        }
        [self setNeedsLayout];
        [self layoutIfNeeded];
    };
    if (!animated || UIAccessibilityIsReduceMotionEnabled()) {
        changes();
        return;
    }
    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:changes completion:nil];
}
@end

@interface DecoratedAppSceneViewController() <UIContextMenuInteractionDelegate>
/// iPadOS 26's window controls over the window's top-leading corner, and
/// the strip along its top that drags it.
@property(nonatomic) LCWindowControlsCapsule *capsule;
/// Shows or hides the capsule for the window's
/// current shape; defined with the floating
/// controls below, called from the zoom morph's
/// landing (2.0.0.114).
- (void)updateWindowControlsVisibility;
/// The zoom morph, defined below; the cold-open
/// path in init schedules it (2.0.0.116).
- (void)zcIOSZoomOpen;
/// Keeps the morph mask's resting shape on the
/// window's current bounds (2.0.0.116).
- (void)zcSyncMorphMaskModel;
@property(nonatomic) UIView *topStrip;
/// The outline over the app in dark mode.
@property(nonatomic) LCWindowBorderView *borderView;
/// isPhoneSplit is declared in the header.

/// What the window's menu offers: the PID, picture in picture and scale.
@property(nonatomic) NSArray<UIMenuElement *> *windowMenuItems;
@property(nonatomic) NSArray* activatedVerticalConstraints;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
/// The title bar's green dot, for a window bar at the bottom.
/// Counts reveals of the window controls of a window filling the screen, so
/// only the latest one's timer hides them. Those show for
/// `LCFloatingControlsRevealDuration` when the app opens and whenever the
/// window takes the screen, and are asked for again by a tap on the leading
/// half of the status bar, or on the multitask dock
/// (`revealWindowControls`). The app doesn't know to leave room for them, as
/// iPadOS's apps do, and touches on the app itself go to its own scene, so
/// the window can't watch for a gesture there; using the app doesn't hide
/// them early, the timer does.
@property(nonatomic) NSUInteger floatingControlsReveal;
@property(nonatomic) BOOL isAppTerminationRequested;
@property(nonatomic) bool isObservingWindowBar;
@property(nonatomic, readwrite) NSInteger snapSlot;
/// The window's frame before it snapped, which it goes back to when another
/// window takes its half, and whose size it gets back when dragged out.
@property(nonatomic) CGRect frameBeforeSnap;
/// Where the window was as the drag that moves it began.
@property(nonatomic) CGRect frameAtDragStart;
/// The window's frame as the drag that resizes it began.
@property(nonatomic) CGRect frameAtResizeStart;
@property(nonatomic, readwrite) BOOL isStashed;
/// Whether a tucked-away window is tucked into the left side, rather than
/// the right.
@property(nonatomic) BOOL stashesLeft;
/// The tab a tucked-away window shows over the sliver of it left on screen.
/// A tap brings the window back; a drag pulls it out.
@property(nonatomic) UIVisualEffectView *stashTab;
/// Whether the window is being dragged by its title bar or tab, which
/// places it until the drag ends.
@property(nonatomic) BOOL isBeingDragged;
/// The registration for the notification the app posts as it's touched.
@property(nonatomic) int touchNotifyToken;
@property(nonatomic) BOOL isListeningForAppTouches;
/// The picture of the window on its way into the multitask dock, while it
/// goes.
@property(nonatomic, weak) UIView *dockFlyer;
/// Which open/close animation is current (2.0.0.96):
/// every minimize, restore and close takes the next
/// number, and a completion that finds its number
/// stale does nothing — rapid switching follows the
/// last operation, and an animation can be interrupted
/// and reversed from where it stands.
@property(nonatomic) NSInteger zcAnimationGeneration;
/// The running iOS zoom morph (2.0.0.112), kept so a
/// rapid reversal stops it instead of stacking a second one.
@property(nonatomic, strong) UIViewPropertyAnimator *zcIOSZoomAnimator;
/// The close morph runs its transform on the
/// same CASpring as the mask, corner radius,
/// icon counter-scale and the desktop settle
/// (2.0.0.126, Jonny: 关闭只有左右缩放、
/// 落点靠上): the property animator's spring
/// is normalized to its duration, so the
/// window scale ran ahead of the mask-height
/// spring and the visible rect stayed tall
/// and narrow — only the left/right edges
/// read as shrinking, top/bottom covered
/// until the end. One curve for every
/// channel, the rect interpolates into the
/// icon as one square, four edges together.
/// The flag stands where the animator stood
/// for interruption and layout guards.
@property(nonatomic) BOOL zcCloseMorphInFlight;
/// Cold-start snapshot overlay (2.0.0.115): the
/// guest's last picture, shown through the open
/// morph until the live scene crossfades in.
/// Since 2.0.0.116 also the no-snapshot icon
/// placeholder (system ground + the app's real
/// icon, counter-scaled so the icon itself
/// expands out of the desktop icon) and the
/// close morph's icon crossfade target.
@property(nonatomic, strong) UIView *zcSnapshotOverlay;
/// Which overlay a dismissal timer belongs to
/// (2.0.0.116): a newer morph's overlay stands
/// the older timer down.
@property(nonatomic) NSInteger zcOverlayGeneration;
/// The morph's aspect mask (2.0.0.116): a plain
/// rounded rect whose height springs between
/// square-at-the-icon and the full window on
/// the same spring as the transform, so the
/// visible frame's four edges converge on the
/// icon together. Uniform scale alone landed
/// a tall rectangle on the square icon — only
/// the left/right edges read as shrinking.
@property(nonatomic, strong) CALayer *zcMorphMaskLayer;
/// Whether the mask's resting shape is the
/// square (closing) rather than the full
/// window (opening), for layout sync.
@property(nonatomic) BOOL zcMorphMaskSquare;
@end

/// Guest snapshots for cold-start opens
/// (2.0.0.115, Jonny approved): taken as a
/// window closes/minimizes, played back as the
/// expanding picture on the next open so a cold
/// guest never expands as a black window.
/// Memory only, never on disk — a hidden app's
/// picture leaves no file behind — and bounded
/// to the eight most recent, oldest dropped.
static NSMutableDictionary<NSString *, UIView *> *ZCGuestSnapshots;
static NSMutableArray<NSString *> *ZCGuestSnapshotOrder;
static void ZCStoreGuestSnapshot(NSString *key, UIView *image) {
    if (!key.length || !image) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ZCGuestSnapshots = [NSMutableDictionary dictionary];
        ZCGuestSnapshotOrder = [NSMutableArray array];
    });
    [ZCGuestSnapshotOrder removeObject:key];
    [ZCGuestSnapshotOrder addObject:key];
    ZCGuestSnapshots[key] = image;
    while (ZCGuestSnapshotOrder.count > 8) {
        NSString *oldest = ZCGuestSnapshotOrder.firstObject;
        [ZCGuestSnapshotOrder removeObjectAtIndex:0];
        [ZCGuestSnapshots removeObjectForKey:oldest];
    }
}

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[LCWindowView alloc] initWithFrame:self.view.frame];
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    
    _dataUUID = dataUUID;
    _scaleRatio = 1.0;
    [self listenForAppTouches];
    // On iPhone an app fills the screen, or a half of the split screen;
    // windows don't float there.
    _isMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"] || LCWindowSnapManager.usesPhoneLayout;
    _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self];
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    // The window's menus keep these, so they hold the window weakly
    __weak typeof(self) weakSelf = self;
    self.windowMenuItems = @[
        [UIAction actionWithTitle:@"lc.multitask.copyPid".loc image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction * _Nonnull action) {
            UIPasteboard.generalPasteboard.string = @(weakSelf.appSceneVC.pid).stringValue;
        }],
        [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction * _Nonnull action) {
            AppSceneViewController *appSceneVC = weakSelf.appSceneVC;
            if ([PiPManager.shared isPiPWithVC:appSceneVC]) {
                [PiPManager.shared stopPiP];
            } else {
                [PiPManager.shared startPiPWithVC:appSceneVC];
            }
        }],
        [UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
            return [weakSelf scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:weakSelf.scaleRatio stepInterval:0.01];
        }]
    ];
    

    [self.navigationItem setTitleMenuProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions){
        return [weakSelf windowMenuTitled:[NSString stringWithFormat:@"PID: %d", weakSelf.pid]];
    }];
    
    // The window controls are the floating capsule alone; the title
    // bar carries no dots of its own (a second mini set flashed at
    // the corner while windows opened).

    // A cold window opens with the same full
    // morph Settings plays (2.0.0.116, Jonny:
    // SideStore/the box just flashed black, no
    // animation): it used to be added visible
    // full-screen with the guest's blank scene
    // showing, and only restores ever morphed.
    // Hide before the first frame can render,
    // then morph on the next runloop, once the
    // caller has placed the window (center,
    // split claims) — the desktop icon stays
    // on screen until the morph's first frame
    // covers it, so there is no black blink
    // and no gap either.
    self.view.hidden = YES;
    self.view.alpha = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!weakSelf || weakSelf.isAppTerminationRequested) return;
        // Already raised or minimized by another
        // path in between: that path owns it.
        if (weakSelf.zcIOSZoomAnimator || weakSelf.zcCloseMorphInFlight) return;
        if (!weakSelf.view.hidden) return;
        [weakSelf zcIOSZoomOpen];
    });

    return self;
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = 44;
    CGRect area = [self screenSafeArea];
    CGRect frame = CGRectMake(0, 0, MIN(LCWindowDefaultSize.width, area.size.width), MIN(LCWindowDefaultSize.height, area.size.height));
    CGPoint rootViewCenter = self.view.superview.center;
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        // save origin as normalized coordinates
        frame.origin.x /= maxFrame.size.width;
        frame.origin.y /= maxFrame.size.height;
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // Navigation bar
    UINavigationBar *navigationBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    navigationBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *navigationItem = [[UINavigationItem alloc] initWithTitle:self.title];
    navigationBar.items = @[navigationItem];
    // A quiet title bar, as on iPadOS: material, no hairline, a smaller title.
    UINavigationBarAppearance *barAppearance = [UINavigationBarAppearance new];
    [barAppearance configureWithDefaultBackground];
    barAppearance.backgroundEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    barAppearance.shadowColor = nil;
    barAppearance.titleTextAttributes = @{
        NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
    };
    navigationBar.standardAppearance = barAppearance;
    navigationBar.compactAppearance = barAppearance;
    navigationBar.scrollEdgeAppearance = barAppearance;
    
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.layer.masksToBounds = NO;
    self.view.layer.shadowColor = UIColor.blackColor.CGColor;
    self.view.layer.shadowOffset = CGSizeMake(0, LCWindowShadowOffsetY);
    self.view.layer.shadowRadius = LCWindowShadowRadius;

    self.navigationBar = navigationBar;
    self.navigationItem = navigationBar.items.firstObject;
    if (!self.navigationBar.superview) {
        [self.view addArrangedSubview:self.navigationBar];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view insertArrangedSubview:fixedPositionContentView atIndex:0];
    } else {
        [self.view addArrangedSubview:fixedPositionContentView];
    }
    [self.view sendSubviewToBack:fixedPositionContentView];
    
    self.contentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.layer.anchorPoint = self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [fixedPositionContentView addSubview:self.contentView];
    
    UIPanGestureRecognizer *moveGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

    // Resize handle (idea stolen from Notes debugging window)
    UIPanGestureRecognizer *resizeGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizeWindow:)];
    resizeGesture.minimumNumberOfTouches = 1;
    resizeGesture.maximumNumberOfTouches = 1;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(self.view.frame.size.width - navBarHeight, self.view.frame.size.height - navBarHeight, navBarHeight, navBarHeight)];
    self.resizeHandle.alpha = _isMaximized ? 0.0 : 1.0;
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    ((LCWindowView *)self.view).resizeHandle = self.resizeHandle;
    
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];

    LCWindowBorderView *borderView = [[LCWindowBorderView alloc] initWithFrame:self.view.bounds];
    [self.view insertSubview:borderView aboveSubview:_appSceneVC.view];
    self.borderView = borderView;

    // Along the top, over the strip the app keeps clear, the window drags
    // as iPadOS's windows drag by their tops.
    UIView *topStrip = [[UIView alloc] init];
    topStrip.backgroundColor = UIColor.clearColor;
    UIPanGestureRecognizer *stripMove = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    stripMove.maximumNumberOfTouches = 1;
    [topStrip addGestureRecognizer:stripMove];
    [self.view addSubview:topStrip];
    self.topStrip = topStrip;

    CGSize closedSize = LCControlsCurrentMetrics().closedSize;
    LCWindowControlsCapsule *capsule = [[LCWindowControlsCapsule alloc] initWithFrame:CGRectMake(0, 0, closedSize.width, closedSize.height)];
    __weak typeof(self) weakSelf = self;
    capsule.closeAction = ^{
        [weakSelf closeWindow];
    };
    capsule.minimizeAction = ^{
        [weakSelf minimizeWindow];
    };
    capsule.maximizeAction = ^{
        [weakSelf maximizeWindow];
    };
    capsule.placement = ^{
        [weakSelf placeWindowControls];
    };
    // A long press shows the window's menu, as on iPadOS.
    [capsule addInteraction:[[UIContextMenuInteraction alloc] initWithDelegate:self]];
    // Start hidden: the closed capsule's mini dots would otherwise
    // flash for a frame before the reveal expands the real controls.
    capsule.hidden = YES;
    capsule.alpha = 0;
    [self.view addSubview:capsule];
    self.capsule = capsule;
    [self.view bringSubviewToFront:self.resizeHandle];

    [self applyWindowStyleMaximized:_isMaximized];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    
    [self updateVerticalConstraints];
    [NSLayoutConstraint activateConstraints:@[
        [_appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    self.isObservingWindowBar = true;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(anotherWindowWasTouched:) name:LCWindowTouchedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(dismissWindowControls) name:LCVirtualWindowsTouchedOutsideNotification object:nil];
    [self updateOriginalFrame];
}

/// Rotation (2.0.0.121): a maximized
/// window takes the new size with the
/// transition itself, so the guest scene
/// re-frames in step instead of sitting
/// portrait-sized in a landscape screen.
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    if (!self.isMaximized || self.switcherBorrowed) return;
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:
        ^(id<UIViewControllerTransitionCoordinatorContext> context) {
        if (!weakSelf.view.superview) return;
        weakSelf.view.frame = weakSelf.view.superview.bounds;
        [weakSelf.view layoutIfNeeded];
    } completion:
        ^(id<UIViewControllerTransitionCoordinatorContext> context) {
        if (!weakSelf.view.superview) return;
        weakSelf.view.frame = weakSelf.view.superview.bounds;
        weakSelf.appSceneVC.view.clipsToBounds = YES;
        [weakSelf.appSceneVC updateFrameWithSettingsBlock:
            ^(UIMutableApplicationSceneSettings *settings) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        }];
        [weakSelf.view layoutIfNeeded];
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self placeWindowControls];
    // Landscape sync (2.0.0.121, Jonny: 横屏
    // 移位/拉伸/透桌面): this window's frame
    // is set by hand, so when the host scene
    // turns, nothing re-framed it — a
    // portrait 393x852 window sat in a
    // landscape 852x393 screen, offset,
    // stretched by the guest's own rotation
    // and showing the desktop around it.
    // A maximized window follows its
    // superview's bounds exactly, and the
    // guest scene settings follow at once.
    UIView *host = self.view.superview;
    if (host && self.isMaximized && !self.switcherBorrowed &&
        !self.zcIOSZoomAnimator && !self.zcCloseMorphInFlight &&
        !CGRectEqualToRect(self.view.frame, host.bounds)) {
        self.view.frame = host.bounds;
        self.appSceneVC.view.clipsToBounds = YES;
        __weak typeof(self) weakSelf = self;
        [self.appSceneVC updateFrameWithSettingsBlock:
            ^(UIMutableApplicationSceneSettings *settings) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        }];
        [self.view layoutIfNeeded];
    }
    // The guest activating can re-frame the
    // window mid-morph (2.0.0.116): the mask's
    // resting shape follows the new bounds, so
    // the landing is never clipped to the
    // frame the morph started from.
    [self zcSyncMorphMaskModel];
}


// Stolen from UIKitester
- (UIView *)scaleSliderViewWithTitle:(NSString *)title min:(CGFloat)minValue max:(CGFloat)maxValue value:(CGFloat)initialValue stepInterval:(CGFloat)step {
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    containerView.exclusiveTouch = YES;

    UIStackView *stackView = [[UIStackView alloc] init];
    stackView.axis = UILayoutConstraintAxisVertical;
    stackView.spacing = 0.0;
    stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [containerView addSubview:stackView];
    
    [NSLayoutConstraint activateConstraints:@[
        [stackView.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:10.0],
        [stackView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-8.0],
        [stackView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor constant:16.0],
        [stackView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor constant:-16.0]
    ]];
    
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    [stackView addArrangedSubview:label];
    
    _UIPrototypingMenuSlider *slider = [[_UIPrototypingMenuSlider alloc] init];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = initialValue;
    slider.stepSize = step;
    
    NSLayoutConstraint *sliderHeight = [slider.heightAnchor constraintEqualToConstant:40.0];
    sliderHeight.active = YES;
    
    [stackView addArrangedSubview:slider];
    
    [slider addTarget:self action:@selector(scaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    
    return containerView;
}

- (void)scaleSliderChanged:(_UIPrototypingMenuSlider *)slider {
    self.scaleRatio = slider.value;
    self.appSceneVC.scaleRatio = _scaleRatio;
    if(self.appSceneVC.usesHostingControllerAPI) {
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(_scaleRatio, _scaleRatio);
    } else {
        self.appSceneVC.contentView.layer.sublayerTransform = CATransform3DMakeScale(_scaleRatio, _scaleRatio, 1.0);
    }
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if(weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            [weakSelf applyWindowedInsetsToSettings:settings];
        }
    }];
}

/// Where this window's anchor icon sits, in the
/// superview's coordinates, for the C open/close
/// (2.0.0.50): the window grows out of this frame and
/// shrinks back into it. The anchor is the entry the
/// last operation came through (2.0.0.96, Jonny):
/// the desktop icon when the guest was opened or
/// restored from the desktop — inside its folder
/// while the folder is open, the folder's desktop
/// place once it has closed — and the dock icon when
/// it was minimized by the quick bar's home button or
/// restored from the dock. Both are computed live at
/// animation time, never from a recorded coordinate:
/// a desktop icon that isn't on the page showing
/// (opened from search, or the desktop has turned
/// away) anchors to the dock instead. The recorded
/// launch frame and a bottom-center frame are only
/// the last fallbacks when neither icon is showing.
- (CGRect)zcIconFrame {
    UIView *superview = self.view.superview;
    NSString *container = self.dataUUID ?: @"";
    BOOL anchorDock = [MultitaskDockManager anchorIsDockForContainer:container];
    // Recorded frame first (2.0.0.132, Jonny's log
    // 2026-12-27): the live frame read at close time
    // had drifted 17pt above the resting icon
    // (open anchor y=438.01, close live y=421.16)
    // because the desktop metrics move while a guest
    // is front, so every close landed above the
    // icon. The frame recorded at launch is the
    // resting icon itself — where the morph must
    // land. Live is only the fallback when nothing
    // was recorded, and the quick bar after that.
    if (!anchorDock && superview) {
        CGRect recorded = [MultitaskDockManager iconFrameForContainer:container];
        CGRect live = [MultitaskDockManager liveIconFrameForContainer:container];
        NSLog(@"[ZC] anchor recorded=%@ live=%@ dy=%.2f container=%@",
              NSStringFromCGRect(recorded), NSStringFromCGRect(live),
              CGRectIsEmpty(recorded) || CGRectIsEmpty(live) ? 0
                  : CGRectGetMidY(live) - CGRectGetMidY(recorded),
              container);
        if (!CGRectIsEmpty(recorded)) {
            return [superview convertRect:recorded fromView:nil];
        }
        if (!CGRectIsEmpty(live)) {
            return [superview convertRect:live fromView:nil];
        }
    }
    if (superview) {
        CGRect dockFrame = [MultitaskDockManager.shared iconFrameForAppUUID:container in:superview];
        NSLog(@"[ZC] anchor dock icon frame container=%@ frame=%@", container, NSStringFromCGRect(dockFrame));
        if (!CGRectIsNull(dockFrame) && !CGRectIsEmpty(dockFrame)) {
            return dockFrame;
        }
    }
    CGRect recorded = [MultitaskDockManager iconFrameForContainer:container];
    if (!CGRectIsEmpty(recorded) && superview) {
        return [superview convertRect:recorded fromView:nil];
    }
    CGSize size = superview ? superview.bounds.size : self.view.window.bounds.size;
    return CGRectMake(size.width / 2 - 32, size.height - 120, 64, 64);
}

/// iOS native-feel snapshot morph (2.0.0.112, Jonny:
/// .111 Material was too fast, no texture; he wants
/// the highest fidelity to native iOS; tightened
/// 2.0.0.113, Jonny: .112 dragged). Every app —
/// guest, SideStore — opens with spring response
/// 0.27/damping 1.0 (critical, no bounce) and
/// closes/minimizes with 0.30/1.0. Uniform scale
/// + crop, never non-uniform stretch; corner radius
/// springs independently in unscaled space; the
/// window stays opaque for the whole morph
/// (2.0.0.113): the .112 alpha crossfade ran over
/// the still-visible source icon on a separate
/// timing from the spring, so a semi-transparent
/// copy of the window sat over its own icon — the
/// double-layer ghost. Opaque and centered on the
/// icon at icon width, the window covers the icon
/// from the first frame and uncovers it only by
/// landing back on it; desktop
/// parallaxes slightly underneath. Host-side
/// transform/opacity/mask only; nothing is injected
/// into the guest. No usable anchor falls back to a
/// center scale-and-fade — never a black screen,
/// never a cover mask.
/// Independent corner-radius spring (2.0.0.112):
/// CASpringAnimation in unscaled space; retargeting
/// reads the presentation value so an interruption
/// continues from where the radius actually is.
- (void)zcSpringCornerRadiusTo:(CGFloat)target
                      response:(NSTimeInterval)response
                       damping:(CGFloat)damping {
    CALayer *presentation = self.view.layer.presentationLayer;
    CGFloat from = presentation ? presentation.cornerRadius
                                : self.view.layer.cornerRadius;
    [self.view.layer removeAnimationForKey:@"zcCornerRadius"];
    CASpringAnimation *spring =
        [CASpringAnimation animationWithKeyPath:@"cornerRadius"];
    spring.fromValue = @(from);
    spring.toValue = @(target);
    spring.mass = 1;
    spring.stiffness = pow(2 * M_PI / response, 2);
    spring.damping = 4 * M_PI * damping / response;
    spring.duration = spring.settlingDuration;
    spring.fillMode = kCAFillModeBoth;
    spring.removedOnCompletion = NO;
    self.view.layer.cornerRadius = target;
    [self.view.layer addAnimation:spring forKey:@"zcCornerRadius"];
}

- (void)zcStopIOSZoomAnimation {
    // Interruption continues from presentation values
    // (2.0.0.112), never snaps to identity mid-flight.
    CALayer *presentation = self.view.layer.presentationLayer;
    BOOL wasAnimating = self.zcIOSZoomAnimator != nil || self.zcCloseMorphInFlight;
    if (wasAnimating && presentation) {
        self.view.transform =
            CATransform3DGetAffineTransform(presentation.transform);
        self.view.alpha = presentation.opacity;
        self.view.layer.cornerRadius = presentation.cornerRadius;
    }
    if (self.zcIOSZoomAnimator) {
        [self.zcIOSZoomAnimator stopAnimation:YES];
        self.zcIOSZoomAnimator = nil;
    }
    self.zcCloseMorphInFlight = NO;
    [self.view.layer removeAllAnimations];
    if (!wasAnimating) {
        self.view.transform = CGAffineTransformIdentity;
        self.view.alpha = 1;
    }
    // The aspect mask and any morph overlay go
    // with the morph (2.0.0.116): a reversal
    // re-creates both for its own direction, and
    // nothing may stay clipped or covered at
    // rest. The overlay generation bump stands
    // any pending dismissal timer down.
    if (self.zcMorphMaskLayer) {
        [self.zcMorphMaskLayer removeAllAnimations];
        self.view.layer.mask = nil;
        self.zcMorphMaskLayer = nil;
    }
    ++self.zcOverlayGeneration;
    [self.zcSnapshotOverlay removeFromSuperview];
    self.zcSnapshotOverlay = nil;
    self.view.layer.masksToBounds = NO;
    [self applyWindowStyleMaximized:_isMaximized];
}

/// One spring for every morph channel
/// (2.0.0.116): transform (the animator),
/// corner radius, mask height and the
/// placeholder icon's counter-scale all run
/// the same response/damping, so they stay in
/// step frame for frame instead of drifting
/// on separate timings.
- (CASpringAnimation *)zcMorphSpringForKeyPath:(NSString *)keyPath
                                          from:(id)from
                                            to:(id)to
                                      response:(NSTimeInterval)response
                                       damping:(CGFloat)damping {
    CASpringAnimation *spring =
        [CASpringAnimation animationWithKeyPath:keyPath];
    spring.fromValue = from;
    spring.toValue = to;
    spring.mass = 1;
    spring.stiffness = pow(2 * M_PI / response, 2);
    spring.damping = 4 * M_PI * damping / response;
    spring.duration = spring.settlingDuration;
    spring.fillMode = kCAFillModeBoth;
    spring.removedOnCompletion = NO;
    return spring;
}

/// The mask's resting shape on the current
/// bounds (2.0.0.116): full window opening,
/// centered square closing.
- (void)zcSyncMorphMaskModel {
    CALayer *mask = self.zcMorphMaskLayer;
    if (!mask) return;
    CGSize size = self.view.bounds.size;
    CGFloat height = self.zcMorphMaskSquare ? size.width : size.height;
    mask.bounds = CGRectMake(0, 0, size.width, height);
    mask.position = CGPointMake(size.width / 2, size.height / 2);
}

/// Springs the visible rect's height between
/// square-at-the-icon and the full window
/// (2.0.0.116), centered, on the morph's own
/// spring: the frame interpolates into the
/// icon's square as one rect — top and bottom
/// edges travel with the left and right —
/// instead of a tall rectangle shrinking onto
/// a square icon and fading out over it.
/// Content is never stretched; the mask only
/// crops, and the crop is the middle slice
/// where the placeholder icon sits.
- (void)zcSpringMorphMaskToSquare:(BOOL)square
                           radius:(CGFloat)radius
                         response:(NSTimeInterval)response
                          damping:(CGFloat)damping {
    CGSize size = self.view.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    CGFloat fromHeight = square ? size.height : size.width;
    CGFloat toHeight = square ? size.width : size.height;
    CALayer *mask = [CALayer layer];
    mask.backgroundColor = UIColor.blackColor.CGColor;
    mask.cornerCurve = kCACornerCurveContinuous;
    mask.cornerRadius = radius;
    self.zcMorphMaskLayer = mask;
    self.zcMorphMaskSquare = square;
    [self zcSyncMorphMaskModel];
    self.view.layer.mask = mask;
    [mask addAnimation:[self zcMorphSpringForKeyPath:@"bounds.size.height"
                                                 from:@(fromHeight)
                                                   to:@(toHeight)
                                             response:response
                                              damping:damping]
                forKey:@"zcMorphMaskHeight"];
    // The mask's own radius rides the same
    // spring as the window layer's, from the
    // icon's radius to the window's (or back).
    CGFloat windowRadius = self.isMaximized
        ? LCMaximizedWindowCornerRadius : LCWindowCornerRadius;
    [mask addAnimation:[self zcMorphSpringForKeyPath:@"cornerRadius"
                                                 from:@(square ? windowRadius : radius)
                                                   to:@(square ? radius : windowRadius)
                                             response:response
                                              damping:damping]
                forKey:@"zcMorphMaskRadius"];
}

/// The no-snapshot placeholder (2.0.0.116,
/// Jonny: 无快照图标放大代替黑屏): the system
/// ground with the app's real icon centered,
/// as a launch screen reads. The icon starts
/// counter-scaled so that at the morph's
/// first frame it fills the square the way
/// the desktop icon does, then springs to its
/// resting size as the window grows — the
/// icon itself expands, linearly into the
/// window, never a black surface expanding.
/// Nil icon (cache miss) still gives the
/// ground and the app's name, never black.
- (UIView *)zcIconPlaceholderOverlayIconFromScale:(CGFloat)iconFromScale
                                        toScale:(CGFloat)iconToScale
                                       response:(NSTimeInterval)response
                                        damping:(CGFloat)damping
                                    clearGround:(BOOL)clearGround
                                       circular:(BOOL)circular {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Closing ground is clear (2.0.0.117,
    // Jonny: 退出闪黑或白): the system ground
    // fading in over the whole window was the
    // flash — white in light, black in dark.
    // Only the icon crossfades; every layer
    // under it keeps the app's own picture.
    overlay.backgroundColor = clearGround
        ? UIColor.clearColor : UIColor.systemBackgroundColor;
    overlay.userInteractionEnabled = NO;
    UIImage *icon = [MultitaskDockManager
        iconImageForContainer:self.dataUUID ?: @""
                      appName:self.title ?: @""];
    if (icon) {
        CGFloat iconSize = 96;
        UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
        iconView.frame = CGRectMake(
            (self.view.bounds.size.width - iconSize) / 2,
            (self.view.bounds.size.height - iconSize) / 2,
            iconSize, iconSize);
        iconView.autoresizingMask =
            UIViewAutoresizingFlexibleLeftMargin |
            UIViewAutoresizingFlexibleRightMargin |
            UIViewAutoresizingFlexibleTopMargin |
            UIViewAutoresizingFlexibleBottomMargin;
        // Into the quick bar the icon lands as
        // the bar's round icon, not the desktop's
        // square one (2.0.0.118, Jonny).
        iconView.layer.cornerRadius = circular
            ? iconSize / 2 : iconSize * 0.225;
        iconView.layer.cornerCurve = kCACornerCurveContinuous;
        iconView.clipsToBounds = YES;
        [overlay addSubview:iconView];
        // Pin to the overlay center with constraints
        // (2.0.0.127): frame+autoresizing let the
        // window stack layout shift the placeholder
        // icon above the card center on close
        // (Jonny's recording), so the landing read
        // above the desktop icon.
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [iconView.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
            [iconView.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
            [iconView.widthAnchor constraintEqualToConstant:iconSize],
            [iconView.heightAnchor constraintEqualToConstant:iconSize],
        ]];
        // The icon counter-scales against the
        // window (2.0.0.116): opening, it starts
        // large relative to the small square —
        // at icon proportion in it — and
        // settles to 1 (96pt) as the window
        // lands; closing, the reverse, ending
        // at icon proportion in the landing
        // square. Same spring either way.
        if (fabs(iconFromScale - iconToScale) > 0.01) {
            iconView.transform =
                CGAffineTransformMakeScale(iconToScale, iconToScale);
            [iconView.layer addAnimation:
                [self zcMorphSpringForKeyPath:@"transform.scale"
                                         from:@(iconFromScale)
                                           to:@(iconToScale)
                                     response:response
                                      damping:damping]
                                  forKey:@"zcPlaceholderIconScale"];
        }
    } else if (self.title.length) {
        UILabel *label = [[UILabel alloc] initWithFrame:overlay.bounds];
        label.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.text = self.title;
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
        label.textColor = UIColor.secondaryLabelColor;
        [overlay addSubview:label];
    }
    return overlay;
}

/// Crossfades the morph overlay out to the
/// live scene (2.0.0.116), once. A stale
/// generation — a newer morph owns the
/// overlay now — stands down.
- (void)zcDismissMorphOverlayAfter:(NSTimeInterval)delay
                        generation:(NSInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf || weakSelf.zcOverlayGeneration != generation) return;
        UIView *overlay = weakSelf.zcSnapshotOverlay;
        if (!overlay) return;
        [UIView animateWithDuration:0.14 delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{ overlay.alpha = 0; }
                         completion:^(BOOL finished) {
            [overlay removeFromSuperview];
            if (weakSelf.zcSnapshotOverlay == overlay) {
                weakSelf.zcSnapshotOverlay = nil;
            }
        }];
    });
}

/// The transform that puts the window exactly over its anchor
/// icon, plus the corner radius that reads as the icon's at
/// that scale. Identity when no anchor is usable.
- (CGAffineTransform)zcIOSZoomAnchorTransform:(CGFloat *)outRadius expand:(CGFloat)expand {
    CGRect anchor = [self zcIconFrame];
    CGSize size = self.view.bounds.size;
    if (CGRectIsEmpty(anchor) || size.width < 1 || size.height < 1 ||
        !self.view.superview) {
        if (outRadius) *outRadius = 28;
        return CGAffineTransformMakeScale(0.92, 0.92);
    }
    // Uniform scale + crop (2.0.0.112 native route):
    // never non-uniform stretch; masksToBounds crops
    // the tall window into the square icon shape.
    // Icon pre-expand (2.0.0.115, native frame
    // study): the icon first swells ~1.6x in
    // place, then morphs into the window. The
    // anchor transform starts at that swollen
    // size, not the resting icon size.
    // Landing is the icon graphic exactly
    // (2.0.0.117, Jonny: 落点偏上没对齐):
    // opening starts at the 1.6x pre-expand,
    // closing ends at 1.0x on the icon frame
    // itself — graphic only, no name row —
    // pixel-rounded so the square sits on
    // the icon, not half a point off it.
    CGFloat sx = MAX(anchor.size.width, 1) * expand / size.width;
    CGFloat sy = sx;
    CGPoint center = self.view.center;
    CGFloat scale = self.view.window.screen.scale ?: 3;
    CGFloat dx = round((CGRectGetMidX(anchor) - center.x) * scale) / scale;
    CGFloat dy = round((CGRectGetMidY(anchor) - center.y) * scale) / scale;
    if (outRadius) {
        // Radius morphs with width (2.0.0.115):
        // clamp(0.26 x window width, 13, 55) in
        // screen points, converted to unscaled
        // space for the layer.
        CGFloat screenRadius = MIN(55, MAX(13, anchor.size.width * expand * 0.26));
        *outRadius = screenRadius / MAX(sx, 0.01);
    }
    return CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy),
                                   CGAffineTransformMakeTranslation(dx, dy));
}

/// iOS spring timing (2.0.0.113): open 0.27/1.0,
/// close 0.30/1.0, critical, no bounce.
- (UIViewPropertyAnimator *)zcIOSZoomAnimatorWithResponse:(NSTimeInterval)response
                                            dampingRatio:(CGFloat)dampingRatio {
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc]
        initWithDampingRatio:dampingRatio
             initialVelocity:CGVectorMake(0, 0)];
    return [[UIViewPropertyAnimator alloc] initWithDuration:response
                                             timingParameters:timing];
}

/// Desktop parallax (2.0.0.113): the Home Screen
/// layer shrinks to 0.97 on a 0.45/0.95 spring under
/// the opening window (.112's 0.94 on 0.7/0.88 was
/// plainly visible and lingered).
- (void)zcPostDesktopParallax:(BOOL)active {
    // The desktop scales about this window's
    // anchor icon (2.0.0.121): scaling about
    // the screen center pushed the target
    // icon away from its resting place while
    // the morph landed on the resting place,
    // so every close read as landing offset
    // from the icon. Anchor point in window
    // coordinates; the desktop turns it into
    // its scale anchor.
    NSMutableDictionary *info = [@{@"active": @(active)} mutableCopy];
    if (self.view.superview && self.view.window) {
        CGRect anchor = [self zcIconFrame];
        if (!CGRectIsEmpty(anchor)) {
            CGPoint center = CGPointMake(CGRectGetMidX(anchor),
                                         CGRectGetMidY(anchor));
            center = [self.view.superview convertPoint:center toView:nil];
            info[@"anchorX"] = @(center.x);
            info[@"anchorY"] = @(center.y);
        }
    }
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"ZCDesktopParallax"
                      object:nil
                    userInfo:info];
}

/// Opens/restores with the iOS zoom morph — the
/// same complete animation Settings plays
/// (2.0.0.116, Jonny: SideStore/the box must
/// open like Settings, not flash black). Cold
/// windows take this path from init now, not
/// only restores. Opaque from the first frame
/// at the icon, expanding as one rect: the
/// .115 alpha hold (transparent for 0.17s,
/// then fade) hid the spring's fast body, so
/// the window simply appeared full-screen —
/// no morph was ever felt, and a cold guest's
/// blank scene showed black behind the fade.
/// What expands is never the blank scene: the
/// last snapshot when there is one, else the
/// icon placeholder, else the live scene of a
/// warm window. The overlay crossfades out
/// only once the guest has connected (cold)
/// or the morph has landed (warm), with a
/// failsafe so it can never cover a live app.
- (void)zcIOSZoomOpen {
    ++self.zcAnimationGeneration;
    NSInteger generation = self.zcAnimationGeneration;
    [self zcStopIOSZoomAnimation];
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.foreground = YES;
    }];
    if (self.isStashed) {
        [self unstashAnimated:NO];
    }
    CGFloat radius = 28;
    CGAffineTransform from = [self zcIOSZoomAnchorTransform:&radius expand:1.6];
    BOOL dockAnchor = [MultitaskDockManager
        anchorIsDockForContainer:self.dataUUID ?: @""];
    if (dockAnchor) {
        // Out of the quick bar's round icon
        // (2.0.0.118): mask/window radius is the
        // half width, a true circle at the icon.
        radius = self.view.bounds.size.width / 2;
    }
    CGFloat fromScale = hypot(from.a, from.c);
    self.view.hidden = NO;
    self.view.transform = from;
    self.view.alpha = 1;
    BOOL cold = self.pid <= 0;
    UIView *snapshot = self.dataUUID ? ZCGuestSnapshots[self.dataUUID] : nil;
    UIView *overlay = nil;
    if (snapshot) {
        // Expand the last picture (2.0.0.115).
        overlay = snapshot;
        overlay.frame = CGRectInset(self.view.bounds, -2, -2);
        overlay.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        overlay.clipsToBounds = YES;
    } else if (cold) {
        // No snapshot: the icon expands instead
        // of a black screen (2.0.0.116).
        // Exact icon proportion (2.0.0.121):
        // 96pt placeholder x counter-scale x
        // window scale must equal the anchor
        // icon's expanded size, i.e.
        // counter-scale = windowWidth / 96.
        // The old 0.60/fromScale rendered the
        // icon ~4% small of the landing square.
        CGFloat iconStart = MIN(5.0, MAX(1.0,
            self.view.bounds.size.width / 96.0));
        // Icon grows outward with the window
        // (2.0.0.132, Jonny: 打开图标缩放反了):
        // ending at 1.0 made the icon shrink
        // 109pt→96pt while the window expanded.
        // 1.6 ends it at ~154pt, growing the
        // whole way as native does.
        overlay = [self zcIconPlaceholderOverlayIconFromScale:iconStart
                                                      toScale:1.6
                                                     response:0.42
                                                      damping:0.86 clearGround:NO
                                                     circular:dockAnchor];
    }
    if (overlay) {
        overlay.alpha = 1;
        [self.view addSubview:overlay];
        self.zcSnapshotOverlay = overlay;
        NSInteger overlayGeneration = ++self.zcOverlayGeneration;
        if (cold) {
            // Held until the guest connects —
            // didInitialize dismisses it — with
            // a failsafe if that never comes
            // (error path, dead guest): the
            // placeholder must not sit over
            // the terminated screen or an alert.
            [self zcDismissMorphOverlayAfter:1.6
                                  generation:overlayGeneration];
        } else {
            // Warm: the live scene is under the
            // snapshot already; crossfade as
            // the morph lands.
            [self zcDismissMorphOverlayAfter:0.34
                                  generation:overlayGeneration];
        }
    }
    self.view.layer.masksToBounds = YES;
    self.view.layer.cornerRadius = radius;
    self.view.layer.shadowOpacity = 0;
    // Square at the icon, full window at rest,
    // on the morph's spring (2.0.0.116): all
    // four edges travel together.
    [self zcSpringMorphMaskToSquare:NO
                             radius:radius
                           response:0.42
                            damping:0.86];
    // The traffic lights ride inside the window
    // only (2.0.0.114, Jonny's recording: dots
    // alone on a black screen while the guest
    // scene was still blank, and dots over the
    // desktop as the window shrank). The capsule
    // stays hidden for the whole morph — one less
    // glass layer compositing over the masked
    // window, too — and updateWindowControls-
    // Visibility brings it back on landing.
    self.capsule.hidden = YES;
    self.capsule.alpha = 0;
    UIViewPropertyAnimator *animator = [self zcIOSZoomAnimatorWithResponse:0.42 dampingRatio:0.86];
    self.zcIOSZoomAnimator = animator;
    __weak typeof(self) weakSelf = self;
    [animator addAnimations:^{
        weakSelf.view.transform = CGAffineTransformIdentity;
    }];
    // Corner radius springs independently in unscaled
    // space with timed retarget (native route), to the
    // window's real radius — no copied constants.
    [self zcSpringCornerRadiusTo:(self.isMaximized
        ? LCMaximizedWindowCornerRadius : LCWindowCornerRadius)
                        response:0.42 damping:0.86];
    [self zcPostDesktopParallax:YES];
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"ZCKeepScreenAwakeRefresh" object:nil];
    [animator addCompletion:^(UIViewAnimatingPosition finalPosition) {
        if (generation != weakSelf.zcAnimationGeneration) return;
        weakSelf.zcIOSZoomAnimator = nil;
        // Landing removes the mask but not a
        // cold placeholder still waiting for
        // its guest (2.0.0.116): stop would
        // take the overlay with it and flash
        // the blank scene the placeholder was
        // covering. Detach it across the stop.
        UIView *held = weakSelf.zcSnapshotOverlay;
        NSInteger heldGeneration = weakSelf.zcOverlayGeneration;
        weakSelf.zcSnapshotOverlay = nil;
        [weakSelf zcStopIOSZoomAnimation];
        weakSelf.zcSnapshotOverlay = held;
        // The stop bumped the generation; the
        // held overlay's dismissal timer is
        // still the live one.
        weakSelf.zcOverlayGeneration = heldGeneration;
        weakSelf.view.hidden = NO;
        weakSelf.view.alpha = 1;
        // Landed: the controls belong to the
        // window again (2.0.0.114).
        [weakSelf updateWindowControlsVisibility];
    }];
    [animator startAnimation];
    NSLog(@"[ZC] ios-zoom open container=%@ response=0.42 damping=0.86 cold=%d overlay=%d", self.dataUUID, cold, overlay != nil);
}

/// Closes/minimizes with the iOS zoom morph,
/// then runs `completion` (hide into the dock, or
/// terminate). Already hidden: completion runs at once.
/// The visible rect interpolates into the
/// source icon's square (2.0.0.116, Jonny:
/// 最小化回来源线性衔接成图标）: mask height,
/// transform and corner radius share one
/// spring, and the icon placeholder crossfades
/// in over the last stretch, so the landing
/// square already reads as the icon before
/// the hide hands over to the real one —
/// never a tall rectangle shrinking onto a
/// square and vanishing.
- (void)zcIOSZoomCloseWithCompletion:(void (^)(void))completion {
    ++self.zcAnimationGeneration;
    NSInteger generation = self.zcAnimationGeneration;
    if (self.view.hidden) {
        [self zcStopIOSZoomAnimation];
        // Already hidden still owes the desktop
        // its scale back (2.0.0.114): every other
        // leaving path posts this, and a missed
        // one left the desktop resting scaled.
        [self zcPostDesktopParallax:NO];
        if (completion) completion();
        return;
    }
    [self zcStopIOSZoomAnimation];
    self.view.alpha = 1;
    // Snapshot for the next cold open (2.0.0.115):
    // the live picture now, before the morph.
    // afterScreenUpdates:NO — no render pass, no
    // hitch on the close.
    if (self.view.bounds.size.width > 1) {
        // snapshotView, not renderInContext: the
        // guest scene is a remote layer and
        // renderInContext captures it blank.
        UIView *shot = [self.view snapshotViewAfterScreenUpdates:NO];
        ZCStoreGuestSnapshot(self.dataUUID, shot);
    }
    CGFloat radius = 28;
    CGAffineTransform to = [self zcIOSZoomAnchorTransform:&radius expand:1.0];
    BOOL dockAnchor = [MultitaskDockManager
        anchorIsDockForContainer:self.dataUUID ?: @""];
    if (dockAnchor) {
        // Into the quick bar it becomes a circle
        // (2.0.0.118, Jonny: 缩放到快捷栏应为
        // 圆形，别延续桌面的方形).
        radius = self.view.bounds.size.width / 2;
    }
    CGFloat toScale = hypot(to.a, to.c);
    self.view.layer.masksToBounds = YES;
    self.view.layer.shadowOpacity = 0;
    // Full window to square at the icon, on
    // the morph's spring (2.0.0.116).
    [self zcSpringMorphMaskToSquare:YES
                             radius:radius
                           response:0.48
                            damping:0.88];
    // The icon the content becomes (2.0.0.116):
    // faded in over the last stretch while the
    // rect is already near-square, so content
    // and icon hand over inside the same
    // shrinking rect. Counter-scaled in
    // reverse: it starts at resting size and
    // grows relative to the window, ending at
    // icon proportion in the landing square.
    CGFloat iconEnd = MIN(5.0, MAX(1.0,
        self.view.bounds.size.width / 96.0));
    UIView *overlay = [self zcIconPlaceholderOverlayIconFromScale:1.0
                                                          toScale:iconEnd
                                                         response:0.48
                                                          damping:0.88 clearGround:YES
                                                          circular:dockAnchor];
    overlay.alpha = 0;
    [self.view addSubview:overlay];
    self.zcSnapshotOverlay = overlay;
    ++self.zcOverlayGeneration;
    // No traffic lights on the shrinking picture
    // (2.0.0.114): they return with the window
    // when it next lands.
    self.capsule.hidden = YES;
    self.capsule.alpha = 0;
    // Transform on the morph's own CASpring
    // (2.0.0.126): from the presentation
    // transform, so interrupting an open
    // reverses from where the window stands.
    // Model lands on the anchor transform at
    // once; the spring carries the picture
    // there on the same curve as the mask
    // height, corner radius, icon
    // counter-scale and desktop settle.
    __weak typeof(self) weakSelf = self;
    CALayer *presentation = self.view.layer.presentationLayer;
    CATransform3D fromTransform = presentation
        ? presentation.transform : CATransform3DIdentity;
    self.zcCloseMorphInFlight = YES;
    self.view.transform = to;
    [self.view.layer addAnimation:
        [self zcMorphSpringForKeyPath:@"transform"
                                 from:[NSValue valueWithCATransform3D:fromTransform]
                                   to:[NSValue valueWithCATransform3D:
                                       CATransform3DMakeAffineTransform(to)]
                             response:0.48
                              damping:0.88]
                           forKey:@"zcCloseTransform"];
    // Landing handover (2.0.0.116): the icon
    // crossfades in as the rect nears the
    // icon, then the whole square fades the
    // last step onto the real icon under it.
    // The handover waits for the landing
    // (2.0.0.126, Jonny: 落点靠上): the old
    // fade was scheduled at 0.54 but the
    // animator completed and hid the window
    // at 0.48, so the fade never played and
    // the last visible frame was the spring
    // still travelling above the icon. Icon
    // in at 0.34, the square fades at 0.46 —
    // the 0.48/0.88 spring is within a point
    // of the anchor there, desktop icon
    // settled under it — and the hide lands
    // after the fade, at 0.58.
    [UIView animateWithDuration:0.14 delay:0.34
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ overlay.alpha = 1; }
                     completion:nil];
    [UIView animateWithDuration:0.10 delay:0.52
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ weakSelf.view.alpha = 0; }
                     completion:nil];
    [self zcSpringCornerRadiusTo:radius
                        response:0.48 damping:0.88];
    [self zcPostDesktopParallax:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.64 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != weakSelf.zcAnimationGeneration) return;
        [weakSelf zcStopIOSZoomAnimation];
        // Stop restores alpha 1 (2.0.0.117):
        // re-zero in the same runloop, before
        // any frame can show the full window
        // flashing black/white over the desktop.
        weakSelf.view.alpha = 0;
        if (completion) completion();
    });
    CGRect zcAnchor = [self zcIconFrame];
    NSLog(@"[ZC] ios-zoom close container=%@ response=0.48 damping=0.88 anchor=%@ iconCenter=%@ center=%@ bounds=%@ maskH=%.1f windowH=%.1f m11=%.4f m22=%.4f anchorPoint=%@ superview=%@",
          self.dataUUID,
          NSStringFromCGRect(zcAnchor),
          NSStringFromCGPoint(CGPointMake(CGRectGetMidX(zcAnchor),
                                          CGRectGetMidY(zcAnchor))),
          NSStringFromCGPoint(self.view.center),
          NSStringFromCGRect(self.view.bounds),
          self.zcMorphMaskLayer.bounds.size.height,
          self.view.bounds.size.height,
          to.a, to.d,
          NSStringFromCGPoint(self.view.layer.anchorPoint),
          NSStringFromCGRect(self.view.superview.bounds));
}

- (void)closeWindow {
    if (_isAppTerminationRequested) return;
    _isAppTerminationRequested = true;
    if (self.dockFlyer) {
        [self.dockFlyer removeFromSuperview];
        self.dockFlyer = nil;
    }
    __weak typeof(self) weakSelf = self;
    [self zcIOSZoomCloseWithCompletion:^{
        weakSelf.view.hidden = YES;
        if ([weakSelf.appSceneVC isAppRunning]) {
            [weakSelf.appSceneVC terminate];
        } else {
            [weakSelf appSceneVCAppDidExit:weakSelf.appSceneVC];
        }
    }];
}

- (void)closeWindowInstant {
    if (_isAppTerminationRequested) return;
    _isAppTerminationRequested = true;
    if (self.dockFlyer) {
        [self.dockFlyer removeFromSuperview];
        self.dockFlyer = nil;
    }
    ++self.zcAnimationGeneration;
    [self zcStopIOSZoomAnimation];
    self.view.hidden = YES;
    if ([self.appSceneVC isAppRunning]) {
        [self.appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [MultitaskDockManager recordAnchorIsDock:YES forContainer:self.dataUUID ?: @""];
    if (self.dockFlyer) {
        [self.dockFlyer removeFromSuperview];
        self.dockFlyer = nil;
    }
    __weak typeof(self) weakSelf = self;
    [self zcIOSZoomCloseWithCompletion:^{
        [weakSelf hideInDock];
    }];
}

- (void)minimizeWindowWithoutAnimation {
    // No early return when already hidden (2.0.0.113):
    // the card switcher's go-home restores its cards
    // already hidden, and this call is the bookkeeping
    // that follows — anchor, desktop parallax off,
    // tucked behind the others. Every step is safe on
    // a hidden window.
    // Into the dock as minimizeWindow goes, anchor and
    // all, but with no picture shrinking after it
    // (2.0.0.97): the card switcher switching apps
    // already animated the cards, and the anchor
    // shrink stacked on it read as a second animation
    // out of the quick bar's corner. Internal one-stage
    // switches keep this direct path; a user minimize
    // plays the iOS zoom morph above.
    [MultitaskDockManager recordAnchorIsDock:YES forContainer:self.dataUUID ?: @""];
    ++self.zcAnimationGeneration;
    if (self.dockFlyer) {
        [self.dockFlyer removeFromSuperview];
        self.dockFlyer = nil;
    }
    [self zcStopIOSZoomAnimation];
    [self zcPostDesktopParallax:NO];
    [self hideInDock];
}

/// Hides the window as it goes into the dock, and sends it behind the
/// others, so the dock brings it back in front.
- (void)hideInDock {
    self.view.hidden = YES;
    [self.view.superview sendSubviewToBack:self.view];
    // A tucked-away window comes back out while it's hidden, so it shows on
    // screen when the multitask dock brings it back.
    if (self.isStashed) {
        [self unstashAnimated:NO];
    }
    // The guest scene stays in the foreground while its
    // window is tucked away (2.0.0.82): .21 sent it to the
    // background to save power, but a backgrounded
    // LiveProcess guest holds no assertion, so iOS killed
    // it after a while and the window came back dead
    // (Jonny 2026-12-22). Keeping the scene foreground is
    // what kept guests alive before .21; the window is
    // hidden, so nothing renders on screen.
    NSLog(@"[ZC] guest minimized, scene kept foreground bundle=%@", self.appSceneVC.bundleId);
    // 屏幕常亮 follows the window in front (2.0.0.58).
    [NSNotificationCenter.defaultCenter postNotificationName:@"ZCKeepScreenAwakeRefresh" object:nil];
}

- (void)restoreFromDock {
    [self zcIOSZoomOpen];
}

- (void)restoreWithoutAnimation {
    // The card already expanded into this window's
    // place (2.0.0.97): showing it is all that is
    // left, with no second grow out of the anchor
    // icon stacked on the card's expansion. The
    // scene returns to the foreground with its
    // window, as restoreFromDock's does.
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.foreground = YES;
    }];
    ++self.zcAnimationGeneration;
    if (self.dockFlyer) {
        [self.dockFlyer removeFromSuperview];
        self.dockFlyer = nil;
    }
    [self zcStopIOSZoomAnimation];
    [self zcPostDesktopParallax:NO];
    // The card landed it at rest (2.0.0.116):
    // no morph residue — a close interrupted
    // mid-fade must not restore half-shrunk
    // and half-transparent.
    self.view.transform = CGAffineTransformIdentity;
    self.view.alpha = 1;
    self.view.hidden = NO;
    if (self.isStashed) {
        [self unstashAnimated:NO];
    }
    [self updateWindowControlsVisibility];
}

- (void)restoreFromDockWithDuration:(NSTimeInterval)duration {
    // iOS zoom open is a fixed spring (2.0.0.112); the
    // caller's duration no longer tunes it.
    (void)duration;
    [self zcIOSZoomOpen];
}

/// How much to shrink the window for it to fit in `rect`.
- (CGFloat)scaleIntoRect:(CGRect)rect {
    CGSize size = self.view.bounds.size;
    return MIN(rect.size.width, rect.size.height) / MAX(MAX(size.width, size.height), 1);
}

- (void)minimizeWindowPiP {
    // No closing animation (2.0.0.50).
    self.view.hidden = YES;
    self.capsule.hidden = YES;
    self.capsule.alpha = 0;
    [self zcPostDesktopParallax:NO];
}

- (void)unminimizeWindowPiP {
    // No opening animation (2.0.0.50).
    self.view.alpha = 1;
    self.view.hidden = NO;
}

- (void)maximizeWindow {
    // Out of an iPhone split screen it fills the screen; otherwise it
    // toggles between full screen and a floating window, on iPhone as
    // on iPad. The split screen itself starts from the quick bar.
    if (self.isPhoneSplit) {
        [LCWindowSnapManager.shared makeFullScreenFromPhoneSplit:self];
        return;
    }
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        // The title bar comes back as the window shrinks, not after.
        self.isMaximized = NO;
        [self updateVerticalConstraints];
        // No scaling animation (2.0.0.50): the frame
        // and settings land at once.
        self.view.frame = newFrame;
        [self applyWindowStyleMaximized:NO];
        self.resizeHandle.alpha = 1;
        [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
        [self.view layoutIfNeeded];
        [self updateMaximizeControl];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        if (self.isStashed) {
            [self unstashAnimated:NO];
        }
        if (self.snapSlot != LCWindowSnapSlotNone) {
            // Full screen takes the window out of its half. Leaving full
            // screen brings it back as it was before it snapped.
            CGRect before = self.frameBeforeSnap;
            [LCWindowSnapManager.shared releaseWindow:self];
            if (!CGRectIsEmpty(before)) {
                [self updateOriginalFrameFromFrame:before];
            }
        } else {
            [self updateOriginalFrame];
        }
        // No scaling animation (2.0.0.50).
        self.isMaximized = YES;
        [self updateVerticalConstraints];
        [self applyWindowStyleMaximized:YES];
        self.resizeHandle.alpha = 0;
        [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
        [self.view layoutIfNeeded];
        [self updateMaximizeControl];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    BOOL skipTerminationScreen = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    BOOL isManual = _isAppTerminationRequested;
    if(isManual || skipTerminationScreen) {

        // The dead window lets go of touches at once
        // (2.0.0.69): a maximized corpse still hit-tests
        // full-screen and swallows every desktop touch
        // until its fade finishes — the desktop looked
        // alive but answered nothing after a guest crash.
        self.view.userInteractionEnabled = NO;

        MultitaskDockManager *dock = [MultitaskDockManager shared];
        // Identity-checked (2.0.0.27): this window's late exit
        // must not drop a relaunched window's entry for the
        // same container.
        [dock removeRunningApp:self.dataUUID view:self.view];
        [LCWindowSnapManager.shared releaseWindow:self];
        [self stopListeningForAppTouches];
        
        // Direct removal (2.0.0.105): no shrink/fade
        // on close; the window leaves at once.
        [self.view.layer removeAllAnimations];
        self.view.transform = CGAffineTransformIdentity;
        [self.view removeFromSuperview];
        [self stopObservingWindowBar];
        [self willMoveToParentViewController:nil];
        [self removeFromParentViewController];
        
        if(skipTerminationScreen) {
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:self.appSceneVC.bundleId dataUUID:self.dataUUID isManualTermination:isManual];
        }
    } else {
        // The terminated label goes on top, visible,
        // and the dead guest surface stops taking
        // touches (2.0.0.69): at index 0 the label sat
        // under the corpse's scene view — invisible,
        // and the window could not be closed.
        self.contentView.userInteractionEnabled = NO;
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        [self.view addSubview:label];
        // The window controls come forward so the
        // window can be closed by hand.
        [self.view bringSubviewToFront:self.navigationBar];
        [self revealWindowControls];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (error) {
            // The cold-open placeholder must not
            // cover the error path (2.0.0.116).
            ++self.zcOverlayGeneration;
            [self.zcSnapshotOverlay removeFromSuperview];
            self.zcSnapshotOverlay = nil;
        } else if (self.zcSnapshotOverlay) {
            // The guest connected (2.0.0.116):
            // give its first frame a beat, then
            // crossfade the snapshot/icon
            // placeholder out to the live scene.
            // This, not a fixed timer, is what
            // ends the cold-open cover — a slow
            // guest keeps its icon instead of
            // flashing black at 0.41s.
            [self zcDismissMorphOverlayAfter:0.18
                                  generation:self.zcOverlayGeneration];
        }
        if(error) {
            [vc appTerminationCleanUp];
            // The launch waiting on this window ends with the error, rather
            // than waiting forever and leaving the app marked as running.
            if (self.pidAvailableHandler) {
                self.pidAvailableHandler(nil, error);
                self.pidAvailableHandler = nil;
                // The launch shows the error itself.
                return;
            }
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = error.localizedDescription;
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            self.pid = vc.pid;
            // The guest connected: clear its relaunch cap
            // once it has survived thirty seconds
            // (2.0.0.33). The virtual window never cleared
            // it before, so two deaths capped auto-relaunch
            // for good.
            [MultitaskRelaunchManager noteGuestConnectedWithDataUUID:self.dataUUID pid:vc.pid];
            [self updateOriginalFrame];
            if (self.pidAvailableHandler) {
                self.pidAvailableHandler(@(self.pid), nil);
                self.pidAvailableHandler = nil;
            }
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        settings.interfaceOrientation = baseSettings.interfaceOrientation;
        settings.deviceOrientation = baseSettings.deviceOrientation;
        settings.foreground = YES;
        
        if(self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }
        CGRect newFrame = CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.height - self.navigationBar.frame.size.height/self.scaleRatio);
        
        if(UIInterfaceOrientationIsLandscape(baseSettings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = CGRectMake(0, 0, newFrame.size.width, newFrame.size.height);
        }
    }];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [change[NSKeyValueChangeNewKey] boolValue];
        // The window controls stay in the leading corner either way.
        if(bottomWindowBar) {
            [self.view addArrangedSubview:self.navigationBar];
        } else {
            [self.view insertArrangedSubview:self.navigationBar atIndex:0];
        }
        
        [self updateVerticalConstraints];
        
        if(_isMaximized) {
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [self updateMaximizedFrameWithSettings:settings];
            }];
        } else {
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [self applyWindowedInsetsToSettings:settings];
            }];
        }
        [self.view layoutIfNeeded];
    }];
}

- (void)stopObservingWindowBar {
    // The exit callback can run twice for one window
    if(!self.isObservingWindowBar) return;
    self.isObservingWindowBar = false;
    [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
}

- (void)dealloc {
    [self stopObservingWindowBar];
    [self stopListeningForAppTouches];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

/// A touch on the app itself goes straight to it, past this window, so the
/// app says so with a notification named for its container (see
/// UIKit+GuestHooks.m), and the window comes to the front for it.
- (void)listenForAppTouches {
    NSString *name = [NSString stringWithFormat:@"%s%@", LC_WINDOW_TOUCHED_NOTIFICATION_PREFIX, self.dataUUID];
    __weak typeof(self) weakSelf = self;
    int token = 0;
    uint32_t status = notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int receivedToken) {
        [weakSelf appWasTouched];
    });
    if (status == NOTIFY_STATUS_OK) {
        self.touchNotifyToken = token;
        self.isListeningForAppTouches = YES;
    }
}

- (void)stopListeningForAppTouches {
    if (!self.isListeningForAppTouches) {
        return;
    }
    self.isListeningForAppTouches = NO;
    notify_cancel(self.touchNotifyToken);
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    // A half of an iPhone split screen stays put: it leaves through the
    // green dot or the divider, not by being dragged out (the split
    // manager's release would leave its slot set under the finger).
    if(_isMaximized || self.isPhoneSplit) return;
    UIView *hostView = self.view.superview;
    if (!hostView) return;
    LCWindowSnapManager *snapManager = LCWindowSnapManager.shared;
    CGPoint finger = [sender locationInView:hostView];

    self.isBeingDragged = sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateChanged;
    if (sender.state == UIGestureRecognizerStateBegan) {
        [self.capsule setExpanded:NO animated:YES];
        CGRect start = self.view.frame;
        if (self.isStashed) {
            start = [self frameOutOfStash:self.view.frame];
            [self leaveStashForDrag];
        }
        if (self.snapSlot != LCWindowSnapSlotNone) {
            [self leaveSnapUnderFinger:finger];
            start = self.view.frame;
        }
        self.frameAtDragStart = start;
    }

    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];
    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);

    switch (sender.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            // No snap preview on iPhone: a floating window there doesn't
            // snap into a half (the halves are the split screen's).
            if (!LCWindowSnapManager.usesPhoneLayout) {
                [snapManager showPreviewForWindow:self fingerLocation:finger];
            }
            [self updateOriginalFrame];
            break;
        case UIGestureRecognizerStateEnded:
            [snapManager hidePreview];
            [self finishMoveWithFinger:finger velocity:[sender velocityInView:hostView]];
            break;
        default:
            [snapManager hidePreview];
            [self updateOriginalFrame];
            break;
    }
}

/// Where a window goes as the drag that moves it ends: into a half when the
/// finger is at an edge that snaps, into the side when it's flung there or
/// is mostly past it, or it stays where it was let go.
- (void)finishMoveWithFinger:(CGPoint)finger velocity:(CGPoint)velocity {
    LCWindowSnapManager *snapManager = LCWindowSnapManager.shared;
    BOOL isFlungSideways = fabs(velocity.x) > LCStashFlingVelocity && fabs(velocity.x) > fabs(velocity.y) * 1.5;
    LCWindowSnapSlot slot = [snapManager slotForFingerLocation:finger inView:self.view.superview];
    // On iPhone the halves belong to the split screen, so a floating
    // window let go at an edge stays floating (or tucks into the side).
    if (slot != LCWindowSnapSlotNone && !isFlungSideways && !LCWindowSnapManager.usesPhoneLayout) {
        self.frameBeforeSnap = self.frameAtDragStart;
        [snapManager snapWindow:self toSlot:slot];
        return;
    }
    NSInteger side = [self stashSideForVelocity:velocity flung:isFlungSideways];
    if (side != 0) {
        [self stashIntoLeftSide:side < 0];
        return;
    }
    [self updateOriginalFrame];
}

/// Takes a snapped window out of its half as a drag begins: back at the size
/// it had, under the finger at the same point along its title bar.
- (void)leaveSnapUnderFinger:(CGPoint)finger {
    CGRect snapped = self.view.frame;
    CGSize size = CGRectIsEmpty(self.frameBeforeSnap) ? snapped.size : self.frameBeforeSnap.size;
    [LCWindowSnapManager.shared releaseWindow:self];
    CGFloat along = snapped.size.width > 0 ? (finger.x - CGRectGetMinX(snapped)) / snapped.size.width : 0.5;
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    CGFloat y = bottomWindowBar ? CGRectGetMaxY(snapped) - size.height : CGRectGetMinY(snapped);
    self.view.frame = CGRectMake(finger.x - along * size.width, y, size.width, size.height);
}

/// Resizes the window from its bottom-right corner, which stays under the
/// finger, down to iPadOS's smallest window and out to the screen's safe
/// area. The top-left corner stays where it is.
- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized || self.snapSlot != LCWindowSnapSlotNone) return;
    UIView *hostView = self.view.superview;
    if (!hostView) return;
    if (sender.state == UIGestureRecognizerStateBegan) {
        [self.capsule setExpanded:NO animated:YES];
        self.frameAtResizeStart = self.view.frame;
    }

    CGPoint translation = [sender translationInView:hostView];
    CGRect start = self.frameAtResizeStart;
    CGRect area = [self screenSafeArea];
    CGSize minimum = [self minimumWindowSize];
    // A window already past the edge doesn't shrink as it's grabbed.
    CGFloat maximumWidth = MAX(MAX(CGRectGetMaxX(area) - CGRectGetMinX(start), start.size.width), minimum.width);
    CGFloat maximumHeight = MAX(MAX(CGRectGetMaxY(area) - CGRectGetMinY(start), start.size.height), minimum.height);
    CGRect frame = start;
    frame.size.width = MIN(MAX(start.size.width + translation.x, minimum.width), maximumWidth);
    frame.size.height = MIN(MAX(start.size.height + translation.y, minimum.height), maximumHeight);
    self.view.frame = frame;
    [self updateOriginalFrame];
}

/// iPadOS's smallest window, or the screen's safe area where that's smaller.
- (CGSize)minimumWindowSize {
    CGRect area = [self screenSafeArea];
    return CGSizeMake(MIN(LCWindowMinimumSize.width, area.size.width), MIN(LCWindowMinimumSize.height, area.size.height));
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // A touch anywhere on the window but its controls closes them, as a
    // touch on the app does.
    LCWindowControlsCapsule *capsule = self.capsule;
    for (UITouch *touch in touches) {
        if (capsule.hidden || ![capsule pointInside:[touch locationInView:capsule] withEvent:event]) {
            [self dismissWindowControls];
            break;
        }
    }
    [self raiseForTouch];
}

/// Brings the window to the front for a touch on it, on its title bar or on
/// the app itself, without bringing a tucked-away window back out: its tab's
/// own tap and drag do that.
- (void)raiseForTouch {
    if (self.view.hidden || !self.view.superview) {
        return;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:LCWindowTouchedNotification object:self];
    // Reading the host view brings it back above the Home Screen first, in
    // case something the Home Screen drew since covered the windows.
    [MultitaskDockManager.shared windowHostingView];
    UIView *hostView = self.view.superview;
    if ([hostView isKindOfClass:VirtualWindowsHostView.class]) {
        [(VirtualWindowsHostView *)hostView raiseSubview:self.view];
    } else {
        [hostView bringSubviewToFront:self.view];
    }
}

- (void)switcherDidRestore {
    self.switcherBorrowed = NO;
    // Frame management resumes: the window takes its own place again at
    // once, its frame and safe area as its settings compute them.
    [UIView performWithoutAnimation:^{
        [self updateVerticalConstraints];
    }];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
        // As iPadOS 26's windows, a window has no title bar: the app fills
        // it to its rounded corners, under the window controls floating over
        // its top-leading corner, and it drags by its top. Full screen, the
        // app goes edge to edge with the screen's safe area passed on to it.
        // Only a window bar at the bottom of the window keeps a title bar.
        BOOL hideWindowBar = self.isMaximized || self.isPhoneSplit || !bottomWindowBar;
        CGFloat navBarHeight = hideWindowBar ? 0 : 44;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        [self updateWindowControlsVisibility];
        [self updateAppSafeArea];
        
        // Update safe area insets
        if(self.isMaximized) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        }
        [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];
        [self updateCornerMasks];

        [self.view layoutIfNeeded];
    }];
}

#pragma mark - Snapping

- (void)didSnapToSlot:(NSInteger)slot frame:(CGRect)frame {
    if (CGRectIsEmpty(self.frameBeforeSnap)) {
        self.frameBeforeSnap = self.view.frame;
    }
    self.snapSlot = slot;
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.view.frame = frame;
        // The divider resizes a snapped window instead.
        self.resizeHandle.alpha = 0;
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)didLeaveSnapRestoringFrame:(BOOL)restoresFrame {
    self.snapSlot = LCWindowSnapSlotNone;
    if (!self.isMaximized) {
        self.resizeHandle.alpha = 1;
    }
    if (!restoresFrame || CGRectIsEmpty(self.frameBeforeSnap)) {
        return;
    }
    CGRect frame = self.frameBeforeSnap;
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.view.frame = frame;
        [self.view layoutIfNeeded];
    } completion:nil];
    [self updateOriginalFrame];
}

#pragma mark - Tucking away

/// The screen's safe area, in the view the windows are in.
- (CGRect)screenSafeArea {
    UIView *hostView = self.view.superview;
    CGRect bounds = hostView ? hostView.bounds : self.view.window.bounds;
    if (CGRectIsEmpty(bounds)) {
        bounds = UIScreen.mainScreen.bounds;
    }
    return UIEdgeInsetsInsetRect(bounds, self.view.window.safeAreaInsets);
}

/// The part of the screen a window tucks against: its safe area.
- (CGRect)stashArea {
    return [self screenSafeArea];
}

/// Which side to tuck the window into as it's let go: the side it's flung
/// toward, or the one it's mostly past. -1 for the left, 1 for the right, 0
/// for neither.
- (NSInteger)stashSideForVelocity:(CGPoint)velocity flung:(BOOL)flung {
    if (flung) {
        return velocity.x < 0 ? -1 : 1;
    }
    CGRect area = [self stashArea];
    CGRect frame = self.view.frame;
    if (frame.size.width <= 0) {
        return 0;
    }
    if ((CGRectGetMinX(area) - CGRectGetMinX(frame)) / frame.size.width >= LCStashOffscreenShare) {
        return -1;
    }
    if ((CGRectGetMaxX(frame) - CGRectGetMaxX(area)) / frame.size.width >= LCStashOffscreenShare) {
        return 1;
    }
    return 0;
}

/// Where a window tucked into a side sits: past it, all but the tab, at the
/// same height, kept where a thumb reaches the tab.
- (CGRect)stashedFrameIntoLeftSide:(BOOL)left fromFrame:(CGRect)frame {
    CGRect area = [self stashArea];
    frame.origin.x = left ? CGRectGetMinX(area) - frame.size.width + LCStashTabWidth : CGRectGetMaxX(area) - LCStashTabWidth;
    frame.origin.y = MAX(CGRectGetMinY(area), MIN(frame.origin.y, CGRectGetMaxY(area) - frame.size.height));
    return frame;
}

/// Where a window brought back out of a side sits: fully on screen, against
/// that side, at the same height.
- (CGRect)frameOutOfStash:(CGRect)frame {
    CGRect area = [self stashArea];
    if (frame.size.width >= area.size.width - LCStashReturnMargin * 2) {
        frame.origin.x = CGRectGetMinX(area);
    } else {
        frame.origin.x = self.stashesLeft ? CGRectGetMinX(area) + LCStashReturnMargin : CGRectGetMaxX(area) - frame.size.width - LCStashReturnMargin;
    }
    frame.origin.y = MAX(CGRectGetMinY(area), MIN(frame.origin.y, CGRectGetMaxY(area) - frame.size.height));
    return frame;
}

/// Tucks the window into a side, as macOS tucks away Picture in Picture.
- (void)stashIntoLeftSide:(BOOL)left {
    self.isStashed = YES;
    self.stashesLeft = left;
    [self showStashTab];
    CGRect frame = [self stashedFrameIntoLeftSide:left fromFrame:self.view.frame];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        self.view.frame = frame;
        self.stashTab.alpha = 1;
        // The tab covers the corner the handle would be in.
        self.resizeHandle.alpha = 0;
    } completion:nil];
}

- (void)unstashAnimated:(BOOL)animated {
    if (!self.isStashed) {
        return;
    }
    self.isStashed = NO;
    CGRect frame = [self frameOutOfStash:self.view.frame];
    UIView *tab = self.stashTab;
    void (^changes)(void) = ^{
        self.view.frame = frame;
        tab.alpha = 0;
        self.resizeHandle.alpha = self.isMaximized ? 0 : 1;
    };
    void (^completion)(BOOL) = ^(BOOL finished) {
        if (!self.isStashed) {
            [tab removeFromSuperview];
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:changes completion:completion];
    } else {
        changes();
        completion(YES);
    }
    [self updateOriginalFrame];
}

- (void)restash {
    if (self.isStashed) {
        self.view.frame = [self stashedFrameIntoLeftSide:self.stashesLeft fromFrame:self.view.frame];
    }
}

/// A drag on the tab pulls the window out wherever the finger takes it.
- (void)leaveStashForDrag {
    self.isStashed = NO;
    UIView *tab = self.stashTab;
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        tab.alpha = 0;
        self.resizeHandle.alpha = 1;
    } completion:^(BOOL finished) {
        if (!self.isStashed) {
            [tab removeFromSuperview];
        }
    }];
}

- (void)stashTabTapped {
    [self unstashAnimated:YES];
}

/// The tab over the sliver of a tucked-away window left on screen: glass,
/// with a chevron pointing back onto the screen.
- (void)showStashTab {
    if (!self.stashTab) {
        UIVisualEffectView *tab = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
        tab.clipsToBounds = YES;
        tab.layer.cornerRadius = LCWindowCornerRadius;
        tab.layer.cornerCurve = kCACornerCurveContinuous;
        tab.alpha = 0;

        UIImageView *chevron = [[UIImageView alloc] init];
        chevron.translatesAutoresizingMaskIntoConstraints = NO;
        chevron.tintColor = [UIColor colorWithWhite:1.0 alpha:0.9];
        chevron.tag = 1;
        [tab.contentView addSubview:chevron];
        [NSLayoutConstraint activateConstraints:@[
            [chevron.centerXAnchor constraintEqualToAnchor:tab.contentView.centerXAnchor],
            [chevron.centerYAnchor constraintEqualToAnchor:tab.contentView.centerYAnchor],
        ]];

        [tab addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(stashTabTapped)]];
        UIPanGestureRecognizer *pull = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
        pull.maximumNumberOfTouches = 1;
        [tab addGestureRecognizer:pull];

        tab.isAccessibilityElement = YES;
        tab.accessibilityTraits = UIAccessibilityTraitButton;
        self.stashTab = tab;
    }
    UIVisualEffectView *tab = self.stashTab;
    BOOL left = self.stashesLeft;
    CGRect bounds = self.view.bounds;
    // Over the part left on screen, rounded on that side as the window is.
    tab.frame = left ? CGRectMake(bounds.size.width - LCStashTabWidth, 0, LCStashTabWidth, bounds.size.height) : CGRectMake(0, 0, LCStashTabWidth, bounds.size.height);
    tab.autoresizingMask = UIViewAutoresizingFlexibleHeight | (left ? UIViewAutoresizingFlexibleLeftMargin : UIViewAutoresizingFlexibleRightMargin);
    tab.layer.maskedCorners = left ? (kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner) : (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner);
    UIImageView *chevron = (UIImageView *)[tab.contentView viewWithTag:1];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    chevron.image = [[UIImage systemImageNamed:left ? @"chevron.compact.right" : @"chevron.compact.left"] imageWithConfiguration:configuration];
    tab.accessibilityLabel = [NSString stringWithFormat:@"Show %@", self.title ?: @"Window"];
    if (tab.superview != self.view) {
        [self.view addSubview:tab];
    }
    [self.view bringSubviewToFront:tab];
}

#pragma mark - Floating controls

/// Shows the floating window controls, then hides them again after
/// `duration` seconds, unless another reveal came in meanwhile.
- (void)revealFloatingControlsFor:(NSTimeInterval)duration {
    NSUInteger reveal = ++self.floatingControlsReveal;
    LCWindowControlsCapsule *capsule = self.capsule;
    [self.view bringSubviewToFront:capsule];
    // Open, so one tap acts: asking for them was the tap that opens them.
    // Expand while still hidden so the closed mini dots never show.
    [capsule setExpanded:YES animated:NO];
    capsule.alpha = 0;
    capsule.hidden = NO;
    [UIView animateWithDuration:0.2 animations:^{
        capsule.alpha = 1;
    }];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || reveal != self.floatingControlsReveal || !(self.isMaximized || self.isPhoneSplit)) return;
        [self hideRevealedWindowControls];
    });
}

/// Hides the window controls of a window filling the screen again.
- (void)hideRevealedWindowControls {
    NSUInteger reveal = ++self.floatingControlsReveal;
    LCWindowControlsCapsule *capsule = self.capsule;
    [UIView animateWithDuration:0.3 animations:^{
        capsule.alpha = 0;
    } completion:^(BOOL finished) {
        if (reveal == self.floatingControlsReveal && capsule.alpha == 0) {
            capsule.hidden = YES;
            [capsule setExpanded:NO animated:NO];
        }
    }];
}

/// The window controls show over a window's top-leading corner, except over
/// one with its window bar at the bottom, which has its own, and over one
/// filling the screen, which shows them for a few seconds at a time: here,
/// as the window opens or takes the screen, and when asked for again.
- (void)updateWindowControlsVisibility {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    LCWindowControlsCapsule *capsule = self.capsule;
    self.floatingControlsReveal++;
    [capsule setExpanded:NO animated:NO];
    BOOL shows = !self.isMaximized && !self.isPhoneSplit && !bottomWindowBar;
    capsule.alpha = shows ? 1 : 0;
    capsule.hidden = !shows;
    [self.view insertSubview:self.borderView aboveSubview:self.appSceneVC.view];
    [self.view bringSubviewToFront:self.topStrip];
    [self.view bringSubviewToFront:capsule];
    [self.view bringSubviewToFront:self.resizeHandle];
    [self placeWindowControls];
    if (self.isMaximized || self.isPhoneSplit) {
        [self revealFloatingControlsFor:LCFloatingControlsRevealDuration];
    }
}

/// Puts the window controls in the window's top-leading corner, where
/// LCControlsCurrentMetrics says: on iPad 21 points in, or 10 points in while
/// open, both concentric with the corner, as iPadOS puts them. Over a window
/// filling the screen they go as far in from the screen's leading safe area,
/// and 2 points less than the status bar's height lower, as SpringBoard moves
/// them for a window at the top of the screen. The strip along the top that
/// drags the window goes with them.
- (void)placeWindowControls {
    LCWindowControlsCapsule *capsule = self.capsule;
    if (!capsule) {
        return;
    }
    LCControlsMetrics metrics = LCControlsCurrentMetrics();
    BOOL isOpen = capsule.isExpanded;
    CGSize size = isOpen ? metrics.openSize : metrics.closedSize;
    CGPoint offset = isOpen ? metrics.openOrigin : metrics.closedOrigin;
    BOOL rightToLeft = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat width = self.view.bounds.size.width;
    // A window filling the screen, or a half of an iPhone's, keeps them
    // clear of the parts of the screen it covers.
    BOOL fillsArea = self.isMaximized || self.isPhoneSplit;
    UIEdgeInsets safeArea = fillsArea ? self.view.safeAreaInsets : UIEdgeInsetsZero;
    CGFloat x = (rightToLeft ? safeArea.right : safeArea.left) + offset.x;
    if (rightToLeft) {
        x = width - x - size.width;
    }
    CGFloat statusBarClearance = 0;
    UIStatusBarManager *statusBar = self.view.window.windowScene.statusBarManager;
    BOOL reachesTop = CGRectGetMinY([self.view convertRect:self.view.bounds toView:nil]) < 1;
    if (fillsArea && reachesTop && statusBar && !statusBar.isStatusBarHidden) {
        statusBarClearance = MAX(CGRectGetHeight(statusBar.statusBarFrame) - LCControlsStatusBarClearance, 0);
    }
    capsule.frame = CGRectMake(x, statusBarClearance + offset.y, size.width, size.height);

    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    self.topStrip.frame = CGRectMake(0, 0, width, LCWindowTopStripHeight);
    self.topStrip.hidden = self.isMaximized || self.isPhoneSplit || bottomWindowBar;
}

/// Closes the window controls.
- (void)collapseWindowControls {
    [self.capsule setExpanded:NO animated:YES];
}

/// Closes the window controls as something else is touched: the app, the
/// rest of the window, another window or what's under the windows. Over a
/// window filling the screen it hides them again.
- (void)dismissWindowControls {
    if ((self.isMaximized || self.isPhoneSplit) && !self.capsule.hidden) {
        [self hideRevealedWindowControls];
        return;
    }
    [self collapseWindowControls];
}

/// A touch on the app brings the window to the front. Over a window
/// filling the screen it leaves the window controls up: they hide when
/// their few seconds run out, not at the first touch on the app, which
/// would take them away before they could be used. A floating window's
/// controls close, as on iPadOS.
- (void)appWasTouched {
    if (!self.isMaximized && !self.isPhoneSplit) {
        [self dismissWindowControls];
    }
    [self raiseForTouch];
}

- (void)anotherWindowWasTouched:(NSNotification *)notification {
    if (notification.object != self) {
        [self dismissWindowControls];
    }
}

- (void)revealWindowControls {
    if (!self.isMaximized && !self.isPhoneSplit) return;
    [self revealFloatingControlsFor:LCFloatingControlsRevealDuration];
}

- (BOOL)revealWindowControlsForStatusBarTap:(UIAction *)action {
    if (!self.isMaximized && !self.isPhoneSplit) return NO;
    // UIStatusBarTapAction says where along the bar the tap was; a tap on
    // the leading half, the clock's, shows the controls, and one on the
    // other half still scrolls the app to the top. Without a position, any
    // tap shows them.
    SEL xPosition = NSSelectorFromString(@"xPosition");
    if ([action respondsToSelector:xPosition]) {
        CGFloat x = [[action valueForKey:@"xPosition"] doubleValue];
        CGFloat width = self.view.bounds.size.width;
        BOOL leading = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? x > width / 2 : x < width / 2;
        if (!leading) return NO;
    }
    [self revealFloatingControlsFor:LCFloatingControlsRevealDuration];
    return YES;
}

#pragma mark - Window style

/// Rounds the window's corners and gives it its shadow: smaller corners and
/// no shadow while it fills the screen, as an iPadOS window has.
- (void)applyWindowStyleMaximized:(BOOL)maximized {
    // A half of an iPhone's split screen goes edge to edge, over black, with
    // its corners rounded toward the divider, and no shadow or outline.
    BOOL phoneSplit = !maximized && self.isPhoneSplit;
    CGFloat radius = maximized ? LCMaximizedWindowCornerRadius : (phoneSplit ? LCPhoneSplitCornerRadius : LCWindowCornerRadius);
    self.view.layer.cornerRadius = radius;
    self.view.layer.shadowOpacity = (maximized || phoneSplit) ? 0 : LCWindowShadowOpacity;
    self.borderView.layer.cornerRadius = radius;
    self.borderView.hidden = maximized || phoneSplit;
    if (!maximized && [self.resizeHandle isKindOfClass:ResizeHandleView.class]) {
        ((ResizeHandleView *)self.resizeHandle).windowCornerRadius = radius;
    }
    [self updateCornerMasks];
    [self.view setNeedsLayout];
}

/// Clips the title bar and the app to the window's rounded corners: the bar
/// takes the corners on its side, the app the others, or all four when the
/// bar is hidden. The window view itself can't clip, or it would cut off its
/// own shadow.
- (void)updateCornerMasks {
    CGFloat radius = self.view.layer.cornerRadius;
    CACornerMask top = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    CACornerMask bottom = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    CACornerMask barCorners = bottomWindowBar ? bottom : top;
    CACornerMask appCorners = self.navigationBar.hidden ? (top | bottom) : (bottomWindowBar ? top : bottom);
    CACornerMask windowCorners = top | bottom;
    if (self.isPhoneSplit) {
        appCorners = windowCorners = [self phoneSplitInnerCorners];
    }
    for (UIView *view in @[self.navigationBar, self.appSceneVC.view]) {
        view.layer.cornerRadius = radius;
        view.layer.cornerCurve = kCACornerCurveContinuous;
        view.layer.masksToBounds = YES;
    }
    self.navigationBar.layer.maskedCorners = barCorners;
    self.appSceneVC.view.layer.maskedCorners = appCorners;
    self.view.layer.maskedCorners = windowCorners;
}

/// Whether the window fills a half of an iPhone's split screen.
- (BOOL)isPhoneSplit {
    return LCWindowSnapManager.usesPhoneLayout && self.snapSlot != LCWindowSnapSlotNone;
}

/// The corners of a half of an iPhone's split screen that face the divider:
/// the first half's bottom, or right in landscape, and the second's top, or
/// left.
- (CACornerMask)phoneSplitInnerCorners {
    UIView *hostView = self.view.superview;
    BOOL stacksVertically = hostView ? [LCWindowSnapManager.shared stacksVerticallyInView:hostView] : YES;
    BOOL isFirst = self.snapSlot == LCWindowSnapSlotFirst;
    if (stacksVertically) {
        return isFirst ? (kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner) : (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner);
    }
    return isFirst ? (kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner) : (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner);
}

#pragma mark - iPhone split screen

- (void)didMoveToSnapSlot:(NSInteger)slot {
    self.snapSlot = slot;
    [self updateCornerMasks];
}

- (void)didEnterPhoneSplitSlot:(NSInteger)slot frame:(CGRect)frame {
    BOOL wasHidden = self.view.hidden;
    [self.dockFlyer removeFromSuperview];
    [self.view.layer removeAllAnimations];
    self.view.transform = CGAffineTransformIdentity;
    self.snapSlot = slot;
    self.isMaximized = NO;
    [self updateVerticalConstraints];
    [self applyWindowStyleMaximized:NO];
    self.resizeHandle.alpha = 0;
    // Direct placement (2.0.0.105): no fade or
    // spring into the split slot.
    self.view.frame = frame;
    [self.view layoutIfNeeded];
    self.view.alpha = 1;
    self.view.hidden = NO;
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        [weakSelf applyWindowedInsetsToSettings:settings];
    }];
    [self updateMaximizeControl];
}

- (void)didLeavePhoneSplitAnimated:(BOOL)animated {
    self.snapSlot = LCWindowSnapSlotNone;
    self.isMaximized = YES;
    // Undoes the dimming of a divider about to close it.
    self.view.alpha = 1;
    void (^changes)(void) = ^{
        [self applyWindowStyleMaximized:YES];
        [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        }];
        [self.view layoutIfNeeded];
    };
    if (animated && !self.view.hidden) {
        [self updateVerticalConstraints];
        [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:changes completion:nil];
    } else {
        [UIView performWithoutAnimation:^{
            [self updateVerticalConstraints];
            changes();
        }];
    }
    [self updateMaximizeControl];
}

/// The green dot's glyph and label follow whether the window fills the screen.
- (void)updateMaximizeControl {
    NSString *symbol = self.isMaximized ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right";
    NSString *label = self.isMaximized ? @"Exit Full Screen" : @"Full Screen";
    if (self.isPhoneSplit) {
        label = @"Full Screen";
    }
    (void)symbol;
    [self.capsule setLabel:label ofButtonAtIndex:2];
}

#pragma mark - Window menu

/// The window's menu: its app's PID, and picture in picture and scale.
- (UIMenu *)windowMenuTitled:(NSString *)title {
    if (!self.appSceneVC.isAppRunning) {
        return [UIMenu menuWithTitle:NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", nil) children:@[]];
    }
    return [UIMenu menuWithTitle:title children:self.windowMenuItems];
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location {
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
        typeof(self) self = weakSelf;
        return [self windowMenuTitled:[NSString stringWithFormat:@"%@ (PID: %d)", self.title, self.pid]];
    }];
}

/// The window controls lift as their own capsule as the menu opens.
- (UITargetedPreview *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configuration:(UIContextMenuConfiguration *)configuration highlightPreviewForItemWithIdentifier:(id<NSCopying>)identifier {
    UIView *capsule = interaction.view;
    UIPreviewParameters *parameters = [UIPreviewParameters new];
    parameters.visiblePath = [UIBezierPath bezierPathWithRoundedRect:capsule.bounds cornerRadius:capsule.bounds.size.height / 2];
    return [[UITargetedPreview alloc] initWithView:capsule parameters:parameters];
}

- (UIEdgeInsets)updateMaximizedSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    if(self.navigationBar.hidden) {
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets = UIEdgeInsetsZero;
    } else if(bottomWindowBar) {
        // allow the control bar to overlap the bottom safe area
        safeAreaInsets.bottom = 0;
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets.top = safeAreaInsets.left = safeAreaInsets.right = 0;
    } else {
        settings.peripheryInsets = UIEdgeInsetsMake(0, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right);
        safeAreaInsets.bottom = safeAreaInsets.left = safeAreaInsets.right = 0;
    }
    // scale peripheryInsets to match the scale ratio
    settings.peripheryInsets = UIEdgeInsetsMake(settings.peripheryInsets.top/_scaleRatio, settings.peripheryInsets.left/_scaleRatio, settings.peripheryInsets.bottom/_scaleRatio, settings.peripheryInsets.right/_scaleRatio);
    if(UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        UIInterfaceOrientation currentOrientation = UIApp.statusBarOrientation;
        if(UIInterfaceOrientationIsLandscape(currentOrientation)) {
            safeAreaInsets.top = 0;
        }
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(settings.peripheryInsets, currentOrientation);

    } else {
        settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(settings.peripheryInsets.top, settings.peripheryInsets.left, settings.peripheryInsets.bottom, settings.peripheryInsets.right);
    }
    
    safeAreaInsets.bottom = 0;
    return safeAreaInsets;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    // Borrowed by the card switcher, the window's frame is its card's:
    // the settings still take the safe area, but the window is not
    // re-framed to full screen under the switcher's scaling.
    if (self.switcherBorrowed) {
        [self updateMaximizedSafeAreaWithSettings:settings];
        return;
    }
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, [self updateMaximizedSafeAreaWithSettings:settings]);
    self.view.frame = maxFrame;
}

/// Re-asserts the scene's insets for the current layout
/// (2.0.0.30), so a host chrome change reaches the
/// guest at once instead of at the next resize.
- (void)refreshSceneInsets {
    [self updateAppSafeArea];
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if (weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            [weakSelf applyWindowedInsetsToSettings:settings];
        }
    }];
}

/// Tells a windowed app to keep the strip along the window's top clear,
/// where the window controls are and the window drags. With the window bar
/// at the bottom nothing covers the app. The screen's own safe area stays
/// outside a window.
- (void)applyWindowedInsetsToSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets insets = UIEdgeInsetsMake(bottomWindowBar ? 0 : LCWindowTopStripHeight / _scaleRatio, 0, 0, 0);
    // A half of an iPhone's split screen has no strip: its app keeps clear
    // of the parts of the screen the half covers, as the status bar.
    if (self.isPhoneSplit) {
        UIEdgeInsets covered = self.view.safeAreaInsets;
        insets = UIEdgeInsetsMake(covered.top / _scaleRatio, covered.left / _scaleRatio, covered.bottom / _scaleRatio, covered.right / _scaleRatio);
    }
    settings.peripheryInsets = insets;
    UIWindowScene *scene = self.view.window.windowScene;
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad && scene) {
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(insets, scene.interfaceOrientation);
    } else {
        settings.safeAreaInsetsPortrait = insets;
    }
}

/// The same for apps hosted with UIKit's scene hosting, which takes the
/// app's safe area from its view's: the strip adds to it.
- (void)updateAppSafeArea {
    // Borrowed by the card switcher, the app keeps the safe area it had:
    // the card's scaling must not read as a new safe area to the app.
    if (self.switcherBorrowed) {
        return;
    }
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    CGFloat top = !self.isMaximized && !bottomWindowBar && !self.isPhoneSplit ? LCWindowTopStripHeight : 0;
    CGFloat bottom = 0;
    self.appSceneVC.additionalSafeAreaInsets = UIEdgeInsetsMake(top, 0, bottom, 0);
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, safeAreaInsets);
    [self applyWindowedInsetsToSettings:settings];

    // Borrowed by the card switcher, the window keeps its card's place.
    if (self.switcherBorrowed) {
        return;
    }

    // A window being dragged goes where the finger takes it, however tall,
    // rather than back on screen.
    if (self.isBeingDragged) {
        return;
    }

    // A snapped window keeps to its half, and a tucked-away one to its side.
    CGRect placed = CGRectNull;
    if (self.snapSlot != LCWindowSnapSlotNone) {
        placed = [LCWindowSnapManager.shared frameForWindow:self];
    } else if (self.isStashed) {
        placed = [self stashedFrameIntoLeftSide:self.stashesLeft fromFrame:self.view.frame];
    }
    if (!CGRectIsNull(placed)) {
        [UIView animateWithDuration:0.3 animations:^{
            self.view.frame = placed;
        }];
        return;
    }
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGSize minimum = [self minimumWindowSize];
    CGRect frame = CGRectZero;
    frame.size.width = MIN(MAX(newFrame.size.width, minimum.width), maxFrame.size.width);
    frame.size.height = MIN(MAX(newFrame.size.height, minimum.height), maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateOriginalFrame {
    // A window in a half or tucked into a side keeps where it last floated.
    if(_isMaximized || self.snapSlot != LCWindowSnapSlotNone || self.isStashed) return;
    [self updateOriginalFrameFromFrame:self.view.frame];
}

- (void)updateOriginalFrameFromFrame:(CGRect)frame {
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake(frame.origin.x / maxFrame.size.width, frame.origin.y / maxFrame.size.height, frame.size.width, frame.size.height);
}

@end
