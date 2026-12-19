#import <Foundation/Foundation.h>

/// devbus agent: runs in every LC Dev process (LC UI, classic guest, LiveProcess guest) and dials the
/// devbus hub over a WebSocket. See devbus/PROTOCOL.md in the ios-apps repo.
/// role: @"host" | @"guest" | @"liveprocess"; app: the selected guest bundle (nil for the LC UI).
void LCDevBusStart(NSString *role, NSString *app);

/// Host (LC UI) integration, via NSNotificationCenter so the SwiftUI framework needs no link to this file:
///  - post LCDevBusRegister with userInfo @{@"ops": NSArray<NSString*>, @"handler": block}
///    where block is void (^)(NSDictionary *request, void (^reply)(NSDictionary *reply)).
///  - post LCDevBusEmit with userInfo = an event dictionary (e.g. @{@"ev": @"apps", @"apps": ...}).
extern NSString *const LCDevBusRegisterNotification;
extern NSString *const LCDevBusEmitNotification;
