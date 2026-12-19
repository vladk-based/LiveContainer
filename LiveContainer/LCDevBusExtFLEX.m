//  LCDevBusExtFLEX.m — headless FLEX bridge (any process). #included by LCDevBusAgent.m.
//  FLEX.framework is embedded unlinked in LC Dev (CI copies it into Frameworks/), so every LC Dev process — the UI
//  and each guest — can dlopen it on demand: network capture, heap census, and the on-screen explorer.

static NSString *DBFXPath(void) {
    NSString *base = NSUserDefaults.lcMainBundle.bundlePath ?: NSBundle.mainBundle.bundlePath;
    return [base stringByAppendingPathComponent:@"Frameworks/FLEX.framework/FLEX"];
}

static NSString *DBFXLoad(void) {  // nil = loaded, else the error
    static NSString *err;
    static BOOL loaded;
    if (loaded) return nil;
    if (NSClassFromString(@"FLEXManager")) { loaded = YES; return nil; }
    if (!dlopen(DBFXPath().fileSystemRepresentation, RTLD_NOW)) {
        const char *e = dlerror();
        err = [NSString stringWithFormat:@"dlopen %@: %s", DBFXPath(), e ?: "?"];
        return err;
    }
    loaded = NSClassFromString(@"FLEXManager") != nil;
    return loaded ? nil : @"FLEX loaded but FLEXManager missing";
}

static id DBFXSend(id target, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!target || ![target respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, s);
}

static id DBFXRecorder(void) { return DBFXSend(NSClassFromString(@"FLEXNetworkRecorder"), @"defaultRecorder"); }

static id DBFXBody(NSData *d, NSUInteger max, BOOL *truncated) {
    if (!d) return NSNull.null;
    if (d.length > max) { d = [d subdataWithRange:NSMakeRange(0, max)]; *truncated = YES; }
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return s ?: @{@"b64": [d base64EncodedStringWithOptions:0]};
}

static NSDictionary *DBFXTxn(id t) {
    NSMutableDictionary *o = [NSMutableDictionary new];
    @try {
        NSURLRequest *rq = [t valueForKey:@"request"];
        NSURLResponse *rs = [t valueForKey:@"response"];
        o[@"id"] = [t valueForKey:@"requestID"] ?: NSNull.null;
        o[@"method"] = rq.HTTPMethod ?: @"";
        o[@"url"] = rq.URL.absoluteString ?: @"";
        if ([rs isKindOfClass:NSHTTPURLResponse.class]) o[@"status"] = @(((NSHTTPURLResponse *)rs).statusCode);
        if (rs.MIMEType) o[@"mime"] = rs.MIMEType;
        NSDate *start = [t valueForKey:@"startTime"];
        if (start) o[@"start"] = @(start.timeIntervalSince1970);
        o[@"duration"] = [t valueForKey:@"duration"] ?: @0;
        o[@"latency"] = [t valueForKey:@"latency"] ?: @0;
        o[@"bytes"] = [t valueForKey:@"receivedDataLength"] ?: @0;
        o[@"state"] = [t valueForKey:@"state"] ?: @0;
        NSError *e = [t valueForKey:@"error"];
        if (e) o[@"error"] = e.localizedDescription ?: e.description;
    } @catch (NSException *ex) {
        o[@"exception"] = ex.reason ?: ex.name;
    }
    return o;
}

