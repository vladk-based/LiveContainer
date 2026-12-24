//  LCDevExitGesture.h - names of the Darwin notifications between a guest's exit gesture (LCDevExitGesture.m)
//  and the window that hosts it (DecoratedAppSceneViewController). No devbus hub or network involved.
#import <Foundation/Foundation.h>

/// what: "ping" (host asks), "pong" (guest: gesture installed and main thread alive), "exit" (guest: minimize me)
static inline const char *LCDevExitName(NSString *appGroup, int pid, NSString *what) {
    return [NSString stringWithFormat:@"%@.lcexit.%d.%@", appGroup, pid, what].UTF8String;
}
