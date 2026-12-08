#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <dlfcn.h>
#include "platform.h"
#include "corner.h"
#include "scene.h"
#include "observe.h"

// Private, and available with SIP enabled. It is the only exact link from an AX window to its WindowServer window.
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *identifier);

// Private SkyLight calls, available with SIP enabled, that make an application frontmost and one of its windows key without
// bringing its windows forward. yabai's autofocus uses them. They load at run time, so a macOS without them raises instead.
static CGError (*setFrontProcess)(ProcessSerialNumber *process, uint32_t window, unsigned long options);
static CGError (*postEventRecord)(ProcessSerialNumber *process, uint8_t *bytes);
static const unsigned long frontWithoutWindows = 0x400;

typedef NS_ENUM(NSInteger, WMRecordLiveness) { WMRecordAlive, WMRecordDestroyedNotified, WMRecordInvalidPending };
typedef NS_ENUM(NSInteger, WMCornerMeasurement) { WMCornerUnmeasured, WMCornerMeasuring, WMCornerMeasured, WMCornerUnmeasurable };

@interface WindowRecord : NSObject
@property AXUIElementRef element;
@property WMWindow observation;
@property WMRect original;
@property WMRect target;
@property WMRect animationStart;
@property double animationTime;
@property double animationDuration;
@property CGWindowID windowID;
@property double writeEchoDeadline;
@property double estimatedCornerRadius;
@property double cornerRadius;
@property BOOL cornerMeasured;
@property WMCornerMeasurement cornerMeasurement;
@property NSUInteger cornerGeneration;
@property double cornerMeasuredTime;
@property NSUInteger cornerFailureCount;
@property double cornerRetryTime;
@property NSUInteger borderPollTimeoutCount;
@property double borderPollRetryTime;
@property double assumedVisibleDeadline;
@property BOOL changed;
@property BOOL sizeSettable;
@property WMMotionState motion;
@property WMRecordLiveness liveness;
@property double invalidSince;
@end
@implementation WindowRecord
- (void)dealloc { if (_element) CFRelease(_element); }
@end

static NSMutableArray<WindowRecord *> *records;
static NSArray<NSDictionary *> *inputWindowOrdering;
static NSMutableDictionary<NSNumber *, NSValue *> *observers;
static NSMutableDictionary<NSNumber *, NSRunningApplication *> *applications;
// An application that does not answer AX stalls every scan for the messaging timeout, and every command scans.
// After two consecutive timeouts, scans of every application skip it for a doubling delay, up to 30 seconds.
// A scan of that one application, an AX notification from it, or its activation retries it at once.
// A scan that a command waits for skips it after one timeout, so only timer scans pay for retries.
static NSMutableDictionary<NSNumber *, NSNumber *> *timeoutCounts;
static NSMutableDictionary<NSNumber *, NSNumber *> *timeoutRetryTimes;
static void forgetTimeouts(pid_t process) { [timeoutCounts removeObjectForKey:@(process)]; [timeoutRetryTimes removeObjectForKey:@(process)]; }
static void countTimeout(NSNumber *process) {
    NSUInteger count = timeoutCounts[process].unsignedIntegerValue + 1;
    timeoutCounts[process] = @(count);
    if (count >= 2) timeoutRetryTimes[process] = @(CACurrentMediaTime() + MIN(30.0, 0.5 * (double)(1u << MIN(count - 2, (NSUInteger)6))));
}
// With AXEnhancedUserInterface on, some applications (Chromium, Electron) animate each frame write, so a readback sees a frame in between.
// The manager turns it off before it writes a frame and on again 0.25 seconds after the last write to that application.
// An application without an entry has not been asked yet, or has the attribute on again.
typedef NS_ENUM(NSInteger, WMEnhancedInterfacePhase) { WMEnhancedInterfaceUnsupported, WMEnhancedInterfaceOff, WMEnhancedInterfaceSuspended };
@interface EnhancedInterfaceState : NSObject
@property WMEnhancedInterfacePhase phase;
// Off: the earliest time to ask again. Suspended: the time to turn the attribute back on.
@property double time;
@end
@implementation EnhancedInterfaceState
@end
static NSMutableDictionary<NSNumber *, EnhancedInterfaceState *> *enhancedInterfaces;
static const CFStringRef enhancedInterfaceAttribute = CFSTR("AXEnhancedUserInterface");

static void suspendEnhancedInterface(pid_t pid) {
    NSNumber *process = @(pid);
    EnhancedInterfaceState *state = enhancedInterfaces[process];
    double now = CACurrentMediaTime();
    if (state.phase == WMEnhancedInterfaceSuspended) { state.time = now + 0.25; return; }
    if (state && (state.phase == WMEnhancedInterfaceUnsupported || now < state.time)) return;
    if ((timeoutRetryTimes[process] && now < timeoutRetryTimes[process].doubleValue) || NSWorkspace.sharedWorkspace.voiceOverEnabled) return;
    if (!state) { state = [EnhancedInterfaceState new]; enhancedInterfaces[process] = state; }
    AXUIElementRef application = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(application, 0.08);
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(application, enhancedInterfaceAttribute, &value);
    BOOL enabled = error == kAXErrorSuccess && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
    if (value) CFRelease(value);
    if (error == kAXErrorAttributeUnsupported) state.phase = WMEnhancedInterfaceUnsupported;
    else if (enabled && AXUIElementSetAttributeValue(application, enhancedInterfaceAttribute, kCFBooleanFalse) == kAXErrorSuccess) { state.phase = WMEnhancedInterfaceSuspended; state.time = now + 0.25; }
    else { state.phase = WMEnhancedInterfaceOff; state.time = now + 2; }
    CFRelease(application);
}

// Once the attribute is on again, the next write asks again. An application that does not answer stays suspended when
// `retry` is set, or it would keep the attribute off for good.
static void resumeEnhancedInterface(NSNumber *process, BOOL retry) {
    AXUIElementRef application = AXUIElementCreateApplication(process.intValue);
    AXUIElementSetMessagingTimeout(application, 0.08);
    AXError error = AXUIElementSetAttributeValue(application, enhancedInterfaceAttribute, kCFBooleanTrue);
    CFRelease(application);
    if (retry && error == kAXErrorCannotComplete) enhancedInterfaces[process].time = CACurrentMediaTime() + 2;
    else [enhancedInterfaces removeObjectForKey:process];
}

// Turns the attribute back on for every application whose restore time is at or before the deadline.
// Shutdown passes INFINITY, so no application stays suspended after the manager exits.
static void resumeEnhancedInterfaces(double deadline) {
    for (NSNumber *process in enhancedInterfaces.allKeys) {
        EnhancedInterfaceState *state = enhancedInterfaces[process];
        if (state.phase == WMEnhancedInterfaceSuspended && state.time <= deadline) resumeEnhancedInterface(process, isfinite(deadline));
    }
}
static uint64_t nextIdentity = 1;
// The first scan of every application also finds windows on other native Spaces. Later scans find only windows created since.
static BOOL initialScanComplete = NO;
static BOOL dirty = YES;
// Commands scan before they act only when this is set: since the last scan of every application, a window appeared,
// went away, or changed geometry or state. Focus changes and the echoes of our own frame writes leave it clear, because
// commands read focus directly and use layout intent, not observed frames. Most hotkeys therefore act without a scan.
static BOOL commandScanNeeded = YES;
static BOOL scanningForCommand = NO;
static void markChanged(void) { dirty = YES; commandScanNeeded = YES; }
// A created window can be unready for the first scan (no subrole, frame, or settable position) and posts no later notification.
// Until this deadline, scans repeat quickly so the window tiles once it is ready instead of at the next periodic scan.
// One settling application is scanned alone on every tick, which costs far less than a scan of every application.
// Zero means every application: a launch, or several applications settling at once.
static double settleScanDeadline = 0;
static pid_t settleProcess = 0;
static void requestSettleScans(pid_t process) {
    double now = CACurrentMediaTime();
    settleProcess = now < settleScanDeadline && settleProcess != process ? 0 : process;
    settleScanDeadline = now + 1.0;
    markChanged();
}
// An application launched hidden is shown after its first window is placed, so the window never appears at the frame
// the application chose. Some applications create no window while hidden, so the deadline shows them anyway.
static NSRunningApplication *revealApplication;
static double revealDeadline = 0;
static double revealPlacementTime = 0;
static double lastScan = 0;
static double lastProcessScan = 0;
// A scan of one application that timed out waits this long before the next, so a busy application cannot stall every tick.
static double processScanRetryTime = 0;
static BOOL serviceActive = NO;
// While macOS slides to another native Space, WindowServer can list the windows of both Spaces as on screen.
// Scans wait until the slide ends, so the layout never takes in windows of the Space being left.
static double spaceChangeDeadline = 0;
static BOOL scansHeld(void) { return CACurrentMediaTime() < spaceChangeDeadline; }
static void scanAndTick(pid_t process);
static BOOL stopping;
static NSString *configPath;
static NSString *bundleFilter;
static NSPanel *borderPanel;
static __weak WindowRecord *borderRecord;
static BOOL pointerPressed, pointerMoving;
// Set while huen's own modified drag moves or resizes a floating window. Its frame writes would otherwise trigger scans,
// and each scan would redraw the border behind the window.
static BOOL dragActive;
static CGWindowID pressedWindow;
static CGRect pressedBounds;
static int serverSocket = -1;
static NSString *socketPath;
static EventHotKeyRef hotkeyRefs[256];
static WMBinding currentBindings[256];
static volatile sig_atomic_t interrupted;
void platform_error(const char *message) { fprintf(stderr, "%s\n", message ?: "unknown error"); }
static bool copyUTF8(char *destination, size_t capacity, NSString *source) {
    NSUInteger used = 0;
    NSRange remaining = NSMakeRange(0, source.length);
    [source getBytes:destination maxLength:capacity - 1 usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, source.length) remainingRange:&remaining];
    destination[used] = 0;
    return remaining.length == 0 && memchr(destination, 0, used) == NULL;
}

static void luaBudget(lua_State *state, lua_Debug *debug) { (void)debug; luaL_error(state, "configuration instruction budget exceeded"); }
static size_t luaMemory;
static void *luaAllocate(void *context, void *pointer, size_t oldSize, size_t newSize) {
    (void)context;
    if (!pointer) oldSize = 0;
    if (!newSize) { free(pointer); luaMemory -= oldSize; return NULL; }
    if (newSize > 16 * 1024 * 1024 || luaMemory - oldSize > 16 * 1024 * 1024 - newSize) return NULL;
    void *result = realloc(pointer, newSize);
    if (result) luaMemory = luaMemory - oldSize + newSize;
    return result;
}
lua_State *platform_lua_open(void) {
    luaMemory = 0;
    lua_State *state = lua_newstate(luaAllocate, NULL, 0);
    if (!state) return NULL;
    luaL_requiref(state, "_G", luaopen_base, 1); lua_pop(state, 1);
    luaL_requiref(state, "table", luaopen_table, 1); lua_pop(state, 1);
    luaL_requiref(state, "string", luaopen_string, 1); lua_pop(state, 1);
    luaL_requiref(state, "math", luaopen_math, 1); lua_pop(state, 1);
    for (const char **name = (const char *[]){"dofile", "loadfile", "load", "collectgarbage", NULL}; *name; name++) { lua_pushnil(state); lua_setglobal(state, *name); }
    lua_sethook(state, luaBudget, LUA_MASKCOUNT, 1000000);
    return state;
}

static BOOL readInvalidElement = NO;
// Set when an AX read times out. A scan stops reading that application, or each further read would wait for the timeout again.
static BOOL readTimedOut = NO;
// Processes with a read that timed out since the current timer tick, scan or command began. A frame read of their windows
// fails at once as a timeout, so an application that does not answer delays a transaction by one timeout, not one per window.
// A write that times out does not add its process, because a window that reads back at its goal counts as placed.
static NSMutableSet<NSNumber *> *stalledProcesses;
static void noteReadError(AXUIElementRef element, AXError error) {
    if (error == kAXErrorInvalidUIElement) readInvalidElement = YES;
    if (error != kAXErrorCannotComplete) return;
    readTimedOut = YES;
    pid_t process = 0;
    if (AXUIElementGetPid(element, &process) == kAXErrorSuccess) [stalledProcesses addObject:@(process)];
}
static BOOL processStalled(AXUIElementRef element) {
    pid_t process = 0;
    if (AXUIElementGetPid(element, &process) != kAXErrorSuccess || ![stalledProcesses containsObject:@(process)]) return NO;
    readTimedOut = YES;
    return YES;
}
static id attribute(AXUIElementRef element, CFStringRef name) {
    CFTypeRef result = NULL;
    AXError error = AXUIElementCopyAttributeValue(element, name, &result);
    noteReadError(element, error);
    if (error != kAXErrorSuccess) return nil;
    return CFBridgingRelease(result);
}

