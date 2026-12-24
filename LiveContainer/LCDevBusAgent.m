//  LCDevBusAgent.m — devbus agent: one outbound WebSocket per LC Dev process.
//  Network.framework (no App Transport Security), all socket state on one serial queue.
//  Protocol: devbus/PROTOCOL.md in the ios-apps repo.

#import "LCDevBusAgent.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>
@import Network;
#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>

NSString *const LCDevBusRegisterNotification = @"LCDevBusRegister";
NSString *const LCDevBusEmitNotification = @"LCDevBusEmit";

typedef void (^DBReply)(NSDictionary *reply);
typedef void (^DBHostHandler)(NSDictionary *request, DBReply reply);

static char gCrashPath[1024];
static int gOrigStderr = -1;

// AVFoundation is reached through the runtime so that no guest gets it linked in just for the keepalive.
@protocol DBAudioSession <NSObject>
- (BOOL)setCategory:(NSString *)category withOptions:(NSUInteger)options error:(NSError **)error;
- (BOOL)setActive:(BOOL)active error:(NSError **)error;
@end
@protocol DBAudioPlayer <NSObject>
- (instancetype)initWithData:(NSData *)data error:(NSError **)error;
@property NSInteger numberOfLoops;
@property float volume;
- (BOOL)play;
- (void)stop;
@property(readonly, getter=isPlaying) BOOL playing;
@end

#pragma mark - helpers

static id DBJSONSafe(id o, int depth) {
    if (!o || o == (id)kCFNull) return NSNull.null;
    if ([o isKindOfClass:NSString.class]) return o;
    if ([o isKindOfClass:NSNumber.class]) {
        if (CFNumberIsFloatType((__bridge CFNumberRef)o) && !isfinite([o doubleValue])) return [o description];
        return o;
    }
    if (depth > 12) return [o description];
    if ([o isKindOfClass:NSArray.class] || [o isKindOfClass:NSSet.class] || [o isKindOfClass:NSOrderedSet.class]) {
        NSMutableArray *a = [NSMutableArray new];
        for (id x in o) { [a addObject:DBJSONSafe(x, depth + 1)]; if (a.count >= 2000) break; }
        return a;
    }
    if ([o isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *d = [NSMutableDictionary new];
        for (id k in o) { d[[k description]] = DBJSONSafe(o[k], depth + 1); if (d.count >= 2000) break; }
        return d;
    }
    if ([o isKindOfClass:NSDate.class]) return @([o timeIntervalSince1970]);
    if ([o isKindOfClass:NSURL.class]) return [o absoluteString];
    if ([o isKindOfClass:NSData.class]) {
        NSData *data = o;
        if (data.length <= 65536) return @{@"b64": [data base64EncodedStringWithOptions:0]};
        return [NSString stringWithFormat:@"<%lu bytes>", (unsigned long)data.length];
    }
    NSString *s = [o description] ?: @"";
    return s.length > 8000 ? [[s substringToIndex:8000] stringByAppendingString:@"…"] : s;
}

static NSData *DBSilentWAV(void) {
    const uint32_t rate = 8000, samples = 8000;  // 1 s, 16-bit mono, all zero
    NSMutableData *d = [NSMutableData dataWithLength:44 + samples * 2];
    uint8_t *p = d.mutableBytes;
    uint32_t dataLen = samples * 2, riffLen = 36 + dataLen, fmtLen = 16, byteRate = rate * 2;
    uint16_t pcm = 1, ch = 1, align = 2, bits = 16;
    memcpy(p, "RIFF", 4); memcpy(p + 4, &riffLen, 4); memcpy(p + 8, "WAVEfmt ", 8);
    memcpy(p + 16, &fmtLen, 4); memcpy(p + 20, &pcm, 2); memcpy(p + 22, &ch, 2); memcpy(p + 24, &rate, 4);
    memcpy(p + 28, &byteRate, 4); memcpy(p + 32, &align, 2); memcpy(p + 34, &bits, 2);
    memcpy(p + 36, "data", 4); memcpy(p + 40, &dataLen, 4);
    return d;
}

static void DBCrashSignal(int sig, siginfo_t *info, void *uctx) {
    int fd = open(gCrashPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        char hdr[160];
        int n = snprintf(hdr, sizeof hdr, "signal %d addr %p pid %d\n", sig, info ? info->si_addr : 0, getpid());
        if (n > 0) write(fd, hdr, (size_t)n);
        void *bt[64];
        int c = backtrace(bt, 64);
        backtrace_symbols_fd(bt, c, fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static NSArray<UIWindow *> *DBWindows(void) {
    NSMutableArray *ws = [NSMutableArray new];
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class]) [ws addObjectsFromArray:((UIWindowScene *)s).windows];
    }
    if (!ws.count) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [ws addObjectsFromArray:UIApplication.sharedApplication.windows];
#pragma clang diagnostic pop
    }
    [ws sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel < b.windowLevel ? NSOrderedAscending : a.windowLevel > b.windowLevel ? NSOrderedDescending : NSOrderedSame;
    }];
    return ws;
}

static NSString *DBViewText(id v) {
    if ([v isKindOfClass:UILabel.class]) return ((UILabel *)v).text;
    if ([v isKindOfClass:UIButton.class]) return ((UIButton *)v).currentTitle;
    if ([v isKindOfClass:UITextField.class]) return ((UITextField *)v).text.length ? ((UITextField *)v).text : ((UITextField *)v).placeholder;
    if ([v isKindOfClass:UITextView.class]) return ((UITextView *)v).text;
    return nil;
}

static UIView *DBFirstResponder(UIView *v) {
    if (v.isFirstResponder) return v;
    for (UIView *s in v.subviews) {
        UIView *f = DBFirstResponder(s);
        if (f) return f;
    }
    return nil;
}

static NSString *DBRect(CGRect r) {
    return [NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

#pragma mark - synthetic touches (the KIF technique: UITouch + IOHIDEvent fed to -[UIApplication sendEvent:])

typedef struct __IOHIDEvent *DBHIDEventRef;
typedef DBHIDEventRef (*DBHIDDigitizer_t)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                          double, double, double, double, double, Boolean, Boolean, uint32_t);
typedef DBHIDEventRef (*DBHIDFinger_t)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, double, double,
                                       double, double, double, double, double, double, Boolean, Boolean, uint32_t);
typedef void (*DBHIDAppend_t)(DBHIDEventRef, DBHIDEventRef, uint32_t);
typedef void (*DBHIDSetInt_t)(DBHIDEventRef, uint32_t, long);

static DBHIDEventRef DBHIDEventForTouch(CGPoint p, UITouchPhase phase, NSString **err) {
    static DBHIDDigitizer_t digitizer;
    static DBHIDFinger_t finger;
    static DBHIDAppend_t append;
    static DBHIDSetInt_t setInt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        digitizer = (DBHIDDigitizer_t)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
        finger = (DBHIDFinger_t)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEventWithQuality");
        append = (DBHIDAppend_t)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
        setInt = (DBHIDSetInt_t)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
    });
    if (!digitizer || !finger || !append || !setInt) { *err = @"IOHIDEvent functions not found"; return NULL; }
    const uint32_t hand = 3, range = 1 << 0, touch = 1 << 1, position = 1 << 2, displayIntegrated = 0xB0019;
    uint64_t t = mach_absolute_time();
    DBHIDEventRef h = digitizer(kCFAllocatorDefault, t, hand, 0, 0, touch, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    setInt(h, displayIntegrated, 1);
    uint32_t mask = phase == UITouchPhaseMoved ? position : (range | touch);
    Boolean down = phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled;
    DBHIDEventRef f = finger(kCFAllocatorDefault, t, 1, 2, mask, p.x, p.y, 0, 0, 0, 0, 0, 0, 0, 0, down, down, 0);
    setInt(f, displayIntegrated, 1);
    append(h, f, 0);
    CFRelease(f);
    return h;
}

static void DBMsg(id obj, NSString *selName, NSMutableArray *missing, void (^call)(SEL sel)) {
    SEL sel = NSSelectorFromString(selName);
    if ([obj respondsToSelector:sel]) call(sel); else [missing addObject:selName];
}

/// Sends one phase of `touch` (created on Began). Returns an error string or nil.
static NSString *DBSendTouch(UITouch *touch, UIWindow *w, CGPoint p, UITouchPhase phase) {
    NSMutableArray *missing = [NSMutableArray new];
    NSString *err = nil;
    DBHIDEventRef hid = DBHIDEventForTouch(p, phase, &err);
    if (!hid) return err;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (phase == UITouchPhaseBegan) {
        UIView *hit = [w hitTest:p withEvent:nil];
        DBMsg(touch, @"setWindow:", missing, ^(SEL s) { ((void (*)(id, SEL, id))objc_msgSend)(touch, s, w); });
        DBMsg(touch, @"_setLocationInWindow:resetPrevious:", missing, ^(SEL s) { ((void (*)(id, SEL, CGPoint, BOOL))objc_msgSend)(touch, s, p, YES); });
        DBMsg(touch, @"setView:", missing, ^(SEL s) { ((void (*)(id, SEL, id))objc_msgSend)(touch, s, hit); });
        DBMsg(touch, @"_setIsFirstTouchForView:", missing, ^(SEL s) { ((void (*)(id, SEL, BOOL))objc_msgSend)(touch, s, YES); });
        DBMsg(touch, @"setTapCount:", missing, ^(SEL s) { ((void (*)(id, SEL, NSUInteger))objc_msgSend)(touch, s, 1); });
        SEL gv = NSSelectorFromString(@"setGestureView:");
        if ([touch respondsToSelector:gv]) ((void (*)(id, SEL, id))objc_msgSend)(touch, gv, hit);
    } else {
        DBMsg(touch, @"_setLocationInWindow:resetPrevious:", missing, ^(SEL s) { ((void (*)(id, SEL, CGPoint, BOOL))objc_msgSend)(touch, s, p, NO); });
    }
    DBMsg(touch, @"setPhase:", missing, ^(SEL s) { ((void (*)(id, SEL, NSInteger))objc_msgSend)(touch, s, phase); });
    DBMsg(touch, @"setTimestamp:", missing, ^(SEL s) { ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(touch, s, now); });
    DBMsg(touch, @"_setHidEvent:", missing, ^(SEL s) { ((void (*)(id, SEL, DBHIDEventRef))objc_msgSend)(touch, s, hid); });
    UIApplication *app = UIApplication.sharedApplication;
    UIEvent *ev = nil;
    SEL te = NSSelectorFromString(@"_touchesEvent");
    if ([app respondsToSelector:te]) ev = ((id (*)(id, SEL))objc_msgSend)(app, te); else [missing addObject:@"_touchesEvent"];
    if (ev) {
        DBMsg(ev, @"_clearTouches", missing, ^(SEL s) { ((void (*)(id, SEL))objc_msgSend)(ev, s); });
        DBMsg(ev, @"_setHIDEvent:", missing, ^(SEL s) { ((void (*)(id, SEL, DBHIDEventRef))objc_msgSend)(ev, s, hid); });
        DBMsg(ev, @"_addTouch:forDelayedDelivery:", missing, ^(SEL s) { ((void (*)(id, SEL, id, BOOL))objc_msgSend)(ev, s, touch, NO); });
    }
    CFRelease(hid);
    if (missing.count) return [@"missing private API: " stringByAppendingString:[missing componentsJoinedByString:@", "]];
    [app sendEvent:ev];
    return nil;
}

/// Window under a screen point (topmost visible first) and the point in its coordinates.
static UIWindow *DBWindowAt(CGPoint screen, CGPoint *local) {
    for (UIWindow *w in DBWindows().reverseObjectEnumerator) {
        if (w.hidden || w.alpha < 0.01) continue;
        CGPoint p = [w convertPoint:screen fromWindow:nil];
        // UITextEffectsWindow (created by the first touch or keyboard) covers the screen but hit-tests to nil
        if ([w pointInside:p withEvent:nil] && [w hitTest:p withEvent:nil]) { *local = p; return w; }
    }
    return nil;
}

static BOOL DBEnableAXAutomation(void);

#pragma mark - extension registry

@interface DBExtOp : NSObject
@property(copy) LCDevBusOpHandler handler;
@property BOOL onMain;
@end
@implementation DBExtOp
@end

static NSMutableDictionary<NSString *, DBExtOp *> *gExtOps;
static NSMutableArray *gStartHooks;
static NSMutableDictionary *gStatus;
static NSObject *gExtLock;