static void DBFXOp(NSDictionary *a, LCDevBusReply reply) {
    NSString *op = a[@"op"];
    NSString *err = DBFXLoad();
    if (err) return reply(DBErr(@"%@", err));
    if ([op isEqualToString:@"flex.load"]) return reply(@{@"loaded": @YES, @"path": DBFXPath()});

    if ([op isEqualToString:@"flex.show"] || [op isEqualToString:@"flex.hide"]) {
        id m = DBFXSend(NSClassFromString(@"FLEXManager"), @"sharedManager");
        if (!m) return reply(DBErr(@"FLEXManager.sharedManager unavailable"));
        DBFXSend(m, [op isEqualToString:@"flex.show"] ? @"showExplorer" : @"hideExplorer");
        return reply(@{@"shown": @([op isEqualToString:@"flex.show"])});
    }

    if ([op isEqualToString:@"net.on"] || [op isEqualToString:@"net.off"]) {
        Class obs = NSClassFromString(@"FLEXNetworkObserver");
        SEL set = NSSelectorFromString(@"setEnabled:");
        if (![obs respondsToSelector:set]) return reply(DBErr(@"FLEXNetworkObserver unavailable"));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(obs, set, [op isEqualToString:@"net.on"]);
        BOOL on = ((BOOL (*)(id, SEL))objc_msgSend)(obs, NSSelectorFromString(@"isEnabled"));
        return reply(@{@"enabled": @(on), @"note": @"captures NSURLSession/NSURLConnection traffic started after this point"});
    }

    if ([op hasPrefix:@"net."]) {
        id rec = DBFXRecorder();
        if (!rec) return reply(DBErr(@"FLEXNetworkRecorder unavailable"));
        if ([op isEqualToString:@"net.clear"]) { DBFXSend(rec, @"clearRecordedActivity"); return reply(@{}); }
        NSArray *txns = [rec valueForKey:@"HTTPTransactions"];
        if ([op isEqualToString:@"net.list"]) {
            NSUInteger limit = a[@"limit"] ? [a[@"limit"] unsignedIntegerValue] : 50;
            NSString *filter = [a[@"filter"] isKindOfClass:NSString.class] ? a[@"filter"] : nil;
            NSMutableArray *out = [NSMutableArray new];
            for (id t in txns) {
                NSDictionary *d = DBFXTxn(t);
                if (filter.length && ![d[@"url"] localizedCaseInsensitiveContainsString:filter]) continue;
                if (a[@"status"] && ![d[@"status"] isEqual:a[@"status"]]) continue;
                [out addObject:d];
                if (out.count >= limit) break;
            }
            return reply(@{@"total": @(txns.count), @"count": @(out.count), @"txns": out});
        }
        if ([op isEqualToString:@"net.get"]) {
            id hit = nil;
            for (id t in txns) if ([[t valueForKey:@"requestID"] isEqual:a[@"id"]]) { hit = t; break; }
            if (!hit) return reply(DBErr(@"no transaction %@", a[@"id"]));
            NSUInteger max = a[@"max"] ? [a[@"max"] unsignedIntegerValue] : 262144;
            BOOL trunc = NO;
            NSMutableDictionary *o = [DBFXTxn(hit) mutableCopy];
            NSURLRequest *rq = [hit valueForKey:@"request"];
            NSURLResponse *rs = [hit valueForKey:@"response"];
            o[@"requestHeaders"] = rq.allHTTPHeaderFields ?: @{};
            if ([rs isKindOfClass:NSHTTPURLResponse.class]) o[@"responseHeaders"] = ((NSHTTPURLResponse *)rs).allHeaderFields;
            NSData *reqBody = nil;
            @try { reqBody = [hit valueForKey:@"cachedRequestBody"]; } @catch (NSException *e) {}
            o[@"requestBody"] = DBFXBody(reqBody, max, &trunc);
            SEL bodySel = NSSelectorFromString(@"cachedResponseBodyForTransaction:");
            NSData *resBody = [rec respondsToSelector:bodySel] ? ((id (*)(id, SEL, id))objc_msgSend)(rec, bodySel, hit) : nil;
            o[@"responseBody"] = DBFXBody(resBody, max, &trunc);
            o[@"truncated"] = @(trunc);
            return reply(o);
        }
    }

    if ([op isEqualToString:@"heap.count"]) {
        id snap = DBFXSend(NSClassFromString(@"FLEXHeapEnumerator"), @"generateHeapSnapshot");
        NSDictionary *counts = [snap valueForKey:@"instanceCountsForClassNames"];
        NSDictionary *sizes = [snap valueForKey:@"instanceSizesForClassNames"];
        if (![counts isKindOfClass:NSDictionary.class]) return reply(DBErr(@"heap snapshot unavailable"));
        NSString *prefix = [a[@"prefix"] isKindOfClass:NSString.class] ? a[@"prefix"] : nil;
        NSArray *names = [counts keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *x, NSNumber *y) { return [y compare:x]; }];
        NSUInteger limit = a[@"limit"] ? [a[@"limit"] unsignedIntegerValue] : 50;
        NSMutableArray *out = [NSMutableArray new];
        for (NSString *n in names) {
            if (prefix.length && ![n hasPrefix:prefix]) continue;
            [out addObject:@{@"class": n, @"count": counts[n], @"bytes": sizes[n] ?: @0}];
            if (out.count >= limit) break;
        }
        return reply(@{@"classes": @(counts.count), @"top": out});
    }
    if ([op isEqualToString:@"heap.find"]) {
        Class he = NSClassFromString(@"FLEXHeapEnumerator");
        SEL s = NSSelectorFromString(@"instancesOfClassWithName:retained:");
        if (![he respondsToSelector:s] || ![a[@"class"] isKindOfClass:NSString.class]) return reply(DBErr(@"need class (and FLEXHeapEnumerator)"));
        NSArray *refs = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(he, s, a[@"class"], NO);
        NSUInteger limit = a[@"limit"] ? [a[@"limit"] unsignedIntegerValue] : 50;
        NSMutableArray *out = [NSMutableArray new];
        for (id r in refs) {
            [out addObject:@{@"ref": [r valueForKey:@"reference"] ?: @"", @"summary": [r valueForKey:@"summary"] ?: @""}];
            if (out.count >= limit) break;
        }
        return reply(@{@"count": @(refs.count), @"instances": out});
    }
    reply(DBErr(@"unknown op %@", op));
}

__attribute__((constructor)) static void DBFXInit(void) {
    LCDevBusRegisterOps(@[@"flex.load", @"flex.show", @"flex.hide", @"net.on", @"net.off", @"net.list", @"net.get", @"net.clear",
                          @"heap.count", @"heap.find"], YES, ^(NSDictionary *a, LCDevBusReply reply) { DBFXOp(a, reply); });
}