// A frame read asks for the first two attributes, a frame write for the first four, and a scan for the first six. Only a
// new window reads them all, to tell whether it is a dialog.
typedef NS_ENUM(NSUInteger, WMWindowAttribute) {
    WMWindowPosition, WMWindowSize, WMWindowMinimized, WMWindowFullScreen, WMWindowSubrole, WMWindowTitle,
    WMWindowModal, WMWindowIdentifier, WMWindowCloseButton, WMWindowFullScreenButton, WMWindowZoomButton, WMWindowCancelButton, WMWindowDefaultButton,
    WMWindowAttributeTotal
};
static const NSUInteger frameAttributeCount = WMWindowSize + 1, movableAttributeCount = WMWindowFullScreen + 1, scanAttributeCount = WMWindowTitle + 1;
static const CFStringRef windowAttributeNames[WMWindowAttributeTotal] = {
    [WMWindowPosition] = kAXPositionAttribute, [WMWindowSize] = kAXSizeAttribute, [WMWindowSubrole] = kAXSubroleAttribute,
    [WMWindowMinimized] = kAXMinimizedAttribute, [WMWindowFullScreen] = CFSTR("AXFullScreen"), [WMWindowTitle] = kAXTitleAttribute,
    [WMWindowModal] = kAXModalAttribute, [WMWindowIdentifier] = kAXIdentifierAttribute, [WMWindowCloseButton] = kAXCloseButtonAttribute,
    [WMWindowFullScreenButton] = kAXFullScreenButtonAttribute, [WMWindowZoomButton] = kAXZoomButtonAttribute,
    [WMWindowCancelButton] = kAXCancelButtonAttribute, [WMWindowDefaultButton] = kAXDefaultButtonAttribute,
};
typedef NS_ENUM(NSInteger, WMAttributeSource) { WMAttributesMissing, WMAttributesBatch, WMAttributesSingle };
// A window whose application rejects the batch call is read one attribute at a time.
typedef struct { AXUIElementRef element; WMAttributeSource source; NSArray *values; } WindowAttributeValues;

// Reads the first `count` attributes of `windowAttributeNames`.
static WindowAttributeValues readWindowAttributes(AXUIElementRef element, NSUInteger count) {
    static CFArrayRef names[WMWindowAttributeTotal + 1];
    if (!names[count]) names[count] = CFArrayCreate(NULL, (const void **)windowAttributeNames, (CFIndex)count, &kCFTypeArrayCallBacks);
    CFArrayRef values = NULL;
    AXError error = AXUIElementCopyMultipleAttributeValues(element, names[count], 0, &values);
    NSArray *batch = CFBridgingRelease(values);
    noteReadError(element, error);
    if (error == kAXErrorCannotComplete || error == kAXErrorInvalidUIElement) return (WindowAttributeValues){element, WMAttributesMissing, nil};
    if (error != kAXErrorSuccess || ![batch isKindOfClass:NSArray.class] || batch.count != count) return (WindowAttributeValues){element, WMAttributesSingle, nil};
    return (WindowAttributeValues){element, WMAttributesBatch, batch};
}

static id windowAttribute(const WindowAttributeValues *attributes, WMWindowAttribute name) {
    if (attributes->source == WMAttributesSingle) return attribute(attributes->element, windowAttributeNames[name]);
    if (attributes->source == WMAttributesMissing) return nil;
    id value = attributes->values[name];
    if (value == NSNull.null) return nil;
    AXValueRef entry = (__bridge AXValueRef)value;
    if (CFGetTypeID(entry) != AXValueGetTypeID() || AXValueGetType(entry) != kAXValueAXErrorType) return value;
    AXError error = kAXErrorFailure;
    AXValueGetValue(entry, kAXValueAXErrorType, &error);
    noteReadError(attributes->element, error);
    return nil;
}

static BOOL windowFrame(const WindowAttributeValues *attributes, WMRect *frame) {
    id position = windowAttribute(attributes, WMWindowPosition);
    if (!position || CFGetTypeID((__bridge CFTypeRef)position) != AXValueGetTypeID()) return NO;
    id size = windowAttribute(attributes, WMWindowSize);
    CGPoint origin; CGSize extent;
    if (!size || CFGetTypeID((__bridge CFTypeRef)size) != AXValueGetTypeID()) return NO;
    if (!AXValueGetValue((__bridge AXValueRef)position, kAXValueCGPointType, &origin) || !AXValueGetValue((__bridge AXValueRef)size, kAXValueCGSizeType, &extent)) return NO;
    *frame = (WMRect){origin.x, origin.y, extent.width, extent.height};
    return YES;
}

// What tells a dialog, settings window, panel or splash screen from a window that tiles.
typedef struct { BOOL modal, filePanel, cancelButton, defaultButton, closeButton, fullScreenButton, zoomButton; } DialogEvidence;
// `zoomEnabled` reads the zoom button's state, which costs a round trip, so the rule calls it only when the answer depends on it.
// A window that can go full screen, even when that is blocked for now, is a primary window.
static BOOL isDialog(DialogEvidence evidence, BOOL (^zoomEnabled)(void)) {
    if (evidence.modal || evidence.filePanel || evidence.cancelButton) return YES;
    if (!evidence.closeButton && !evidence.fullScreenButton && !evidence.zoomButton) return evidence.defaultButton;
    return evidence.closeButton && !evidence.fullScreenButton && !(evidence.zoomButton && zoomEnabled());
}

// Read once, when a window is first seen. A failed or timed-out read leaves the window a tiling candidate.
static BOOL readDialog(AXUIElementRef element) {
    WindowAttributeValues attributes = readWindowAttributes(element, WMWindowAttributeTotal);
    if (attributes.source != WMAttributesBatch) return NO;
    NSString *identifier = windowAttribute(&attributes, WMWindowIdentifier);
    id zoomButton = windowAttribute(&attributes, WMWindowZoomButton);
    DialogEvidence evidence = {
        .modal = [windowAttribute(&attributes, WMWindowModal) boolValue],
        .filePanel = [identifier isKindOfClass:NSString.class] && [@[@"open-panel", @"save-panel", @"nsopenpanel", @"nssavepanel"] containsObject:identifier.lowercaseString],
        .cancelButton = windowAttribute(&attributes, WMWindowCancelButton) != nil, .defaultButton = windowAttribute(&attributes, WMWindowDefaultButton) != nil,
        .closeButton = windowAttribute(&attributes, WMWindowCloseButton) != nil, .fullScreenButton = windowAttribute(&attributes, WMWindowFullScreenButton) != nil,
        .zoomButton = zoomButton != nil,
    };
    return isDialog(evidence, ^BOOL {
        if (CFGetTypeID((__bridge CFTypeRef)zoomButton) != AXUIElementGetTypeID()) return NO;
        AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)zoomButton, 0.08);
        return [attribute((__bridge AXUIElementRef)zoomButton, kAXEnabledAttribute) boolValue];
    });
}

static BOOL readFrame(AXUIElementRef element, WMRect *frame) {
    if (processStalled(element)) return NO;
    WindowAttributeValues attributes = readWindowAttributes(element, frameAttributeCount);
    return windowFrame(&attributes, frame);
}

// What a frame write needs, from one read. A window is movable only when it reports both its minimized and its full-screen
// state and is in neither.
typedef struct { WMRect frame; BOOL readable; BOOL movable; } WindowMovableState;
static WindowMovableState readMovableState(AXUIElementRef element) {
    WindowMovableState state = {0};
    if (processStalled(element)) return state;
    WindowAttributeValues attributes = readWindowAttributes(element, movableAttributeCount);
    state.readable = windowFrame(&attributes, &state.frame);
    id minimized = windowAttribute(&attributes, WMWindowMinimized);
    id fullscreen = windowAttribute(&attributes, WMWindowFullScreen);
    state.movable = minimized && fullscreen && ![minimized boolValue] && ![fullscreen boolValue];
    return state;
}

static NSUInteger largestScreen(WMRect frame) {
    double primaryHeight = CGDisplayBounds(CGMainDisplayID()).size.height;
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSUInteger largest = NSNotFound;
    double largestArea = 0;
    for (NSUInteger index = 0; index < screens.count; index++) {
        NSRect full = screens[index].frame;
        CGRect overlap = CGRectIntersection(CGRectMake(full.origin.x, primaryHeight - NSMaxY(full), full.size.width, full.size.height), CGRectMake(frame.left, frame.top, frame.width, frame.height));
        double area = CGRectIsNull(overlap) ? 0 : overlap.size.width * overlap.size.height;
        if (area > largestArea) { largestArea = area; largest = index; }
    }
    return largest;
}

// Shared by every cross-display settle in one run-loop tick or command, so moving many windows cannot stall it.
static double settleBudgetDeadline = 0;
// The same moments start a new set of stalled processes.
void platform_settle_budget_begin(void) { settleBudgetDeadline = CACurrentMediaTime() + 0.1; [stalledProcesses removeAllObjects]; }

// `state` is the window's state read just before this write.
static BOOL writeFrame(WindowRecord *record, WMRect frame, BOOL settle, WindowMovableState state) {
    if (!state.movable) return NO;
    WMRect current = state.frame;
    BOOL priorReadable = state.readable;
    BOOL resizeNeeded = record.sizeSettable && (!priorReadable || current.width != frame.width || current.height != frame.height);
    CGPoint origin = CGPointMake(frame.left, frame.top);
    CGSize extent = CGSizeMake(frame.width, frame.height);
    AXValueRef position = AXValueCreate(kAXValueCGPointType, &origin);
    AXValueRef size = AXValueCreate(kAXValueCGSizeType, &extent);
    suspendEnhancedInterface(record.observation.pid);
    // Move before resizing to avoid clamping at the old origin, then restore the origin after resizing.
    AXError initialPositionResult = AXUIElementSetAttributeValue(record.element, kAXPositionAttribute, position);
    // Even an unchanged size can be clamped after moving down or offscreen.
    AXError sizeResult = resizeNeeded ? AXUIElementSetAttributeValue(record.element, kAXSizeAttribute, size) : kAXErrorSuccess;
    AXError positionResult = AXUIElementSetAttributeValue(record.element, kAXPositionAttribute, position);
    BOOL applied = initialPositionResult == kAXErrorSuccess && sizeResult == kAXErrorSuccess && positionResult == kAXErrorSuccess;
    if (applied && settle && resizeNeeded && priorReadable && largestScreen(current) != largestScreen(frame)) {
        // AppKit sizes against the previous screen until the app handles the move, so rewrite once it settles.
        // Stop when the size is near the target, a rewrite does not change it (cell snapping, minimum size),
        // or the tick's settle budget is spent.
        WMRect settled, previous = {0};
        BOOL rewritten = NO;
        for (NSUInteger attempt = 0; attempt < 10 && CACurrentMediaTime() < settleBudgetDeadline && readFrame(record.element, &settled); attempt++) {
            if (fabs(settled.width - frame.width) <= 1 && fabs(settled.height - frame.height) <= 1) break;
            if (rewritten && fabs(settled.width - previous.width) <= 0.5 && fabs(settled.height - previous.height) <= 0.5) break;
            previous = settled;
            usleep(10000);
            AXUIElementSetAttributeValue(record.element, kAXSizeAttribute, size);
            AXUIElementSetAttributeValue(record.element, kAXPositionAttribute, position);
            rewritten = YES;
        }
    }
    if (applied) record.writeEchoDeadline = CACurrentMediaTime() + 0.25;
    CFRelease(position); CFRelease(size);
    return applied;
}

static BOOL framesNear(WMRect first, WMRect second, double tolerance) {
    return fabs(first.left - second.left) <= tolerance && fabs(first.top - second.top) <= tolerance && fabs(first.width - second.width) <= tolerance && fabs(first.height - second.height) <= tolerance;
}

