//  LCDevBusExtCode.m — hot reload (any process). #included by LCDevBusAgent.m.
//  code.load {path, info?}: signs a dylib on the phone with the JIT-less certificate (the way tweaks are signed),
//  dlopens it and posts "LCDevCodeLoaded" on the main thread with userInfo {path, info, result}. The running app
//  decides what to do with the code and reports back by filling `result`, which is merged into the reply.
//  The certificate and its password are only read here and handed to the signer; never logged or replied.

static void DBCodeLoad(NSDictionary *a, LCDevBusReply reply) {
    void (^fail)(NSString *) = ^(NSString *e) { reply(@{@"ok": @NO, @"error": e}); };
    NSString *path = [a[@"path"] isKindOfClass:NSString.class] ? a[@"path"] : nil;  // full path, as `put` replies it
    if (!path.length || ![NSFileManager.defaultManager fileExistsAtPath:path]) return fail(@"need path: an existing dylib");

    // The signer (SecuritySigner) lives in the LC UI framework; a guest process has not loaded it.
    if (!NSClassFromString(@"SecuritySigner")) {
        NSString *lc = NSUserDefaults.lcMainBundle.bundlePath ?: NSBundle.mainBundle.bundlePath;
        NSString *ui = [lc stringByAppendingPathComponent:@"Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        if (!dlopen(ui.fileSystemRepresentation, RTLD_LAZY)) return fail([NSString stringWithFormat:@"signer: %s", dlerror()]);
    }
    Class signer = NSClassFromString(@"SecuritySigner");
    SEL sel = NSSelectorFromString(@"signWithFileURLs:key:pass:completionHandler:");
    if (![signer respondsToSelector:sel]) return fail(@"signer not found");
    NSData *key = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCertificateData"];
    if (!key) return fail(@"no JIT-less certificate (import it in LC Dev settings)");

    NSDate *start = NSDate.date;
    void (^signed_)(BOOL, NSError *) = ^(BOOL ok, NSError *error) {
        if (!ok) return fail([NSString stringWithFormat:@"sign: %@", error.localizedDescription ?: @"failed"]);
        double signMs = -start.timeIntervalSinceNow * 1000;
        // LOCAL: the new image's symbols must not shadow the app's for later loads.
        void *handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!handle) return fail([NSString stringWithFormat:@"dlopen: %s", dlerror() ?: "failed"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *result = [NSMutableDictionary new];
            [NSNotificationCenter.defaultCenter postNotificationName:@"LCDevCodeLoaded" object:nil
                userInfo:@{@"path": path, @"info": a[@"info"] ?: @{}, @"result": result}];
            result[@"signMs"] = @((long)signMs);
            result[@"totalMs"] = @((long)(-start.timeIntervalSinceNow * 1000));
            reply(result);
        });
    };
    ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(signer, sel, @[[NSURL fileURLWithPath:path]], key,
                                                  LCSharedUtils.certificatePassword, signed_);
}

__attribute__((constructor)) static void DBCodeInit(void) {
    LCDevBusRegisterOps(@[@"code.load"], NO, ^(NSDictionary *a, LCDevBusReply reply) { DBCodeLoad(a, reply); });
}
