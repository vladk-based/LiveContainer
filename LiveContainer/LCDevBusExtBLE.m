//  LCDevBusExtBLE.m — Bluetooth LE wake path (LC UI / host process only). #included by LCDevBusAgent.m.
//  The server runs a BLE peripheral (devbus/blewake.py). LC Dev keeps a *pending* connection to it with state
//  restoration, so iOS connects in the background whenever the phone is in range and wakes (or relaunches) LC Dev;
//  a notify on the wake characteristic wakes it too. Every wake reconnects the bus socket.

@import CoreBluetooth;

static NSString *const DBBLEService = @"6E0B0001-8D4C-4C8A-9E2B-5C1D2A3B4C5D";
static NSString *const DBBLEWakeChar = @"6E0B0002-8D4C-4C8A-9E2B-5C1D2A3B4C5D";
static NSString *const DBBLEStatusChar = @"6E0B0003-8D4C-4C8A-9E2B-5C1D2A3B4C5D";
static NSString *const DBBLESavedKey = @"devbus.ble.peripheral";

@interface DBBLEManager : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@end

@implementation DBBLEManager {
    dispatch_queue_t _q;
    CBCentralManager *_cm;
    CBPeripheral *_p;            // the peripheral we keep a (pending) connection to
    NSString *_state;
    BOOL _restored;
    NSUInteger _wakes, _connects;
    NSTimeInterval _lastWake, _lastConnect;
    UIBackgroundTaskIdentifier _bg;   // main thread only
}

+ (instancetype)shared {
    static DBBLEManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [self new]; });
    return m;
}

- (void)start {
    if (_q) return;
    _q = dispatch_queue_create("devbus.ble", DISPATCH_QUEUE_SERIAL);
    _state = @"starting";
    _bg = UIBackgroundTaskInvalid;
    dispatch_async(_q, ^{
        self->_cm = [[CBCentralManager alloc] initWithDelegate:self queue:self->_q
                                                       options:@{CBCentralManagerOptionRestoreIdentifierKey: @"devbus.ble",
                                                                 CBCentralManagerOptionShowPowerAlertKey: @NO}];
    });
}

- (void)setState:(NSString *)s {
    if ([s isEqualToString:_state]) return;
    _state = s;
    LCDevBusSetStatus(@"ble", s);
    LCDevBusEmit(@{@"ev": @"ble", @"state": s});
    LCDevBusLog([@"ble: " stringByAppendingString:s]);
}

/// Background time for the bus to reconnect after a BLE wake (iOS gives ~10 s per BLE event otherwise).
- (void)wake:(NSString *)why {
    LCDevBusWake(why);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        if (self->_bg != UIBackgroundTaskInvalid) return;
        self->_bg = [app beginBackgroundTaskWithName:@"devbus.ble" expirationHandler:^{
            [app endBackgroundTask:self->_bg];
            self->_bg = UIBackgroundTaskInvalid;
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self->_bg == UIBackgroundTaskInvalid) return;
            [app endBackgroundTask:self->_bg];
            self->_bg = UIBackgroundTaskInvalid;
        });
    });
}

- (void)adopt:(CBPeripheral *)p {
    _p = p;
    p.delegate = self;
    [NSUserDefaults.standardUserDefaults setObject:p.identifier.UUIDString forKey:DBBLESavedKey];
}

- (void)connectPending {
    if (!_p || _cm.state != CBManagerStatePoweredOn) return;
    if (_p.state == CBPeripheralStateConnected) { [self subscribe]; return; }
    // No timeout: iOS keeps this pending forever and connects (waking us) when the peripheral is back in range.
    [_cm connectPeripheral:_p options:nil];
    [self setState:@"pending"];
}

- (void)scan {
    [_cm stopScan];
    [_cm scanForPeripheralsWithServices:@[[CBUUID UUIDWithString:DBBLEService]] options:nil];
    [self setState:@"scanning"];
}

- (void)findPeripheral {
    if (_p) return [self connectPending];
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:DBBLESavedKey];
    NSUUID *u = saved ? [[NSUUID alloc] initWithUUIDString:saved] : nil;
    CBPeripheral *p = u ? [_cm retrievePeripheralsWithIdentifiers:@[u]].firstObject : nil;
    if (!p) p = [_cm retrieveConnectedPeripheralsWithServices:@[[CBUUID UUIDWithString:DBBLEService]]].firstObject;
    if (p) { [self adopt:p]; [self connectPending]; }
    else [self scan];
}

- (void)subscribe {
    CBService *svc = nil;
    for (CBService *s in _p.services) if ([s.UUID isEqual:[CBUUID UUIDWithString:DBBLEService]]) svc = s;
    if (!svc) { [_p discoverServices:@[[CBUUID UUIDWithString:DBBLEService]]]; return; }
    if (!svc.characteristics.count) {
        [_p discoverCharacteristics:@[[CBUUID UUIDWithString:DBBLEWakeChar], [CBUUID UUIDWithString:DBBLEStatusChar]] forService:svc];
        return;
    }
    for (CBCharacteristic *c in svc.characteristics) {
        if ([c.UUID isEqual:[CBUUID UUIDWithString:DBBLEWakeChar]] && !c.isNotifying) [_p setNotifyValue:YES forCharacteristic:c];
        if ([c.UUID isEqual:[CBUUID UUIDWithString:DBBLEStatusChar]]) {
            NSString *s = [NSString stringWithFormat:@"%@ %d", LCDevBusRole() ?: @"?", getpid()];
            CBCharacteristicWriteType t = (c.properties & CBCharacteristicPropertyWriteWithoutResponse) ? CBCharacteristicWriteWithoutResponse : CBCharacteristicWriteWithResponse;
            [_p writeValue:[s dataUsingEncoding:NSUTF8StringEncoding] forCharacteristic:c type:t];
        }
    }
    [self setState:@"connected"];
}

