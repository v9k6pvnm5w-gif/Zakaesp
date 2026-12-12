// zaka_esp.mm - transparent overlay window drawn inside the game process
#include "zaka_esp.h"
#include "zaka_ue.h"

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <vector>
#include <cmath>
#include <string>

using namespace zaka;

// ---------------------------------------------------------------- overlay view
@interface ZakaOverlayView : UIView
@property (nonatomic, strong) CADisplayLink *link;
@end

@implementation ZakaOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.multipleTouchEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
        _link.frameInterval = 1;
        [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
}

- (void)tick {
    if (self.window) [self setNeedsDisplay];
}

- (void)drawBox:(CGRect)r color:(UIColor *)c ctx:(CGContextRef)ctx {
    CGContextSetStrokeColorWithColor(ctx, c.CGColor);
    CGContextSetLineWidth(ctx, 1.4f);
    CGContextStrokeRect(ctx, r);
    // corner accents
    CGFloat k = MIN(r.size.width, r.size.height) * 0.22f;
    CGContextSetLineWidth(ctx, 2.2f);
    CGPoint p[4] = { {r.origin.x, r.origin.y},
                     {CGRectGetMaxX(r), r.origin.y},
                     {r.origin.x, CGRectGetMaxY(r)},
                     {CGRectGetMaxX(r), CGRectGetMaxY(r)} };
    for (int i = 0; i < 4; i++) {
        CGFloat sx = (i % 2 == 0) ? 1.0f : -1.0f;
        CGFloat sy = (i < 2) ? 1.0f : -1.0f;
        CGContextMoveToPoint(ctx, p[i].x, p[i].y);
        CGContextAddLineToPoint(ctx, p[i].x + k * sx, p[i].y);
        CGContextMoveToPoint(ctx, p[i].x, p[i].y);
        CGContextAddLineToPoint(ctx, p[i].x, p[i].y + k * sy);
    }
    CGContextStrokePath(ctx);
}

- (void)drawRect:(CGRect)rect {
    if (!zaka::ready()) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGRect b = self.bounds;
    const float sw = (float)b.size.width;
    const float sh = (float)b.size.height;
    if (sw < 10.0f || sh < 10.0f) return;

    Camera cam = camera();
    if (!cam.ok) return;

    if (cfg().esp) {
        std::vector<Target> list = collect();

        float bestPx = 1e9f;
        Target best;
        bool haveBest = false;

        for (size_t i = 0; i < list.size(); i++) {
            Target &t = list[i];
            Vec3 head = t.loc;
            head.z += cfg().headHeight;

            float fx = 0, fy = 0, hx = 0, hy = 0;
            if (!worldToScreen(t.loc, cam, sw, sh, fx, fy)) continue;
            if (!worldToScreen(head, cam, sw, sh, hx, hy)) continue;
            if (fx < -sw || fx > sw * 2.0f || fy < -sh || fy > sh * 2.0f) {
                // still allow head-only info, skip drawing offscreen
                continue;
            }

            float bh = fabsf(fy - hy);
            if (bh < 6.0f || bh > sh * 1.6f) continue;
            float bw = bh * 0.42f;
            CGRect box = CGRectMake(hx - bw * 0.5f, hy, bw, bh);

            UIColor *col = (UIColor *)[UIColor colorWithRed:0.20f green:1.00f blue:0.55f alpha:0.95f];
            if (t.dist < 60.0f) col = [UIColor colorWithRed:1.0f green:0.85f blue:0.15f alpha:0.95f];
            if (t.dist < 25.0f) col = [UIColor colorWithRed:1.0f green:0.30f blue:0.30f alpha:0.95f];

            if (cfg().boxes) [self drawBox:box color:col ctx:ctx];

            CGContextSetFillColorWithColor(ctx, col.CGColor);
            CGContextFillRect(ctx, CGRectMake(hx - 2.0f, hy - 2.0f, 4.0f, 4.0f));

            if (cfg().distText) {
                NSString *s = [NSString stringWithFormat:@"%.0fm", t.dist];
                NSDictionary *at = @{ NSFontAttributeName: [UIFont boldSystemFontOfSize:11.0f],
                                      NSForegroundColorAttributeName: col };
                [s drawAtPoint:CGPointMake(CGRectGetMidX(box) - 10.0f, hy - 15.0f) withAttributes:at];
            }

            if (cfg().lines) {
                CGContextSetStrokeColorWithColor(ctx, [col colorWithAlphaComponent:0.45f].CGColor);
                CGContextSetLineWidth(ctx, 1.0f);
                CGContextMoveToPoint(ctx, sw * 0.5f, sh);
                CGContextAddLineToPoint(ctx, hx, hy + bh);
                CGContextStrokePath(ctx);
            }

            // aim target pick
            if (cfg().aim && t.dist <= cfg().aimRange) {
                float dx = hx - sw * 0.5f;
                float dy = hy + bh * 0.45f - sh * 0.5f;
                float px = sqrtf(dx * dx + dy * dy);
                if (px < cfg().aimRadius && px < bestPx) {
                    bestPx = px; best = t; haveBest = true;
                }
            }
        }

        if (cfg().aim && haveBest) {
            Vec3 aimPoint = best.loc;
            aimPoint.z += cfg().headHeight * 0.62f;
            aimStep(aimPoint);
        }
    }

    if (cfg().crosshair) {
        CGFloat cx = sw * 0.5f, cy = sh * 0.5f;
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.85].CGColor);
        CGContextSetLineWidth(ctx, 1.5f);
        CGContextMoveToPoint(ctx, cx - 9, cy);
        CGContextAddLineToPoint(ctx, cx - 3, cy);
        CGContextMoveToPoint(ctx, cx + 3, cy);
        CGContextAddLineToPoint(ctx, cx + 9, cy);
        CGContextMoveToPoint(ctx, cx, cy - 9);
        CGContextAddLineToPoint(ctx, cx, cy - 3);
        CGContextMoveToPoint(ctx, cx, cy + 3);
        CGContextAddLineToPoint(ctx, cx, cy + 9);
        CGContextStrokePath(ctx);
    }
}

