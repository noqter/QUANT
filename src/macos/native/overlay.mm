// Windows above everything: labels, the capture cover and the screenshot picker.
#import "common.h"
#import <Carbon/Carbon.h>
#import <CoreText/CoreText.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <atomic>

AVSampleBufferDisplayLayer *protectedLayer(void) {
    AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
    layer.preventsCapture = YES;
    layer.opaque = NO;
    layer.videoGravity = AVLayerVideoGravityResize;
    return layer;
}
void showBuffer(AVSampleBufferDisplayLayer *layer, CVPixelBufferRef buffer) {
    CMVideoFormatDescriptionRef format = nullptr;
    CMSampleBufferRef sample = nullptr;
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
    if (CMVideoFormatDescriptionCreateForImageBuffer(nullptr, buffer, &format) == noErr &&
        CMSampleBufferCreateReadyWithImageBuffer(nullptr, buffer, format, &timing, &sample) == noErr) {
        CFArrayRef marks = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(marks, 0), kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        if (layer.sampleBufferRenderer.status == AVQueuedSampleBufferRenderingStatusFailed) [layer.sampleBufferRenderer flush];
        [layer.sampleBufferRenderer enqueueSampleBuffer:sample];
    }
    if (sample) CFRelease(sample);
    if (format) CFRelease(format);
}
@interface QmPanel : NSPanel
@property BOOL keys;
@end
@implementation QmPanel
- (BOOL)canBecomeKeyWindow { return self.keys; }
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen { return frame; }
@end
NSPanel *overlayPanel(CGRect frame) {
    QmPanel *w = [[QmPanel alloc] initWithContentRect:flip(frame)
                                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.hasShadow = NO;
    w.releasedWhenClosed = NO;
    w.hidesOnDeactivate = NO;
    w.ignoresMouseEvents = YES;
    w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.level = NSScreenSaverWindowLevel;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                           NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    w.contentView.wantsLayer = YES;
    return w;
}

// ---- Labels ----

struct QmLabel {
    QmRect rect;
    uint32_t back, color; // 0xRRGGBB
    float size, alpha;
    bool lines, visible_in_captures;
};
@interface QmLabelWindow : NSObject
@property NSPanel *panel;
@property CALayer *layer;
@end
@implementation QmLabelWindow
@end

static void drawText(CGContextRef ctx, NSString *s, NSFont *font, uint32_t color, CGRect box, bool lines) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    style.lineBreakMode = lines ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    NSAttributedString *rich = [[NSAttributedString alloc]
        initWithString:s
            attributes:@{
                NSFontAttributeName : font,
                NSParagraphStyleAttributeName : style,
                NSForegroundColorAttributeName : [NSColor colorWithSRGBRed:(color >> 16 & 255) / 255. green:(color >> 8 & 255) / 255. blue:(color & 255) / 255. alpha:1]
            }];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    NSStringDrawingOptions options = NSStringDrawingUsesLineFragmentOrigin | (lines ? NSStringDrawingTruncatesLastVisibleLine : 0);
    CGRect need = [rich boundingRectWithSize:box.size options:options];
    double h = MIN(ceil(need.size.height), box.size.height);
    [rich drawWithRect:CGRectMake(box.origin.x, box.origin.y + (box.size.height - h) / 2, box.size.width, h) options:options];
    [NSGraphicsContext restoreGraphicsState];
}
static CVPixelBufferRef labelImage(NSString *s, QmLabel l, double scale) {
    int w = (l.rect.right - l.rect.left) * scale, h = (l.rect.bottom - l.rect.top) * scale;
    CVPixelBufferRef buffer = nullptr;
    NSDictionary *traits = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}, (id)kCVPixelBufferCGBitmapContextCompatibilityKey : @YES};
    if (w < 1 || h < 1 || CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)traits, &buffer) != kCVReturnSuccess) return nullptr;
    CVPixelBufferLockBaseAddress(buffer, 0);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, kCVAttachmentMode_ShouldPropagate);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), w, h, 8, CVPixelBufferGetBytesPerRow(buffer), space,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    CGContextScaleCTM(ctx, scale, scale);
    CGRect all = CGRectMake(0, 0, w / scale, h / scale);
    CGPathRef shape = CGPathCreateWithRoundedRect(all, 8, 8, nullptr);
    CGContextAddPath(ctx, shape);
    CGContextSetRGBFillColor(ctx, (l.back >> 16 & 255) / 255., (l.back >> 8 & 255) / 255., (l.back & 255) / 255., 1);
    CGContextFillPath(ctx);
    CGPathRelease(shape);
    drawText(ctx, s, [NSFont systemFontOfSize:l.size weight:NSFontWeightSemibold], l.color, CGRectInset(all, 10, l.lines ? 6 : 0), l.lines);
    CGContextRelease(ctx);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}