static void DBExtInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gExtOps = [NSMutableDictionary new];
        gStartHooks = [NSMutableArray new];
        gStatus = [NSMutableDictionary new];
        gExtLock = [NSObject new];
    });
}

void LCDevBusRegisterOps(NSArray<NSString *> *ops, BOOL main, LCDevBusOpHandler handler) {
    DBExtInit();
    DBExtOp *e = [DBExtOp new];
    e.handler = handler;
    e.onMain = main;
    @synchronized (gExtLock) { for (NSString *op in ops) gExtOps[op] = e; }
}

static DBExtOp *DBExtFor(NSString *op) {
    DBExtInit();
    @synchronized (gExtLock) { return gExtOps[op]; }
}

static NSArray *DBExtNames(void) {
    DBExtInit();
    @synchronized (gExtLock) { return gExtOps.allKeys; }
}

#pragma mark - agent

@interface LCDevBusAgent : NSObject
+ (instancetype)shared;
- (void)log:(NSString *)msg;
- (void)sendJSON:(NSDictionary *)obj;
- (void)wakeAsync:(NSString *)why;
- (void)statusChanged;
@property(readonly) NSString *role;
@end

@implementation LCDevBusAgent {
    dispatch_queue_t _q;
    NSString *_role, *_app, *_sid, *_device;
    NSArray<NSString *> *_endpoints;
    NSString *_token;
    NSDictionary *_cfg;
    NSUInteger _epIndex, _gen, _failures;
    nw_connection_t _conn;
    BOOL _ready, _reconnectPending;
    CFAbsoluteTime _lastRx, _attemptStart;
    dispatch_source_t _pingTimer;
    NSString *_connectedURL;
    nw_path_monitor_t _monitor;
    // incoming put
    NSFileHandle *_putFH;
    NSString *_putPath;
    long long _putLeft;
    BOOL _putInstall, _putDiscard;
    DBReply _putReply;
    // logs
    NSMutableArray<NSString *> *_ring, *_pending;
    BOOL _flushScheduled;
    // host (LC UI) integration
    NSMutableDictionary<NSString *, DBHostHandler> *_hostOps;
    NSArray *_lastApps;
    // keepalive (main thread)
    id<DBAudioPlayer> _player;
    BOOL _keepalive;
    // idempotency: results of requests that carried "idem", replayed instead of re-run (on _q)
    NSMutableDictionary<NSString *, NSDictionary *> *_idemDone;
    NSMutableArray<NSString *> *_idemOrder;
    NSMutableDictionary<NSString *, NSMutableArray<DBReply> *> *_idemRunning;
    BOOL _statusPending;
}

- (NSString *)role { return _role; }

+ (instancetype)shared {
    static LCDevBusAgent *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [self new]; });
    return a;
}

#pragma mark start / config

- (void)startWithRole:(NSString *)role app:(NSString *)app {
    if (_q) return;
    _q = dispatch_queue_create("devbus.agent", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_q, (__bridge void *)self, (__bridge void *)self, NULL);
    _role = role;
    _app = app;
    uint32_t r = arc4random();
    _sid = [NSString stringWithFormat:@"%08x", r];
    _ring = [NSMutableArray new];
    _pending = [NSMutableArray new];
    _hostOps = [NSMutableDictionary new];
    _device = UIDevice.currentDevice.name ?: @"iPhone";
    [self loadConfig];
    if ([_cfg[@"crash"] boolValue] || !_cfg[@"crash"]) [self installCrashHandlers];
    if (!_cfg[@"logs"] || [_cfg[@"logs"] boolValue]) [self startLogCapture];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:LCDevBusRegisterNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSArray *ops = n.userInfo[@"ops"];
        DBHostHandler h = n.userInfo[@"handler"];
        if (![ops isKindOfClass:NSArray.class] || !h) return;
        dispatch_async(self->_q, ^{
            for (NSString *op in ops) self->_hostOps[op] = h;
            if (self->_ready) [self sendJSON:[self hello]];
        });
    }];
    [nc addObserverForName:LCDevBusEmitNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSDictionary *ev = n.userInfo;
        if (![ev isKindOfClass:NSDictionary.class]) return;
        dispatch_async(self->_q, ^{
            if ([ev[@"ev"] isEqual:@"apps"]) self->_lastApps = ev[@"apps"];
            [self sendJSON:ev];
        });
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        dispatch_async(self->_q, ^{ [self wake:@"active"]; });
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        [self log:@"entered background"];
    }];

    _monitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(_monitor, _q);
    nw_path_monitor_set_update_handler(_monitor, ^(nw_path_t path) {
        if (nw_path_get_status(path) == nw_path_status_satisfied) [self wake:@"network"];
    });
    nw_path_monitor_start(_monitor);

    // keepalive: bool, or {"host":true,"liveprocess":true,"guest":false}; default on for host and liveprocess
    id ka = _cfg[@"keepalive"];
    if ([ka isKindOfClass:NSDictionary.class]) ka = ka[role];
    BOOL keep = ka ? [ka boolValue] : ![role isEqualToString:@"guest"];
    if (keep) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self setKeepalive:YES]; });
    }
    _idemDone = [NSMutableDictionary new];
    _idemOrder = [NSMutableArray new];
    _idemRunning = [NSMutableDictionary new];
    [self loadIdem];
    dispatch_async(_q, ^{ [self connect]; });
    DBExtInit();
    NSArray *hooks;
    @synchronized (gExtLock) { hooks = [gStartHooks copy]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^h)(NSString *) in hooks) {
            @try { h(role); } @catch (NSException *e) { [self log:[NSString stringWithFormat:@"start hook: %@", e]]; }
        }
        DBEnableAXAutomation();  // accessibility trees are built lazily: turn automation on before the first ui.find
        // after the hooks (so extension ops exist) and once UIKit is up
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), self->_q, ^{ [self runAutostart]; });
    });
}

#pragma mark idempotency (on _q)

- (NSString *)idemPath {
    NSString *g = self.groupDir;
    return g ? [g stringByAppendingPathComponent:[NSString stringWithFormat:@"devbus/idem-%@.json", _role]] : nil;
}

- (void)loadIdem {
    NSString *p = self.idemPath;
    NSDictionary *d = p ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:p] ?: NSData.data options:0 error:nil] : nil;
    if (![d isKindOfClass:NSDictionary.class]) return;
    for (NSString *k in d[@"order"]) if ([d[@"done"][k] isKindOfClass:NSDictionary.class]) { _idemDone[k] = d[@"done"][k]; [_idemOrder addObject:k]; }
}

- (void)rememberIdem:(NSString *)key reply:(NSDictionary *)r {
    // Keep small replies only (no blobs); 64 most recent; persisted so a relaunched process does not re-run a delivered job.
    NSMutableDictionary *m = [r mutableCopy];
    [m removeObjectForKey:@"id"];
    NSData *probe = [NSJSONSerialization dataWithJSONObject:DBJSONSafe(m, 0) options:0 error:nil];
    if (probe.length > 16384) m = [@{@"ok": r[@"ok"] ?: @YES, @"truncated": @YES} mutableCopy];
    _idemDone[key] = m;
    [_idemOrder removeObject:key];
    [_idemOrder addObject:key];
    while (_idemOrder.count > 64) { [_idemDone removeObjectForKey:_idemOrder.firstObject]; [_idemOrder removeObjectAtIndex:0]; }
    NSString *p = self.idemPath;
    if (!p) return;
    [NSFileManager.defaultManager createDirectoryAtPath:p.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *d = [NSJSONSerialization dataWithJSONObject:DBJSONSafe(@{@"order": _idemOrder, @"done": _idemDone}, 0) options:0 error:nil];
    [d writeToFile:p atomically:YES];
}

#pragma mark seq / autostart scripts (on _q)

/// Runs ops in order inside this process (no round trip per step). A step: {op, ...args, delay?: seconds before it}.
- (void)runSteps:(NSArray *)steps stopOnError:(BOOL)stop reply:(DBReply)reply {
    if (![steps isKindOfClass:NSArray.class]) return reply(DBErr(@"need steps: [{op, ...}]"));
    NSSet *blobOps = [NSSet setWithArray:@[@"get", @"put", @"ui.screenshot", @"seq"]];
    NSMutableArray *results = [NSMutableArray new];
    __block void (^next)(NSUInteger);
    next = ^(NSUInteger i) {
        if (i >= steps.count) { next = nil; return reply(@{@"results": results, @"ok": @YES}); }
        NSDictionary *st = steps[i];
        if (![st isKindOfClass:NSDictionary.class] || ![st[@"op"] isKindOfClass:NSString.class] || [blobOps containsObject:st[@"op"]]) {
            next = nil;
            return reply(DBErr(@"step %lu: need an op (not get/put/ui.screenshot/seq)", (unsigned long)i));
        }
        double delay = [st[@"delay"] doubleValue];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self->_q, ^{
            [self dispatch:st reply:^(NSDictionary *r) {
                dispatch_async(self->_q, ^{
                    NSMutableDictionary *m = [r ?: @{} mutableCopy];
                    m[@"op"] = st[@"op"];
                    if (!m[@"ok"]) m[@"ok"] = @YES;
                    [results addObject:m];
                    if (stop && ![m[@"ok"] boolValue]) {
                        next = nil;
                        return reply(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"step %lu (%@) failed: %@", (unsigned long)i, st[@"op"], m[@"error"]], @"results": results});
                    }
                    void (^n)(NSUInteger) = next;  // strong local: `next` may be cleared while the block runs
                    if (n) n(i + 1);
                });
            }];
        });
    };
    void (^first)(NSUInteger) = next;
    first(0);
}

/// Per-app satellite scripts: <group>/devbus/apps/<bundle>.json = {"steps": [...]} runs in that app's process at start
/// (bundle = the guest's bundle id; "host" for the LC UI). E.g. turn on network logging every time an app launches.
- (void)runAutostart {
    NSString *key = [_role isEqualToString:@"host"] ? @"host" : (_app ?: NSBundle.mainBundle.bundleIdentifier ?: @"");
    NSString *p = [self.groupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"devbus/apps/%@.json", key]];
    NSData *data = p ? [NSData dataWithContentsOfFile:p] : nil;
    if (!data) return;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![j isKindOfClass:NSDictionary.class]) { [self log:[NSString stringWithFormat:@"autostart %@: bad JSON", key]]; return; }
    [self log:[NSString stringWithFormat:@"autostart %@: %lu steps", key, (unsigned long)[j[@"steps"] count]]];
    [self runSteps:j[@"steps"] stopOnError:NO reply:^(NSDictionary *r) {
        NSData *out = [NSJSONSerialization dataWithJSONObject:DBJSONSafe(r, 0) options:0 error:nil];
        NSString *s = [[NSString alloc] initWithData:out ?: NSData.data encoding:NSUTF8StringEncoding] ?: @"";
        [self log:[NSString stringWithFormat:@"autostart %@ done: %@", key, s.length > 2000 ? [s substringToIndex:2000] : s]];
    }];
}

#pragma mark extension glue

- (void)wakeAsync:(NSString *)why {
    if (!_q) return;
    dispatch_async(_q, ^{ [self wake:why]; });
}

- (void)statusChanged {
    if (!_q) return;
    dispatch_async(_q, ^{
        if (self->_statusPending) return;
        self->_statusPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), self->_q, ^{
            self->_statusPending = NO;
            if (self->_ready) [self sendJSON:@{@"ev": @"status", @"status": [self status]}];
        });
    });
}

- (NSDictionary *)status {
    NSMutableDictionary *s;
    @synchronized (gExtLock) { s = [gStatus mutableCopy]; }
    s[@"keepalive"] = @(_keepalive);
    s[@"uptime"] = @((long)NSProcessInfo.processInfo.systemUptime);
    return s;
}

- (NSString *)docs {
    const char *h = getenv("LC_HOME_PATH") ?: getenv("HOME");
    return [NSString stringWithFormat:@"%s/Documents", h];
}

- (NSString *)groupDir {
    NSString *g = LCSharedUtils.appGroupPath.path;
    return g ? [g stringByAppendingPathComponent:@"LiveContainer"] : nil;
}

