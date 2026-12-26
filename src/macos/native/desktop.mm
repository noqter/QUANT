// Displays, windows of other apps, permissions and the main window of QUANT.
#import "common.h"
#include <atomic>
#import <CoreGraphics/CGWindow.h>

struct QmDisplay {
    QmRect rect, work;
    uint32_t id, width, height;
    float scale;
    char name[128], uuid[40];
};
struct QmWindow {
    QmRect rect;
    uint32_t id;
    int32_t pid, layer;
    float alpha;
    char title[256], owner[128];
};

// The main display comes first. `width` and `height` are pixels. Names and work
// areas come from AppKit and are only filled on the main thread.
extern "C" int qm_displays(QmDisplay *out, int cap) {
    @autoreleasepool {
        CGDirectDisplayID ids[16];
        uint32_t count = 0;
        if (CGGetActiveDisplayList(16, ids, &count) != kCGErrorSuccess) return 0;
        count = MIN(count, (uint32_t)cap);
        for (uint32_t i = 0; i < count; i++) {
            QmDisplay d = {};
            CGRect bounds = CGDisplayBounds(ids[i]);
            d.id = ids[i];
            d.rect = d.work = fromRect(bounds);
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(ids[i]);
            d.width = mode ? (uint32_t)CGDisplayModeGetPixelWidth(mode) : (uint32_t)bounds.size.width;
            d.height = mode ? (uint32_t)CGDisplayModeGetPixelHeight(mode) : (uint32_t)bounds.size.height;
            d.scale = bounds.size.width > 0 ? d.width / bounds.size.width : 1;
            if (mode) CGDisplayModeRelease(mode);
            if (CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(ids[i])) {
                fill(d.uuid, sizeof d.uuid, CFBridgingRelease(CFUUIDCreateString(nullptr, uuid)));
                CFRelease(uuid);
            }
            if (NSThread.isMainThread)
                for (NSScreen *screen in NSScreen.screens)
                    if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == ids[i]) {
                        fill(d.name, sizeof d.name, screen.localizedName);
                        d.work = fromRect(flip(screen.visibleFrame));
                    }
            out[i] = d;
        }
        return (int)count;
    }
}

// Windows on the screen from front to back.
extern "C" int qm_windows(QmWindow *out, int cap) {
    @autoreleasepool {
        NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        int count = 0;
        for (NSDictionary *info in list) {
            if (count == cap) break;
            QmWindow w = {};
            CGRect r;
            if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &r)) continue;
            w.rect = fromRect(r);
            w.id = [info[(id)kCGWindowNumber] unsignedIntValue];
            w.pid = [info[(id)kCGWindowOwnerPID] intValue];
            w.layer = [info[(id)kCGWindowLayer] intValue];
            w.alpha = [info[(id)kCGWindowAlpha] floatValue];
            fill(w.title, sizeof w.title, info[(id)kCGWindowName] ?: @"");
            fill(w.owner, sizeof w.owner, info[(id)kCGWindowOwnerName] ?: @"");
            out[count++] = w;
        }
        return count;
    }
}

extern "C" bool qm_reduce_motion(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

// The name of an app as people know it, null for a process without one.
extern "C" char *qm_app_name(int pid) {
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        return app.localizedName ? copyText(app.localizedName) : nullptr;
    }
}
extern "C" bool qm_activate(int pid) {
    @autoreleasepool {
        return [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] activateWithOptions:0];
    }
}

// 0 screen, 1 accessibility, 2 input monitoring, 3 microphone. With `ask`, macOS
// shows its own prompt when the person has not decided yet.
extern "C" int qm_capture_allowed(bool ask);
// macOS has not asked yet and will do it in a dialog of its own. Only the microphone and system audio.
extern "C" bool qm_undecided(int kind) {
    if (kind == 4) return qm_capture_allowed(false) == -1;
    return kind == 3 && [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined;
}
extern "C" bool qm_allowed(int kind, bool ask) {
    @autoreleasepool {
        // Tests never ask.
        if (getenv("QUANT_QUIET")) ask = false;
        switch (kind) {
        case 0: return CGPreflightScreenCaptureAccess() || (ask && CGRequestScreenCaptureAccess());
        case 1:
            return AXIsProcessTrustedWithOptions(
                (__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(ask)});
        case 2: return CGPreflightListenEventAccess() || (ask && CGRequestListenEventAccess());
        case 4: return qm_capture_allowed(ask) == 1;
        default: {
            AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
            if (status == AVAuthorizationStatusNotDetermined && ask && !NSThread.isMainThread) {
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                __block bool ok = false;
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                         completionHandler:^(BOOL granted) {
                                             ok = granted;
                                             dispatch_semaphore_signal(done);
                                         }];
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                return ok;
            }
            return status == AVAuthorizationStatusAuthorized;
        }
        }
    }
}