extern "C" void *qm_label_new(void) { return (void *)CFBridgingRetain([QmLabelWindow new]); }
extern "C" void qm_label_show(void *h, const char *s, QmLabel l) {
    QmLabelWindow *w = (__bridge QmLabelWindow *)h;
    NSString *label = text(s);
    onMain(^{
        if (!w.panel) {
            w.panel = overlayPanel(toRect(l.rect));
            // Above the cover, so people still see it there.
            w.panel.level = NSScreenSaverWindowLevel + 2;
            w.layer = l.visible_in_captures ? [CALayer layer] : protectedLayer();
            w.layer.actions = @{@"contents" : NSNull.null, @"bounds" : NSNull.null, @"position" : NSNull.null, @"opacity" : NSNull.null};
            [w.panel.contentView.layer addSublayer:w.layer];
        }
        [w.panel setFrame:flip(toRect(l.rect)) display:NO];
        double scale = w.panel.backingScaleFactor;
        w.layer.frame = w.panel.contentView.bounds;
        w.layer.opacity = l.alpha;
        CVPixelBufferRef image = labelImage(label, l, scale);
        if (!image) return;
        if (l.visible_in_captures) {
            w.layer.contentsScale = scale;
            w.layer.contents = (__bridge id)CVPixelBufferGetIOSurface(image);
        } else {
            showBuffer((AVSampleBufferDisplayLayer *)w.layer, image);
        }
        CVPixelBufferRelease(image);
        [w.panel orderFrontRegardless];
    });
}
extern "C" void qm_label_hide(void *h) {
    QmLabelWindow *w = (__bridge QmLabelWindow *)h;
    onMain(^{ [w.panel orderOut:nil]; });
}
extern "C" void qm_label_free(void *h) {
    QmLabelWindow *w = CFBridgingRelease(h);
    onMain(^{ [w.panel close]; });
}

// ---- Cover ----

// A black window over a display. Its only content is a protected layer with a live
// picture of the desktop below, so people see through it and a capture gets black.
@interface QmCover : NSObject <SCStreamOutput, SCStreamDelegate>
@property NSPanel *panel;
@property AVSampleBufferDisplayLayer *layer;
@property SCStream *stream;
@property CGDirectDisplayID display;
@property BOOL shown;
@end
static NSMutableArray<QmCover *> *covers;
static EventHotKeyRef coverKey;
static std::atomic<bool> covered{false};
extern "C" void qm_cover_hide(void);
extern "C" bool qm_cover_active(void) { return covered; }