- (void)loadConfig {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *groupCfg = self.groupDir ? [self.groupDir stringByAppendingPathComponent:@"devbus.json"] : nil;
    NSString *docsCfg = [self.docs stringByAppendingPathComponent:@"devbus.json"];
    NSDictionary *best = nil;
    NSDate *bestDate = nil;
    NSString *bestPath = nil;
    for (NSString *p in @[groupCfg ?: @"", docsCfg]) {
        if (!p.length) continue;
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (!d) continue;
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:NSDictionary.class]) continue;
        NSDate *m = [fm attributesOfItemAtPath:p error:nil].fileModificationDate ?: NSDate.distantPast;
        if (!bestDate || [m compare:bestDate] == NSOrderedDescending) { best = j; bestDate = m; bestPath = p; }
    }
    // Keep a copy in the app group so LiveProcess guests (separate HOME) can read it.
    if (best && groupCfg && [bestPath isEqualToString:docsCfg]) {
        [fm createDirectoryAtPath:self.groupDir withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSData dataWithContentsOfFile:docsCfg] writeToFile:groupCfg atomically:YES];
    }
    _cfg = best ?: @{};
    NSMutableArray *eps = [NSMutableArray new];
    for (id e in ([best[@"endpoints"] isKindOfClass:NSArray.class] ? best[@"endpoints"] : @[])) {
        if ([e isKindOfClass:NSString.class] && [e length]) [eps addObject:e];
    }
    if (!eps.count && [best[@"host"] isKindOfClass:NSString.class]) {
        [eps addObject:[NSString stringWithFormat:@"ws://%@:%@", best[@"host"], best[@"port"] ?: @8765]];
    }
    _endpoints = eps;
    _token = [best[@"token"] isKindOfClass:NSString.class] ? best[@"token"] : nil;
}

- (void)installCrashHandlers {
    NSString *dir = self.groupDir ? [self.groupDir stringByAppendingPathComponent:@"devbus"] : [self.docs stringByAppendingPathComponent:@"devbus"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"crash-%@-%@.txt", _role, _sid]];
    strlcpy(gCrashPath, p.fileSystemRepresentation, sizeof gCrashPath);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = DBCrashSignal;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP};
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) sigaction(sigs[i], &sa, NULL);
}

- (NSArray<NSString *> *)takeCrashReports {
    NSString *dir = [[NSString stringWithUTF8String:gCrashPath] stringByDeletingLastPathComponent];
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if (![f hasPrefix:@"crash-"] || [f containsString:_sid]) continue;
        NSString *p = [dir stringByAppendingPathComponent:f];
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (s.length) [out addObject:[NSString stringWithFormat:@"%@\n%@", f, s]];
        [NSFileManager.defaultManager removeItemAtPath:p error:nil];
    }
    return out;
}

#pragma mark logs

- (void)startLogCapture {
    setenv("OS_ACTIVITY_DT_MODE", "YES", 1);  // NSLog also writes to stderr
    int fds[2];
    if (pipe(fds) != 0) return;
    gOrigStderr = dup(STDERR_FILENO);
    dup2(fds[1], STDOUT_FILENO);
    dup2(fds[1], STDERR_FILENO);
    close(fds[1]);
    setvbuf(stdout, NULL, _IOLBF, 0);
    int rfd = fds[0];
    [NSThread detachNewThreadWithBlock:^{
        NSMutableData *acc = [NSMutableData new];
        char buf[4096];
        ssize_t n;
        while ((n = read(rfd, buf, sizeof buf)) > 0) {
            if (gOrigStderr >= 0) write(gOrigStderr, buf, (size_t)n);
            [acc appendBytes:buf length:(NSUInteger)n];
            const char *b = acc.bytes;
            NSUInteger start = 0;
            for (NSUInteger i = 0; i < acc.length; i++) {
                if (b[i] != '\n') continue;
                NSString *line = [[NSString alloc] initWithBytes:b + start length:i - start encoding:NSUTF8StringEncoding];
                if (line.length) [self addLogLine:line];
                start = i + 1;
            }
            if (start) [acc replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
            if (acc.length > 16384) {
                [self addLogLine:[[NSString alloc] initWithData:acc encoding:NSUTF8StringEncoding] ?: @"<binary>"];
                acc.length = 0;
            }
        }
    }];
}

- (void)addLogLine:(NSString *)line {
    dispatch_async(_q, ^{
        [self->_ring addObject:line];
        if (self->_ring.count > 500) [self->_ring removeObjectsInRange:NSMakeRange(0, self->_ring.count - 500)];
        [self->_pending addObject:line];
        if (self->_pending.count > 2000) [self->_pending removeObjectsInRange:NSMakeRange(0, self->_pending.count - 2000)];
        if (!self->_flushScheduled) {
            self->_flushScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), self->_q, ^{
                self->_flushScheduled = NO;
                [self flushLogs];
            });
        }
    });
}

- (void)flushLogs {
    if (!_ready || !_pending.count) return;
    [self sendJSON:@{@"ev": @"log", @"lines": [_pending copy]}];
    [_pending removeAllObjects];
}

- (void)log:(NSString *)msg {
    NSString *line = [@"[devbus] " stringByAppendingString:msg];
    if (gOrigStderr >= 0) {
        NSData *d = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        write(gOrigStderr, d.bytes, d.length);
    }
    if (_q) [self addLogLine:line];
}

#pragma mark connection (all on _q)

- (void)wake:(NSString *)why {
    if (!_endpoints.count) [self loadConfig];
    if (!_endpoints.count) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_ready) {
        if (now - _lastRx > 25) { [self log:[NSString stringWithFormat:@"stale on %@, reconnecting", why]]; [self failed:_gen]; }
        return;
    }
    if (_conn && now - _attemptStart < 3) return;
    _failures = 0;
    [self connect];
}

- (void)connect {
    if (_conn) { nw_connection_cancel(_conn); _conn = nil; }
    _ready = NO;
    if (!_endpoints.count || !_token) return;
    NSUInteger gen = ++_gen;
    _attemptStart = CFAbsoluteTimeGetCurrent();
    NSString *base = _endpoints[_epIndex % _endpoints.count];
    if (![base containsString:@"://"]) base = [@"ws://" stringByAppendingString:base];
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSString *url = [NSString stringWithFormat:@"%@/ws?token=%@&sid=%@", base, _token, _sid];
    BOOL tls = [base hasPrefix:@"wss://"];

    nw_endpoint_t ep = nw_endpoint_create_url(url.UTF8String);
    if (!ep) { _epIndex++; [self reconnectAfter:1]; return; }
    nw_parameters_configure_protocol_block_t tcp = ^(nw_protocol_options_t o) {
        nw_tcp_options_set_enable_keepalive(o, true);
        nw_tcp_options_set_keepalive_idle_time(o, 15);
        nw_tcp_options_set_connection_timeout(o, 6);
        nw_tcp_options_set_no_delay(o, true);
    };
    nw_parameters_t params = nw_parameters_create_secure_tcp(tls ? NW_PARAMETERS_DEFAULT_CONFIGURATION : NW_PARAMETERS_DISABLE_PROTOCOL, tcp);
    nw_protocol_options_t ws = nw_ws_create_options(nw_ws_version_13);
    nw_ws_options_set_auto_reply_ping(ws, true);
    nw_ws_options_set_maximum_message_size(ws, 16 << 20);
    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_protocol_stack_prepend_application_protocol(stack, ws);

    nw_connection_t c = nw_connection_create(ep, params);
    _conn = c;
    nw_connection_set_queue(c, _q);
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t st, nw_error_t err) {
        if (gen != self->_gen) return;
        switch (st) {
            case nw_connection_state_ready:
                self->_ready = YES;
                self->_failures = 0;
                self->_connectedURL = base;
                self->_lastRx = CFAbsoluteTimeGetCurrent();
                [self sendJSON:[self hello]];
                [self flushLogs];
                [self startPing];
                [self receive:c gen:gen];
                break;
            case nw_connection_state_waiting:
            case nw_connection_state_failed:
                [self failed:gen];
                break;
            default:
                break;
        }
    });
    nw_connection_set_better_path_available_handler(c, ^(bool better) {
        if (better && gen == self->_gen && self->_ready) { [self log:@"better path available"]; [self failed:gen]; }
    });
    nw_connection_start(c);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), _q, ^{
        if (gen == self->_gen && !self->_ready) [self failed:gen];
    });
}

- (void)failed:(NSUInteger)gen {
    if (gen != _gen) return;
    BOOL wasReady = _ready;
    _ready = NO;
    _gen++;
    [self stopPing];
    if (_conn) { nw_connection_cancel(_conn); _conn = nil; }
    [self abortPut];
    double delay = 0.5;
    if (!wasReady) {
        _epIndex++;
        if (_epIndex % MAX(_endpoints.count, 1) == 0) {  // tried every endpoint
            _failures++;
            delay = MIN(30.0, pow(2.0, MIN(_failures, 5)));
        } else {
            delay = 0.1;
        }
    }
    // jitter (±25%) so the host and every guest do not reconnect in lockstep after a hub restart
    delay *= 0.75 + (arc4random_uniform(1000) / 2000.0);
    [self reconnectAfter:delay];
}

- (void)reconnectAfter:(double)delay {
    if (_reconnectPending) return;
    _reconnectPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), _q, ^{
        self->_reconnectPending = NO;
        if (!self->_ready) [self connect];
    });
}

