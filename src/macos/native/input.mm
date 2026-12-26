// Keys, mouse buttons and synthetic input.
#import "common.h"
#import <Carbon/Carbon.h>

// What a key types in the current keyboard layout, 0 for nothing. macOS answers only on the main thread.
extern "C" uint32_t qm_key_char(uint16_t code) {
    if (!NSThread.isMainThread) return 0;
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = source ? (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : nullptr;
    UniChar out[4];
    UniCharCount n = 0;
    UInt32 dead = 0;
    if (data) UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), code, kUCKeyActionDisplay, 0, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, out);
    if (source) CFRelease(source);
    return n == 1 ? out[0] : 0;
}
#import <IOKit/hidsystem/ev_keymap.h>

extern "C" bool qm_key_down(int key) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, (CGKeyCode)key);
}
// 0 left, 1 right, 2 middle, 3 and 4 side buttons.
extern "C" bool qm_button_down(int button) {
    return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, (CGMouseButton)button);
}
extern "C" uint64_t qm_modifiers(void) { return CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState); }
extern "C" bool qm_cursor(double *x, double *y) {
    CGEventRef e = CGEventCreate(nullptr);
    if (!e) return false;
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    *x = p.x;
    *y = p.y;
    return true;
}

static void post(CGEventRef e) {
    if (!e) return;
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}
extern "C" void qm_click(int button, double x, double y, int clicks) {
    const CGEventType down[] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown};
    const CGEventType up[] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
    CGPoint at = CGPointMake(x, y);
    int kind = MIN(button, 2);
    for (int n = 1; n <= clicks; n++)
        for (CGEventType type : {down[kind], up[kind]}) {
            CGEventRef e = CGEventCreateMouseEvent(nullptr, type, at, (CGMouseButton)button);
            if (e) CGEventSetIntegerValueField(e, kCGMouseEventClickState, n);
            post(e);
        }
}
extern "C" void qm_move_by(double dx, double dy) {
    double x, y;
    if (!qm_cursor(&x, &y)) return;
    // Stay on a display. Outside of all of them macOS would keep the old place.
    CGPoint to = CGPointMake(x + dx, y + dy);
    uint32_t n = 0;
    if (CGGetDisplaysWithPoint(to, 0, nullptr, &n) != kCGErrorSuccess || n == 0) {
        CGDirectDisplayID now;
        if (CGGetDisplaysWithPoint(CGPointMake(x, y), 1, &now, &n) != kCGErrorSuccess || n == 0) now = CGMainDisplayID();
        CGRect r = CGDisplayBounds(now);
        to.x = MIN(MAX(to.x, CGRectGetMinX(r)), CGRectGetMaxX(r) - 1);
        to.y = MIN(MAX(to.y, CGRectGetMinY(r)), CGRectGetMaxY(r) - 1);
    }
    CGEventRef e = CGEventCreateMouseEvent(nullptr, kCGEventMouseMoved, to, kCGMouseButtonLeft);
    if (e) {
        CGEventSetDoubleValueField(e, kCGMouseEventDeltaX, dx);
        CGEventSetDoubleValueField(e, kCGMouseEventDeltaY, dy);
    }
    post(e);
}
extern "C" void qm_scroll(int lines) { post(CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 1, lines)); }
extern "C" void qm_key(int key) {
    for (bool down : {true, false}) {
        CGEventRef e = CGEventCreateKeyboardEvent(nullptr, (CGKeyCode)key, down);
        if (e) CGEventSetFlags(e, (CGEventFlags)0);
        post(e);
    }
}
extern "C" void qm_type(const uint16_t *units, int count) {
    for (bool down : {true, false}) {
        CGEventRef e = CGEventCreateKeyboardEvent(nullptr, 0, down);
        if (e) {
            CGEventSetFlags(e, (CGEventFlags)0);
            CGEventKeyboardSetUnicodeString(e, count, units);
        }
        post(e);
    }
}
// NX_KEYTYPE_* keys: play, next, previous and volume.
extern "C" void qm_media_key(int key) {
    @autoreleasepool {
        for (int state : {0xa, 0xb}) {
            NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined
                                            location:NSZeroPoint
                                       modifierFlags:(NSEventModifierFlags)(state << 8)
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:8
                                               data1:(key << 16) | (state << 8)
                                               data2:-1];
            CGEventPost(kCGHIDEventTap, e.CGEvent);
        }
    }
}

// Reports input to every app. kind: 0 key down, 1 key up, 2 button down, 3 button
// up, 4 wheel (code > 0 is up). Returning true keeps the event from other apps.
typedef bool (*QmInput)(void *data, int kind, int code, uint64_t flags);
struct Watch {
    QmInput report;
    void *data;
    CFMachPortRef tap;
};
static CGEventRef seen(CGEventTapProxy, CGEventType type, CGEventRef e, void *data) {
    Watch *w = (Watch *)data;
    // Clicks of the autoclicker are not shortcuts.
    if (CGEventGetIntegerValueField(e, kCGEventSourceUnixProcessID) == getpid()) return e;
    int kind, code;
    switch (type) {
    case kCGEventTapDisabledByTimeout:
    case kCGEventTapDisabledByUserInput: CGEventTapEnable(w->tap, true); return e;
    case kCGEventKeyDown:
        if (CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat)) return e;
        kind = 0, code = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
        break;
    case kCGEventKeyUp: kind = 1, code = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode); break;
    case kCGEventLeftMouseDown:
    case kCGEventRightMouseDown:
    case kCGEventOtherMouseDown: kind = 2, code = (int)CGEventGetIntegerValueField(e, kCGMouseEventButtonNumber); break;
    case kCGEventLeftMouseUp:
    case kCGEventRightMouseUp:
    case kCGEventOtherMouseUp: kind = 3, code = (int)CGEventGetIntegerValueField(e, kCGMouseEventButtonNumber); break;
    case kCGEventScrollWheel:
        // Trackpads scroll in small steps that are not turns of a wheel.
        if (CGEventGetIntegerValueField(e, kCGScrollWheelEventIsContinuous)) return e;
        kind = 4, code = (int)CGEventGetIntegerValueField(e, kCGScrollWheelEventDeltaAxis1);
        if (!code) return e;
        break;
    default: return e;
    }
    return w->report(w->data, kind, code, CGEventGetFlags(e)) ? nullptr : e;
}
// Runs for the life of the process. Returns false when macOS does not allow it.
extern "C" bool qm_watch(QmInput report, void *data, bool swallow) {
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseUp) | CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventRightMouseUp) |
                       CGEventMaskBit(kCGEventOtherMouseDown) | CGEventMaskBit(kCGEventOtherMouseUp) | CGEventMaskBit(kCGEventScrollWheel);
    Watch w{report, data, nullptr};
    w.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, swallow ? kCGEventTapOptionDefault : kCGEventTapOptionListenOnly, mask, seen, &w);
    if (!w.tap) return false;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(nullptr, w.tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(w.tap, true);
    CFRunLoopRun();
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    CFMachPortInvalidate(w.tap);
    CFRelease(source);
    CFRelease(w.tap);
    return true;
}
