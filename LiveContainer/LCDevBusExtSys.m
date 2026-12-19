//  LCDevBusExtSys.m — system info and private-API surface probes (any process). #included by LCDevBusAgent.m.

#include <sys/sysctl.h>

static void DBSysOpenFrameworks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *f in @[@"SpringBoardServices", @"BackBoardServices", @"FrontBoardServices", @"MobileCoreServices"]) {
            NSString *dir = [f isEqualToString:@"MobileCoreServices"] ? @"Frameworks" : @"PrivateFrameworks";
            dlopen([NSString stringWithFormat:@"/System/Library/%@/%@.framework/%@", dir, f, f].fileSystemRepresentation, RTLD_LAZY);
        }
        dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
    });
}

static NSString *DBSysctl(const char *name) {
    char buf[256] = {0};
    size_t len = sizeof buf - 1;
    return sysctlbyname(name, buf, &len, NULL, 0) == 0 ? @(buf) : nil;
}

/// String args: "@text" -> NSString, else UTF-8 C string; numbers -> intptr_t; null -> NULL. Up to 6 args.
static id DBSysCall(void *fn, NSArray *args, NSString *ret, NSMutableArray *keep) {
    intptr_t v[6] = {0};
    for (NSUInteger i = 0; i < MIN(args.count, 6u); i++) {
        id x = args[i];
        if ([x isKindOfClass:NSNumber.class]) v[i] = (intptr_t)[x longLongValue];
        else if ([x isKindOfClass:NSString.class] && [x hasPrefix:@"@"]) { NSString *s = [x substringFromIndex:1]; [keep addObject:s]; v[i] = (intptr_t)(__bridge void *)s; }
        else if ([x isKindOfClass:NSString.class]) { NSData *d = [x dataUsingEncoding:NSUTF8StringEncoding]; NSMutableData *z = [d mutableCopy]; [z appendBytes:"" length:1]; [keep addObject:z]; v[i] = (intptr_t)z.bytes; }
    }
    typedef intptr_t (*fi_t)(intptr_t, intptr_t, intptr_t, intptr_t, intptr_t, intptr_t);
    typedef double (*fd_t)(intptr_t, intptr_t, intptr_t, intptr_t, intptr_t, intptr_t);
    typedef float (*ff_t)(intptr_t, intptr_t, intptr_t, intptr_t, intptr_t, intptr_t);
    if ([ret isEqualToString:@"double"]) return @(((fd_t)fn)(v[0], v[1], v[2], v[3], v[4], v[5]));
    if ([ret isEqualToString:@"float"]) return @(((ff_t)fn)(v[0], v[1], v[2], v[3], v[4], v[5]));
    intptr_t r = ((fi_t)fn)(v[0], v[1], v[2], v[3], v[4], v[5]);
    if ([ret isEqualToString:@"void"]) return NSNull.null;
    if ([ret isEqualToString:@"int"]) return @((int)r);
    if ([ret isEqualToString:@"bool"]) return @((BOOL)(r & 0xff));
    if ([ret isEqualToString:@"cstr"]) return r ? @((const char *)r) : NSNull.null;
    if ([ret isEqualToString:@"id"] || [ret isEqualToString:@"cf"]) {  // cf: +1 CF object (Copy/Create rule)
        if (!r) return NSNull.null;
        id o = [ret isEqualToString:@"cf"] ? CFBridgingRelease((CFTypeRef)r) : (__bridge id)(void *)r;
        return DBJSONSafe(o, 0);
    }
    return @((long long)r);
}

static id DBSysSafe(id (^blk)(void)) {
    @try { return blk() ?: NSNull.null; } @catch (NSException *e) { return [NSString stringWithFormat:@"exception: %@", e.reason]; }
}

static NSDictionary *DBSysInfo(void) {
    UIDevice *dev = UIDevice.currentDevice;
    dev.batteryMonitoringEnabled = YES;
    UIScreen *scr = UIScreen.mainScreen;
    NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:NSHomeDirectory() error:nil];
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    return @{@"model": DBSysctl("hw.machine") ?: @"", @"system": [NSString stringWithFormat:@"%@ %@", dev.systemName, dev.systemVersion],
             @"build": DBSysctl("kern.osversion") ?: @"", @"name": dev.name ?: @"",
             @"battery": @{@"level": @(dev.batteryLevel), @"state": @(dev.batteryState)},
             @"thermal": @(pi.thermalState), @"lowPower": @(pi.lowPowerModeEnabled),
             @"brightness": @(scr.brightness), @"screen": DBRect(scr.bounds), @"scale": @(scr.scale),
             @"idleTimerDisabled": @(UIApplication.sharedApplication.idleTimerDisabled),
             @"appState": @(UIApplication.sharedApplication.applicationState),
             @"diskFree": fs[NSFileSystemFreeSize] ?: @0, @"diskTotal": fs[NSFileSystemSize] ?: @0,
             @"memory": @(pi.physicalMemory), @"uptime": @((long)pi.systemUptime), @"cpus": @(pi.activeProcessorCount),
             @"locale": NSLocale.currentLocale.localeIdentifier ?: @"", @"timeZone": NSTimeZone.localTimeZone.name ?: @""};
}