- (void)startPing {
    [self stopPing];
    NSUInteger gen = _gen;
    _pingTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
    dispatch_source_set_timer(_pingTimer, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(_pingTimer, ^{
        if (gen != self->_gen || !self->_ready || !self->_conn) return;
        if (CFAbsoluteTimeGetCurrent() - self->_lastRx > 50) { [self log:@"watchdog: silent for 50s"]; [self failed:gen]; return; }
        nw_protocol_metadata_t md = nw_ws_create_metadata(nw_ws_opcode_ping);
        nw_ws_metadata_set_pong_handler(md, self->_q, ^(nw_error_t e) { if (!e) self->_lastRx = CFAbsoluteTimeGetCurrent(); });
        nw_content_context_t ctx = nw_content_context_create("ping");
        nw_content_context_set_metadata_for_protocol(ctx, md);
        nw_connection_send(self->_conn, dispatch_data_empty, ctx, true, NW_CONNECTION_SEND_IDEMPOTENT_CONTENT);
    });
    dispatch_resume(_pingTimer);
}

- (void)stopPing {
    if (_pingTimer) { dispatch_source_cancel(_pingTimer); _pingTimer = nil; }
}

- (void)receive:(nw_connection_t)c gen:(NSUInteger)gen {
    nw_connection_receive_message(c, ^(dispatch_data_t content, nw_content_context_t ctx, bool complete, nw_error_t error) {
        if (gen != self->_gen) return;
        if (error) { [self failed:gen]; return; }
        self->_lastRx = CFAbsoluteTimeGetCurrent();
        nw_protocol_definition_t def = nw_protocol_copy_ws_definition();
        nw_protocol_metadata_t md = ctx ? nw_content_context_copy_protocol_metadata(ctx, def) : nil;
        nw_ws_opcode_t opc = md ? nw_ws_metadata_get_opcode(md) : nw_ws_opcode_invalid;
        if (opc == nw_ws_opcode_close || (!content && ctx && nw_content_context_get_is_final(ctx))) { [self failed:gen]; return; }
        NSData *data = (NSData *)content;  // dispatch_data_t is toll-free bridged to NSData
        @try {
            if (opc == nw_ws_opcode_text && data) [self handleText:data];
            else if (opc == nw_ws_opcode_binary && data) [self handleBinary:data];
        } @catch (NSException *e) {
            [self log:[NSString stringWithFormat:@"exception: %@", e]];
        }
        [self receive:c gen:gen];
    });
}

- (void)sendJSON:(NSDictionary *)obj {
    NSData *d = [NSJSONSerialization dataWithJSONObject:DBJSONSafe(obj, 0) options:0 error:nil];
    if (!d) return;
    if (dispatch_get_specific((__bridge void *)self) == (__bridge void *)self) { [self sendData:d opcode:nw_ws_opcode_text]; return; }
    dispatch_async(_q, ^{ [self sendData:d opcode:nw_ws_opcode_text]; });
}

- (void)sendData:(NSData *)d opcode:(nw_ws_opcode_t)op {
    if (!_ready || !_conn) return;
    nw_protocol_metadata_t md = nw_ws_create_metadata(op);
    nw_content_context_t ctx = nw_content_context_create("devbus");
    nw_content_context_set_metadata_for_protocol(ctx, md);
    dispatch_data_t dd = dispatch_data_create(d.bytes, d.length, _q, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(_conn, dd, ctx, true, NW_CONNECTION_SEND_IDEMPOTENT_CONTENT);
}

- (void)sendBlob:(NSData *)data header:(NSDictionary *)header {
    NSMutableDictionary *h = [header mutableCopy];
    h[@"ok"] = @YES;
    h[@"blob"] = @YES;
    h[@"size"] = @(data.length);
    dispatch_async(_q, ^{
        NSData *j = [NSJSONSerialization dataWithJSONObject:DBJSONSafe(h, 0) options:0 error:nil];
        [self sendData:j opcode:nw_ws_opcode_text];
        const NSUInteger chunk = 256 * 1024;
        for (NSUInteger off = 0; off < data.length; off += chunk) {
            [self sendData:[data subdataWithRange:NSMakeRange(off, MIN(chunk, data.length - off))] opcode:nw_ws_opcode_binary];
        }
    });
}

#pragma mark hello

- (NSArray *)opList {
    NSMutableArray *ops = [@[@"ping", @"info", @"fs.ls", @"fs.stat", @"fs.rm", @"fs.mkdir", @"fs.mv", @"fs.read", @"fs.write",
                            @"get", @"put", @"config.reload", @"defaults.get", @"defaults.set", @"defaults.del", @"defaults.dump", @"pb.get", @"pb.set",
                            @"url.open", @"objc.kvc", @"objc.call", @"objc.classes", @"objc.methods", @"ui.tree", @"ui.screenshot",
                            @"ui.tap", @"ui.type", @"ui.touch", @"ui.drag", @"dlopen", @"log.backlog", @"keepalive", @"probe",
                            @"proc.exit", @"proc.ui", @"proc.launch", @"proc.crash",
                            @"ui.find", @"ui.elements", @"ui.tapq", @"ui.wait", @"seq"] mutableCopy];
    [ops addObjectsFromArray:_hostOps.allKeys];
    [ops addObjectsFromArray:DBExtNames()];
    return ops;
}

- (NSDictionary *)hello {
    NSMutableDictionary *h = [@{@"ev": @"hello", @"proto": @2, @"sid": _sid, @"role": _role, @"pid": @(getpid()),
                                @"device": _device ?: @"", @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                                @"name": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"",
                                @"scheme": NSUserDefaults.lcAppUrlScheme ?: @"", @"ops": [self opList],
                                @"keepalive": @(_keepalive), @"status": [self status]} mutableCopy];
    // Commit this LC Dev was built from (stamped by the "Dev build" workflow); tells the PC whether an update really landed.
    NSString *build = [NSUserDefaults.lcMainBundle objectForInfoDictionaryKey:@"LCDevBuild"];
    if (build) h[@"build"] = build;
    if (_app) h[@"app"] = _app;
    if (_lastApps) h[@"apps"] = _lastApps;
    NSArray *crashes = [self takeCrashReports];
    if (crashes.count) h[@"crash"] = crashes;
    NSString *err = [NSUserDefaults.lcUserDefaults stringForKey:@"error"];
    if (err) h[@"error"] = err;
    return h;
}

#pragma mark dispatch

- (NSString *)resolve:(NSString *)p {
    if (![p isKindOfClass:NSString.class]) return nil;
    NSDictionary *roots = @{@"@docs": self.docs, @"@group": self.groupDir ?: @"/nonexistent", @"@bundle": NSBundle.mainBundle.bundlePath,
                            @"@lc": NSUserDefaults.lcMainBundle.bundlePath ?: @"", @"@tmp": NSTemporaryDirectory()};
    for (NSString *k in roots) {
        if ([p isEqualToString:k] || [p hasPrefix:[k stringByAppendingString:@"/"]]) return [roots[k] stringByAppendingString:[p substringFromIndex:k.length]];
    }
    if ([p isEqualToString:@"~"] || [p hasPrefix:@"~/"]) return [@(getenv("HOME") ?: "") stringByAppendingString:[p substringFromIndex:1]];
    return p;
}

- (void)handleText:(NSData *)data {
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"op"] isKindOfClass:NSString.class]) return;
    id rid = d[@"id"] ?: NSNull.null;
    NSString *idem = [d[@"idem"] isKindOfClass:NSString.class] ? d[@"idem"] : nil;
    if (idem) {
        // Same job delivered again (hub retry after a reconnect): replay the stored result, or join the running one.
        NSDictionary *done = _idemDone[idem];
        if (done) {
            NSMutableDictionary *m = [done mutableCopy];
            m[@"id"] = rid;
            m[@"replayed"] = @YES;
            [self sendJSON:m];
            return;
        }
        NSMutableArray *waiting = _idemRunning[idem];
        if (waiting) {
            [waiting addObject:^(NSDictionary *r) { NSMutableDictionary *m = [r mutableCopy]; m[@"id"] = rid; m[@"replayed"] = @YES; [self sendJSON:m]; }];
            return;
        }
        _idemRunning[idem] = [NSMutableArray new];
    }
    __block BOOL replied = NO;
    DBReply reply = ^(NSDictionary *r) {
        NSMutableDictionary *m = [r ?: @{} mutableCopy];
        m[@"id"] = rid;
        if (!m[@"ok"]) m[@"ok"] = @YES;
        [self sendJSON:m];
        if (idem) dispatch_async(self->_q, ^{
            if (replied) return;
            replied = YES;
            [self rememberIdem:idem reply:m];
            for (DBReply w in self->_idemRunning[idem]) w(m);
            [self->_idemRunning removeObjectForKey:idem];
        });
    };
    [self dispatch:d reply:reply];
}

/// Routes one request to its handler (host op, extension op, main-thread op or agent-queue op). Call on _q.
- (void)dispatch:(NSDictionary *)d reply:(DBReply)reply {
    NSString *op = d[@"op"];
    DBHostHandler host = _hostOps[op];
    if (host) {
        dispatch_async(dispatch_get_main_queue(), ^{ host(d, reply); });
        return;
    }
    DBExtOp *ext = DBExtFor(op);
    if (ext) {
        void (^go)(void) = ^{
            @try { ext.handler(d, reply); }
            @catch (NSException *e) { reply(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"%@: %@", e.name, e.reason]}); }
        };
        if (ext.onMain) dispatch_async(dispatch_get_main_queue(), go); else go();
        return;
    }
    static NSSet *mainOps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mainOps = [NSSet setWithArray:@[@"pb.get", @"pb.set", @"url.open", @"objc.kvc", @"objc.call", @"ui.tree", @"ui.screenshot",
                                        @"ui.tap", @"ui.type", @"ui.touch", @"ui.drag", @"keepalive", @"proc.exit", @"proc.ui",
                                        @"proc.launch", @"proc.crash", @"ui.find", @"ui.elements", @"ui.tapq", @"ui.wait"]];
    });
    void (^run)(void) = ^{
        @try {
            [self run:op args:d reply:reply];
        } @catch (NSException *e) {
            reply(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"%@: %@", e.name, e.reason]});
        }
    };
    if ([mainOps containsObject:op]) dispatch_async(dispatch_get_main_queue(), run);
    else run();
}

static NSDictionary *DBErr(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static NSDictionary *DBErr(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    return @{@"ok": @NO, @"error": s};
}

- (void)run:(NSString *)op args:(NSDictionary *)a reply:(DBReply)reply {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *path = [self resolve:a[@"path"]];
    NSError *err = nil;

    if ([op isEqualToString:@"ping"]) {
        reply(@{@"pong": @YES, @"role": _role, @"sid": _sid});
    } else if ([op isEqualToString:@"seq"]) {
        [self runSteps:a[@"steps"] stopOnError:a[@"stop_on_error"] ? [a[@"stop_on_error"] boolValue] : YES reply:reply];
    } else if ([op isEqualToString:@"info"]) {
        reply([self info]);
    } else if ([op isEqualToString:@"config.reload"]) {
        // Re-read devbus.json; if the endpoint list changed, reconnect (to the first endpoint) after replying.
        NSArray *old = _endpoints;
        [self loadConfig];
        BOOL changed = ![old isEqualToArray:_endpoints];
        reply(@{@"endpoints": _endpoints ?: @[], @"reconnecting": @(changed)});
        if (changed) {
            _epIndex = 0;
            NSUInteger gen = _gen;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), _q, ^{ [self failed:gen]; });
        }
    } else if ([op isEqualToString:@"log.backlog"]) {
        reply(@{@"lines": [_ring copy]});
    } else if ([op isEqualToString:@"fs.ls"]) {
        NSArray *names = [fm contentsOfDirectoryAtPath:path error:&err];
        if (!names) return reply(DBErr(@"%@", err.localizedDescription));
        NSMutableArray *out = [NSMutableArray new];
        for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
            NSDictionary *at = [fm attributesOfItemAtPath:[path stringByAppendingPathComponent:n] error:nil];
            [out addObject:@{@"name": n, @"dir": @([at.fileType isEqualToString:NSFileTypeDirectory]), @"size": @(at.fileSize),
                             @"mtime": @(at.fileModificationDate.timeIntervalSince1970)}];
        }
        reply(@{@"path": path, @"entries": out});
    } else if ([op isEqualToString:@"fs.stat"]) {
        NSDictionary *at = [fm attributesOfItemAtPath:path error:&err];
        at ? reply(@{@"path": path, @"attrs": at}) : reply(DBErr(@"%@", err.localizedDescription));
    } else if ([op isEqualToString:@"fs.rm"]) {
        [fm removeItemAtPath:path error:&err] ? reply(@{}) : reply(DBErr(@"%@", err.localizedDescription));
    } else if ([op isEqualToString:@"fs.mkdir"]) {
        [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:&err] ? reply(@{}) : reply(DBErr(@"%@", err.localizedDescription));
    } else if ([op isEqualToString:@"fs.mv"]) {
        NSString *to = [self resolve:a[@"to"]];
        if ([a[@"force"] boolValue]) [fm removeItemAtPath:to error:nil];
        [fm moveItemAtPath:path toPath:to error:&err] ? reply(@{}) : reply(DBErr(@"%@", err.localizedDescription));
    } else if ([op isEqualToString:@"fs.read"]) {
        NSUInteger max = a[@"max"] ? [a[@"max"] unsignedIntegerValue] : 1 << 20;
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!fh) return reply(DBErr(@"cannot open %@", path));
        NSData *d = [fh readDataOfLength:max];
        [fh closeFile];
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        s ? reply(@{@"text": s, @"bytes": @(d.length)}) : reply(@{@"b64": [d base64EncodedStringWithOptions:0], @"bytes": @(d.length)});
    } else if ([op isEqualToString:@"fs.write"]) {
        NSData *d = a[@"b64"] ? [[NSData alloc] initWithBase64EncodedString:a[@"b64"] options:0] : [a[@"text"] dataUsingEncoding:NSUTF8StringEncoding];
        if (!d || !path) return reply(DBErr(@"need path and text or b64"));
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([a[@"append"] boolValue] && [fm fileExistsAtPath:path]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            [fh seekToEndOfFile];
            [fh writeData:d];
            [fh closeFile];
        } else if (![d writeToFile:path options:NSDataWritingAtomic error:&err]) {
            return reply(DBErr(@"%@", err.localizedDescription));
        }
        reply(@{@"bytes": @(d.length), @"path": path});
    } else if ([op isEqualToString:@"get"]) {
        NSDictionary *at = [fm attributesOfItemAtPath:path error:&err];
        if (!at) return reply(DBErr(@"%@", err.localizedDescription));
        if (at.fileSize > 128 << 20) return reply(DBErr(@"too big (%llu bytes)", at.fileSize));
        NSData *d = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:&err];
        if (!d) return reply(DBErr(@"%@", err.localizedDescription));
        [self sendBlob:d header:@{@"id": a[@"id"] ?: NSNull.null, @"path": path, @"name": path.lastPathComponent}];
    } else if ([op isEqualToString:@"put"]) {
        [self beginPut:a reply:reply];
    } else if ([op hasPrefix:@"defaults."]) {
        [self defaults:op args:a reply:reply];
    } else if ([op isEqualToString:@"pb.get"]) {
        reply(@{@"text": UIPasteboard.generalPasteboard.string ?: NSNull.null});
    } else if ([op isEqualToString:@"pb.set"]) {
        UIPasteboard.generalPasteboard.string = a[@"text"] ?: @"";
        reply(@{});
    } else if ([op isEqualToString:@"url.open"]) {
        NSURL *u = [NSURL URLWithString:a[@"url"] ?: @""];
        if (!u) return reply(DBErr(@"bad url"));
        [UIApplication.sharedApplication openURL:u options:@{} completionHandler:^(BOOL ok) { reply(@{@"opened": @(ok)}); }];
    } else if ([op hasPrefix:@"objc."]) {
        [self objc:op args:a reply:reply];
    } else if ([op hasPrefix:@"ui."]) {
        [self ui:op args:a reply:reply];
    } else if ([op isEqualToString:@"dlopen"]) {
        void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        const char *e = h ? NULL : dlerror();
        h ? reply(@{@"handle": [NSString stringWithFormat:@"%p", h]}) : reply(DBErr(@"%s", e ?: "dlopen failed"));
    } else if ([op isEqualToString:@"keepalive"]) {
        if (a[@"on"]) [self setKeepalive:[a[@"on"] boolValue]];
        reply(@{@"keepalive": @(_keepalive), @"playing": @(_player.isPlaying)});
    } else if ([op isEqualToString:@"probe"]) {
        reply([self probe:a[@"what"]]);
    } else if ([op isEqualToString:@"proc.crash"]) {
        // Test the crash capture: an uncaught exception (default) or a bad memory access.
        BOOL segv = [a[@"kind"] isEqual:@"segv"];
        reply(@{@"crashing": segv ? @"segv" : @"exception"});
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (segv) { volatile int *p = (int *)(uintptr_t)8; *p = 1; }
            @throw [NSException exceptionWithName:@"DevBusTestCrash" reason:@"proc.crash requested over devbus" userInfo:nil];
        });
    } else if ([op isEqualToString:@"proc.exit"]) {
        reply(@{@"exiting": @YES});
        int code = [a[@"code"] intValue];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(code); });
    } else if ([op isEqualToString:@"proc.ui"] || [op isEqualToString:@"proc.launch"]) {
        if ([_role isEqualToString:@"liveprocess"]) return reply(DBErr(@"not in a LiveProcess guest: use proc.exit"));
        NSString *bundle = a[@"bundle"];
        if ([op isEqualToString:@"proc.launch"] && !bundle) return reply(DBErr(@"need bundle"));
        reply(@{@"relaunching": @YES});
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (bundle) {
                NSURLComponents *c = [NSURLComponents new];
                c.scheme = NSUserDefaults.lcAppUrlScheme ?: @"lcdev";
                c.host = @"livecontainer-launch";
                NSMutableArray *q = [@[[NSURLQueryItem queryItemWithName:@"bundle-name" value:bundle]] mutableCopy];
                if (a[@"container"]) [q addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:a[@"container"]]];
                c.queryItems = q;
                [LCSharedUtils launchToGuestAppWithURL:c.URL];
            } else {
                [NSUserDefaults.lcUserDefaults setObject:@"ui" forKey:@"selected"];
                [LCSharedUtils launchToGuestAppWithClassicMode:0];
            }
        });
    } else {
        reply(DBErr(@"unknown op %@ (role %@)", op, _role));
    }
}