@implementation QmCover
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (type != SCStreamOutputTypeScreen || !image) return;
    showBuffer(self.layer, image);
    if (self.shown) return;
    self.shown = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ self.panel.alphaValue = 1; });
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    // Without the live picture people would be left with a black screen.
    qm_cover_hide();
}
- (void)close {
    [self.stream stopCaptureWithCompletionHandler:nil];
    self.stream = nil;
    [self.panel close];
}
@end
static OSStatus coverPressed(EventHandlerCallRef, EventRef event, void *) {
    EventHotKeyID id;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, nullptr, sizeof id, nullptr, &id);
    if (id.signature != 'QCOV') return eventNotHandledErr;
    qm_cover_hide();
    return noErr;
}
extern "C" void qm_cover_hide(void) {
    onMain(^{
        for (QmCover *c in covers) [c close];
        covers = nil;
        if (coverKey) UnregisterEventHotKey(coverKey);
        coverKey = nullptr;
        covered = false;
    });
}
// Calls `done` once: null when every display is covered, else the reason.
extern "C" void qm_cover_show(void (*done)(void *data, const char *error), void *data) {
    covered = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        qm_cover_hide();
        covered = true;
        covers = [NSMutableArray new];
        CGDirectDisplayID ids[16];
        uint32_t count = 0;
        CGGetActiveDisplayList(16, ids, &count);
        for (uint32_t i = 0; i < count; i++) {
            QmCover *c = [QmCover new];
            c.display = ids[i];
            c.panel = overlayPanel(CGDisplayBounds(ids[i]));
            c.panel.level = NSScreenSaverWindowLevel + 1;
            c.panel.opaque = YES;
            c.panel.backgroundColor = NSColor.blackColor;
            c.panel.alphaValue = 0;
            c.layer = protectedLayer();
            c.layer.opaque = YES;
            c.layer.frame = c.panel.contentView.bounds;
            [c.panel.contentView.layer addSublayer:c.layer];
            [c.panel orderFrontRegardless];
            [covers addObject:c];
        }
        static EventHandlerUPP handler;
        if (!handler) {
            handler = NewEventHandlerUPP(coverPressed);
            EventTypeSpec kind = {kEventClassKeyboard, kEventHotKeyPressed};
            InstallEventHandler(GetApplicationEventTarget(), handler, 1, &kind, nullptr, nullptr);
        }
        RegisterEventHotKey(kVK_F6, 0, EventHotKeyID{'QCOV', 1}, GetApplicationEventTarget(), 0, &coverKey);
        NSArray<QmCover *> *mine = covers.copy;
        [SCShareableContent
            getShareableContentExcludingDesktopWindows:NO
                                   onScreenWindowsOnly:NO
                                     completionHandler:^(SCShareableContent *content, NSError *) {
                                         dispatch_async(dispatch_get_main_queue(), ^{
                                             if (!content) {
                                                 qm_cover_hide();
                                                 done(data, "capture");
                                                 return;
                                             }
                                             NSMutableIndexSet *numbers = [NSMutableIndexSet new];
                                             for (QmCover *c in mine) [numbers addIndex:c.panel.windowNumber];
                                             NSMutableArray<SCWindow *> *own = [NSMutableArray new];
                                             for (SCWindow *w in content.windows)
                                                 if ([numbers containsIndex:w.windowID]) [own addObject:w];
                                             __block bool failed = own.count < mine.count;
                                             dispatch_group_t started = dispatch_group_create();
                                             for (QmCover *c in mine) {
                                                 SCDisplay *display = nil;
                                                 for (SCDisplay *d in content.displays)
                                                     if (d.displayID == c.display) display = d;
                                                 if (!display || failed) {
                                                     failed = true;
                                                     break;
                                                 }
                                                 SCStreamConfiguration *cfg = [SCStreamConfiguration new];
                                                 CGDisplayModeRef mode = CGDisplayCopyDisplayMode(c.display);
                                                 cfg.width = mode ? CGDisplayModeGetPixelWidth(mode) : display.width;
                                                 cfg.height = mode ? CGDisplayModeGetPixelHeight(mode) : display.height;
                                                 double hz = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
                                                 if (mode) CGDisplayModeRelease(mode);
                                                 cfg.minimumFrameInterval = CMTimeMake(1, hz >= 30 ? (int)lround(hz) : 120);
                                                 cfg.pixelFormat = kCVPixelFormatType_32BGRA;
                                                 cfg.showsCursor = NO;
                                                 cfg.queueDepth = 4;
                                                 c.stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:display excludingWindows:own] configuration:cfg delegate:c];
                                                 [c.stream addStreamOutput:c type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0) error:nil];
                                                 dispatch_group_enter(started);
                                                 [c.stream startCaptureWithCompletionHandler:^(NSError *e) {
                                                     if (e) failed = true;
                                                     dispatch_group_leave(started);
                                                 }];
                                             }
                                             dispatch_group_notify(started, dispatch_get_main_queue(), ^{
                                                 if (failed) qm_cover_hide();
                                                 done(data, failed ? "capture" : nullptr);
                                             });
                                         });
                                     }];
    });
}