static id DBSysWorkspace(void) {
    DBSysOpenFrameworks();
    Class ws = NSClassFromString(@"LSApplicationWorkspace");
    return ws ? ((id (*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(@"defaultWorkspace")) : nil;
}

static NSDictionary *DBSysSurface(void) {
    DBSysOpenFrameworks();
    NSMutableDictionary *classes = [NSMutableDictionary new], *syms = [NSMutableDictionary new], *calls = [NSMutableDictionary new];
    for (NSString *c in @[@"LSApplicationWorkspace", @"LSApplicationProxy", @"FBSSystemService", @"FBSOpenApplicationService",
                          @"SBSApplicationShortcutService", @"BKSDisplayServices", @"UIStatusBarManager", @"AXBackBoardServer",
                          @"NETunnelProviderManager", @"PHPhotoLibrary", @"CLLocationManager", @"CBCentralManager",
                          @"AVAudioSession", @"MCProfileConnection", @"RBSProcessHandle", @"BKSProcessAssertion", @"_UIApplicationExtensionDiscovery"])
        classes[c] = @(NSClassFromString(c) != nil);
    for (NSString *s in @[@"SBSCopyFrontmostApplicationDisplayIdentifier", @"SBSSpringBoardServerPort", @"SBSGetScreenLockStatus",
                          @"BKSDisplayBrightnessGetCurrent", @"BKSDisplayBrightnessSet", @"BKSHIDServicesSetBacklightFactorWithFadeDuration",
                          @"MGCopyAnswer", @"_AXSAutomationEnabled", @"_AXSSetAutomationEnabled", @"IOHIDEventSystemClientCreate",
                          @"GSSendEvent", @"CARenderServerRenderDisplay", @"IOSurfaceCreate", @"SecTaskCopyValueForEntitlement",
                          @"sandbox_check", @"csops", @"proc_listallpids", @"proc_pidpath", @"notify_post", @"posix_spawn", @"task_for_pid"]) {
        void *p = dlsym(RTLD_DEFAULT, s.UTF8String);
        Dl_info di;
        syms[s] = p && dladdr(p, &di) ? @(di.dli_fname).lastPathComponent : (p ? @YES : NSNull.null);
    }
    NSMutableArray *keep = [NSMutableArray new];
    void *f;
    if ((f = dlsym(RTLD_DEFAULT, "SBSCopyFrontmostApplicationDisplayIdentifier"))) calls[@"frontmost"] = DBSysSafe(^{ return DBSysCall(f, @[], @"cf", keep); });
    if ((f = dlsym(RTLD_DEFAULT, "SBSSpringBoardServerPort"))) calls[@"springboardPort"] = DBSysSafe(^{ return DBSysCall(f, @[], @"int", keep); });
    if ((f = dlsym(RTLD_DEFAULT, "BKSDisplayBrightnessGetCurrent"))) calls[@"brightnessBKS"] = DBSysSafe(^{ return DBSysCall(f, @[], @"float", keep); });
    if ((f = dlsym(RTLD_DEFAULT, "MGCopyAnswer"))) {
        for (NSString *k in @[@"ProductType", @"BuildVersion", @"BatteryCurrentCapacity", @"DeviceClass"])
            calls[[@"MG." stringByAppendingString:k]] = DBSysSafe(^{ return DBSysCall(f, @[[@"@" stringByAppendingString:k]], @"cf", keep); });
    }
    typedef int (*listpids_t)(void *, int);
    typedef int (*pidpath_t)(int, void *, uint32_t);
    listpids_t lp = (listpids_t)dlsym(RTLD_DEFAULT, "proc_listallpids");
    pidpath_t pp = (pidpath_t)dlsym(RTLD_DEFAULT, "proc_pidpath");
    if (lp) {
        int pids[2048];
        int n = lp(pids, sizeof pids);
        NSMutableArray *paths = [NSMutableArray new];
        for (int i = 0; pp && i < n && paths.count < 40; i++) {
            char buf[1024] = {0};
            if (pp(pids[i], buf, sizeof buf) > 0) [paths addObject:[NSString stringWithFormat:@"%d %s", pids[i], buf]];
        }
        calls[@"processes"] = @{@"count": @(n), @"visible": paths};
    }
    typedef int (*sbcheck_t)(pid_t, const char *, int, ...);
    sbcheck_t sc = (sbcheck_t)dlsym(RTLD_DEFAULT, "sandbox_check");
    if (sc) {
        NSMutableDictionary *m = [NSMutableDictionary new];
        for (NSString *svc in @[@"com.apple.springboard.services", @"com.apple.backboard.display.services", @"com.apple.frontboard.systemappservices",
                                @"com.apple.lsd.mapdb", @"com.apple.iohideventsystem", @"com.apple.CARenderServer", @"com.apple.mobile.installd"])
            m[svc] = sc(getpid(), "mach-lookup", 2 /* SANDBOX_FILTER_GLOBAL_NAME */, svc.UTF8String) == 0 ? @"allowed" : @"denied";
        calls[@"machLookup"] = m;
    }
    return @{@"classes": classes, @"symbols": syms, @"calls": calls, @"role": LCDevBusRole() ?: @""};
}

static void DBSysOp(NSDictionary *a, LCDevBusReply reply) {
    NSString *op = a[@"op"];
    if ([op isEqualToString:@"sym.find"]) {
        for (NSString *p in [a[@"dlopen"] isKindOfClass:NSArray.class] ? a[@"dlopen"] : @[]) dlopen(p.fileSystemRepresentation, RTLD_LAZY);
        DBSysOpenFrameworks();
        NSMutableDictionary *out = [NSMutableDictionary new];
        for (NSString *n in [a[@"names"] isKindOfClass:NSArray.class] ? a[@"names"] : @[]) {
            void *p = dlsym(RTLD_DEFAULT, n.UTF8String);
            Dl_info di;
            out[n] = p ? @{@"addr": [NSString stringWithFormat:@"%p", p], @"image": dladdr(p, &di) && di.dli_fname ? @(di.dli_fname) : @""} : NSNull.null;
        }
        return reply(@{@"symbols": out});
    }
    if ([op isEqualToString:@"sym.call"]) {
        if ([a[@"dlopen"] isKindOfClass:NSString.class]) dlopen([a[@"dlopen"] fileSystemRepresentation], RTLD_LAZY);
        DBSysOpenFrameworks();
        void *fn = [a[@"name"] isKindOfClass:NSString.class] ? dlsym(RTLD_DEFAULT, [a[@"name"] UTF8String]) : NULL;
        if (!fn) return reply(DBErr(@"symbol %@ not found", a[@"name"]));
        NSMutableArray *keep = [NSMutableArray new];
        NSArray *args = [a[@"args"] isKindOfClass:NSArray.class] ? a[@"args"] : @[];
        return reply(@{@"value": DBSysCall(fn, args, [a[@"ret"] isKindOfClass:NSString.class] ? a[@"ret"] : @"long", keep)});
    }
    if ([op isEqualToString:@"sys.info"]) return reply(DBSysInfo());
    if ([op isEqualToString:@"sys.set"]) {
        if (a[@"brightness"]) UIScreen.mainScreen.brightness = [a[@"brightness"] doubleValue];
        if (a[@"idle"]) UIApplication.sharedApplication.idleTimerDisabled = [a[@"idle"] boolValue];
        return reply(@{@"brightness": @(UIScreen.mainScreen.brightness), @"idleTimerDisabled": @(UIApplication.sharedApplication.idleTimerDisabled)});
    }
    if ([op isEqualToString:@"sys.apps"]) {
        id ws = DBSysWorkspace();
        NSString *used = nil;
        NSArray *apps = nil;
        for (NSString *s in @[@"allInstalledApplications", @"allApplications"]) {
            if ([ws respondsToSelector:NSSelectorFromString(s)]) { apps = ((id (*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(s)); used = s; if (apps.count) break; }
        }
        if (!used) return reply(DBErr(@"LSApplicationWorkspace unavailable"));
        NSString *filter = [a[@"filter"] isKindOfClass:NSString.class] ? a[@"filter"] : nil;
        NSUInteger limit = a[@"limit"] ? [a[@"limit"] unsignedIntegerValue] : 500;
        NSMutableArray *out = [NSMutableArray new];
        for (id p in apps) {
            NSString *b = DBSysSafe(^{ return [p valueForKey:@"bundleIdentifier"]; });
            NSString *n = DBSysSafe(^{ return [p valueForKey:@"localizedName"]; });
            if (filter.length && ![[NSString stringWithFormat:@"%@ %@", b, n] localizedCaseInsensitiveContainsString:filter]) continue;
            [out addObject:@{@"bundle": b, @"name": n, @"type": DBSysSafe(^{ return [p valueForKey:@"applicationType"]; })}];
            if (out.count >= limit) break;
        }
        return reply(@{@"via": used, @"total": @(apps.count), @"apps": out});
    }
    if ([op isEqualToString:@"sys.openapp"]) {
        id ws = DBSysWorkspace();
        SEL s = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (![ws respondsToSelector:s] || ![a[@"bundle"] isKindOfClass:NSString.class]) return reply(DBErr(@"need bundle (and LSApplicationWorkspace)"));
        BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, s, a[@"bundle"]);
        return reply(@{@"opened": @(ok), @"appState": @(UIApplication.sharedApplication.applicationState)});
    }
    if ([op isEqualToString:@"sys.surface"]) return reply(DBSysSurface());
    reply(DBErr(@"unknown op %@", op));
}

__attribute__((constructor)) static void DBSysInit(void) {
    LCDevBusRegisterOps(@[@"sym.find"], NO, ^(NSDictionary *a, LCDevBusReply reply) { DBSysOp(a, reply); });
    LCDevBusRegisterOps(@[@"sym.call", @"sys.info", @"sys.set", @"sys.apps", @"sys.openapp", @"sys.surface"], YES,
                        ^(NSDictionary *a, LCDevBusReply reply) { DBSysOp(a, reply); });
}