#pragma mark CBCentralManagerDelegate

- (void)centralManager:(CBCentralManager *)central willRestoreState:(NSDictionary<NSString *, id> *)dict {
    _restored = YES;
    CBPeripheral *p = [dict[CBCentralManagerRestoredStatePeripheralsKey] firstObject];
    LCDevBusLog([NSString stringWithFormat:@"ble: restored by iOS (peripheral %@)", p.identifier.UUIDString ?: @"none"]);
    if (p) [self adopt:p];
    [self wake:@"ble-restore"];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    switch (central.state) {
        case CBManagerStatePoweredOn: [self findPeripheral]; break;
        case CBManagerStatePoweredOff: [self setState:@"off"]; break;
        case CBManagerStateUnauthorized: [self setState:@"unauthorized"]; break;
        case CBManagerStateUnsupported: [self setState:@"unsupported"]; break;
        case CBManagerStateResetting: [self setState:@"resetting"]; break;
        default: [self setState:@"unknown"]; break;
    }
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)p advertisementData:(NSDictionary *)ad RSSI:(NSNumber *)rssi {
    [central stopScan];
    LCDevBusLog([NSString stringWithFormat:@"ble: found %@ (%@) rssi %@", p.name ?: @"?", p.identifier.UUIDString, rssi]);
    [self adopt:p];
    [self connectPending];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)p {
    _connects++;
    _lastConnect = NSDate.date.timeIntervalSince1970;
    [self wake:@"ble-connect"];
    [self subscribe];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    LCDevBusLog([NSString stringWithFormat:@"ble: connect failed: %@", error.localizedDescription]);
    [self connectPending];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    [self connectPending];
}

#pragma mark CBPeripheralDelegate

- (void)peripheral:(CBPeripheral *)p didDiscoverServices:(NSError *)error {
    if (error) { LCDevBusLog([@"ble: services: " stringByAppendingString:error.localizedDescription]); return; }
    [self subscribe];
}

- (void)peripheral:(CBPeripheral *)p didDiscoverCharacteristicsForService:(CBService *)s error:(NSError *)error {
    if (error) { LCDevBusLog([@"ble: characteristics: " stringByAppendingString:error.localizedDescription]); return; }
    [self subscribe];
}

- (void)peripheral:(CBPeripheral *)p didModifyServices:(NSArray<CBService *> *)invalidated {
    [p discoverServices:@[[CBUUID UUIDWithString:DBBLEService]]];  // the server restarted its GATT app
}

- (void)peripheral:(CBPeripheral *)p didUpdateValueForCharacteristic:(CBCharacteristic *)c error:(NSError *)error {
    if (error || ![c.UUID isEqual:[CBUUID UUIDWithString:DBBLEWakeChar]]) return;
    _wakes++;
    _lastWake = NSDate.date.timeIntervalSince1970;
    NSString *v = c.value ? [[NSString alloc] initWithData:c.value encoding:NSUTF8StringEncoding] : nil;
    LCDevBusLog([NSString stringWithFormat:@"ble: wake #%lu (%@)", (unsigned long)_wakes, v ?: @""]);
    [self wake:@"ble"];
}

#pragma mark ops (agent queue -> our queue)

- (void)op:(NSString *)op reply:(LCDevBusReply)reply {
    if (!_q) return reply(DBErr(@"ble not running (host only, or \"ble\": false in devbus.json)"));
    dispatch_async(_q, ^{
        if ([op isEqualToString:@"ble.forget"]) {
            if (self->_p) [self->_cm cancelPeripheralConnection:self->_p];
            self->_p = nil;
            [NSUserDefaults.standardUserDefaults removeObjectForKey:DBBLESavedKey];
            if (self->_cm.state == CBManagerStatePoweredOn) [self scan];
        } else if ([op isEqualToString:@"ble.scan"]) {
            if (self->_cm.state == CBManagerStatePoweredOn) [self scan];
        }
        reply(@{@"state": self->_state ?: @"", @"peripheral": self->_p.identifier.UUIDString ?: NSNull.null,
                @"name": self->_p.name ?: NSNull.null, @"restored": @(self->_restored), @"wakes": @(self->_wakes),
                @"connects": @(self->_connects), @"lastWake": @(self->_lastWake), @"lastConnect": @(self->_lastConnect),
                @"auth": @((NSInteger)CBManager.authorization)});
    });
}

@end

static BOOL DBBLEEnabled(void) {
    NSString *g = LCDevBusGroupDir();
    NSData *d = g ? [NSData dataWithContentsOfFile:[g stringByAppendingPathComponent:@"devbus.json"]] : nil;
    NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return !([j isKindOfClass:NSDictionary.class] && j[@"ble"] && ![j[@"ble"] boolValue]);
}

__attribute__((constructor)) static void DBBLEInit(void) {
    LCDevBusRegisterOps(@[@"ble.status", @"ble.forget", @"ble.scan"], NO, ^(NSDictionary *a, LCDevBusReply reply) {
        [DBBLEManager.shared op:a[@"op"] reply:reply];
    });
    LCDevBusOnStart(^(NSString *role) {
        if ([role isEqualToString:@"host"] && DBBLEEnabled()) [DBBLEManager.shared start];
    });
}