// AX reports every window element invalid while the session is locked or off console.
static BOOL sessionUnavailable(void) {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (!session || [session[@"CGSSessionScreenIsLocked"] boolValue]) return YES;
    NSNumber *onConsole = session[(__bridge NSString *)kCGSessionOnConsoleKey];
    return onConsole && !onConsole.boolValue;
}

static void observationCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *context) {
    (void)observer;
    if (CFEqual(notification, kAXUIElementDestroyedNotification)) {
        uint64_t identity = (uint64_t)(uintptr_t)context;
        if (!sessionUnavailable()) for (WindowRecord *record in records) if (record.observation.identity == identity) { record.liveness = WMRecordDestroyedNotified; break; }
        markChanged();
        return;
    }
    if (CFEqual(notification, kAXWindowCreatedNotification) || CFEqual(notification, kAXApplicationShownNotification)) {
        pid_t process = 0;
        AXUIElementGetPid(element, &process);
        forgetTimeouts(process);
        requestSettleScans(process);
        // Place a new window now instead of at the next timer tick. The scan runs outside this AX callback.
        dispatch_async(dispatch_get_main_queue(), ^{
            pid_t target = settleProcess;
            if (serviceActive && !scansHeld() && CACurrentMediaTime() - (target ? lastProcessScan : lastScan) > 0.005) scanAndTick(target);
        });
        return;
    }
    dirty = YES;
    if (CFEqual(notification, kAXFocusedWindowChangedNotification)) return;
    if (CFEqual(notification, kAXMovedNotification) || CFEqual(notification, kAXResizedNotification)) {
        // An application reports our own frame write back. That is not a change a command has to scan for.
        for (WindowRecord *record in records) if (CFEqual(record.element, element)) {
            if (CACurrentMediaTime() < record.writeEchoDeadline) return;
            break;
        }
    }
    commandScanNeeded = YES;
}

static void freezeRecordsForUnavailableSession(void) {
    for (WindowRecord *record in records) {
        WMWindow observation = record.observation; observation.stale = true; record.observation = observation;
        record.animationDuration = 0; record.motion = WMMotionIdle;
        if (record.liveness == WMRecordInvalidPending) { record.liveness = WMRecordAlive; record.invalidSince = 0; }
    }
}

// A nonzero process limits AX reads to that application. Other applications keep their last observations.
static void scanWindows(pid_t onlyProcess) {
    if (sessionUnavailable()) { freezeRecordsForUnavailableSession(); return; }
    NSMutableArray<WindowRecord *> *pendingRemovals = [NSMutableArray array];
    NSArray *visibleWindows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    inputWindowOrdering = visibleWindows;
    // WindowServer lists on-screen windows front to back. A window's position in that list is its stacking order.
    NSMutableDictionary<NSNumber *, NSNumber *> *stackOrders = [NSMutableDictionary dictionary];
    [visibleWindows enumerateObjectsUsingBlock:^(NSDictionary *visibleWindow, NSUInteger order, BOOL *stop) {
        (void)stop;
        if ([visibleWindow[(__bridge NSString *)kCGWindowLayer] intValue] == 0) stackOrders[visibleWindow[(__bridge NSString *)kCGWindowNumber]] = @(order);
    }];
    NSMutableSet<NSNumber *> *livePids = [NSMutableSet set];
    for (NSRunningApplication *application in NSWorkspace.sharedWorkspace.runningApplications) {
        if (application.processIdentifier == getpid() || application.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        if (bundleFilter.length && ![application.bundleIdentifier isEqualToString:bundleFilter]) continue;
        NSNumber *process = @(application.processIdentifier);
        NSRunningApplication *previous = applications[process];
        if (previous && (previous.terminated || (previous.launchDate && application.launchDate && ![previous.launchDate isEqualToDate:application.launchDate]))) {
            AXObserverRef observer = [observers[process] pointerValue];
            if (observer) { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes); CFRelease(observer); [observers removeObjectForKey:process]; }
            NSIndexSet *expired = [records indexesOfObjectsPassingTest:^BOOL(WindowRecord *record, NSUInteger index, BOOL *stop) { (void)index; (void)stop; return record.observation.pid == application.processIdentifier; }];
            [records removeObjectsAtIndexes:expired];
            [enhancedInterfaces removeObjectForKey:process];
        }
        applications[process] = application;
        [livePids addObject:process];
        if (onlyProcess && application.processIdentifier != onlyProcess) continue;
        if (!onlyProcess && (scanningForCommand ? timeoutCounts[process] != nil : timeoutRetryTimes[process] && CACurrentMediaTime() < timeoutRetryTimes[process].doubleValue)) continue;
        AXUIElementRef appElement = AXUIElementCreateApplication(application.processIdentifier);
        AXUIElementSetMessagingTimeout(appElement, 0.08);
        AXObserverRef observer;
        if (!observers[process] && AXObserverCreate(application.processIdentifier, observationCallback, &observer) == kAXErrorSuccess) {
            BOOL registered = YES;
            for (NSString *name in @[(__bridge NSString *)kAXWindowCreatedNotification, (__bridge NSString *)kAXFocusedWindowChangedNotification, (__bridge NSString *)kAXApplicationHiddenNotification, (__bridge NSString *)kAXApplicationShownNotification]) {
                AXError added = AXObserverAddNotification(observer, appElement, (__bridge CFStringRef)name, NULL);
                if (added != kAXErrorSuccess && added != kAXErrorNotificationAlreadyRegistered) registered = NO;
            }
            if (registered) {
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes);
                observers[process] = [NSValue valueWithPointer:observer];
            } else {
                // A launching application can reject registration. Retry soon, or its new windows would wait for periodic scans.
                // Applications that keep rejecting it are retried only by periodic scans.
                CFRelease(observer);
                if (application.launchDate && -application.launchDate.timeIntervalSinceNow < 5) requestSettleScans(application.processIdentifier);
            }
        }
        CFTypeRef windowValues = NULL;
        readTimedOut = NO;
        AXError scanResult = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute, &windowValues);
        if (scanResult != kAXErrorSuccess || !windowValues || CFGetTypeID(windowValues) != CFArrayGetTypeID()) {
            if (windowValues) CFRelease(windowValues);
            for (WindowRecord *record in records) if (record.observation.pid == application.processIdentifier) {
                WMWindow observation = record.observation; observation.stale = true; record.observation = observation;
                if (record.liveness == WMRecordInvalidPending) { record.liveness = WMRecordAlive; record.invalidSince = 0; }
            }
            if (scanResult == kAXErrorCannotComplete) { countTimeout(process); [stalledProcesses addObject:process]; }
            CFRelease(appElement); continue;
        }
        forgetTimeouts(application.processIdentifier);
        NSArray *windows = CFBridgingRelease(windowValues);
        NSMutableDictionary<NSValue *, NSValue *> *frames = [NSMutableDictionary dictionary];
        NSUInteger invalidCount = 0;
        WindowAttributeValues reads[MAX(windows.count, 1)];
        for (NSUInteger index = 0; index < windows.count; index++) {
            AXUIElementRef element = (__bridge AXUIElementRef)windows[index];
            AXUIElementSetMessagingTimeout(element, 0.08);
            WMRect frame;
            readInvalidElement = NO;
            reads[index] = readWindowAttributes(element, scanAttributeCount);
            if (windowFrame(&reads[index], &frame)) frames[[NSValue valueWithPointer:element]] = [NSValue valueWithBytes:&frame objCType:@encode(WMRect)];
            else if (readInvalidElement) invalidCount++;
            if (readTimedOut) break;
        }
        // Every listed window of a tracked application reading invalid is the lock revoking AX before the session reports it.
        if (!readTimedOut && windows.count > 0 && invalidCount == windows.count && !application.terminated) {
            BOOL hasTrackedRecord = NO;
            for (WindowRecord *candidate in records) if (candidate.observation.pid == application.processIdentifier) { hasTrackedRecord = YES; break; }
            if (hasTrackedRecord) {
                CFRelease(appElement);
                freezeRecordsForUnavailableSession();
                return;
            }
        }
        id focused = readTimedOut ? nil : attribute(appElement, kAXFocusedWindowAttribute);
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
        for (NSUInteger index = 0; index < windows.count; index++) {
            if (readTimedOut) break;
            AXUIElementRef element = (__bridge AXUIElementRef)windows[index];
            WindowRecord *record = nil;
            for (WindowRecord *candidate in records) if (candidate.observation.pid == application.processIdentifier && CFEqual(candidate.element, element)) { record = candidate; break; }
            if (record) { record.liveness = WMRecordAlive; record.invalidSince = 0; }
            NSString *subrole = windowAttribute(&reads[index], WMWindowSubrole);
            BOOL standard = [subrole isEqualToString:(__bridge NSString *)kAXStandardWindowSubrole];
            NSValue *cachedFrame = frames[[NSValue valueWithPointer:element]];
            if (record && (!subrole || (standard && !cachedFrame))) { [seen addObject:@(record.observation.identity)]; WMWindow observation = record.observation; observation.stale = true; record.observation = observation; continue; }
            if (!standard || !cachedFrame) continue;
            WMRect frame;
            [cachedFrame getValue:&frame];
            if (!record) {
                if (records.count >= 1024) continue;
                Boolean positionSettable = false, sizeSettable = false;
                AXUIElementIsAttributeSettable(element, kAXPositionAttribute, &positionSettable);
                AXUIElementIsAttributeSettable(element, kAXSizeAttribute, &sizeSettable);
                CGWindowID windowID = 0;
                if (!positionSettable || _AXUIElementGetWindow(element, &windowID) != kAXErrorSuccess || !windowID) continue;
                record = [WindowRecord new]; record.element = (AXUIElementRef)CFRetain(element); record.windowID = windowID; record.original = frame; record.sizeSettable = sizeSettable;
                // WindowServer can publish a new window tens of milliseconds after AX does. A window created after the first scan
                // in an application that is not hidden opens on the current Space, so place it at once and let WindowServer
                // confirm it within the deadline. Without that confirmation it stops being eligible.
                BOOL revealing = revealApplication && revealApplication.processIdentifier == application.processIdentifier;
                // WindowServer does not list a hidden application's window, so that window stays assumed until it is shown.
                if (initialScanComplete && (!application.hidden || revealing)) record.assumedVisibleDeadline = (revealing ? revealDeadline : CACurrentMediaTime()) + 0.5;
                WMWindow initial = {0}; initial.identity = nextIdentity++; initial.pid = application.processIdentifier; initial.dialog = readDialog(element); record.observation = initial;
                [records addObject:record];
                observer = [observers[process] pointerValue];
                if (observer) for (NSString *name in @[(__bridge NSString *)kAXUIElementDestroyedNotification, (__bridge NSString *)kAXMovedNotification, (__bridge NSString *)kAXResizedNotification, (__bridge NSString *)kAXWindowMiniaturizedNotification, (__bridge NSString *)kAXWindowDeminiaturizedNotification]) AXObserverAddNotification(observer, element, (__bridge CFStringRef)name, (void *)(uintptr_t)initial.identity);
            }
            WMWindow observation = record.observation;
            observation.frame = frame; observation.stale = false;
            NSNumber *stackOrder = stackOrders[@(record.windowID)];
            observation.onscreen = stackOrder || CACurrentMediaTime() < record.assumedVisibleDeadline;
            observation.public_window_id = stackOrder ? record.windowID : 0;
            observation.stack_order = stackOrder ? stackOrder.unsignedIntValue : UINT32_MAX;
            observation.hit_eligible = platform_input_rect_unobscured(observation.public_window_id, frame);
            observation.minimized = [windowAttribute(&reads[index], WMWindowMinimized) boolValue];
            observation.fullscreen = [windowAttribute(&reads[index], WMWindowFullScreen) boolValue];
            observation.focused = application.active && focused && CFEqual((__bridge CFTypeRef)focused, element);
            copyUTF8(observation.bundle, sizeof(observation.bundle), application.bundleIdentifier);
            observation.process_token = application.launchDate ? application.launchDate.timeIntervalSinceReferenceDate : 0;
            NSString *title = windowAttribute(&reads[index], WMWindowTitle);
            observation.title_complete = copyUTF8(observation.title, sizeof(observation.title), [title isKindOfClass:NSString.class] ? title : @"");
            record.observation = observation;
            [seen addObject:@(observation.identity)];
        }
        if (readTimedOut) {
            // The application stopped answering partway, usually while it launches or is busy. Keep its records as they
            // are: the windows not reached are unknown, not gone.
            countTimeout(process);
            if (onlyProcess) processScanRetryTime = CACurrentMediaTime() + 0.05;
            CFRelease(appElement); continue;
        }
        double now = CACurrentMediaTime();
        for (WindowRecord *record in records) {
            if (record.observation.pid != application.processIdentifier || [seen containsObject:@(record.observation.identity)]) continue;
            CFTypeRef role = NULL, minimized = NULL;
            AXError roleResult = AXUIElementCopyAttributeValue(record.element, kAXRoleAttribute, &role);
            AXError minimizedResult = AXUIElementCopyAttributeValue(record.element, kAXMinimizedAttribute, &minimized);
            BOOL invalidHandle = roleResult == kAXErrorInvalidUIElement || minimizedResult == kAXErrorInvalidUIElement;
            BOOL nonWindowRole = roleResult == kAXErrorSuccess && role && !CFEqual(role, kAXWindowRole);
            WMWindow observation = record.observation;
            observation.stale = true; observation.onscreen = false; observation.focused = false;
            if (minimizedResult == kAXErrorSuccess && minimized && CFGetTypeID(minimized) == CFBooleanGetTypeID()) observation.minimized = CFBooleanGetValue(minimized);
            record.observation = observation;
            record.animationDuration = 0; record.motion = WMMotionIdle;
            if (role) CFRelease(role);
            if (minimized) CFRelease(minimized);
            if (!nonWindowRole && invalidHandle && record.liveness == WMRecordAlive) {
                record.liveness = WMRecordInvalidPending;
                record.invalidSince = now;
                requestSettleScans(record.observation.pid);
            } else if (nonWindowRole || (invalidHandle && (record.liveness == WMRecordDestroyedNotified || now - record.invalidSince >= 0.5))) [pendingRemovals addObject:record];
        }
        CFRelease(appElement);
    }
    if (sessionUnavailable()) { freezeRecordsForUnavailableSession(); return; }
    if (pendingRemovals.count > 0) [records removeObjectsInArray:pendingRemovals];
    NSIndexSet *dead = [records indexesOfObjectsPassingTest:^BOOL(WindowRecord *record, NSUInteger index, BOOL *stop) { (void)index; (void)stop; return ![livePids containsObject:@(record.observation.pid)]; }];
    [records removeObjectsAtIndexes:dead];
    for (NSNumber *process in observers.allKeys) if (![livePids containsObject:process]) { AXObserverRef observer = [observers[process] pointerValue]; CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes); CFRelease(observer); [observers removeObjectForKey:process]; }
    for (NSNumber *process in applications.allKeys) if (![livePids containsObject:process]) {
        // A running application that the scan no longer manages gets the attribute back. A pid that no longer runs may belong to another process.
        EnhancedInterfaceState *state = enhancedInterfaces[process];
        if (state.phase == WMEnhancedInterfaceSuspended && !applications[process].terminated) resumeEnhancedInterface(process, NO);
        [enhancedInterfaces removeObjectForKey:process];
        [applications removeObjectForKey:process]; forgetTimeouts(process.intValue);
    }
    if (!onlyProcess) initialScanComplete = YES;
}

