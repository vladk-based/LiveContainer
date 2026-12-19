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

/// Extension ops (LCDevBusExt*.m, #included at the end of LCDevBusAgent.m). Register from a constructor or a start hook.
typedef void (^LCDevBusReply)(NSDictionary *reply);
typedef void (^LCDevBusOpHandler)(NSDictionary *args, LCDevBusReply reply);
/// main=YES: handler runs on the main queue; NO: on the agent's serial queue (never block it; hop to your own queue).
/// The reply may be called later, from any thread, exactly once. Error: reply(@{@"ok": @NO, @"error": @"..."}).
void LCDevBusRegisterOps(NSArray<NSString *> *ops, BOOL main, LCDevBusOpHandler handler);
/// Called once on the main queue right after the agent starts, with its role (host / guest / liveprocess).
void LCDevBusOnStart(void (^hook)(NSString *role));
void LCDevBusLog(NSString *msg);           // into the bus log stream ("[devbus] ..." line)
void LCDevBusEmit(NSDictionary *event);    // send an event, e.g. @{@"ev": @"ble", @"state": @"connected"}
void LCDevBusWake(NSString *why);          // reconnect now if not connected (or if the socket looks stale)
void LCDevBusSetStatus(NSString *key, id value);  // extra field in the hello "status" dictionary (resent on change)
NSString *LCDevBusRole(void);
NSString *LCDevBusGroupDir(void);          // <app group>/LiveContainer, shared by every LC Dev process