// ---- One picture of the screen ----

static SCShareableContent *shareable(void) {
    __block SCShareableContent *result = nil;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *) {
        result = content;
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    return result;
}
// RGBA pixels of an area on one display, scaled down so that no side is over
// `limit`. Call it from a worker thread.
extern "C" uint8_t *qm_grab(uint32_t id, QmRect area, int limit, bool cursor, int *w, int *h) {
    @autoreleasepool {
        static NSLock *lock = [NSLock new];
        static NSMutableDictionary<NSNumber *, SCContentFilter *> *filters;
        static NSDate *since;
        [lock lock];
        // The list of displays rarely changes, reading it takes longer than a picture.
        if (!filters || -since.timeIntervalSinceNow > 5) {
            filters = [NSMutableDictionary new];
            since = [NSDate date];
            for (SCDisplay *d in shareable().displays) filters[@(d.displayID)] = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
        }
        SCContentFilter *filter = filters[@(id)];
        if (!filter) filters = nil;
        [lock unlock];
        if (!filter) return nullptr;
        CGRect screen = CGDisplayBounds(id), part = CGRectOffset(toRect(area), -screen.origin.x, -screen.origin.y);
        double scale = filter.pointPixelScale, side = MAX(part.size.width, part.size.height) * scale;
        if (side > limit) scale *= limit / side;
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.sourceRect = part;
        cfg.width = MAX(1, (size_t)lround(part.size.width * scale));
        cfg.height = MAX(1, (size_t)lround(part.size.height * scale));
        cfg.showsCursor = cursor;
        cfg.colorSpaceName = kCGColorSpaceSRGB;
        __block CGImageRef image = nullptr;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        [SCScreenshotManager captureImageWithFilter:filter
                                      configuration:cfg
                                  completionHandler:^(CGImageRef img, NSError *) {
                                      if (img) image = CGImageRetain(img);
                                      dispatch_semaphore_signal(ready);
                                  }];
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) || !image) return nullptr;
        *w = (int)CGImageGetWidth(image);
        *h = (int)CGImageGetHeight(image);
        uint8_t *out = (uint8_t *)calloc((size_t)*w * *h, 4);
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(out, *w, *h, 8, (size_t)*w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        CGContextSetBlendMode(ctx, kCGBlendModeCopy);
        CGContextDrawImage(ctx, CGRectMake(0, 0, *w, *h), image);
        CGContextRelease(ctx);
        CGImageRelease(image);
        return out;
    }
}

// ---- Picking an area ----

// kind: 0 move, 1 press, 2 release, 3 cancel, 4 key. Coordinates are global points.
// It fills in what to draw next.
struct QmPickView {
    double x, y, w, h;    // the chosen area
    double cx, cy;        // the magnifier card
    uint8_t lens[15 * 15 * 4];
    char size[48], color[48];
};
typedef void (*QmPick)(void *data, int kind, double x, double y, int key, QmPickView *view);
static const double LENS = 135, CELL = 9, CARD = LENS + 48;