bool platform_session_attributes(uint64_t identity, HuenSessionAttributes *output) {
    for (WindowRecord *record in records) if (record.observation.identity == identity && !record.observation.stale && !record.observation.minimized && !record.observation.fullscreen) {
        return huen_session_identify(record.element, record.observation.pid, record.windowID, output);
    }
    return false;
}

bool platform_input_rect_unobscured(uint32_t window_id, WMRect frame) {
    if (!window_id) return false;
    CGRect target = CGRectMake(frame.left, frame.top, frame.width, frame.height);
    for (NSDictionary *front in inputWindowOrdering) {
        if ([front[(__bridge NSString *)kCGWindowNumber] unsignedIntValue] == window_id) return true;
        if ([front[(__bridge NSString *)kCGWindowOwnerPID] intValue] == getpid() || [front[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)front[(__bridge NSString *)kCGWindowBounds], &bounds) || CGRectIntersectsRect(target, bounds)) return false;
    }
    return false;
}

size_t platform_windows(WMWindow *output, size_t capacity) {
    size_t count = MIN(capacity, records.count);
    for (size_t index = 0; index < count; index++) {
        WindowRecord *record = records[index];
        output[index] = record.observation;
        output[index].motion = record.motion;
    }
    return count;
}

size_t platform_refresh_windows(WMWindow *output, size_t capacity) {
    if (!scansHeld() && (commandScanNeeded || CACurrentMediaTime() - lastScan > 2)) {
        dirty = NO; commandScanNeeded = NO;
        lastScan = CACurrentMediaTime();
        scanningForCommand = YES;
        scanWindows(0);
        scanningForCommand = NO;
    }
    return platform_windows(output, capacity);
}

size_t platform_displays(WMDisplay *output, size_t capacity) {
    double primaryHeight = CGDisplayBounds(CGMainDisplayID()).size.height;
    size_t count = 0;
    for (NSScreen *screen in NSScreen.screens) {
        if (count >= capacity) break;
        NSRect visible = screen.visibleFrame;
        WMDisplay display = {0}; display.identity = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        display.built_in = CGDisplayIsBuiltin(display.identity);
        display.frame = (WMRect){visible.origin.x, primaryHeight - NSMaxY(visible), visible.size.width, visible.size.height};
        NSRect full = screen.frame;
        display.full_bounds = (WMRect){full.origin.x, primaryHeight - NSMaxY(full), full.size.width, full.size.height};
        copyUTF8(display.name, sizeof(display.name), screen.localizedName);
        output[count++] = display;
    }
    return count;
}

bool platform_pointer(WMPoint *point) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return false;
    CGPoint location = CGEventGetLocation(event);
    CFRelease(event);
    *point = (WMPoint){location.x, location.y};
    return true;
}

bool platform_pointer_buttons(void) { return NSEvent.pressedMouseButtons != 0; }
bool platform_warp_pointer(WMPoint point) {
    return CGWarpMouseCursorPosition(CGPointMake(point.left, point.top)) == kCGErrorSuccess;
}

uint32_t platform_window_at(WMPoint point) {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    CGPoint location = CGPointMake(point.left, point.top);
    pid_t selfPID = getpid();
    for (NSDictionary *window in windows) {
        if ([window[(__bridge NSString *)kCGWindowOwnerPID] intValue] == selfPID || [window[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge NSString *)kCGWindowBounds], &bounds) || !CGRectContainsPoint(bounds, location)) continue;
        if ([window[(__bridge NSString *)kCGWindowLayer] intValue] != 0) return 0;
        return [window[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
    }
    return 0;
}

bool platform_frame(uint64_t identity, WMRect frame, double duration, WMFrameIntent intent) {
    for (WindowRecord *record in records) if (record.observation.identity == identity) {
        if (record.observation.stale || record.observation.minimized || record.observation.fullscreen) return false;
        WMRect priorTarget = record.target;
        if (duration > 0 && record.motion == WMMotionRejected && framesNear(priorTarget, frame, 2)) return false;
        if (duration > 0 && memcmp(&priorTarget, &frame, sizeof(frame)) == 0 && record.motion == WMMotionAnimating) return true;
        WindowMovableState state = readMovableState(record.element);
        if (!state.readable) return false;
        WMRect current = state.frame;
        BOOL near = framesNear(current, frame, intent == WMFrameIntentVerifiedPlacement ? 0 : 2);
        record.motion = WMMotionIdle; record.target = frame;
        if (!near) record.changed = YES;
        if (near || duration <= 0) {
            record.animationDuration = 0;
            BOOL applied = near || writeFrame(record, frame, YES, state);
            return applied;
        }
        record.animationStart = current; record.animationTime = CACurrentMediaTime(); record.animationDuration = duration; record.motion = WMMotionAnimating;
        return true;
    }
    return false;
}

bool platform_read_frame(uint64_t identity, WMRect *frame) {
    for (WindowRecord *record in records) if (record.observation.identity == identity) {
        if (!readFrame(record.element, frame)) return false;
        // A write does not scan again, so without this the observation keeps the frame from before the write until the next scan.
        // The manager would then take its own write for a snap back and learn a size bound from it.
        WMWindow observation = record.observation; observation.frame = *frame; record.observation = observation;
        return true;
    }
    return false;
}

bool platform_adopt_original(uint64_t identity, WMRect frame, WMRect *actual) {
    for (WindowRecord *record in records) if (record.observation.identity == identity) {
        record.original = frame;
        writeFrame(record, frame, YES, readMovableState(record.element));
        BOOL readable = readFrame(record.element, actual);
        BOOL verified = readable && framesNear(*actual, frame, 2);
        record.changed = !verified;
        if (readable) { WMWindow observation = record.observation; observation.frame = *actual; record.observation = observation; }
        return verified;
    }
    return false;
}

static BOOL loadSkyLight(void) {
    static dispatch_once_t loaded;
    dispatch_once(&loaded, ^{
        void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (!library) return;
        setFrontProcess = dlsym(library, "_SLPSSetFrontProcessWithOptions");
        postEventRecord = dlsym(library, "SLPSPostEventRecordTo");
    });
    return setFrontProcess && postEventRecord;
}

// An event record declares 0xf8 bytes, but WindowServer reads past them on macOS 14 and later, so the buffer is larger
// and zeroed.
typedef struct { _Alignas(8) uint8_t bytes[0x100]; } SkyLightEventRecord;

// The records that WindowServer sends an application when one of its windows becomes key or stops being key.
static void postWindowActivation(ProcessSerialNumber *process, CGWindowID windowID, BOOL active) {
    SkyLightEventRecord record = { .bytes = { [0x04] = 0xf8, [0x08] = 0x0d, [0x8a] = active ? 0x01 : 0x02 } };
    memcpy(record.bytes + 0x3c, &windowID, sizeof(windowID));
    postEventRecord(process, record.bytes);
}

// A press and release that make the window key. They land far outside every display, so no application takes them for a
// click on its content or chrome.
static BOOL postMakeKey(ProcessSerialNumber *process, CGWindowID windowID) {
    SkyLightEventRecord record = { .bytes = { [0x04] = 0xf8, [0x3a] = 0x10 } };
    memcpy(record.bytes + 0x3c, &windowID, sizeof(windowID));
    const double outside = 300000.0;
    for (size_t offset = 0x10; offset < 0x30; offset += sizeof(outside)) memcpy(record.bytes + offset, &outside, sizeof(outside));
    record.bytes[0x08] = 0x01;
    if (postEventRecord(process, record.bytes) != kCGErrorSuccess) return NO;
    record.bytes[0x08] = 0x02;
    return postEventRecord(process, record.bytes) == kCGErrorSuccess;
}

static BOOL focusWithoutRaise(WindowRecord *record) {
    ProcessSerialNumber process;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (GetProcessForPID(record.observation.pid, &process) != noErr) return NO;
#pragma clang diagnostic pop
    // Within the frontmost application, the window that is key now must hear that it stopped being key.
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == record.observation.pid) {
        AXUIElementRef appElement = AXUIElementCreateApplication(record.observation.pid);
        AXUIElementSetMessagingTimeout(appElement, 0.08);
        id keyWindow = attribute(appElement, kAXFocusedWindowAttribute);
        CFRelease(appElement);
        CGWindowID keyWindowID = 0;
        if (keyWindow && CFGetTypeID((__bridge CFTypeRef)keyWindow) == AXUIElementGetTypeID()) _AXUIElementGetWindow((__bridge AXUIElementRef)keyWindow, &keyWindowID);
        if (keyWindowID && keyWindowID != record.windowID) {
            postWindowActivation(&process, keyWindowID, NO);
            // Some applications ignore both records when they arrive together.
            usleep(10000);
            postWindowActivation(&process, record.windowID, YES);
        }
    }
    if (setFrontProcess(&process, record.windowID, frontWithoutWindows) != kCGErrorSuccess) return NO;
    return postMakeKey(&process, record.windowID);
}

