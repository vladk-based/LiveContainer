//  LCDevExitGesture.m - leave any guest with a three-finger pinch-in (or three-finger triple tap). #included by
//  LCDevBusAgent.m, but independent of the devbus connection. A hosted scene's touches go straight to the guest
//  process, so the recognizers live here, on every window of the guest. One and two finger touches are not
//  cancelled or delayed.

#import <UIKit/UIGestureRecognizerSubclass.h>
#import <notify.h>
#import "LCDevExitGesture.h"

static const CGFloat LCExitBeginScale = 0.85;   // fingers this much closer: the window starts to follow
static const CGFloat LCExitCommitScale = 0.6;   // released below this: leave the app

@interface LCExitPinch : UIGestureRecognizer
@property(nonatomic) CGFloat scale;
@end

@implementation LCExitPinch {
    NSMutableSet<UITouch *> *_fingers;
    CGFloat _startSpread;
}

// mean distance from the centroid, in screen points, so shrinking our own window does not feed back into it
- (CGFloat)spread {
    CGPoint p[3], c = CGPointZero;
    int n = 0;
    UIWindow *w = (UIWindow *)self.view;    // only ever added to windows
    for (UITouch *t in _fingers) {
        if (n == 3) break;
        p[n] = [w convertPoint:[t locationInView:w] toCoordinateSpace:w.screen.coordinateSpace];
        c.x += p[n].x / 3; c.y += p[n].y / 3;
        n++;
    }
    CGFloat sum = 0;
    for (int i = 0; i < n; i++) sum += hypot(p[i].x - c.x, p[i].y - c.y);
    return sum / 3;
}

- (BOOL)active { return self.state == UIGestureRecognizerStateBegan || self.state == UIGestureRecognizerStateChanged; }

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_fingers) _fingers = [NSMutableSet new];
    [_fingers unionSet:touches];
    if (_fingers.count > 3) {
        self.state = self.active ? UIGestureRecognizerStateCancelled : UIGestureRecognizerStateFailed;
    } else if (_fingers.count == 3 && self.state == UIGestureRecognizerStatePossible) {
        _startSpread = self.spread;
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_fingers.count != 3 || _startSpread < 20) return;
    CGFloat s = self.spread / _startSpread;
    if (self.state == UIGestureRecognizerStatePossible) {
        if (s >= LCExitBeginScale) return;
        self.scale = s;
        self.state = UIGestureRecognizerStateBegan;
    } else if (self.active) {
        self.scale = s;
        self.state = UIGestureRecognizerStateChanged;
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.active) {
        self.state = UIGestureRecognizerStateEnded;
    } else if (self.state == UIGestureRecognizerStatePossible) {
        [_fingers minusSet:touches];
        _startSpread = 0;
        if (!_fingers.count) self.state = UIGestureRecognizerStateFailed;
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.state = self.active ? UIGestureRecognizerStateCancelled : UIGestureRecognizerStateFailed;
}

- (void)reset {
    [_fingers removeAllObjects];
    _startSpread = 0;
    _scale = 1;
}

- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
@end

@interface LCExitTap : UITapGestureRecognizer
@end
@implementation LCExitTap
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
@end

@interface LCExitGesture : NSObject <UIGestureRecognizerDelegate>
@end

@implementation LCExitGesture {
    BOOL _multitask;    // hosted in an LC Dev window; otherwise a classic guest that owns the app process
    BOOL _leaving;
    int _pingToken;
    NSMapTable<UIWindow *, NSArray *> *_shrunk;  // window -> original transform, corner radius, clipping, fills the scene
}

+ (instancetype)shared {
    static LCExitGesture *g;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g = [self new]; });
    return g;
}

static BOOL LCExitSkipsWindow(UIWindow *w) {
    NSString *c = NSStringFromClass(w.class);
    return [c containsString:@"Keyboard"] || [c containsString:@"TextEffects"];
}

- (void)startMultitask:(BOOL)multitask {
    _multitask = multitask;
    _shrunk = [NSMapTable weakToStrongObjectsMapTable];

    // Three fingers are also iOS's undo/redo/copy/paste gestures (pinch-in is "copy"): off in guests.
    class_replaceMethod(UIResponder.class, NSSelectorFromString(@"editingInteractionConfiguration"),
                        imp_implementationWithBlock(^NSInteger(id responder) { return 0; /* None */ }), "q@:");

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIWindowDidBecomeVisibleNotification, UIWindowDidBecomeKeyNotification,
                                      UIApplicationDidBecomeActiveNotification, UISceneDidActivateNotification]) {
        [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            if ([n.object isKindOfClass:UIWindow.class]) [self attach:n.object];
            else [self attachAll];
            [self report];
        }];
    }
    if (_multitask) {
        // answered on the main queue: a hung app stops answering and LC Dev brings its dock back
        notify_register_dispatch(LCDevExitName(LCSharedUtils.appGroupID, getpid(), @"ping"), &_pingToken,
                                 dispatch_get_main_queue(), ^(int token) {
            [self attachAll];
            [self report];
        });
    }
}