// ---- The tile over System Settings ----

// The icon of QUANT, ready to be dragged into a list in Privacy & Security.
@interface QmTile : NSImageView <NSDraggingSource>
@end
@implementation QmTile
- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event {}
- (void)mouseDragged:(NSEvent *)event {
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:NSBundle.mainBundle.bundleURL];
    [item setDraggingFrame:self.bounds contents:self.image];
    [self beginDraggingSessionWithItems:@[ item ] event:event source:self];
}
@end
static NSPanel *tilePanel;
static std::atomic<bool> tileOpen{false};
@interface QmLater : NSObject
@end
@implementation QmLater
- (void)later:(id)sender {
    tileOpen = false;
    [tilePanel orderOut:nil];
}
@end

// Shows the tile at the bottom of the screen without taking the focus. No title hides it.
extern "C" void qm_tile(const char *title, const char *note, const char *later) {
    NSString *head = title ? text(title) : nil, *body = title ? text(note) : nil, *skip = title ? text(later) : nil;
    tileOpen = head != nil;
    onMain(^{
        [tilePanel orderOut:nil];
        tilePanel = nil;
        if (!head) return;
        static QmLater *target;
        if (!target) target = [QmLater new];
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        NSSize size = {540, 112};
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(NSMidX(screen) - size.width / 2, NSMinY(screen) + 28, size.width, size.height)
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.releasedWhenClosed = NO;
        panel.hidesOnDeactivate = NO;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        NSView *back = panel.contentView;
        back.wantsLayer = YES;
        back.layer.backgroundColor = [NSColor colorWithSRGBRed:0.075 green:0.075 blue:0.086 alpha:0.97].CGColor;
        back.layer.cornerRadius = 22;
        back.layer.borderWidth = 1;
        back.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
        QmTile *icon = [[QmTile alloc] initWithFrame:NSMakeRect(18, 19, 74, 74)];
        icon.image = [NSWorkspace.sharedWorkspace iconForFile:NSBundle.mainBundle.bundlePath];
        icon.image.size = icon.frame.size;
        icon.accessibilityLabel = head;
        NSButton *button = [NSButton buttonWithTitle:skip target:target action:@selector(later:)];
        button.bordered = NO;
        button.contentTintColor = [NSColor colorWithWhite:1 alpha:0.75];
        [button sizeToFit];
        button.frameOrigin = NSMakePoint(size.width - button.frame.size.width - 20, (size.height - button.frame.size.height) / 2);
        CGFloat width = NSMinX(button.frame) - 124;
        NSTextField *name = [NSTextField labelWithString:head], *hint = [NSTextField wrappingLabelWithString:body];
        name.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
        hint.font = [NSFont systemFontOfSize:12.5];
        hint.textColor = [NSColor colorWithWhite:1 alpha:0.7];
        hint.selectable = NO;
        CGFloat h = ceil([hint.cell cellSizeForBounds:NSMakeRect(0, 0, width, 200)].height), top = (size.height + h + 24) / 2;
        name.frame = NSMakeRect(110, top - 21, width, 21);
        hint.frame = NSMakeRect(110, top - 24 - h, width, h);
        for (NSView *v in @[ icon, name, hint, button ]) [back addSubview:v];
        tilePanel = panel;
        if (getenv("QUANT_QUIET")) {
            panel.level = NSNormalWindowLevel - 1;
            [panel orderBack:nil];
            return;
        }
        panel.level = NSFloatingWindowLevel;
        [panel orderFrontRegardless];
    });
}
extern "C" bool qm_tile_open(void) { return tileOpen; }
extern "C" int64_t qm_clipboard_count(void) { return NSPasteboard.generalPasteboard.changeCount; }

// ---- The main window ----

typedef void (*QmResize)(void *data, bool active);
typedef void (*QmOpen)(void *data);
static NSWindow *window(intptr_t h) { return (__bridge NSWindow *)(void *)h; }

@interface QmReopen : NSObject {
  @public
    QmOpen open;
    void *data;
}
@end
@implementation QmReopen
- (void)reopen:(id)event reply:(id)reply { open(data); }
- (void)show:(NSNotification *)note { open(data); }
@end

extern "C" intptr_t qm_window_of(void *view) { return (intptr_t)(__bridge void *)((__bridge NSView *)view).window; }

// The last press of the left button in a window of QUANT.
static NSEvent *pressed;

// Moves the window with the mouse. macOS measures the grip from the press. winit passes
// the event that came last, which is not always from the mouse, and the window jumps.
extern "C" void qm_window_drag(void) {
    if (pressed.window && NSEvent.pressedMouseButtons & 1) [pressed.window performWindowDragWithEvent:pressed];
}