bool platform_focus(uint64_t identity, bool raise) {
    for (WindowRecord *record in records) if (record.observation.identity == identity && !record.observation.minimized && !record.observation.fullscreen && !record.observation.stale) {
        if (!raise && loadSkyLight()) {
            dirty = YES;
            return focusWithoutRaise(record);
        }
        NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:record.observation.pid];
        BOOL activated = [application activateWithOptions:0];
        AXError raised = AXUIElementPerformAction(record.element, kAXRaiseAction);
        AXUIElementSetAttributeValue(record.element, kAXMainAttribute, kCFBooleanTrue);
        dirty = YES;
        return activated && raised == kAXErrorSuccess;
    }
    return false;
}

void platform_clear_focus(void) {
    if (!NSApp.active) [NSApp activateIgnoringOtherApps:YES];
}

uint64_t platform_focused_window(void) {
    NSRunningApplication *application = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!application) return 0;
    AXUIElementRef appElement = AXUIElementCreateApplication(application.processIdentifier);
    AXUIElementSetMessagingTimeout(appElement, 0.08);
    id focusedWindow = attribute(appElement, kAXFocusedWindowAttribute);
    CFRelease(appElement);
    if (!focusedWindow || CFGetTypeID((__bridge CFTypeRef)focusedWindow) != AXUIElementGetTypeID()) return 0;
    for (WindowRecord *record in records) if (record.observation.pid == application.processIdentifier && !record.observation.stale && CFEqual(record.element, (__bridge CFTypeRef)focusedWindow)) return record.observation.identity;
    return 0;
}

uint32_t platform_unmanaged_focus(WMRect *frame) {
    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(systemWide, 0.08);
    id application = attribute(systemWide, kAXFocusedApplicationAttribute);
    CFRelease(systemWide);
    if (!application || CFGetTypeID((__bridge CFTypeRef)application) != AXUIElementGetTypeID()) return 0;
    AXUIElementRef appElement = (__bridge AXUIElementRef)application;
    pid_t process = 0;
    if (AXUIElementGetPid(appElement, &process) != kAXErrorSuccess || process == getpid()) return 0;
    AXUIElementSetMessagingTimeout(appElement, 0.08);
    id window = attribute(appElement, kAXFocusedWindowAttribute);
    if (!window || CFGetTypeID((__bridge CFTypeRef)window) != AXUIElementGetTypeID()) return 0;
    for (WindowRecord *record in records) if (record.observation.pid == process && CFEqual(record.element, (__bridge CFTypeRef)window)) return 0;
    // An application can keep focus on a window it has hidden. Only a window on screen holds focus against the pointer.
    CGWindowID windowID = 0;
    if (_AXUIElementGetWindow((__bridge AXUIElementRef)window, &windowID) != kAXErrorSuccess || !windowID) return 0;
    NSDictionary *listed = [CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, windowID)) firstObject];
    CGRect bounds;
    if (![listed[(__bridge NSString *)kCGWindowIsOnscreen] boolValue] || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)listed[(__bridge NSString *)kCGWindowBounds], &bounds)) return 0;
    *frame = (WMRect){bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height};
    return windowID;
}

static void revealLaunchedApplication(void) {
    NSRunningApplication *application = revealApplication;
    if (!application) return;
    revealApplication = nil;
    if (application.terminated) return;
    // NSRunningApplication can refuse to activate another application from the background, so also ask through AX.
    AXUIElementRef appElement = AXUIElementCreateApplication(application.processIdentifier);
    AXUIElementSetMessagingTimeout(appElement, 0.08);
    AXUIElementSetAttributeValue(appElement, kAXHiddenAttribute, kCFBooleanFalse);
    [application unhide];
    [application activateWithOptions:0];
    AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute, kCFBooleanTrue);
    CFRelease(appElement);
    for (WindowRecord *record in records) if (record.observation.pid == application.processIdentifier) {
        AXUIElementPerformAction(record.element, kAXRaiseAction);
        AXUIElementSetAttributeValue(record.element, kAXMainAttribute, kCFBooleanTrue);
        break;
    }
    requestSettleScans(application.processIdentifier);
}
static void revealWhenPlaced(void) {
    if (!revealApplication) return;
    if (revealApplication.terminated || CACurrentMediaTime() > revealDeadline) { revealLaunchedApplication(); return; }
    for (WindowRecord *record in records) if (record.observation.pid == revealApplication.processIdentifier && record.target.width > 0) {
        // Show the application when its window is at the frame we asked for. A launching application can still override
        // or adjust that frame, so stop waiting 150 ms after the first placement.
        double now = CACurrentMediaTime();
        if (!revealPlacementTime) revealPlacementTime = now;
        WMRect actual;
        if ((readFrame(record.element, &actual) && framesNear(actual, record.target, 2)) || now - revealPlacementTime > 0.15) { revealLaunchedApplication(); return; }
    }
}

// Window rules call this once per rule when a window is discovered. Compiled expressions are kept by pattern.
int platform_regex_match(const char *pattern, const char *text, size_t length) {
    static NSMutableDictionary<NSString *, NSRegularExpression *> *compiled;
    static dispatch_once_t created;
    dispatch_once(&created, ^{ compiled = [NSMutableDictionary dictionary]; });
    NSString *source = [NSString stringWithUTF8String:pattern];
    if (!source) return -1;
    NSRegularExpression *expression;
    @synchronized (compiled) {
        expression = compiled[source] ?: [NSRegularExpression regularExpressionWithPattern:source options:0 error:NULL];
        if (expression) compiled[source] = expression;
    }
    if (!expression) return -1;
    NSString *subject = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    if (!subject) return 0;
    return [expression firstMatchInString:subject options:0 range:NSMakeRange(0, subject.length)] ? 1 : 0;
}

static WMLaunchStatus launchStatus;
uint64_t platform_launch(const char *bundle, bool new_instance, bool hidden) {
    NSString *identifier = [NSString stringWithUTF8String:bundle];
    NSURL *url = nil;
    for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier]) if (!application.terminated && application.bundleURL && [NSFileManager.defaultManager fileExistsAtPath:application.bundleURL.path]) { url = application.bundleURL; break; }
    // Hiding applies to a new process only. It must not hide an application that already shows windows.
    BOOL hide = hidden && (new_instance || !url);
    if (!url) url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:identifier];
    if (!url) return 0;
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.createsNewApplicationInstance = new_instance;
    configuration.activates = YES;
    configuration.hides = hide;
    uint64_t requestID = launchStatus.request_id + 1;
    launchStatus = (WMLaunchStatus){ .request_id = requestID, .state = 1 };
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:configuration completionHandler:^(NSRunningApplication *application, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (launchStatus.request_id != requestID) return;
            launchStatus.state = error || !application ? 3 : 2;
            copyUTF8(launchStatus.message, sizeof(launchStatus.message), error.localizedDescription ?: @"");
            if (hide && application && !error) {
                revealLaunchedApplication();
                revealApplication = application;
                revealPlacementTime = 0;
                revealDeadline = CACurrentMediaTime() + 1.0;
                requestSettleScans(application.processIdentifier);
            }
        });
    }];
    return requestID;
}
WMLaunchStatus platform_launch_status(void) { return launchStatus; }

bool platform_exec(const char *shell) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    task.arguments = @[@"-c", [NSString stringWithUTF8String:shell]];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    return [task launchAndReturnError:NULL];
}

static WindowRecord *closingRecord;
static double closingProcessToken;
double platform_monotonic(void) { return CACurrentMediaTime(); }
void platform_close_cancel(void) { closingRecord = nil; closingProcessToken = 0; }

bool platform_close(uint64_t identity, bool track, double *process_token) {
    if (platform_focused_window() != identity) return false;
    for (WindowRecord *record in records) if (record.observation.identity == identity && !record.observation.stale && !record.observation.minimized && !record.observation.fullscreen) {
        NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:record.observation.pid];
        double token = application.launchDate.timeIntervalSinceReferenceDate;
        if (track && token == 0) return false;
        id button = attribute(record.element, kAXCloseButtonAttribute);
        if (!button || CFGetTypeID((__bridge CFTypeRef)button) != AXUIElementGetTypeID()) return false;
        if (AXUIElementPerformAction((__bridge AXUIElementRef)button, kAXPressAction) != kAXErrorSuccess) return false;
        if (track) { closingRecord = record; closingProcessToken = token; *process_token = token; }
        markChanged();
        return true;
    }
    return false;
}

int platform_close_state(uint64_t identity, int pid, double process_token) {
    if (sessionUnavailable() || !closingRecord || closingRecord.observation.identity != identity || closingRecord.observation.pid != pid || closingProcessToken != process_token) return -1;
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (application.terminated || application.launchDate.timeIntervalSinceReferenceDate != process_token) return -1;
    AXUIElementRef appElement = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(appElement, 0.08);
    CFTypeRef value = NULL;
    AXError result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute, &value);
    CFRelease(appElement);
    if (result != kAXErrorSuccess || !value || CFGetTypeID(value) != CFArrayGetTypeID()) { if (value) CFRelease(value); return -1; }
    NSArray *allWindows = CFBridgingRelease(value);
    for (id window in allWindows) {
        if (CFGetTypeID((__bridge CFTypeRef)window) != AXUIElementGetTypeID()) return -1;
        if (CFEqual(closingRecord.element, (__bridge CFTypeRef)window)) return 0;
    }
    return allWindows.count == 0 ? 2 : 1;
}

bool platform_terminate_if_empty(uint64_t identity, int pid, double process_token) {
    if (platform_close_state(identity, pid, process_token) != 2) return false;
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return application.launchDate.timeIntervalSinceReferenceDate == process_token && [application terminate];
}

double platform_process_token(int pid) {
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return application && !application.terminated && application.launchDate ? application.launchDate.timeIntervalSinceReferenceDate : 0;
}

static void scanAndTick(pid_t process) {
    lastProcessScan = CACurrentMediaTime();
    if (!process) { dirty = NO; commandScanNeeded = NO; lastScan = lastProcessScan; }
    platform_settle_budget_begin();
    scanWindows(process);
    wm_tick();
    revealWhenPlaced();
}

// No public API reports a window's corner radius, so it is read from the transparency of the window's own top-left corner.
static double cornerRadiusFromImage(CGImageRef image, double side) {
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    if (width < 2 || height < 2) return -1;
    NSMutableData *alpha = [NSMutableData dataWithLength:width * height];
    CGContextRef context = CGBitmapContextCreate(alpha.mutableBytes, width, height, 8, width, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    if (!context) return -1;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    CGContextRelease(context);
    return huen_corner_radius(alpha.bytes, width, height, side);
}

static void measureCorner(WindowRecord *record, BOOL force) {
    CGWindowID windowID = record.observation.public_window_id;
    if (!windowID || !huen_scene_capture_allowed()) return;
    double now = CACurrentMediaTime();
    BOOL retryDue = record.cornerMeasurement == WMCornerUnmeasurable && now >= record.cornerRetryTime;
    // One capture costs ~120 ms wall time (~2.7 ms process CPU); a 2-second refresh catches silent shape changes at ~0.14% CPU.
    BOOL refreshDue = record.cornerMeasurement == WMCornerMeasured && now - record.cornerMeasuredTime >= 2.0;
    if (!force && record.cornerMeasurement != WMCornerUnmeasured && !retryDue && !refreshDue) return;
    record.cornerMeasurement = WMCornerMeasuring;
    NSUInteger generation = record.cornerGeneration + 1;
    record.cornerGeneration = generation;
    __weak WindowRecord *weakRecord = record;
    void (^finish)(double) = ^(double radius) {
        dispatch_async(dispatch_get_main_queue(), ^{
            WindowRecord *measured = weakRecord;
            // A newer generation means the corner changed during the capture, and a new measurement has started.
            if (!measured || measured.cornerGeneration != generation) return;
            // The 48-point capture holds a continuous corner of radius 31 at most.
            if (radius < 0 || radius > 31) {
                NSUInteger failures = measured.cornerFailureCount + 1;
                measured.cornerFailureCount = failures;
                // Transient failures (for example, a window momentarily off screen) retry with doubling backoff up to 30 seconds.
                measured.cornerRetryTime = CACurrentMediaTime() + MIN(30.0, (double)(1u << MIN(failures - 1, (NSUInteger)5)));
                measured.cornerMeasurement = WMCornerUnmeasurable;
                return;
            }
            measured.cornerFailureCount = 0; measured.cornerRetryTime = 0;
            measured.cornerMeasured = YES; measured.cornerMeasuredTime = CACurrentMediaTime();
            measured.cornerMeasurement = WMCornerMeasured; measured.cornerRadius = radius;
            if (measured == borderRecord && borderPanel.visible) borderPanel.contentView.layer.cornerRadius = radius + borderPanel.contentView.layer.borderWidth;
        });
    };
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *error) {
        SCWindow *window = nil;
        if (!error) for (SCWindow *candidate in content.windows) if (candidate.windowID == windowID) window = candidate;
        if (!window) { finish(-1); return; }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        double side = 48;
        SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
        configuration.sourceRect = CGRectMake(0, 0, side, side);
        configuration.width = configuration.height = (size_t)(side * filter.pointPixelScale);
        configuration.pixelFormat = kCVPixelFormatType_32BGRA;
        configuration.ignoreShadowsSingleWindow = YES;
        configuration.showsCursor = NO;
        [SCScreenshotManager captureImageWithFilter:filter configuration:configuration completionHandler:^(CGImageRef image, NSError *captureError) {
            finish(image && !captureError ? cornerRadiusFromImage(image, side) : -1);
        }];
    }];
}