@end

// ---------------------------------------------------------------- host-side glue
static UIWindow *gWin = nil;
static ZakaOverlayView *gView = nil;
static dispatch_source_t gTimer = nil;
static int gTries = 0;

static void zakaAttach(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gWin) {
            gWin.hidden = NO;
            return;
        }
        CGRect screen = [UIScreen mainScreen].bounds;

        UIWindowScene *scene = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]] &&
                    s.activationState == UISceneActivationStateForegroundActive) {
                    scene = (UIWindowScene *)s;
                    break;
                }
            }
        }

        UIWindow *w = nil;
        if (scene) {
            w = [[UIWindow alloc] initWithWindowScene:scene];
            w.frame = scene.coordinateSpace.bounds;
        } else {
            w = [[UIWindow alloc] initWithFrame:screen];
        }
        w.windowLevel = UIWindowLevelStatusBar + 100.0f;
        w.backgroundColor = [UIColor clearColor];
        w.opaque = NO;
        w.hidden = NO;

        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = [UIColor clearColor];
        vc.view.userInteractionEnabled = NO;
        vc.view.frame = w.bounds;
        w.rootViewController = vc;

        ZakaOverlayView *v = [[ZakaOverlayView alloc] initWithFrame:w.bounds];
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [vc.view addSubview:v];

        gWin = w;
        gView = v;
        zaka::logLine("overlay attached");
    });
}

namespace zaka {

void startOverlay() {
    logLine("startOverlay()");

    if (gTimer) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!gTimer) return;
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              1ull * NSEC_PER_SEC, 200ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gTimer, ^{
        gTries++;
        if (ready()) {
            static bool attached = false;
            if (!attached) { attached = true; zakaAttach(); }
            return;
        }
        if (gTries % 5 == 0) reset();       // full re-detect every 5s while in menu
        if (init()) zakaAttach();
    });
    dispatch_resume(gTimer);

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) {
        if (ready()) {
            if (gView && gWin && gWin.hidden) gWin.hidden = NO;
            if (!gWin) zakaAttach();
        }
    }];
}

void stopOverlay() {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gView) { [gView.link invalidate]; [gView removeFromSuperview]; gView = nil; }
        if (gWin) { gWin.hidden = YES; gWin = nil; }
    });
}

} // namespace zaka