- (void)attach:(UIWindow *)w {
    if (LCExitSkipsWindow(w) || objc_getAssociatedObject(w, (__bridge void *)self)) return;
    LCExitPinch *pinch = [[LCExitPinch alloc] initWithTarget:self action:@selector(pinched:)];
    LCExitTap *tap = [[LCExitTap alloc] initWithTarget:self action:@selector(tapped:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 3;
    for (UIGestureRecognizer *g in @[pinch, tap]) {
        g.cancelsTouchesInView = NO;
        g.delaysTouchesBegan = NO;
        g.delaysTouchesEnded = NO;
        g.delegate = self;
        [w addGestureRecognizer:g];
    }
    objc_setAssociatedObject(w, (__bridge void *)self, @[pinch, tap], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)attachAll {
    for (UIWindow *w in DBWindows()) [self attach:w];
}

- (NSUInteger)attachedCount {
    NSUInteger n = 0;
    for (UIWindow *w in DBWindows()) {
        for (id g in objc_getAssociatedObject(w, (__bridge void *)self)) {
            if ([w.gestureRecognizers containsObject:g]) { n++; break; }
        }
    }
    return n;
}

// tells the host the way out exists; without this it keeps its dock on screen
- (void)report {
    if (_multitask && self.attachedCount) notify_post(LCDevExitName(LCSharedUtils.appGroupID, getpid(), @"pong"));
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

#pragma mark shrink / leave

- (void)shrink:(CGFloat)scale {
    CGFloat s = MAX(0.5, MIN(1, scale));
    for (UIWindow *w in DBWindows()) {
        if (w.hidden || LCExitSkipsWindow(w)) continue;
        NSArray *was = [_shrunk objectForKey:w];
        if (!was) {
            was = @[[NSValue valueWithCGAffineTransform:w.transform], @(w.layer.cornerRadius), @(w.layer.masksToBounds),
                    @(CGRectEqualToRect(w.frame, w.windowScene.coordinateSpace.bounds))];
            [_shrunk setObject:was forKey:w];
        }
        w.layer.cornerRadius = 40;
        w.layer.masksToBounds = YES;
        w.transform = CGAffineTransformScale([was[0] CGAffineTransformValue], s, s);
    }
}

- (void)restore {
    [UIView animateWithDuration:0.25 animations:^{
        for (UIWindow *w in self->_shrunk.keyEnumerator.allObjects) {
            NSArray *was = [self->_shrunk objectForKey:w];
            w.transform = [was[0] CGAffineTransformValue];
            // hiding the scene lays its windows out again, by frame: a scaled-down one comes out with huge bounds
            if (w.windowScene && [was[3] boolValue]) w.frame = w.windowScene.coordinateSpace.bounds;
            w.layer.cornerRadius = [was[1] doubleValue];
            w.layer.masksToBounds = [was[2] boolValue];
        }
    } completion:^(BOOL finished) {
        [self->_shrunk removeAllObjects];
        self->_leaving = NO;
    }];
}

- (void)leave {
    if (_leaving) return;
    _leaving = YES;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    [UIView animateWithDuration:0.15 animations:^{ [self shrink:0.55]; }];
    if (_multitask) {
        notify_post(LCDevExitName(LCSharedUtils.appGroupID, getpid(), @"exit"));
        // the host has minimized the window by now; be normal again when it is shown
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self restore]; });
    } else {
        // classic guest: same way as the proc.ui op, relaunches LC Dev into its own UI
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSUserDefaults.lcUserDefaults setObject:@"ui" forKey:@"selected"];
            [LCSharedUtils launchToGuestAppWithClassicMode:0];
        });
    }
}

- (void)pinched:(LCExitPinch *)g {
    if (_leaving) return;
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        [self shrink:g.scale];
    } else if (g.state == UIGestureRecognizerStateEnded && g.scale < LCExitCommitScale) {
        [self leave];
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self restore];
    }
}

- (void)tapped:(UITapGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateRecognized) [self leave];
}

@end

/// Guest processes only. The `gesture` op drives the same code as the fingers do, for tests over the bus.
static void LCDevExitGestureStart(NSString *role) {
    if ([role isEqualToString:@"host"]) return;
    BOOL multitask = [role isEqualToString:@"liveprocess"];
    [LCExitGesture.shared startMultitask:multitask];
    LCDevBusRegisterOps(@[@"gesture"], YES, ^(NSDictionary *a, LCDevBusReply reply) {
        LCExitGesture *g = LCExitGesture.shared;
        NSString *action = a[@"action"] ?: @"status";
        if ([action isEqualToString:@"shrink"]) [g shrink:[a[@"scale"] ?: @0.7 doubleValue]];
        else if ([action isEqualToString:@"restore"]) [g restore];
        else if ([action isEqualToString:@"exit"]) [g leave];
        reply(@{@"ok": @YES, @"windows": @(g.attachedCount), @"multitask": @(multitask)});
    });
}