// macOS 26 centers the close button on the window corner's arc, so its offset from the top-left is the corner radius:
// 16 for a title bar, 20 for a compact toolbar, 26 for a unified toolbar. Earlier releases use one fixed radius.
// Applications that move their close button break that estimate, so it only stands in until the corner is measured.
// A toolbar that appears or goes away moves the close button with the corner, so a changed estimate starts a new measurement.
static void applyBorderCorner(WindowRecord *record, WMRect frame, BOOL forceMeasure, BOOL frameFresh) {
    double radius = 10;
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
        if (frameFresh) {
            readTimedOut = NO;
            id button = attribute(record.element, kAXCloseButtonAttribute);
            BOOL hasButton = button && CFGetTypeID((__bridge CFTypeRef)button) == AXUIElementGetTypeID();
            // A child element inherits the default AX timeout, which would stall the main thread if the app stops answering.
            if (hasButton) AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)button, 0.08);
            WMRect bounds;
            BOOL hasBounds = hasButton && readFrame((__bridge AXUIElementRef)button, &bounds);
            if (!readTimedOut) {
                double estimate = !hasBounds ? 16
                    : MIN(MAX(MIN(bounds.top + bounds.height / 2 - frame.top, bounds.left + bounds.width / 2 - frame.left), 10), 26);
                if (estimate != record.estimatedCornerRadius) {
                    BOOL hadEstimate = record.estimatedCornerRadius > 0;
                    record.estimatedCornerRadius = estimate;
                    if (hadEstimate) {
                        record.cornerMeasured = NO;
                        record.cornerMeasurement = WMCornerUnmeasured;
                        record.cornerGeneration = record.cornerGeneration + 1;
                        record.cornerFailureCount = 0;
                        record.cornerRetryTime = 0;
                    }
                }
            }
        }
        measureCorner(record, forceMeasure);
        radius = record.cornerMeasured ? record.cornerRadius : (record.estimatedCornerRadius > 0 ? record.estimatedCornerRadius : 16);
    }
    // The layer draws its border inside its bounds, so the outer radius grows by the width to keep the inner edge on the window's arc.
    borderPanel.contentView.layer.cornerRadius = radius + borderPanel.contentView.layer.borderWidth;
}

void platform_border(uint64_t identity, double width, uint32_t color) {
    if (pointerMoving || dragActive) return;
    WindowRecord *focused = nil;
    for (WindowRecord *record in records) if (record.observation.identity == identity && !record.observation.minimized && !record.observation.fullscreen && !record.observation.stale) focused = record;
    if (!focused || width <= 0) { [borderPanel orderOut:nil]; borderRecord = nil; return; }
    if (!borderPanel) {
        borderPanel = [[NSPanel alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
        borderPanel.opaque = NO; borderPanel.backgroundColor = NSColor.clearColor; borderPanel.ignoresMouseEvents = YES; borderPanel.level = NSFloatingWindowLevel;
        // The default behavior fades a panel out over about 250 ms, which leaves the border behind a window that moved away.
        borderPanel.animationBehavior = NSWindowAnimationBehaviorNone;
        borderPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorFullScreenAuxiliary;
        borderPanel.contentView.wantsLayer = YES;
        // macOS 26 draws window corners as continuous curves.
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) borderPanel.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    }
    BOOL targetChanged = focused != borderRecord || !borderPanel.visible;
    NSNumber *process = @(focused.observation.pid);
    BOOL processInBackoff = timeoutRetryTimes[process] && CACurrentMediaTime() < timeoutRetryTimes[process].doubleValue;
    WMRect frame = focused.observation.frame;
    BOOL frameFresh = !processInBackoff && readFrame(focused.element, &frame);
    [borderPanel setFrame:NSInsetRect(NSMakeRect(frame.left, CGDisplayBounds(CGMainDisplayID()).size.height - frame.top - frame.height, frame.width, frame.height), -width, -width) display:YES];
    borderPanel.contentView.layer.borderWidth = width;
    applyBorderCorner(focused, frame, targetChanged, frameFresh);
    borderRecord = focused;
    borderPanel.contentView.layer.borderColor = [NSColor colorWithRed:((color >> 16) & 255) / 255.0 green:((color >> 8) & 255) / 255.0 blue:(color & 255) / 255.0 alpha:0.95].CGColor;
    [borderPanel orderFrontRegardless];
}

@interface StatusItemOwner : NSObject
@property(nonatomic, strong) NSStatusItem *item;
@end

@implementation StatusItemOwner
- (void)dispatchCommand:(NSMenuItem *)sender {
    if (stopping || !self.item.menu || sender.target != self || !sender.enabled || sender.menu != self.item.menu ||
        [self.item.menu indexOfItem:sender] < 0) return;
    NSString *command = [sender.representedObject copy];
    platform_settle_budget_begin();
    const char *reply = wm_command(command.UTF8String);
    NSData *data = [NSData dataWithBytes:reply length:strlen(reply)];
    id response = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![response isKindOfClass:NSDictionary.class]) {
        platform_error("Status menu command returned invalid JSON");
    } else if (response[@"error"]) {
        NSString *message = response[@"err_message"];
        platform_error([message isKindOfClass:NSString.class] ? message.UTF8String : "Status menu command failed");
    }
}
@end

static StatusItemOwner *statusOwner;

// A template image, so the menu bar tints the box for light and dark mode; the text is cut out of it.
static NSImage *statusBadge(NSString *label) {
    NSDictionary *attributes = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightBold], NSForegroundColorAttributeName: NSColor.blackColor };
    NSSize textSize = [label sizeWithAttributes:attributes];
    CGFloat height = 16, width = MAX(height, ceil(textSize.width) + 8);
    NSImage *image = [NSImage imageWithSize:NSMakeSize(width, height) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        [NSColor.blackColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:bounds xRadius:4 yRadius:4] fill];
        CGContextSetBlendMode(NSGraphicsContext.currentContext.CGContext, kCGBlendModeDestinationOut);
        [label drawAtPoint:NSMakePoint((width - textSize.width) / 2, (height - textSize.height) / 2) withAttributes:attributes];
        return YES;
    }];
    image.template = YES;
    image.accessibilityDescription = label;
    return image;
}

void platform_status_present(const WMStatusPresentation *presentation) {
    BOOL removing = !presentation || stopping;
    if (!removing && presentation->row_count > 12) { platform_error("Status menu exceeds row limit"); return; }
    if (!statusOwner) {
        if (removing) return;
        statusOwner = [StatusItemOwner new];
        statusOwner.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    }
    [statusOwner.item.menu cancelTracking];
    for (NSMenuItem *entry in statusOwner.item.menu.itemArray) entry.target = nil;
    if (removing) {
        statusOwner.item.menu = nil;
        [NSStatusBar.systemStatusBar removeStatusItem:statusOwner.item];
        statusOwner = nil;
        return;
    }
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    for (size_t index = 0; index < presentation->row_count; index++) {
        const WMStatusRow *row = &presentation->rows[index];
        NSMenuItem *entry = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8String:row->title] action:@selector(dispatchCommand:) keyEquivalent:@""];
        entry.target = statusOwner;
        entry.representedObject = [NSString stringWithUTF8String:row->command];
        entry.enabled = row->enabled;
        entry.state = row->checked ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:entry];
    }
    NSString *badge = [NSString stringWithUTF8String:presentation->badge];
    statusOwner.item.button.image = badge.length ? statusBadge(badge) : nil;
    statusOwner.item.button.imagePosition = NSImageLeading;
    statusOwner.item.button.title = [NSString stringWithUTF8String:presentation->title];
    statusOwner.item.button.toolTip = [NSString stringWithUTF8String:presentation->tooltip];
    statusOwner.item.menu = menu;
}

static OSStatus hotkeyCallback(EventHandlerCallRef next, EventRef event, void *context) {
    (void)next; (void)context;
    EventHotKeyID identity;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(identity), NULL, &identity) == noErr && identity.id < 256 && hotkeyRefs[identity.id]) { platform_settle_budget_begin(); wm_hotkey_delivered(identity.id, currentBindings[identity.id].command); }
    return noErr;
}
void platform_hotkey_pressed(uint32_t key, uint32_t modifiers) {
    for (uint32_t slot = 0; slot < 256; slot++) if (currentBindings[slot].command[0] && currentBindings[slot].key == key && currentBindings[slot].modifiers == modifiers) { wm_hotkey_pressed(slot, currentBindings[slot].command); return; }
}
bool platform_rebind(void) {
    bool complete = true;
    // A slot that failed to register keeps its binding, so the key press still runs it and the next call registers it again.
    for (size_t slot = 0; slot < 256; slot++) if (currentBindings[slot].command[0]) {
        if (hotkeyRefs[slot]) UnregisterEventHotKey(hotkeyRefs[slot]);
        EventHotKeyID identity = {'HUEN', (UInt32)slot};
        if (RegisterEventHotKey(currentBindings[slot].key, currentBindings[slot].modifiers, identity, GetApplicationEventTarget(), 0, &hotkeyRefs[slot]) != noErr) { hotkeyRefs[slot] = NULL; complete = false; }
    }
    return complete;
}

bool platform_bindings(const WMBinding *bindings, size_t count) {
    if (count > 128) return false;
    EventHotKeyRef staged[256] = {0}; WMBinding stagedBindings[256] = {0}; BOOL newlyRegistered[256] = {0};
    for (size_t index = 0; index < count; index++) {
        size_t slot = 256;
        for (size_t oldIndex = 0; oldIndex < 256; oldIndex++) if (hotkeyRefs[oldIndex] && currentBindings[oldIndex].key == bindings[index].key && currentBindings[oldIndex].modifiers == bindings[index].modifiers) { slot = oldIndex; break; }
        if (slot < 256) { staged[slot] = hotkeyRefs[slot]; stagedBindings[slot] = bindings[index]; continue; }
        for (size_t candidate = 0; candidate < 256; candidate++) if (!hotkeyRefs[candidate] && !staged[candidate]) { slot = candidate; break; }
        EventHotKeyID identity = {'HUEN', (UInt32)slot};
        if (slot == 256 || RegisterEventHotKey(bindings[index].key, bindings[index].modifiers, identity, GetApplicationEventTarget(), 0, &staged[slot]) != noErr) {
            for (size_t rollback = 0; rollback < 256; rollback++) if (newlyRegistered[rollback]) UnregisterEventHotKey(staged[rollback]);
            fprintf(stderr, "hotkey collision at binding %zu; previous bindings retained\n", index + 1); return false;
        }
        newlyRegistered[slot] = YES; stagedBindings[slot] = bindings[index];
    }
    for (size_t oldIndex = 0; oldIndex < 256; oldIndex++) if (hotkeyRefs[oldIndex] && !staged[oldIndex]) UnregisterEventHotKey(hotkeyRefs[oldIndex]);
    memcpy(hotkeyRefs, staged, sizeof(staged)); memcpy(currentBindings, stagedBindings, sizeof(stagedBindings));
    return true;
}