// The magnifier with the size and the colour.
@interface QmCard : NSView {
  @public
    QmPickView now;
    CGColorRef line;
}
@end
@implementation QmCard
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)p { return nil; }
- (void)dealloc { CGColorRelease(line); }
- (void)drawRect:(NSRect)dirty {
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextSetRGBFillColor(ctx, 0x13 / 255., 0x13 / 255., 0x16 / 255., 1);
    CGContextFillRect(ctx, self.bounds);
    for (int i = 0; i < 225; i++) {
        const uint8_t *p = now.lens + i * 4;
        CGContextSetRGBFillColor(ctx, p[0] / 255., p[1] / 255., p[2] / 255., 1);
        CGContextFillRect(ctx, CGRectMake(i % 15 * CELL, i / 15 * CELL, CELL, CELL));
    }
    CGContextSetStrokeColorWithColor(ctx, line);
    CGContextStrokeRectWithWidth(ctx, CGRectMake(7 * CELL, 7 * CELL, CELL, CELL), 1);
    CGContextStrokeRectWithWidth(ctx, self.bounds, 2);
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    NSDictionary *look = @{
        NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName : [NSColor colorWithSRGBRed:0.97 green:0.97 blue:0.98 alpha:1],
        NSParagraphStyleAttributeName : style
    };
    int row = 0;
    for (const char *s : {now.size, now.color})
        [text(s) drawInRect:CGRectMake(4, LENS + 5 + 20 * row++, LENS - 8, 18) withAttributes:look];
}
@end

@interface QmPicker : NSView {
  @public
    QmPick report;
    void *data;
    CGPoint origin;
    QmCard *card;
    CAShapeLayer *dim, *edge;
    __weak NSArray<NSPanel *> *panels;
}
@end
@implementation QmPicker
- (instancetype)initWithFrame:(NSRect)frame image:(CGImageRef)image accent:(uint32_t)accent {
    self = [super initWithFrame:frame];
    self.wantsLayer = YES;
    self.layer.contents = (__bridge id)image;
    self.layer.contentsGravity = kCAGravityResize;
    CGColorRef line = CGColorCreateSRGB((accent >> 16 & 255) / 255., (accent >> 8 & 255) / 255., (accent & 255) / 255., 1);
    dim = [CAShapeLayer layer];
    dim.fillRule = kCAFillRuleEvenOdd;
    dim.fillColor = CGColorGetConstantColor(kCGColorBlack);
    dim.opacity = 0.56;
    edge = [CAShapeLayer layer];
    edge.fillColor = nil;
    edge.strokeColor = line;
    edge.lineWidth = 2;
    for (CAShapeLayer *layer in @[ dim, edge ]) {
        layer.actions = @{@"path" : NSNull.null};
        [self.layer addSublayer:layer];
    }
    card = [[QmCard alloc] initWithFrame:CGRectMake(0, 0, LENS, CARD)];
    card->line = line;
    card.hidden = YES;
    [self addSubview:card];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor]; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas.copy) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)show:(const QmPickView *)view {
    CGRect area = CGRectMake(view->x - origin.x, view->y - origin.y, view->w, view->h);
    CGMutablePathRef hole = CGPathCreateMutable();
    CGPathAddRect(hole, nullptr, self.bounds);
    CGPathAddRect(hole, nullptr, CGRectIntersection(area, self.bounds));
    dim.path = hole;
    CGPathRelease(hole);
    CGPathRef line = CGPathCreateWithRect(area, nullptr);
    edge.path = line;
    CGPathRelease(line);
    CGPoint at = CGPointMake(view->cx - origin.x, view->cy - origin.y);
    card.hidden = !CGRectIntersectsRect(CGRectMake(at.x, at.y, LENS, CARD), self.bounds);
    [card setFrameOrigin:at];
    card->now = *view;
    card.needsDisplay = YES;
}
- (void)send:(int)kind key:(int)key {
    CGPoint p = flip(CGRectMake(NSEvent.mouseLocation.x, NSEvent.mouseLocation.y, 0, 0)).origin;
    QmPickView next = card->now;
    report(data, kind, p.x, p.y, key, &next);
    for (NSPanel *w in panels) [(QmPicker *)w.contentView show:&next];
}
- (void)mouseMoved:(NSEvent *)e { [self send:0 key:0]; }
- (void)mouseDragged:(NSEvent *)e { [self send:0 key:0]; }
- (void)mouseDown:(NSEvent *)e { [self send:1 key:0]; }
- (void)mouseUp:(NSEvent *)e { [self send:2 key:0]; }
- (void)rightMouseUp:(NSEvent *)e { [self send:3 key:0]; }
- (void)keyDown:(NSEvent *)e { [self send:4 key:e.keyCode]; }
@end

