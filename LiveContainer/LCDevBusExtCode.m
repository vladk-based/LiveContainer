//  LCDevBusExtCode.m - hot reload. #included by LCDevBusAgent.m.
//  code.sign {path}: signs a dylib with the JIT-less certificate, the way tweaks are signed. LC Dev's own process only:
//  a signature made inside a guest carries the guest's identifier, and iOS then refuses to load it.
//  The certificate and its password are only read here and handed to the signer; never logged or replied.

static void DBCodeSign(NSDictionary *a, LCDevBusReply reply) {
    void (^fail)(NSString *) = ^(NSString *e) { reply(@{@"ok": @NO, @"error": e}); };
    NSString *path = [a[@"path"] isKindOfClass:NSString.class] ? a[@"path"] : nil;
    if (!path.length || ![NSFileManager.defaultManager fileExistsAtPath:path]) return fail(@"need path: an existing dylib");
    Class signer = NSClassFromString(@"SecuritySigner");
    SEL sel = NSSelectorFromString(@"signWithFileURLs:key:pass:completionHandler:");
    if (![signer respondsToSelector:sel]) return fail(@"no signer in this process: send it to LC Dev (host)");
    NSData *key = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCertificateData"];
    if (!key) return fail(@"no JIT-less certificate (import it in LC Dev settings)");
    void (^done)(BOOL, NSError *) = ^(BOOL ok, NSError *error) {
        if (ok) reply(@{@"ok": @YES});
        else fail(error.localizedDescription ?: @"signing failed");
    };
    ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(signer, sel, @[[NSURL fileURLWithPath:path]], key,
                                                  LCSharedUtils.certificatePassword, done);
}

__attribute__((constructor)) static void DBCodeInit(void) {
    LCDevBusRegisterOps(@[@"code.sign"], NO, ^(NSDictionary *a, LCDevBusReply reply) { DBCodeSign(a, reply); });
}