size_t platform_restore(void) {
    size_t outstanding = 0;
    for (WindowRecord *record in records) {
        record.animationDuration = 0; record.motion = WMMotionIdle;
        if (!record.changed) continue;
        // Shutdown does not retry, so restore asks every window even when another window of its application timed out.
        [stalledProcesses removeAllObjects];
        WindowMovableState state = readMovableState(record.element);
        WMRect actual;
        if (state.movable) {
            writeFrame(record, record.original, YES, state);
            if (readFrame(record.element, &actual) && framesNear(actual, record.original, 2)) { record.changed = NO; continue; }
        }
        outstanding++;
        fprintf(stderr, "restore incomplete for window %llu\n", (unsigned long long)record.observation.identity);
    }
    return outstanding;
}
void platform_quit(void) { stopping = YES; platform_status_present(NULL); }
const char *platform_config_path(void) { return configPath.fileSystemRepresentation; }
const char *platform_filter(void) { return bundleFilter.UTF8String ?: ""; }
void platform_config_changed(void) { markChanged(); }
void platform_drag_active(bool active) {
    if (active == dragActive) return;
    dragActive = active;
    if (active) { [borderPanel orderOut:nil]; return; }
    // The next timer tick scans and redraws the border at the final frame.
    markChanged();
    lastScan = 0;
}
static void signalHandler(int signalNumber) { (void)signalNumber; interrupted = 1; }
static int lockDescriptor = -1;
// Nonzero while macOS waits for the answer to a quit request: logout, restart, shutdown, or a Quit Apple event.
static double terminateDeadline = 0;
// Both exits release the service here. After a quit request AppKit exits inside the reply, so nothing after
// `[NSApp run]` runs.
static void releaseService(NSTimer *timer) {
    serviceActive = NO; [timer invalidate];
    // The process exits next, so no frame write follows.
    resumeEnhancedInterfaces(INFINITY);
    huen_observe_stop();
    close(serverSocket); unlink(socketPath.fileSystemRepresentation); close(lockDescriptor);
}
// Without a delegate AppKit exits at once and leaves windows parked at a display corner. A quit request starts the
// same stop path as a signal. The timer answers it, at most 5 seconds later so a logout never waits long on the manager.
// Cancelling would stop the logout. AppKit waits in NSModalPanelRunLoopMode, which is one of the common modes.
@interface TerminationDelegate : NSObject <NSApplicationDelegate>
@end
@implementation TerminationDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (terminateDeadline == 0) { terminateDeadline = CACurrentMediaTime() + 5; platform_quit(); }
    return NSTerminateLater;
}
@end
// NSApplication holds its delegate weakly.
static TerminationDelegate *terminationDelegate;
int platform_main(int argc, char **argv) {
    @autoreleasepool {
        configPath = [NSHomeDirectory() stringByAppendingPathComponent:@".config/huen-wm/config.lua"];
        if (![NSFileManager.defaultManager fileExistsAtPath:configPath]) {
            NSString *bundled = [NSBundle.mainBundle pathForResource:@"config" ofType:@"lua"];
            if (bundled) configPath = bundled;
        }
        socketPath = [NSString stringWithFormat:@"/tmp/huen-wm-%u.sock", getuid()];
        NSMutableArray<NSString *> *arguments = [NSMutableArray array];
        for (int index = 1; index < argc; index++) {
            NSString *first = arguments.firstObject;
            if (first && ![@[@"start", @"doctor", @"validate", @"help", @"--help"] containsObject:first]) {
                [arguments addObject:[NSString stringWithUTF8String:argv[index]]];
                continue;
            }
            if (!strcmp(argv[index], "--config") || !strcmp(argv[index], "--app")) {
                if (index + 1 >= argc) { fprintf(stderr, "missing value for %s\n", argv[index]); return 1; }
                BOOL isConfig = !strcmp(argv[index], "--config"); NSString *value = [NSString stringWithUTF8String:argv[++index]];
                if (!value.length) { fputs("option value cannot be empty\n", stderr); return 1; }
                if (isConfig) configPath = value.stringByExpandingTildeInPath; else bundleFilter = value;
            } else if (!strncmp(argv[index], "--", 2) && strcmp(argv[index], "--help")) { fprintf(stderr, "unknown option: %s\n", argv[index]); return 1; }
            else [arguments addObject:[NSString stringWithUTF8String:argv[index]]];
        }
        // Raycast, Finder, and Spotlight launch the app through Launch Services with no arguments.
        if (argc == 1 && NSRunningApplication.currentApplication.bundleIdentifier) [arguments addObject:@"start"];
        NSString *verb = arguments.firstObject ?: @"--help";
        if (([verb isEqualToString:@"start"] || [verb isEqualToString:@"doctor"] || [verb isEqualToString:@"validate"]) && arguments.count != 1) { fputs("unexpected positional argument\n", stderr); return 1; }
        if ([verb isEqualToString:@"--help"] || [verb isEqualToString:@"help"]) { puts("huen-wm start [--config PATH] [--app BUNDLE_ID]\nhuen-wm doctor | validate [--config PATH]\nhuen-wm status | windows | monitors | workspaces\nhuen-wm focus [--wrap] left|right|up|down | focus last | focus urgent\nhuen-wm focus-monitor|send-to-monitor|move-to-monitor MONITOR\nhuen-wm move-workspace-to-monitor|swap-monitor-workspaces MONITOR\nMONITOR: left | right | up | down | next | previous | built-in | external | name:NAME\nhuen-wm cycle next|previous [tiled|floating]\nhuen-wm swap left|right|up|down|next|previous\nhuen-wm move left|right|up|down | resize DELTA\nhuen-wm resize width|height DELTA\nhuen-wm center | move-by DX DY | resize-by DX DY\nhuen-wm split horizontal|vertical|toggle | fullscreen\nhuen-wm toggle-floating | layout dwindle|master\nhuen-wm workspace|send-to-workspace|move-to-workspace SELECTOR\nhuen-wm move-app BUNDLE SELECTOR\nSELECTOR: INDEX | name:NAME | previous | +N | -N | occupied+N | occupied-N | empty | next-empty\nhuen-wm mode NAME | launch [--new-instance] BUNDLE\nhuen-wm exec-and-forget SHELLTEXT\nhuen-wm close [--quit-if-last-window]\nhuen-wm reload | restore | recover | stop | quit\nhuen-wm wrong [NOTE...]\nWorkspace parking is reversible during a live session. After a crash, the next start returns parked windows of still-running applications to their prior frames."); return 0; }
        if ([verb isEqualToString:@"doctor"]) {
            NSString *directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/HuenWM"];
            NSMutableDictionary<NSString *, NSNumber *> *events = [NSMutableDictionary dictionary];
            id lastMark = NSNull.null;
            // The rotated file is older, so it is read first.
            for (NSString *name in @[@"journal.1.jsonl", @"journal.jsonl"]) {
                NSData *contents = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:name] options:NSDataReadingMappedIfSafe error:NULL];
                const char *bytes = contents.bytes; NSUInteger start = 0;
                while (start < contents.length) {
                    const char *newline = memchr(bytes + start, '\n', contents.length - start);
                    NSUInteger end = newline ? (NSUInteger)(newline - bytes) : contents.length;
                    NSDictionary *record = [NSJSONSerialization JSONObjectWithData:[contents subdataWithRange:NSMakeRange(start, end - start)] options:0 error:NULL];
                    start = end + 1;
                    if (![record isKindOfClass:NSDictionary.class] || ![record[@"event"] isKindOfClass:NSString.class]) continue;
                    events[record[@"event"]] = @(events[record[@"event"]].unsignedIntegerValue + 1);
                    if ([record[@"event"] isEqualToString:@"mark"]) lastMark = record;
                }
            }
            NSDictionary *report = @{ @"accessibility": AXIsProcessTrusted() ? @YES : @NO, @"screen_capture": @(huen_scene_capture_allowed()), @"screen_capture_required_for_tiling": @NO, @"zig": @HUEN_ZIG_VERSION, @"socket": socketPath, @"config": configPath, @"bundle_id": NSBundle.mainBundle.bundleIdentifier ?: @"unbundled", @"workspace_backend": @"reversible-corner-parking", @"recovery": @"parking-journal", @"permission_prompted": @NO, @"input_monitoring": @(CGPreflightListenEventAccess()), @"journal": @{ @"path": [directory stringByAppendingPathComponent:@"journal.jsonl"], @"events": events, @"last_mark": lastMark } };
            NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil]; fwrite(data.bytes, 1, data.length, stdout); puts(""); return 0;
        }
        if ([verb isEqualToString:@"validate"]) { BOOL valid = wm_initialize(configPath.fileSystemRepresentation); if (valid) puts("{\"ok\":true}"); return valid ? 0 : 1; }
        if (![verb isEqualToString:@"start"]) {
            NSString *operands = [arguments componentsJoinedByString:@" "];
            if ([operands rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\r\n"]].location != NSNotFound) { fputs("command must be one line\n", stderr); return 1; }
            NSString *command = [operands stringByAppendingString:@"\n"];
            if ([command lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 511) { fputs("command too long\n", stderr); return 1; }
            struct stat metadata;
            int descriptor = lstat(socketPath.fileSystemRepresentation, &metadata) == 0 && metadata.st_uid == getuid() && S_ISSOCK(metadata.st_mode) ? socket(AF_UNIX, SOCK_STREAM, 0) : -1;
            if (descriptor >= 0) {
                struct sockaddr_un address = {0}; address.sun_family = AF_UNIX;
                strlcpy(address.sun_path, socketPath.fileSystemRepresentation, sizeof(address.sun_path));
                struct timeval timeout = {2, 0}; setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)); setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
                if (connect(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0) { close(descriptor); descriptor = -1; }
            }
            if (descriptor < 0) { fprintf(stderr, "huen-wm is not running for this user\n"); return 1; }
            int noSignal = 1;
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
            const char *commandBytes = command.UTF8String;
            size_t commandRemaining = strlen(commandBytes);
            while (commandRemaining) {
                ssize_t amount = write(descriptor, commandBytes, commandRemaining);
                if (amount < 0 && errno == EINTR) continue;
                if (amount <= 0) { perror("command write"); close(descriptor); return 1; }
                commandBytes += amount;
                commandRemaining -= (size_t)amount;
            }
            NSMutableData *reply = [NSMutableData data]; char buffer[8192]; ssize_t received;
            for (;;) {
                received = read(descriptor, buffer, sizeof(buffer));
                if (received < 0 && errno == EINTR) continue;
                if (received < 0) { perror("reply read"); close(descriptor); return 1; }
                if (!received) break;
                if (reply.length + (NSUInteger)received > 4 * 1024 * 1024) { fputs("runtime reply too large\n", stderr); close(descriptor); return 1; }
                [reply appendBytes:buffer length:(NSUInteger)received];
            }
            close(descriptor); if (!reply.length) { fputs("runtime did not respond\n", stderr); return 1; }
            id parsed = [NSJSONSerialization JSONObjectWithData:reply options:0 error:NULL];
            if (![parsed isKindOfClass:NSDictionary.class] && ![parsed isKindOfClass:NSArray.class]) { fputs("runtime returned invalid JSON\n", stderr); return 1; }
            if (fwrite(reply.bytes, 1, reply.length, stdout) != reply.length || fflush(stdout) != 0) { perror("reply output"); return 1; }
            return [parsed isKindOfClass:NSDictionary.class] && parsed[@"error"] ? 1 : 0;
        }
        // A direct exec inherits its parent app's TCC responsible identity, so macOS checks the parent's permissions
        // and files the menu-bar item under the parent. Relaunch the bundle through Launch Services so Huen WM owns itself.
        if (!NSRunningApplication.currentApplication.bundleIdentifier) {
            NSBundle *bundle = NSBundle.mainBundle;
            if (!bundle.bundleIdentifier || ![bundle.bundleURL.pathExtension isEqualToString:@"app"]) {
                fputs("huen-wm start must run from the signed Huen WM.app bundle (install with mise run install, then open the app)\n", stderr);
                return 1;
            }
            NSString *lockPath = [socketPath stringByAppendingString:@".lock"];
            int lockDescriptor = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
            if (lockDescriptor < 0 || flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0) {
                if (lockDescriptor >= 0) close(lockDescriptor);
                fputs("huen-wm already running or lock unavailable\n", stderr);
                return 1;
            }
            close(lockDescriptor);
            NSString *resolvedConfig = [NSURL fileURLWithPath:configPath].standardizedURL.path;
            if (!wm_initialize(resolvedConfig.fileSystemRepresentation)) return 1;
            NSMutableArray<NSString *> *launchArgs = [NSMutableArray arrayWithObjects:@"/usr/bin/open", @"-n", @"-g", @"-a", bundle.bundlePath, @"--args", @"start", @"--config", resolvedConfig, nil];
            if (bundleFilter.length) { [launchArgs addObject:@"--app"]; [launchArgs addObject:bundleFilter]; }
            char *launchVector[13];
            for (NSUInteger index = 0; index < launchArgs.count; index++) launchVector[index] = (char *)launchArgs[index].fileSystemRepresentation;
            launchVector[launchArgs.count] = NULL;
            execv("/usr/bin/open", launchVector);
            perror("open");
            return 1;
        }
        NSString *lockPath = [socketPath stringByAppendingString:@".lock"];
        lockDescriptor = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
        if (lockDescriptor < 0 || flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0) { if (lockDescriptor >= 0) close(lockDescriptor); fputs("huen-wm already running or lock unavailable\n", stderr); return 1; }
        if (!AXIsProcessTrusted()) { fputs("Accessibility permission required. Grant it to the signed Huen WM app in System Settings, then start explicitly. No permission was requested.\n", stderr); close(lockDescriptor); return 1; }
        [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        records = [NSMutableArray array]; observers = [NSMutableDictionary dictionary]; applications = [NSMutableDictionary dictionary]; timeoutCounts = [NSMutableDictionary dictionary]; timeoutRetryTimes = [NSMutableDictionary dictionary]; enhancedInterfaces = [NSMutableDictionary dictionary]; stalledProcesses = [NSMutableSet set];
        if (!wm_initialize(configPath.fileSystemRepresentation)) { close(lockDescriptor); return 1; }
        EventTypeSpec hotkeyEvent = {kEventClassKeyboard, kEventHotKeyPressed}; InstallApplicationEventHandler(hotkeyCallback, 1, &hotkeyEvent, NULL, NULL);
        if (!wm_activate_config()) { close(lockDescriptor); return 1; }
        huen_observe_start();
        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0);
        if (serverSocket < 0) { platform_status_present(NULL); perror("IPC socket"); close(lockDescriptor); return 1; }
        struct sockaddr_un address = {0}; address.sun_family = AF_UNIX; strlcpy(address.sun_path, socketPath.fileSystemRepresentation, sizeof(address.sun_path));
        unlink(socketPath.fileSystemRepresentation);
        mode_t oldMask = umask(0077); int bindResult = bind(serverSocket, (struct sockaddr *)&address, sizeof(address)); umask(oldMask);
        if (bindResult || listen(serverSocket, 8)) { platform_status_present(NULL); perror("IPC socket"); close(lockDescriptor); return 1; }
        fcntl(serverSocket, F_SETFL, O_NONBLOCK);
        signal(SIGINT, signalHandler); signal(SIGTERM, signalHandler); signal(SIGPIPE, SIG_IGN);
        __block double lastConfigCheck = 0, lastCornerCheck = 0; __block struct timespec lastModified = {0};
        // AX observers exist only for applications seen by an earlier scan, so launches need their own signal.
        NSNotificationCenter *workspaceCenter = NSWorkspace.sharedWorkspace.notificationCenter;
        for (NSNotificationName name in @[NSWorkspaceDidLaunchApplicationNotification, NSWorkspaceDidUnhideApplicationNotification]) {
            [workspaceCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
                NSRunningApplication *subject = notification.userInfo[NSWorkspaceApplicationKey];
                requestSettleScans(subject ? subject.processIdentifier : 0);
            }];
        }
        [workspaceCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            NSRunningApplication *activated = notification.userInfo[NSWorkspaceApplicationKey];
            if (activated) forgetTimeouts(activated.processIdentifier);
            dirty = YES;
        }];
        // Neither event reaches an AX observer: a terminated application's windows go away, and a native Space change
        // changes which windows WindowServer lists.
        [workspaceCenter addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) { (void)notification; markChanged(); }];
        [workspaceCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            (void)notification;
            double now = CACurrentMediaTime();
            spaceChangeDeadline = now + 0.7;
            // Settle scans that the hold would cut short keep running for 0.3 seconds after it.
            if (now < settleScanDeadline) settleScanDeadline = MAX(settleScanDeadline, spaceChangeDeadline + 0.3);
            markChanged();
        }];
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsUnlocked" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) { (void)notification; requestSettleScans(0); }];
        [workspaceCenter addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) { (void)notification; requestSettleScans(0); }];
        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *timerValue) {
            (void)timerValue;
            platform_settle_budget_begin();
            wm_hotkey_poll();
            wm_config_poll();
            if (interrupted) platform_quit();
            wm_input_poll();
            double now = CACurrentMediaTime();
            revealWhenPlaced();
            // While the pointer moves or resizes a window, a scan stalls that window for its duration and the border trails it.
            // Scans and the border wait for the release. WindowServer reports the move within one tick.
            // A press with a modifier is left alone, because huen's own mouse controls use one.
            BOOL pressed = NSEvent.pressedMouseButtons & 1;
            if (!pressed) {
                pressedWindow = 0;
                if (pointerMoving) { pointerMoving = NO; if (!scansHeld()) scanAndTick(0); }
            } else if (!pointerPressed && !(NSEvent.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand))) {
                WMPoint pointer;
                if (platform_pointer(&pointer)) for (NSDictionary *window in (NSArray *)CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID))) {
                    if ([window[(__bridge NSString *)kCGWindowLayer] intValue] != 0 || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge NSString *)kCGWindowBounds], &pressedBounds) || !CGRectContainsPoint(pressedBounds, CGPointMake(pointer.left, pointer.top))) continue;
                    pressedWindow = [window[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
                    break;
                }
            } else if (pressedWindow && !pointerMoving) {
                NSArray *listing = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, pressedWindow));
                CGRect bounds;
                if (listing.count && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)listing[0][(__bridge NSString *)kCGWindowBounds], &bounds) && !CGRectEqualToRect(bounds, pressedBounds)) { pointerMoving = YES; [borderPanel orderOut:nil]; }
            }
            pointerPressed = pressed;
            BOOL settling = now < settleScanDeadline;
            // Slightly under three 60 Hz ticks, so settle scans of every application run every 50 ms instead of every fourth tick.
            if (pointerMoving || dragActive || scansHeld()) {
            } else if ((dirty && now - lastScan > 0.15) || (settling && !settleProcess && now - lastScan > 0.045) || now - lastScan > 2) scanAndTick(0);
            else if (settling && settleProcess && now - lastProcessScan > 0.012 && now > processScanRetryTime) scanAndTick(settleProcess);
            // A window's corner can change without a notification or a frame change, as when its toolbar is hidden.
            WindowRecord *bordered = borderRecord;
            if (bordered && borderPanel.visible && !pointerMoving && !dragActive && now - lastCornerCheck > 0.25) {
                lastCornerCheck = now;
                NSNumber *process = @(bordered.observation.pid);
                BOOL processInBackoff = timeoutRetryTimes[process] && now < timeoutRetryTimes[process].doubleValue;
                BOOL pollInBackoff = now < bordered.borderPollRetryTime;
                if (!processInBackoff && !pollInBackoff) {
                    readTimedOut = NO;
                    WMRect frame;
                    BOOL frameFresh = readFrame(bordered.element, &frame);
                    if (frameFresh) applyBorderCorner(bordered, frame, NO, YES);
                    else if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) measureCorner(bordered, NO);
                    if (readTimedOut) {
                        // Keep poll timeouts off the shared process backoff so periodic scans still run and mark stale windows.
                        NSUInteger timeouts = bordered.borderPollTimeoutCount + 1;
                        bordered.borderPollTimeoutCount = timeouts;
                        bordered.borderPollRetryTime = CACurrentMediaTime() + MIN(30.0, 0.5 * (double)(1u << MIN(timeouts - 1, (NSUInteger)6)));
                    } else if (frameFresh) {
                        bordered.borderPollTimeoutCount = 0;
                        bordered.borderPollRetryTime = 0;
                    }
                } else if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
                    measureCorner(bordered, NO);
                }
            }
            if (now - lastConfigCheck > 0.25) {
                struct stat metadata;
                if (stat(configPath.fileSystemRepresentation, &metadata) == 0 && (metadata.st_mtimespec.tv_sec != lastModified.tv_sec || metadata.st_mtimespec.tv_nsec != lastModified.tv_nsec)) {
                    BOOL deferred = NO;
                    if (lastModified.tv_sec) {
                        const char *result = wm_command("reload");
                        deferred = strstr(result, "WorkspaceTransitionPending") != NULL || strstr(result, "ConfigLoadPending") != NULL;
                        if (!deferred && strstr(result, "\"error\"")) fprintf(stderr, "automatic reload rejected: %s", result);
                    }
                    if (!deferred) lastModified = metadata.st_mtimespec;
                }
                lastConfigCheck = now;
            }
            now = CACurrentMediaTime();
            for (WindowRecord *record in records) if (record.motion == WMMotionAnimating) {
                if (record.observation.stale || !record.observation.onscreen || record.observation.minimized || record.observation.fullscreen) { record.animationDuration = 0; record.motion = WMMotionIdle; continue; }
                double progress = MIN(1, (now - record.animationTime) / record.animationDuration); double eased = 1 - pow(1 - progress, 3);
                WMRect start = record.animationStart, target = record.target;
                BOOL applied = writeFrame(record, (WMRect){start.left + (target.left - start.left) * eased, start.top + (target.top - start.top) * eased, start.width + (target.width - start.width) * eased, start.height + (target.height - start.height) * eased}, progress >= 1, readMovableState(record.element));
                if (!applied || progress >= 1) {
                    WMRect actual;
                    record.motion = !applied || !readFrame(record.element, &actual) || !framesNear(actual, target, 2) ? WMMotionRejected : WMMotionIdle;
                    record.animationDuration = 0;
                    markChanged();
                }
            }
            resumeEnhancedInterfaces(CACurrentMediaTime());
            int client = accept(serverSocket, NULL, NULL);
            if (client >= 0) {
                double deadline = CACurrentMediaTime() + 0.1;
                int clientFlags = fcntl(client, F_GETFL);
                // macOS inherits O_NONBLOCK from the listening socket.
                if (clientFlags >= 0 && fcntl(client, F_SETFL, clientFlags & ~O_NONBLOCK) == 0) {
                    char command[512]; size_t used = 0; BOOL complete = NO;
                    while (used < sizeof(command) - 1) {
                        double remainingTime = deadline - CACurrentMediaTime();
                        if (remainingTime <= 0) break;
                        struct timeval timeout = {0, MAX(1, (int)(remainingTime * 1000000))};
                        if (setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0) break;
                        ssize_t amount = read(client, command + used, sizeof(command) - 1 - used);
                        if (amount < 0 && errno == EINTR) continue;
                        if (amount <= 0) break;
                        used += amount;
                        if (memchr(command, '\n', used)) { complete = YES; break; }
                    }
                    command[used] = 0; char *newline = strchr(command, '\n'); if (newline) *newline = 0;
                    double commandStarted = CACurrentMediaTime();
                    platform_settle_budget_begin();
                    const char *reply = complete ? wm_command(command) : "{\"error\":\"incomplete or oversized command\"}\n";
                    deadline += CACurrentMediaTime() - commandStarted;
                    size_t remaining = strlen(reply);
                    while (remaining) {
                        double remainingTime = deadline - CACurrentMediaTime();
                        if (remainingTime <= 0) break;
                        struct timeval timeout = {0, MAX(1, (int)(remainingTime * 1000000))};
                        if (setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) != 0) break;
                        ssize_t amount = write(client, reply, remaining);
                        if (amount < 0 && errno == EINTR) continue;
                        if (amount <= 0) break;
                        reply += amount; remaining -= amount;
                    }
                }
                close(client);
            }
            BOOL stopped = stopping && wm_shutdown();
            if (terminateDeadline != 0 && (stopped || CACurrentMediaTime() >= terminateDeadline)) {
                if (!stopped) platform_error("Quit deadline passed before shutdown finished; the parking journal recovers parked windows at the next start");
                releaseService(timerValue);
                [NSApp replyToApplicationShouldTerminate:YES];
            } else if (stopped) { [NSApp stop:nil]; NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0]; [NSApp postEvent:wake atStart:NO]; }
        }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
        terminationDelegate = [TerminationDelegate new]; NSApp.delegate = terminationDelegate;
        serviceActive = YES; [NSApp run]; releaseService(timer); return 0;
    }
}