// Opens a frozen picture on every display. `pixels` are RGBA in the order of ids.
extern "C" void *qm_pick_open(const uint32_t *ids, const uint8_t *const *pixels, const int *sizes, int count, uint32_t accent, QmPick report, void *data) {
    NSMutableArray<NSPanel *> *panels = [NSMutableArray new];
    NSMutableArray *images = [NSMutableArray new];
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    for (int i = 0; i < count; i++) {
        int w = sizes[i * 2], h = sizes[i * 2 + 1];
        CFDataRef bytes = CFDataCreate(nullptr, pixels[i], (CFIndex)w * h * 4);
        CGDataProviderRef source = CGDataProviderCreateWithCFData(bytes);
        [images addObject:CFBridgingRelease(CGImageCreate(w, h, 8, 32, (size_t)w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big, source, nullptr, false, kCGRenderingIntentDefault))];
        CGDataProviderRelease(source);
        CFRelease(bytes);
    }
    CGColorSpaceRelease(space);
    NSData *displays = [NSData dataWithBytes:ids length:count * sizeof *ids];
    dispatch_async(dispatch_get_main_queue(), ^{
        CGPoint mouse = NSEvent.mouseLocation;
        for (int i = 0; i < count; i++) {
            CGRect frame = CGDisplayBounds(((const uint32_t *)displays.bytes)[i]);
            QmPanel *w = (QmPanel *)overlayPanel(frame);
            w.keys = YES;
            w.ignoresMouseEvents = NO;
            w.acceptsMouseMovedEvents = YES;
            QmPicker *view = [[QmPicker alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, frame.size.height)
                                                       image:(__bridge CGImageRef)images[i]
                                                      accent:accent];
            view->report = report;
            view->data = data;
            view->origin = frame.origin;
            view->panels = panels;
            w.contentView = view;
            [panels addObject:w];
            [w orderFrontRegardless];
            if (i == 0 || CGRectContainsPoint(w.frame, mouse)) {
                [w makeKeyWindow];
                [w makeFirstResponder:view];
            }
        }
        [NSCursor.crosshairCursor set];
        if (panels.count) [(QmPicker *)panels.firstObject.contentView send:0 key:0];
    });
    return (void *)CFBridgingRetain(panels);
}
// Waits until no report can come any more.
extern "C" void qm_pick_close(void *h) {
    NSMutableArray<NSPanel *> *panels = CFBridgingRelease(h);
    dispatch_block_t close = ^{
        for (NSPanel *w in panels) {
            ((QmPicker *)w.contentView)->report = [](void *, int, double, double, int, QmPickView *) {};
            [w orderOut:nil];
            [w close];
        }
        [panels removeAllObjects];
        [NSCursor.arrowCursor set];
    };
    if (NSThread.isMainThread) close();
    else dispatch_sync(dispatch_get_main_queue(), close);
}
extern "C" void qm_warp(double x, double y) {
    CGWarpMouseCursorPosition(CGPointMake(x, y));
    CGAssociateMouseAndMouseCursorPosition(true);
}