// Rounded corners, a minimize animation and reports of a drag at the edges.
extern "C" void qm_window_attach(intptr_t h, QmResize resize, void *data) {
    NSWindow *w = window(h);
    w.styleMask |= NSWindowStyleMaskMiniaturizable;
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.hasShadow = YES;
    w.releasedWhenClosed = NO;
    // For checks beside the work of the user: always behind other windows, without focus.
    if (getenv("QUANT_QUIET")) w.level = NSNormalWindowLevel - 1;
    // The frame too: the glass lies in it, and macOS would draw a square outline around the glass.
    for (NSView *v in @[ w.contentView, w.contentView.superview ]) {
        v.wantsLayer = YES;
        v.layer.cornerRadius = 10;
        v.layer.masksToBounds = YES;
    }
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^(NSEvent *e) { return pressed = e; }];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSWindowWillStartLiveResizeNotification object:w queue:nil usingBlock:^(NSNotification *) { resize(data, true); }];
    [center addObserverForName:NSWindowDidEndLiveResizeNotification object:w queue:nil usingBlock:^(NSNotification *) { resize(data, false); }];
}
// Called for a click in the Dock, a second `open` and a second copy of QUANT.
extern "C" void qm_on_open(QmOpen open, void *data) {
    static QmReopen *target;
    target = [QmReopen new];
    target->open = open;
    target->data = data;
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:target
                                                     andSelector:@selector(reopen:reply:)
                                                   forEventClass:kCoreEventClass
                                                      andEventID:kAEReopenApplication];
    [NSDistributedNotificationCenter.defaultCenter addObserver:target selector:@selector(show:) name:@"cz.breakthepattern.quant.show" object:nil];
}
extern "C" void qm_ask_open(void) {
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:@"cz.breakthepattern.quant.show" object:nil userInfo:nil deliverImmediately:YES];
}
extern "C" void qm_window_show(intptr_t h, bool on) {
    onMain(^{
        NSWindow *w = window(h);
        if (!on) {
            // First a menu bar app, then without a window. Utilities that quit apps
            // after their last window closes leave menu bar apps alone.
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            [w orderOut:nil];
            return;
        }
        if (getenv("QUANT_QUIET")) {
            [w orderBack:nil];
            return;
        }
        if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular) [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        if (w.isMiniaturized) [w deminiaturize:nil];
        [w makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    });
}
// 0 hidden, 1 minimized, 2 on the screen.
extern "C" int qm_window_state(intptr_t h) {
    NSWindow *w = window(h);
    return w.isMiniaturized ? 1 : w.isVisible ? 2 : 0;
}
extern "C" uint32_t qm_window_number(intptr_t h) { return (uint32_t)window(h).windowNumber; }

// The frosted desktop behind the window. QUANT draws its own background over it.
// `tint` is 0xAABBGGRR and lies between the two.
extern "C" void qm_window_glass(intptr_t h, bool on, uint32_t tint) {
    onMain(^{
        NSView *content = window(h).contentView, *frame = content.superview;
        NSString *name = @"quant-glass";
        for (NSView *v in frame.subviews.copy)
            if ([v.identifier isEqualToString:name]) [v removeFromSuperview];
        if (!on) return;
        // Liquid Glass came with macOS 26. Looked up by name, so older SDKs build QUANT too.
        if (Class liquid = NSClassFromString(@"NSGlassEffectView")) {
            NSView *glass = [[liquid alloc] initWithFrame:content.frame];
            [glass setValue:@10 forKey:@"cornerRadius"];
            glass.identifier = name;
            glass.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
            glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [frame addSubview:glass positioned:NSWindowBelow relativeTo:content];
            return;
        }
        NSVisualEffectView *glass = [[NSVisualEffectView alloc] initWithFrame:content.frame];
        glass.identifier = name;
        glass.material = NSVisualEffectMaterialHUDWindow;
        glass.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        glass.state = NSVisualEffectStateActive;
        glass.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        glass.wantsLayer = YES;
        glass.layer.cornerRadius = 10;
        glass.layer.masksToBounds = YES;
        CALayer *shade = [CALayer layer];
        shade.frame = glass.bounds;
        shade.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        shade.backgroundColor = [NSColor colorWithSRGBRed:(tint & 255) / 255. green:(tint >> 8 & 255) / 255. blue:(tint >> 16 & 255) / 255. alpha:(tint >> 24) / 255.].CGColor;
        [glass.layer addSublayer:shade];
        [frame addSubview:glass positioned:NSWindowBelow relativeTo:content];
    });
}