- (NSDictionary *)info {
    task_vm_info_data_t vm;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    uint64_t footprint = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS ? vm.phys_footprint : 0;
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    return @{@"role": _role, @"sid": _sid, @"pid": @(getpid()), @"app": _app ?: NSNull.null,
             @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"", @"bundlePath": NSBundle.mainBundle.bundlePath ?: @"",
             @"lcBundlePath": NSUserDefaults.lcMainBundle.bundlePath ?: @"", @"exe": NSBundle.mainBundle.executablePath ?: @"",
             @"home": @(getenv("HOME") ?: ""), @"lcHome": @(getenv("LC_HOME_PATH") ?: ""), @"docs": self.docs,
             @"group": self.groupDir ?: NSNull.null, @"tmp": NSTemporaryDirectory(), @"os": pi.operatingSystemVersionString,
             @"footprintMB": @(footprint / 1048576.0), @"uptime": @(pi.systemUptime), @"endpoint": _connectedURL ?: NSNull.null,
             @"endpoints": _endpoints ?: @[], @"keepalive": @(_keepalive), @"tweaks": @(getenv("LC_GLOBAL_TWEAKS_FOLDER") ?: ""),
             @"thermal": @(pi.thermalState), @"lowPower": @(pi.lowPowerModeEnabled)};
}

#pragma mark put

- (void)beginPut:(NSDictionary *)a reply:(DBReply)reply {
    [self abortPut];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *name = [a[@"name"] lastPathComponent];
    long long size = [a[@"size"] longLongValue];
    NSString *dest = a[@"dest"] ? [self resolve:a[@"dest"]] : [self.docs stringByAppendingPathComponent:@"Drop"];
    BOOL isDir = NO;
    NSString *path;
    if (!a[@"dest"] || [a[@"dest"] hasSuffix:@"/"] || ([fm fileExistsAtPath:dest isDirectory:&isDir] && isDir)) {
        [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
        path = [dest stringByAppendingPathComponent:name ?: @"upload.bin"];
    } else {
        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        path = dest;
    }
    [fm removeItemAtPath:path error:nil];
    [fm createFileAtPath:path contents:nil attributes:nil];
    _putFH = [NSFileHandle fileHandleForWritingAtPath:path];
    _putPath = path;
    _putLeft = size;
    _putInstall = [a[@"install"] boolValue];
    _putReply = reply;
    _putDiscard = (_putFH == nil);
    if (_putDiscard) { reply(DBErr(@"cannot write %@", path)); _putReply = nil; }
    [self log:[NSString stringWithFormat:@"put %@ (%lld bytes)", path, size]];
    if (size <= 0) [self finishPut];
}

- (void)handleBinary:(NSData *)data {
    if (_putLeft <= 0) { [self log:[NSString stringWithFormat:@"stray binary frame (%lu bytes)", (unsigned long)data.length]]; return; }
    if (_putFH) [_putFH writeData:data];
    _putLeft -= (long long)data.length;
    if (_putLeft <= 0) [self finishPut];
}

- (void)finishPut {
    [_putFH closeFile];
    _putFH = nil;
    _putLeft = 0;
    DBReply reply = _putReply;
    _putReply = nil;
    if (_putDiscard || !reply) return;
    NSString *path = _putPath;
    if (!_putInstall) return reply(@{@"path": path});
    DBHostHandler install = _hostOps[@"install"];
    if (install) {
        reply(@{@"path": path, @"install": @"started"});
        dispatch_async(dispatch_get_main_queue(), ^{
            install(@{@"op": @"install", @"path": path}, ^(NSDictionary *r) { [self log:[NSString stringWithFormat:@"install %@ -> %@", path.lastPathComponent, r]]; });
        });
    } else {
        // Not the LC UI: leave a marker; LC UI installs pending files when it starts (proc.ui gets there).
        NSString *marker = [self.docs stringByAppendingPathComponent:@"Drop/.pending-install"];
        NSString *line = [path stringByAppendingString:@"\n"];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:marker];
        if (!fh) { [line writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
        else { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
        reply(@{@"path": path, @"install": @"deferred"});
    }
}

- (void)abortPut {
    if (!_putFH && !_putReply) return;
    [_putFH closeFile];
    _putFH = nil;
    if (_putPath && _putLeft > 0) [NSFileManager.defaultManager removeItemAtPath:_putPath error:nil];
    _putLeft = 0;
    _putReply = nil;
}

#pragma mark defaults

- (NSUserDefaults *)defaultsFor:(NSString *)domain {
    if (!domain.length || [domain isEqualToString:@"std"]) return NSUserDefaults.standardUserDefaults;
    if ([domain isEqualToString:@"lc"]) return NSUserDefaults.lcUserDefaults;
    if ([domain isEqualToString:@"shared"]) return NSUserDefaults.lcSharedDefaults;
    return [[NSUserDefaults alloc] initWithSuiteName:domain];
}

- (void)defaults:(NSString *)op args:(NSDictionary *)a reply:(DBReply)reply {
    NSUserDefaults *u = [self defaultsFor:a[@"domain"]];
    NSString *key = a[@"key"];
    if (!u) return reply(DBErr(@"no such defaults domain"));
    if ([op isEqualToString:@"defaults.dump"]) {
        NSString *prefix = a[@"prefix"] ?: @"";
        NSMutableDictionary *out = [NSMutableDictionary new];
        [u.dictionaryRepresentation enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, BOOL *stop) {
            if (!prefix.length || [k hasPrefix:prefix]) out[k] = v;
        }];
        return reply(@{@"values": out});
    }
    if (!key) return reply(DBErr(@"need key"));
    if ([op isEqualToString:@"defaults.get"]) return reply(@{@"value": [u objectForKey:key] ?: NSNull.null});
    if ([op isEqualToString:@"defaults.set"]) { [u setObject:a[@"value"] forKey:key]; return reply(@{}); }
    if ([op isEqualToString:@"defaults.del"]) { [u removeObjectForKey:key]; return reply(@{}); }
    reply(DBErr(@"unknown op %@", op));
}

#pragma mark objc (main thread)

- (UIViewController *)topVC {
    UIWindow *key = nil;
    for (UIWindow *w in DBWindows()) if (w.isKeyWindow) key = w;
    UIViewController *vc = (key ?: DBWindows().lastObject).rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (id)target:(NSString *)t {
    if (![t isKindOfClass:NSString.class]) return nil;
    if ([t isEqualToString:@"@app"]) return UIApplication.sharedApplication;
    if ([t isEqualToString:@"@delegate"]) return UIApplication.sharedApplication.delegate;
    if ([t isEqualToString:@"@window"]) { for (UIWindow *w in DBWindows()) if (w.isKeyWindow) return w; return DBWindows().lastObject; }
    if ([t isEqualToString:@"@root"]) { for (UIWindow *w in DBWindows()) if (w.isKeyWindow) return w.rootViewController; return DBWindows().lastObject.rootViewController; }
    if ([t isEqualToString:@"@top"]) return [self topVC];
    if ([t isEqualToString:@"@defaults"]) return NSUserDefaults.standardUserDefaults;
    if ([t isEqualToString:@"@bundle"]) return NSBundle.mainBundle;
    if ([t isEqualToString:@"@agent"]) return self;
    return NSClassFromString(t);
}

static BOOL DBSetArg(NSInvocation *inv, NSUInteger idx, const char *type, id v, NSMutableArray *keep, NSString **err) {
    while (*type && strchr("rnNoORV", *type)) type++;
    switch (*type) {
        case '@': { id o = (v == NSNull.null) ? nil : v; if (o) [keep addObject:o]; [inv setArgument:&o atIndex:idx]; return YES; }
        case '#': { Class c = NSClassFromString([v description]); [inv setArgument:&c atIndex:idx]; return YES; }
        case ':': { SEL s = NSSelectorFromString([v description]); [inv setArgument:&s atIndex:idx]; return YES; }
        case 'c': case 'B': { BOOL b = [v boolValue]; [inv setArgument:&b atIndex:idx]; return YES; }
        case 'C': { unsigned char x = (unsigned char)[v unsignedIntValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 's': { short x = [v shortValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'S': { unsigned short x = [v unsignedShortValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'i': { int x = [v intValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'I': { unsigned x = [v unsignedIntValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'l': case 'q': { long long x = [v longLongValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'L': case 'Q': { unsigned long long x = [v unsignedLongLongValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'f': { float x = [v floatValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        case 'd': { double x = [v doubleValue]; [inv setArgument:&x atIndex:idx]; return YES; }
        default: *err = [NSString stringWithFormat:@"unsupported argument type %s", type]; return NO;
    }
}

static id DBReturnValue(NSInvocation *inv, const char *type) {
    while (*type && strchr("rnNoORV", *type)) type++;
    switch (*type) {
        case 'v': return NSNull.null;
        case '@': case '#': { __unsafe_unretained id o = nil; [inv getReturnValue:&o]; id strong = o; return strong ?: NSNull.null; }
        case ':': { SEL s; [inv getReturnValue:&s]; return s ? NSStringFromSelector(s) : NSNull.null; }
        case 'c': case 'B': { BOOL b; [inv getReturnValue:&b]; return @(b); }
        case 'C': { unsigned char x; [inv getReturnValue:&x]; return @(x); }
        case 's': { short x; [inv getReturnValue:&x]; return @(x); }
        case 'S': { unsigned short x; [inv getReturnValue:&x]; return @(x); }
        case 'i': { int x; [inv getReturnValue:&x]; return @(x); }
        case 'I': { unsigned x; [inv getReturnValue:&x]; return @(x); }
        case 'l': case 'q': { long long x; [inv getReturnValue:&x]; return @(x); }
        case 'L': case 'Q': { unsigned long long x; [inv getReturnValue:&x]; return @(x); }
        case 'f': { float x; [inv getReturnValue:&x]; return @(x); }
        case 'd': { double x; [inv getReturnValue:&x]; return @(x); }
        default: {
            NSUInteger size = 0, align = 0;
            NSGetSizeAndAlignment(type, &size, &align);
            if (size == 0 || size > 256) return [NSString stringWithFormat:@"<%s>", type];
            NSMutableData *buf = [NSMutableData dataWithLength:size];
            [inv getReturnValue:buf.mutableBytes];
            if (!strncmp(type, "{CGRect", 7)) return DBRect(*(CGRect *)buf.bytes);
            if (!strncmp(type, "{CGSize", 7)) { CGSize s = *(CGSize *)buf.bytes; return [NSString stringWithFormat:@"%.1f,%.1f", s.width, s.height]; }
            if (!strncmp(type, "{CGPoint", 8)) { CGPoint p = *(CGPoint *)buf.bytes; return [NSString stringWithFormat:@"%.1f,%.1f", p.x, p.y]; }
            return [NSString stringWithFormat:@"<%s %@>", type, buf];
        }
    }
}

- (void)objc:(NSString *)op args:(NSDictionary *)a reply:(DBReply)reply {
    if ([op isEqualToString:@"objc.classes"]) {
        NSString *prefix = a[@"prefix"] ?: @"";
        unsigned int n = 0;
        Class *list = objc_copyClassList(&n);
        NSMutableArray *out = [NSMutableArray new];
        for (unsigned int i = 0; i < n && out.count < 3000; i++) {
            NSString *name = @(class_getName(list[i]));
            if (!prefix.length || [name hasPrefix:prefix]) [out addObject:name];
        }
        free(list);
        return reply(@{@"total": @(n), @"classes": [out sortedArrayUsingSelector:@selector(compare:)]});
    }
    if ([op isEqualToString:@"objc.methods"]) {
        Class c = NSClassFromString(a[@"class"] ?: a[@"target"] ?: @"");
        if (!c) return reply(DBErr(@"no such class"));
        NSMutableArray *inst = [NSMutableArray new], *cls = [NSMutableArray new], *props = [NSMutableArray new], *ivars = [NSMutableArray new];
        unsigned int n = 0;
        Method *m = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n; i++) [inst addObject:NSStringFromSelector(method_getName(m[i]))];
        free(m);
        m = class_copyMethodList(object_getClass(c), &n);
        for (unsigned int i = 0; i < n; i++) [cls addObject:NSStringFromSelector(method_getName(m[i]))];
        free(m);
        objc_property_t *p = class_copyPropertyList(c, &n);
        for (unsigned int i = 0; i < n; i++) [props addObject:@(property_getName(p[i]))];
        free(p);
        Ivar *iv = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) [ivars addObject:[NSString stringWithFormat:@"%s %s", ivar_getName(iv[i]), ivar_getTypeEncoding(iv[i]) ?: ""]];
        free(iv);
        return reply(@{@"class": NSStringFromClass(c), @"super": NSStringFromClass(class_getSuperclass(c)) ?: NSNull.null,
                       @"instance": inst, @"classMethods": cls, @"properties": props, @"ivars": ivars});
    }
    id obj = [self target:a[@"target"]];
    if (!obj) return reply(DBErr(@"no such target %@ (class name or @app @delegate @window @root @top @defaults @bundle)", a[@"target"]));
    NSString *kp = a[@"keyPath"];
    if (kp.length) obj = [obj valueForKeyPath:kp];
    if ([op isEqualToString:@"objc.kvc"]) {
        NSString *setKey = a[@"set"];
        if (setKey.length) {
            [obj setValue:(a[@"value"] == NSNull.null ? nil : a[@"value"]) forKeyPath:setKey];
            return reply(@{@"set": setKey});
        }
        return reply(@{@"class": NSStringFromClass([obj class]) ?: @"nil", @"value": DBJSONSafe(obj, 0)});
    }
    if ([op isEqualToString:@"objc.call"]) {
        SEL sel = NSSelectorFromString(a[@"sel"] ?: @"description");
        NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
        if (!sig) return reply(DBErr(@"%@ does not respond to %@", [obj class], a[@"sel"]));
        NSArray *args = [a[@"args"] isKindOfClass:NSArray.class] ? a[@"args"] : @[];
        if (sig.numberOfArguments - 2 != args.count) return reply(DBErr(@"%@ takes %lu args", a[@"sel"], (unsigned long)(sig.numberOfArguments - 2)));
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = obj;
        inv.selector = sel;
        NSMutableArray *keep = [NSMutableArray new];
        for (NSUInteger i = 0; i < args.count; i++) {
            NSString *e = nil;
            if (!DBSetArg(inv, i + 2, [sig getArgumentTypeAtIndex:i + 2], args[i], keep, &e)) return reply(DBErr(@"arg %lu: %@", (unsigned long)i, e));
        }
        [inv invoke];
        id ret = DBReturnValue(inv, sig.methodReturnType);
        return reply(@{@"type": @(sig.methodReturnType), @"class": ret == NSNull.null ? @"void/nil" : NSStringFromClass([ret class]), @"value": DBJSONSafe(ret, 0)});
    }
    reply(DBErr(@"unknown op %@", op));
}

#pragma mark ui (main thread)

- (NSDictionary *)node:(UIView *)v depth:(int)depth budget:(int *)budget axDepth:(int)axDepth {
    if (--(*budget) < 0) return @{@"c": @"…"};
    NSMutableDictionary *n = [@{@"c": NSStringFromClass(v.class), @"f": DBRect(v.frame)} mutableCopy];
    if (v.accessibilityIdentifier.length) n[@"id"] = v.accessibilityIdentifier;
    if (v.accessibilityLabel.length) n[@"l"] = v.accessibilityLabel;
    NSString *t = DBViewText(v);
    if (t.length) n[@"t"] = t;
    if (v.hidden) n[@"h"] = @YES;
    if ([v isKindOfClass:UIControl.class] && !((UIControl *)v).enabled) n[@"disabled"] = @YES;
    if (depth > 0 && !v.hidden) {
        NSMutableArray *sub = [NSMutableArray new];
        for (UIView *s in v.subviews) [sub addObject:[self node:s depth:depth - 1 budget:budget axDepth:axDepth]];
        if (sub.count) n[@"sub"] = sub;
        if (!v.subviews.count || [NSStringFromClass(v.class) containsString:@"Hosting"]) {
            NSArray *ax = [self axElements:v depth:axDepth];
            if (ax.count) n[@"ax"] = ax;
        }
    }
    return n;
}

- (NSArray *)axElements:(id)container depth:(int)depth {
    if (depth <= 0) return @[];
    NSArray *els = nil;
    @try { els = [container accessibilityElements]; } @catch (NSException *e) { return @[]; }
    NSMutableArray *out = [NSMutableArray new];
    for (id el in els) {
        if ([el isKindOfClass:UIView.class]) continue;
        NSMutableDictionary *d = [NSMutableDictionary new];
        if ([el respondsToSelector:@selector(accessibilityLabel)] && [el accessibilityLabel].length) d[@"l"] = [el accessibilityLabel];
        if ([el respondsToSelector:@selector(accessibilityIdentifier)] && [el accessibilityIdentifier].length) d[@"id"] = [el accessibilityIdentifier];
        if ([el respondsToSelector:@selector(accessibilityValue)] && [el accessibilityValue].length) d[@"v"] = [el accessibilityValue];
        if ([el respondsToSelector:@selector(accessibilityFrame)]) d[@"f"] = DBRect([el accessibilityFrame]);
        if ([el respondsToSelector:@selector(accessibilityTraits)] && ([el accessibilityTraits] & UIAccessibilityTraitButton)) d[@"button"] = @YES;
        NSArray *kids = [self axElements:el depth:depth - 1];
        if (kids.count) d[@"ax"] = kids;
        if (d.count) [out addObject:d];
    }
    return out;
}

- (BOOL)matches:(id)el want:(NSDictionary *)a exact:(BOOL)exact {
    NSString *wid = a[@"id"], *wl = a[@"label"], *wt = a[@"text"];
    NSString *eid = [el respondsToSelector:@selector(accessibilityIdentifier)] ? [el accessibilityIdentifier] : nil;
    NSString *el_l = [el respondsToSelector:@selector(accessibilityLabel)] ? [el accessibilityLabel] : nil;
    NSString *et = [el isKindOfClass:UIView.class] ? DBViewText(el) : nil;
    BOOL (^m)(NSString *, NSString *) = ^BOOL(NSString *have, NSString *want) {
        if (!want.length || !have.length) return NO;
        return exact ? [have isEqualToString:want] : [have localizedCaseInsensitiveContainsString:want];
    };
    return m(eid, wid) || m(el_l, wl) || m(et, wt) || (!wl && m(el_l, wt)) || (!wt && m(et, wl));
}

- (id)find:(id)root want:(NSDictionary *)a exact:(BOOL)exact depth:(int)depth {
    if (depth > 60) return nil;
    if ([root isKindOfClass:UIView.class] && ((UIView *)root).hidden) return nil;
    if ([self matches:root want:a exact:exact]) return root;
    if ([root isKindOfClass:UIView.class]) {
        for (UIView *s in ((UIView *)root).subviews.reverseObjectEnumerator) {
            id f = [self find:s want:a exact:exact depth:depth + 1];
            if (f) return f;
        }
    }
    NSArray *els = nil;
    @try { els = [root accessibilityElements]; } @catch (NSException *e) {}
    for (id el in els) {
        if ([el isKindOfClass:UIView.class]) continue;
        id f = [self find:el want:a exact:exact depth:depth + 1];
        if (f) return f;
    }
    return nil;
}

- (NSString *)activate:(id)el {
    if ([el isKindOfClass:UISwitch.class]) {
        UISwitch *s = el;
        [s setOn:!s.on animated:YES];
        [s sendActionsForControlEvents:UIControlEventValueChanged];
        return @"switch toggled";
    }
    if ([el isKindOfClass:UIControl.class]) {
        [(UIControl *)el sendActionsForControlEvents:UIControlEventTouchUpInside | UIControlEventPrimaryActionTriggered];
        return @"control actions sent";
    }
    for (UIView *v = [el isKindOfClass:UIView.class] ? el : nil; v; v = v.superview) {
        if ([v isKindOfClass:UITableViewCell.class]) {
            UIView *tv = v.superview;
            while (tv && ![tv isKindOfClass:UITableView.class]) tv = tv.superview;
            UITableView *table = (UITableView *)tv;
            NSIndexPath *ip = [table indexPathForCell:(UITableViewCell *)v];
            if (ip && [table.delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                [table selectRowAtIndexPath:ip animated:YES scrollPosition:UITableViewScrollPositionNone];
                [table.delegate tableView:table didSelectRowAtIndexPath:ip];
                return @"table row selected";
            }
        }
        if ([v isKindOfClass:UICollectionViewCell.class]) {
            UIView *cv = v.superview;
            while (cv && ![cv isKindOfClass:UICollectionView.class]) cv = cv.superview;
            UICollectionView *coll = (UICollectionView *)cv;
            NSIndexPath *ip = [coll indexPathForCell:(UICollectionViewCell *)v];
            if (ip && [coll.delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                [coll selectItemAtIndexPath:ip animated:YES scrollPosition:UICollectionViewScrollPositionNone];
                [coll.delegate collectionView:coll didSelectItemAtIndexPath:ip];
                return @"collection item selected";
            }
        }
    }
    if ([el respondsToSelector:@selector(accessibilityActivate)] && [el accessibilityActivate]) return @"accessibilityActivate";
    return nil;
}

#pragma mark semantic elements (XCUITest-style queries, main thread)

/// KIF's trick: turn on accessibility automation so SwiftUI/UIKit build their accessibility trees without VoiceOver.
static BOOL DBEnableAXAutomation(void) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW);
        void (*set)(int) = h ? (void (*)(int))dlsym(h, "_AXSSetAutomationEnabled") : NULL;
        int (*get)(void) = h ? (int (*)(void))dlsym(h, "_AXSAutomationEnabled") : NULL;
        if (set) set(1);
        on = get ? get() != 0 : NO;
    });
    return on;
}

static NSArray *DBTraitNames(UIAccessibilityTraits t) {
    NSMutableArray *o = [NSMutableArray new];
    struct { UIAccessibilityTraits bit; const char *name; } map[] = {
        {UIAccessibilityTraitButton, "button"}, {UIAccessibilityTraitLink, "link"}, {UIAccessibilityTraitHeader, "header"},
        {UIAccessibilityTraitSearchField, "search"}, {UIAccessibilityTraitImage, "image"}, {UIAccessibilityTraitSelected, "selected"},
        {UIAccessibilityTraitStaticText, "text"}, {UIAccessibilityTraitNotEnabled, "disabled"}, {UIAccessibilityTraitAdjustable, "adjustable"},
        {UIAccessibilityTraitKeyboardKey, "key"}, {UIAccessibilityTraitTabBar, "tabbar"}, {UIAccessibilityTraitToggleButton, "toggle"}};
    for (size_t i = 0; i < sizeof map / sizeof *map; i++) if (t & map[i].bit) [o addObject:@(map[i].name)];
    return o;
}

static NSString *DBStr(id el, SEL s) {
    if (![el respondsToSelector:s]) return nil;
    id v = ((id (*)(id, SEL))objc_msgSend)(el, s);
    if ([v isKindOfClass:NSAttributedString.class]) v = [v string];
    return [v isKindOfClass:NSString.class] && [v length] ? v : nil;
}

/// Accessibility children of any container: accessibilityElements, else the informal count/index protocol.
static NSArray *DBAXChildren(id c) {
    NSArray *els = nil;
    @try {
        els = [c accessibilityElements];
        if (!els.count && [c respondsToSelector:@selector(accessibilityElementCount)]) {
            NSInteger n = [c accessibilityElementCount];
            if (n > 0 && n != NSNotFound && n < 2000) {
                NSMutableArray *m = [NSMutableArray new];
                for (NSInteger i = 0; i < n; i++) { id e = [c accessibilityElementAtIndex:i]; if (e) [m addObject:e]; }
                els = m;
            }
        }
    } @catch (NSException *e) { els = nil; }
    return els;
}

- (NSDictionary *)describe:(id)el screen:(CGRect)screen {
    NSMutableDictionary *d = [NSMutableDictionary new];
    d[@"c"] = NSStringFromClass([el class]);
    CGRect f = CGRectNull;
    if ([el isKindOfClass:UIView.class]) {
        UIView *v = el;
        if (!v.window) return nil;
        f = [v convertRect:v.bounds toCoordinateSpace:v.window.screen.coordinateSpace ?: UIScreen.mainScreen.coordinateSpace];
    } else if ([el respondsToSelector:@selector(accessibilityFrame)]) {
        f = [el accessibilityFrame];
    }
    if (CGRectIsNull(f) || CGRectIsEmpty(f)) return nil;
    CGRect vis = CGRectIntersection(f, screen);
    if (CGRectIsEmpty(vis)) d[@"offscreen"] = @YES;
    d[@"f"] = DBRect(f);
    CGPoint c = CGPointMake(CGRectGetMidX(CGRectIsEmpty(vis) ? f : vis), CGRectGetMidY(CGRectIsEmpty(vis) ? f : vis));
    d[@"center"] = [NSString stringWithFormat:@"%.0f,%.0f", c.x, c.y];
    NSString *l = DBStr(el, @selector(accessibilityLabel)), *i = DBStr(el, @selector(accessibilityIdentifier)),
             *v = DBStr(el, @selector(accessibilityValue)), *t = [el isKindOfClass:UIView.class] ? DBViewText(el) : nil;
    if (l) d[@"l"] = l;
    if (i) d[@"id"] = i;
    if (v) d[@"v"] = v;
    if (t && ![t isEqualToString:l]) d[@"t"] = t;
    UIAccessibilityTraits tr = [el respondsToSelector:@selector(accessibilityTraits)] ? [el accessibilityTraits] : 0;
    if ([el isKindOfClass:UIControl.class]) { tr |= UIAccessibilityTraitButton; if (!((UIControl *)el).enabled) tr |= UIAccessibilityTraitNotEnabled; }
    if ([el isKindOfClass:UITextField.class] || [el isKindOfClass:UITextView.class]) d[@"input"] = @YES;
    NSArray *tn = DBTraitNames(tr);
    if (tn.count) d[@"traits"] = tn;
    // Hittable: the topmost view under the center is the element, inside it, or (for accessibility elements) inside its container.
    CGPoint local = CGPointZero;
    UIWindow *w = CGRectIsEmpty(vis) ? nil : DBWindowAt(c, &local);
    UIView *hit = w ? [w hitTest:local withEvent:nil] : nil;
    UIView *anchor = [el isKindOfClass:UIView.class] ? el : nil;
    if (!anchor) {
        id cont = el;
        for (int k = 0; k < 12 && cont && ![cont isKindOfClass:UIView.class]; k++)
            cont = [cont respondsToSelector:@selector(accessibilityContainer)] ? [cont accessibilityContainer] : nil;
        anchor = [cont isKindOfClass:UIView.class] ? cont : nil;
    }
    BOOL ok = hit && anchor && ([hit isDescendantOfView:anchor] || [anchor isDescendantOfView:hit]);
    d[@"hit"] = @(ok);
    if (!ok && hit) d[@"hitClass"] = NSStringFromClass(hit.class);
    return d;
}

static BOOL DBWant(NSString *have, id want, BOOL exact) {
    if (![want isKindOfClass:NSString.class] || ![want length]) return YES;   // no constraint
    if (!have.length) return NO;
    return exact ? [have isEqualToString:want] : [have localizedCaseInsensitiveContainsString:want];
}

/// q nil: every element worth showing (labelled, identified, text, input or control). q: ident/label/text/value/class/trait/exact.
/// ("ident" = accessibilityIdentifier: "id" is the RPC id and "timeout" is taken by the hub.)
- (NSArray *)elements:(NSDictionary *)q limit:(NSUInteger)limit {
    DBEnableAXAutomation();
    CGRect screen = UIScreen.mainScreen.bounds;
    BOOL exact = [q[@"exact"] boolValue];
    NSMutableArray *out = [NSMutableArray new];
    NSHashTable *seen = [NSHashTable weakObjectsHashTable];
    NSMutableSet *keys = [NSMutableSet new];
    __block int visited = 0;
    __block void (^walk)(id, int);
    walk = ^(id el, int depth) {
        if (out.count >= limit || depth > 80 || ++visited > 20000 || [seen containsObject:el]) return;
        [seen addObject:el];
        if ([el isKindOfClass:UIView.class]) {
            UIView *v = el;
            if (v.hidden || v.alpha < 0.01) return;
        }
        NSString *l = DBStr(el, @selector(accessibilityLabel)), *i = DBStr(el, @selector(accessibilityIdentifier));
        NSString *t = [el isKindOfClass:UIView.class] ? DBViewText(el) : nil, *v = DBStr(el, @selector(accessibilityValue));
        BOOL interesting = l || i || t || [el isKindOfClass:UIControl.class] || [el isKindOfClass:UITextField.class] || [el isKindOfClass:UITextView.class];
        BOOL match;
        if (!q) match = interesting;
        else {
            NSString *text = t ?: l;
            match = interesting && DBWant(i, q[@"ident"], exact) && DBWant(l ?: t, q[@"label"], exact) && DBWant(text, q[@"text"], exact)
                    && DBWant(v, q[@"value"], exact) && DBWant(NSStringFromClass([el class]), q[@"class"], NO);
            if (match && [q[@"trait"] isKindOfClass:NSString.class]) {
                UIAccessibilityTraits tr = [el respondsToSelector:@selector(accessibilityTraits)] ? [el accessibilityTraits] : 0;
                if ([el isKindOfClass:UIControl.class]) tr |= UIAccessibilityTraitButton;
                match = [DBTraitNames(tr) containsObject:q[@"trait"]];
            }
        }
        if (match) {
            NSDictionary *d = [self describe:el screen:screen];
            // UIKit views and their accessibility proxies describe the same thing: keep the first (topmost) one.
            NSString *key = d ? [NSString stringWithFormat:@"%@|%@|%@", d[@"l"] ?: @"", d[@"t"] ?: @"", d[@"f"]] : nil;
            if (key && ![keys containsObject:key]) { [keys addObject:key]; [out addObject:d]; }
        }
        if ([el isKindOfClass:UIView.class]) {
            for (UIView *s in [((UIView *)el).subviews reverseObjectEnumerator]) walk(s, depth + 1);
        }
        for (id c in DBAXChildren(el)) if (![c isKindOfClass:UIView.class] || ((UIView *)c).superview != el) walk(c, depth + 1);
    };
    for (UIWindow *w in DBWindows().reverseObjectEnumerator) { if (!w.hidden) walk(w, 0); }
    walk = nil;
    return out;
}

- (void)ui:(NSString *)op args:(NSDictionary *)a reply:(DBReply)reply {
    NSArray<UIWindow *> *windows = DBWindows();
    if ([op isEqualToString:@"ui.tree"]) {
        int depth = a[@"depth"] ? [a[@"depth"] intValue] : 40, budget = a[@"max"] ? [a[@"max"] intValue] : 4000;
        int axDepth = a[@"ax"] ? [a[@"ax"] intValue] : 6;
        NSMutableArray *out = [NSMutableArray new];
        for (UIWindow *w in windows) [out addObject:[self node:w depth:depth budget:&budget axDepth:axDepth]];
        return reply(@{@"windows": out, @"top": NSStringFromClass([self topVC].class) ?: NSNull.null});
    }
    if ([op isEqualToString:@"ui.screenshot"]) {
        CGRect bounds = UIScreen.mainScreen.bounds;
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.scale = a[@"scale"] ? [a[@"scale"] doubleValue] : 1.0;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:bounds.size format:fmt];
        void (^draw)(UIGraphicsImageRendererContext *) = ^(UIGraphicsImageRendererContext *ctx) {
            for (UIWindow *w in windows) if (!w.hidden) [w drawViewHierarchyInRect:w.frame afterScreenUpdates:[a[@"fresh"] boolValue]];
        };
        BOOL jpeg = a[@"quality"] != nil;
        NSData *img = jpeg ? [r JPEGDataWithCompressionQuality:[a[@"quality"] doubleValue] actions:draw] : [r PNGDataWithActions:draw];
        return [self sendBlob:img header:@{@"id": a[@"id"] ?: NSNull.null, @"format": jpeg ? @"jpeg" : @"png",
                                           @"windows": @(windows.count), @"state": @(UIApplication.sharedApplication.applicationState)}];
    }
    if ([op isEqualToString:@"ui.tap"]) {
        id el = nil;
        for (NSNumber *exact in @[@YES, @NO]) {
            for (UIWindow *w in windows.reverseObjectEnumerator) { el = [self find:w want:a exact:exact.boolValue depth:0]; if (el) break; }
            if (el) break;
        }
        if (!el) return reply(DBErr(@"nothing matches id/label/text"));
        NSString *how = [self activate:el];
        return how ? reply(@{@"tapped": NSStringFromClass([el class]), @"how": how}) : reply(DBErr(@"found %@ but could not activate it", [el class]));
    }
    if ([op isEqualToString:@"ui.touch"] || [op isEqualToString:@"ui.drag"]) {
        BOOL drag = [op isEqualToString:@"ui.drag"];
        CGPoint pa = CGPointMake([a[@"x"] doubleValue], [a[@"y"] doubleValue]);
        CGPoint pb = drag ? CGPointMake([a[@"x2"] doubleValue], [a[@"y2"] doubleValue]) : pa;
        CGPoint la = CGPointZero;
        UIWindow *w = DBWindowAt(pa, &la);
        if (!w) return reply(DBErr(@"no window at %.0f,%.0f", pa.x, pa.y));
        CGPoint lb = drag ? [w convertPoint:pb fromWindow:nil] : la;
        NSUInteger steps = drag ? MAX((NSUInteger)1, [a[@"steps"] unsignedIntegerValue] ?: 12) : 0;
        double dur = drag ? (a[@"duration"] ? [a[@"duration"] doubleValue] : 0.35) : (a[@"hold"] ? [a[@"hold"] doubleValue] : 0.06);
        UITouch *touch = [UITouch new];
        NSString *e = DBSendTouch(touch, w, la, UITouchPhaseBegan);
        if (e) return reply(DBErr(@"%@", e));
        NSString *hitClass = NSStringFromClass([w hitTest:la withEvent:nil].class) ?: @"nil";
        for (NSUInteger i = 1; i <= steps; i++) {
            CGPoint p = CGPointMake(la.x + (lb.x - la.x) * i / steps, la.y + (lb.y - la.y) * i / steps);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * i / (steps + 1) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DBSendTouch(touch, w, p, UITouchPhaseMoved);
            });
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *e2 = DBSendTouch(touch, w, lb, UITouchPhaseEnded);
            reply(e2 ? DBErr(@"%@", e2) : @{@"window": NSStringFromClass(w.class), @"hit": hitClass,
                                            @"local": [NSString stringWithFormat:@"%.0f,%.0f", la.x, la.y]});
        });
        return;
    }
    if ([op isEqualToString:@"ui.find"] || [op isEqualToString:@"ui.elements"]) {
        BOOL all = [op isEqualToString:@"ui.elements"];
        NSUInteger limit = a[@"limit"] ? [a[@"limit"] unsignedIntegerValue] : (all ? 400 : 50);
        NSArray *els = [self elements:all ? nil : a limit:limit];
        return reply(@{@"elements": els, @"count": @(els.count), @"screen": DBRect(UIScreen.mainScreen.bounds),
                       @"top": NSStringFromClass([self topVC].class) ?: NSNull.null, @"ax": @(DBEnableAXAutomation())});
    }
    if ([op isEqualToString:@"ui.wait"]) {
        // Poll until an element matching the query appears (gone=true: disappears). secs: default 10.
        double timeout = a[@"secs"] ? [a[@"secs"] doubleValue] : 10, interval = 0.25;
        BOOL gone = [a[@"gone"] boolValue];
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        __block void (^poll)(void) = nil;
        poll = ^{
            NSArray *els = [self elements:a limit:1];
            BOOL done = gone ? els.count == 0 : els.count > 0;
            double waited = CFAbsoluteTimeGetCurrent() - t0;
            if (done || waited > timeout) {
                poll = nil;  // breaks the self-reference cycle
                if (done) return reply(@{@"found": @(!gone), @"element": els.firstObject ?: NSNull.null, @"waited": @(round(waited * 100) / 100)});
                return reply(DBErr(@"timeout after %.1fs waiting for %@", waited, gone ? @"element to go away" : @"element"));
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)), dispatch_get_main_queue(), poll);
        };
        void (^first)(void) = poll;  // a strong local: the block clears `poll` (its last other reference) while running
        first();
        return;
    }
    if ([op isEqualToString:@"ui.tapq"]) {
        // Semantic tap: find (id/label/text/class/trait, index) then a real synthetic touch at the element's center.
        NSArray *els = [self elements:a limit:50];
        NSUInteger idx = [a[@"index"] unsignedIntegerValue];
        if (idx >= els.count) return reply(DBErr(@"no element matches (%lu found)", (unsigned long)els.count));
        NSDictionary *el = els[idx];
        CGPoint c = CGPointFromString([NSString stringWithFormat:@"{%@}", el[@"center"]]);
        if (![el[@"hit"] boolValue] && ![a[@"force"] boolValue])
            return reply(DBErr(@"element is covered or offscreen (hit test lands on %@); pass force=true to tap anyway", el[@"hitClass"] ?: @"nothing"));
        CGPoint local = CGPointZero;
        UIWindow *w = DBWindowAt(c, &local);
        if (!w) return reply(DBErr(@"no window at %.0f,%.0f", c.x, c.y));
        UITouch *touch = [UITouch new];
        NSString *e = DBSendTouch(touch, w, local, UITouchPhaseBegan);
        if (e) return reply(DBErr(@"%@", e));
        double hold = a[@"hold"] ? [a[@"hold"] doubleValue] : 0.06;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *e2 = DBSendTouch(touch, w, local, UITouchPhaseEnded);
            reply(e2 ? DBErr(@"%@", e2) : @{@"tapped": el, @"matches": @(els.count)});
        });
        return;
    }
    if ([op isEqualToString:@"ui.type"]) {
        UIView *fr = nil;
        for (UIWindow *w in windows) if ((fr = DBFirstResponder(w))) break;
        if (![fr conformsToProtocol:@protocol(UIKeyInput)]) return reply(DBErr(@"no text field has focus"));
        [(id<UIKeyInput>)fr insertText:a[@"text"] ?: @""];
        return reply(@{@"into": NSStringFromClass(fr.class)});
    }
    reply(DBErr(@"unknown op %@", op));
}

#pragma mark keepalive (main thread)

- (void)setKeepalive:(BOOL)on {
    if (on == _keepalive) return;
    dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
    Class S = NSClassFromString(@"AVAudioSession"), P = NSClassFromString(@"AVAudioPlayer");
    if (!S || !P) { [self log:@"keepalive: AVFAudio unavailable"]; return; }
    id<DBAudioSession> session = ((id (*)(id, SEL))objc_msgSend)(S, NSSelectorFromString(@"sharedInstance"));
    NSError *e = nil;
    if (on) {
        // In a guest the audio session is the guest's own: only claim it if the guest has not configured it.
        NSString *cat = [(id)session respondsToSelector:@selector(category)] ? [(id)session performSelector:@selector(category)] : nil;
        BOOL claim = [_role isEqualToString:@"host"] || !cat || [cat isEqualToString:@"AVAudioSessionCategorySoloAmbient"];
        if (claim) {
            [session setCategory:@"AVAudioSessionCategoryPlayback" withOptions:1 /* MixWithOthers */ error:&e];
            [session setActive:YES error:&e];
        } else {
            [self log:[NSString stringWithFormat:@"keepalive: guest owns the audio session (%@), not touching it", cat]];
        }
        id<DBAudioPlayer> p = [(id<DBAudioPlayer>)[P alloc] initWithData:DBSilentWAV() error:&e];
        p.numberOfLoops = -1;
        p.volume = 0;
        BOOL ok = [p play];
        _player = p;
        _keepalive = YES;
        [self log:[NSString stringWithFormat:@"keepalive on (play=%d err=%@)", ok, e.localizedDescription ?: @"none"]];
        dispatch_async(_q, ^{ if (self->_ready) [self sendJSON:[self hello]]; });
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            [NSNotificationCenter.defaultCenter addObserverForName:@"AVAudioSessionInterruptionNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                NSUInteger type = [n.userInfo[@"AVAudioSessionInterruptionTypeKey"] unsignedIntegerValue];
                [self log:[NSString stringWithFormat:@"audio interruption %lu", (unsigned long)type]];
                if (type == 0 && self->_keepalive) {  // ended
                    [session setActive:YES error:nil];
                    [self->_player play];
                }
            }];
        });
    } else {
        [_player stop];
        _player = nil;
        _keepalive = NO;
        [session setActive:NO error:&e];
        [self log:@"keepalive off"];
    }
}

#pragma mark probes

- (NSDictionary *)probe:(NSString *)what {
    NSMutableDictionary *out = [NSMutableDictionary new];
    BOOL all = !what.length || [what isEqualToString:@"all"];
    if (all || [what isEqualToString:@"spawn"]) {
        typedef int (*spawn_t)(pid_t *, const char *, void *, void *, char *const[], char *const[]);
        spawn_t sp = (spawn_t)dlsym(RTLD_DEFAULT, "posix_spawn");
        pid_t pid = 0;
        char *argv[] = {"sh", "-c", "echo devbus", NULL};
        extern char **environ;
        int rc = sp ? sp(&pid, "/bin/sh", NULL, NULL, argv, environ) : -1;
        out[@"spawn"] = @{@"rc": @(rc), @"err": rc > 0 ? @(strerror(rc)) : @"", @"pid": @(pid)};
    }
    if (all || [what isEqualToString:@"sandbox"]) {
        NSMutableDictionary *paths = [NSMutableDictionary new];
        for (NSString *p in @[@"/", @"/var/mobile", @"/var/mobile/Containers/Data/Application", @"/var/mobile/Containers/Shared/AppGroup",
                              @"/var/containers/Bundle/Application", @"/var/mobile/Library/Preferences", @"/private/var/tmp",
                              @"/usr/bin", @"/bin", @"/System/Library/PrivateFrameworks", self.docs, self.groupDir ?: @"",
                              [self.groupDir stringByAppendingPathComponent:@"../.."] ?: @""]) {
            if (!p.length) continue;
            DIR *d = opendir(p.fileSystemRepresentation);
            if (!d) { paths[p] = [NSString stringWithFormat:@"denied: %s", strerror(errno)]; continue; }
            int n = 0;
            while (readdir(d)) n++;
            closedir(d);
            paths[p] = @(n);
        }
        out[@"sandbox"] = paths;
    }
    if (all || [what isEqualToString:@"keychain"]) {
        NSDictionary *add = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword, (__bridge id)kSecAttrService: @"devbus.probe",
                              (__bridge id)kSecAttrAccount: _sid, (__bridge id)kSecValueData: [@"x" dataUsingEncoding:NSUTF8StringEncoding],
                              (__bridge id)kSecReturnAttributes: @YES};
        CFTypeRef res = NULL;
        OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, &res);
        NSDictionary *attrs = CFBridgingRelease(res);
        OSStatus del = SecItemDelete((__bridge CFDictionaryRef)@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                                                                 (__bridge id)kSecAttrService: @"devbus.probe", (__bridge id)kSecAttrAccount: _sid});
        out[@"keychain"] = @{@"add": @(st), @"delete": @(del), @"group": attrs[(__bridge id)kSecAttrAccessGroup] ?: NSNull.null};
    }
    if (all || [what isEqualToString:@"entitlements"]) {
        typedef CFTypeRef (*task_create_t)(CFAllocatorRef);
        typedef CFTypeRef (*task_ent_t)(CFTypeRef, CFStringRef, CFErrorRef *);
        task_create_t create = (task_create_t)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
        task_ent_t value = (task_ent_t)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
        NSMutableDictionary *ents = [NSMutableDictionary new];
        if (create && value) {
            CFTypeRef task = create(NULL);
            for (NSString *k in @[@"application-identifier", @"com.apple.developer.team-identifier", @"keychain-access-groups",
                                  @"com.apple.security.application-groups", @"get-task-allow", @"com.apple.developer.kernel.increased-memory-limit",
                                  @"com.apple.developer.kernel.extended-virtual-addressing"]) {
                CFTypeRef v = value(task, (__bridge CFStringRef)k, NULL);
                id o = CFBridgingRelease(v);
                if ([o isKindOfClass:NSArray.class] && [o count] > 4) o = @{@"count": @([o count]), @"first": [o firstObject]};
                ents[k] = o ?: NSNull.null;
            }
            if (task) CFRelease(task);
        }
        out[@"entitlements"] = ents;
    }
    if (all || [what isEqualToString:@"net"]) {
        NSMutableArray *ifs = [NSMutableArray new];
        struct ifaddrs *ifa = NULL;
        if (getifaddrs(&ifa) == 0) {
            for (struct ifaddrs *i = ifa; i; i = i->ifa_next) {
                if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
                char buf[INET_ADDRSTRLEN];
                inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, buf, sizeof buf);
                [ifs addObject:[NSString stringWithFormat:@"%s %s%s", i->ifa_name, buf, (i->ifa_flags & IFF_UP) ? "" : " (down)"]];
            }
            freeifaddrs(ifa);
        }
        out[@"net"] = ifs;
    }
    return out;
}

@end

static void LCDevExitGestureStart(NSString *role);

void LCDevBusStart(NSString *role, NSString *app) {
    LCDevExitGestureStart(role);
    LCDevBusAgent *a = LCDevBusAgent.shared;
    [a startWithRole:role app:app];
}

void LCDevBusOnStart(void (^hook)(NSString *role)) {
    DBExtInit();
    @synchronized (gExtLock) { [gStartHooks addObject:[hook copy]]; }
}

void LCDevBusLog(NSString *msg) { [LCDevBusAgent.shared log:msg ?: @""]; }
void LCDevBusEmit(NSDictionary *event) { if (event) [LCDevBusAgent.shared sendJSON:event]; }
void LCDevBusWake(NSString *why) { [LCDevBusAgent.shared wakeAsync:why ?: @"ext"]; }
NSString *LCDevBusRole(void) { return LCDevBusAgent.shared.role; }
NSString *LCDevBusGroupDir(void) { NSString *g = LCSharedUtils.appGroupPath.path; return g ? [g stringByAppendingPathComponent:@"LiveContainer"] : nil; }

void LCDevBusSetStatus(NSString *key, id value) {
    if (!key) return;
    DBExtInit();
    BOOL changed;
    @synchronized (gExtLock) {
        changed = ![gStatus[key] isEqual:value];
        if (value) gStatus[key] = value; else [gStatus removeObjectForKey:key];
    }
    if (changed) [LCDevBusAgent.shared statusChanged];
}

// Extension modules share this translation unit (static helpers above) and need no Xcode project entries.
#include "LCDevBusExtSys.m"
#include "LCDevBusExtBLE.m"
#include "LCDevBusExtFLEX.m"
#include "LCDevBusExtCode.m"
#include "LCDevExitGesture.m"
