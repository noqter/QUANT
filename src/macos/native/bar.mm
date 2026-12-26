// The panel under the menu bar icon: a small QUANT window. It is native, because the main window does not
// draw while it is hidden, and it takes the keyboard without bringing QUANT to the front.
// Rust describes the page as JSON rows and gets every change back as (row, action, value).
#import "common.h"

typedef char *(*QmBarRead)(void);
typedef void (*QmBarAct)(const char *row, const char *action, const char *value);
extern "C" void qm_window_glass(intptr_t h, bool on, uint32_t tint);

// The sizes of the compact window.
static const CGFloat kSide = 122, kWidth = 424, kHeight = 500, kHead = 45, kPitch = 30, kInner = kWidth - kSide - 28;
static const CGFloat kValue = 50, kMute = 66;

static NSDictionary *page;
// A colour of the current look. The glass has other ones than the dark look.
static NSColor *ink(NSArray *c) {
    return [NSColor colorWithSRGBRed:[c[0] doubleValue] / 255 green:[c[1] doubleValue] / 255 blue:[c[2] doubleValue] / 255 alpha:[c[3] doubleValue] / 255];
}
static NSColor *look(NSString *name) { return ink(page[@"colors"][name]); }
static NSFont *font(CGFloat size, bool bold) {
    return [NSFont fontWithName:bold ? @"HelveticaNeue-Medium" : @"HelveticaNeue" size:size * 1.04] ?: [NSFont systemFontOfSize:size];
}
static NSDictionary *style(CGFloat size, bool bold, NSColor *color, NSTextAlignment side = NSTextAlignmentLeft) {
    NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    p.alignment = side;
    return @{NSFontAttributeName : font(size, bold), NSForegroundColorAttributeName : color, NSParagraphStyleAttributeName : p};
}
// One line in the vertical middle of `r`.
static void write(NSString *s, NSRect r, NSDictionary *how) {
    CGFloat h = ceil([s sizeWithAttributes:how].height);
    r.origin.y += round((r.size.height - h) / 2);
    r.size.height = h;
    [s drawWithRect:r options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine attributes:how context:nil];
}
// An icon of QUANT, drawn as SVG.
static NSImage *glyph(NSString *svg) { return svg.length ? [[NSImage alloc] initWithData:[svg dataUsingEncoding:NSUTF8StringEncoding]] : nil; }
static void stamp(NSImage *image, NSPoint middle, CGFloat size, NSColor *color) {
    NSImage *tinted = [NSImage imageWithSize:NSMakeSize(size, size) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [image drawInRect:r];
        [color set];
        NSRectFillUsingOperation(r, NSCompositingOperationSourceIn);
        return YES;
    }];
    [tinted drawInRect:NSMakeRect(middle.x - size / 2, middle.y - size / 2, size, size)
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1
        respectFlipped:YES
                 hints:nil];
}
static void plate(NSRect r, CGFloat radius, NSColor *fill, NSColor *edge) {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:edge ? NSInsetRect(r, 0.5, 0.5) : r xRadius:radius yRadius:radius];
    [fill setFill];
    [p fill];
    [edge setStroke];
    if (edge) [p stroke];
}

// ---- Controls ----

@interface QmFlat : NSView
@property(copy) void (^draw)(NSRect bounds);
@end
@implementation QmFlat
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty { if (self.draw) self.draw(self.bounds); }
@end

// Every button: rows of tools, pages in the sidebar and small boxes.
@interface QmPress : NSButton
@property(copy) void (^press)(void);
@property(strong) NSImage *icon;
@property(copy) NSString *sub;
@property(strong) NSColor *tint, *dot;
@property CGFloat iconSize, iconX, textX;
@property bool boxed, chosen, middle, over;
@end
@implementation QmPress
+ (QmPress *)title:(NSString *)title frame:(NSRect)r press:(void (^)(void))press {
    QmPress *b = [[QmPress alloc] initWithFrame:r];
    b.title = title;
    b.bordered = NO;
    b.press = press;
    b.target = b;
    b.action = @selector(pressed:);
    [b addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                    options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                      owner:b
                                                   userInfo:nil]];
    return b;
}
// A box with a short text in the middle, or an icon alone.
+ (QmPress *)box:(NSString *)title frame:(NSRect)r press:(void (^)(void))press {
    QmPress *b = [QmPress title:title frame:r press:press];
    b.boxed = b.middle = true;
    return b;
}
- (void)mouseEntered:(NSEvent *)e { self.over = true; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e { self.over = false; self.needsDisplay = YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)pressed:(id)sender { self.press(); }
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask { plate(self.bounds, 7, NSColor.blackColor, nil); }
- (void)drawRect:(NSRect)dirty {
    NSRect r = self.bounds;
    bool lit = self.over && self.enabled;
    NSColor *text = self.chosen ? look(@"bg0") : look(self.sub || self.boxed || lit ? @"text" : @"muted");
    if (!self.enabled) text = [text colorWithAlphaComponent:0.4];
    if (self.chosen) plate(r, 7, look(@"text"), nil);
    else if (self.boxed) plate(r, 8, look(lit ? @"raised" : @"field"), look(@"line"));
    else if (lit) plate(r, 7, look(@"raised"), nil);
    CGFloat y = NSMidY(r);
    if (self.icon) stamp(self.icon, NSMakePoint(self.middle ? NSMidX(r) : self.iconX, y), self.iconSize, self.tint && !self.chosen ? self.tint : text);
    if (self.dot) plate(NSMakeRect(self.iconX - 5, y - 5, 10, 10), 5, self.dot, nil);
    if (self.icon && self.middle) return;
    NSRect line = self.middle ? NSInsetRect(r, 3, 0) : NSMakeRect(self.textX, 0, r.size.width - self.textX - 6, r.size.height);
    if (self.sub) {
        write(self.title, NSMakeRect(line.origin.x, y - 18, line.size.width, 18), style(13, true, text));
        write(self.sub, NSMakeRect(line.origin.x, y, line.size.width, 17), style(12, false, look(@"muted")));
    } else {
        write(self.title, line, style(self.middle ? 12 : 13, true, text, self.middle ? NSTextAlignmentCenter : NSTextAlignmentLeft));
    }
}
@end

@interface QmPick : NSPopUpButton
@property(copy) void (^pick)(NSString *value);
@property(copy) NSArray *shown;
@end
@implementation QmPick
- (void)choices:(NSArray *)list value:(NSString *)value {
    NSArray *now = @[ list, value ?: @"" ];
    if ([now isEqual:self.shown]) return;
    self.shown = now;
    [self removeAllItems];
    for (NSArray *c in list) {
        // addItemWithTitle: would drop a second device of the same name.
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:c[1] action:nil keyEquivalent:@""];
        item.representedObject = c[0];
        [self.menu addItem:item];
        if ([c[0] isEqual:value]) [self selectItem:item];
    }
    self.needsDisplay = YES;
}
- (void)picked:(id)sender { self.pick(self.selectedItem.representedObject); }
- (void)drawRect:(NSRect)dirty {
    NSRect r = self.bounds;
    plate(r, 8, look(@"field"), look(@"line"));
    write(self.titleOfSelectedItem ?: @"", NSMakeRect(9, 0, r.size.width - 30, r.size.height), style(12, true, look(@"text")));
    NSBezierPath *arrow = [NSBezierPath bezierPath];
    CGFloat x = NSMaxX(r) - 13, y = NSMidY(r), down = self.isFlipped ? 2 : -2;
    [arrow moveToPoint:NSMakePoint(x - 4, y - down)];
    [arrow lineToPoint:NSMakePoint(x, y + down)];
    [arrow lineToPoint:NSMakePoint(x + 4, y - down)];
    arrow.lineWidth = 1.4;
    [look(@"muted") setStroke];
    [arrow stroke];
}
@end

@interface QmToggle : NSButton
@property(copy) void (^flip)(void);
@end
@implementation QmToggle
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)flipped:(id)sender { self.flip(); }
- (NSAccessibilitySubrole)accessibilitySubrole { return NSAccessibilitySwitchSubrole; }
- (void)drawRect:(NSRect)dirty {
    NSRect r = self.bounds;
    bool on = self.state == NSControlStateValueOn;
    plate(r, 10, look(on ? @"accent" : @"off"), nil);
    plate(NSMakeRect(on ? NSMaxX(r) - 17 : 3, NSMidY(r) - 7, 14, 14), 7, look(@"bg0"), nil);
}
@end

// The slider of the mixer: thin, up to 100 % in the accent colour, above it in gold, with a mark at 100 %.
@interface QmRailCell : NSSliderCell
@property bool muted, boost;
@end
@implementation QmRailCell
- (NSRect)rail { return NSMakeRect(7, round(NSMidY(self.controlView.bounds)) - 2.5, self.controlView.bounds.size.width - 14, 5); }
- (NSRect)barRectFlipped:(BOOL)flipped { return [self rail]; }
- (NSRect)knobRectFlipped:(BOOL)flipped {
    NSRect r = [self rail];
    CGFloat x = NSMinX(r) + r.size.width * self.doubleValue / self.maxValue;
    return NSMakeRect(x - 7, NSMidY(r) - 7, 14, 14);
}
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)v {
    NSRect r = [self rail];
    CGFloat unit = r.size.width / self.maxValue, value = self.doubleValue;
    auto part = [&](CGFloat a, CGFloat b, NSColor *c) { plate(NSMakeRect(NSMinX(r) + a * unit, r.origin.y, (b - a) * unit, 5), 2.5, c, nil); };
    if (self.maxValue > 100) part(100, self.maxValue, look(self.boost ? @"goldrail" : @"farrail"));
    part(0, 100, look(@"rail"));
    part(0, MIN(value, 100), look(self.muted ? @"muted" : @"accent"));
    if (value > 100) part(100, value, look(@"gold"));
    if (self.maxValue > 100) plate(NSMakeRect(NSMinX(r) + 100 * unit - 0.9, NSMidY(r) - 8, 1.8, 16), 0, look(@"text"), nil);
    NSRect knob = [self knobRectFlipped:YES];
    plate(NSInsetRect(knob, 1, 1), 6, look(value > 100 ? @"gold" : @"text"), nil);
}
- (void)drawWithFrame:(NSRect)frame inView:(NSView *)v { [self drawInteriorWithFrame:frame inView:v]; }
@end
@interface QmLevel : NSSlider
@property(copy) void (^slide)(int value);
@end
@implementation QmLevel
+ (Class)cellClass { return QmRailCell.class; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e {
    if (e.clickCount == 2 && self.maxValue > 100) {
        self.doubleValue = 100;
        self.slide(100);
    } else {
        [super mouseDown:e];
    }
}
- (void)slid:(id)sender {
    int v = (int)lround(self.doubleValue);
    // An app rests at 100 %, in the middle.
    if (self.maxValue > 100 && abs(v - 100) < 3) self.doubleValue = v = 100;
    self.needsDisplay = YES;
    self.slide(v);
}
@end

// ---- The panel ----

@interface QmBar : NSPanel <NSWindowDelegate>
@end
static QmBarRead readPage;
static QmBarAct act;
static NSImage *mark;
static QmBar *panel;
static NSStatusItem *status;
static NSTimeInterval closed;
static NSTimer *timer;
// Counts what was sent to Rust. A page read before the last change is old.
static NSUInteger sent;
// Pages that are being read. The timer waits for them, or slow reads would pile up before the changes.
static int reading;
static NSString *shape;
static NSScrollView *list;
static NSMutableArray<void (^)(NSDictionary *)> *updates;

static void show(NSDictionary *next, bool rebuild);

static dispatch_queue_t queue(void) {
    static dispatch_queue_t q = dispatch_queue_create("cz.breakthepattern.quant.bar", DISPATCH_QUEUE_SERIAL);
    return q;
}
// Reads the page away from the main thread, because Core Audio may take a while.
static void fetch(void (^then)(NSDictionary *next)) {
    NSUInteger at = sent;
    reading++;
    dispatch_async(queue(), ^{
        char *raw = readPage();
        NSData *data = [NSData dataWithBytesNoCopy:raw length:strlen(raw) freeWhenDone:YES];
        NSDictionary *next = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            reading--;
            if (next && at == sent) then(next);
        });
    });
}
static void refresh(void) {
    fetch(^(NSDictionary *next) {
        // Not under an open menu or a slider that is being dragged.
        bool busy = NSEvent.pressedMouseButtons & 1 || [NSRunLoop.mainRunLoop.currentMode isEqual:NSEventTrackingRunLoopMode];
        if (!panel.isVisible) page = next;
        else if (!busy) show(next, false);
    });
}
// A drag makes many values. Only the last one of a row waits for its turn.
static void send(NSString *row, NSString *action, NSString *value) {
    if ([action isEqual:@"press"]) {
        // The same as a choice in the menu of the icon, and on the same thread.
        sent++;
        act(row.UTF8String, action.UTF8String, value.UTF8String);
        refresh();
        return;
    }
    static NSMutableDictionary<NSString *, NSString *> *waiting = [NSMutableDictionary new];
    NSString *key = [NSString stringWithFormat:@"%@\n%@", row, action];
    sent++;
    @synchronized(waiting) {
        bool queued = waiting[key] != nil;
        waiting[key] = value;
        if (queued) return;
    }
    dispatch_async(queue(), ^{
        NSString *last;
        @synchronized(waiting) {
            last = waiting[key];
            [waiting removeObjectForKey:key];
        }
        act(row.UTF8String, action.UTF8String, last.UTF8String);
        dispatch_async(dispatch_get_main_queue(), ^{ refresh(); });
    });
}
static void hide(void) {
    if (!panel.isVisible) return;
    closed = NSProcessInfo.processInfo.systemUptime;
    [timer invalidate];
    timer = nil;
    [panel orderOut:nil];
}

@implementation QmBar
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)cancelOperation:(id)sender { hide(); }
- (void)windowDidResignKey:(NSNotification *)note { hide(); }
- (void)chosen:(NSMenuItem *)item {
    NSArray *what = item.representedObject;
    if ([what[1] isEqual:@"front"]) hide();
    send(what[0], what[1], what[2]);
}
@end

// ---- Rows ----

static CGFloat rowHeight(NSDictionary *row) {
    NSString *k = row[@"k"];
    if ([k isEqual:@"app"]) return 58;
    if ([k isEqual:@"line"]) return 17;
    if ([k isEqual:@"button"]) return 44;
    if ([k isEqual:@"main"]) return 46;
    if ([k isEqual:@"note"]) {
        NSRect r = [row[@"title"] boundingRectWithSize:NSMakeSize(kInner, 400)
                                               options:NSStringDrawingUsesLineFragmentOrigin
                                            attributes:@{NSFontAttributeName : font(12, false)}];
        return ceil(r.size.height) + 14;
    }
    return 34;
}
static NSString *percent(int n) { return [NSString stringWithFormat:@"%d %%", n]; }
static void words(QmFlat *v, NSRect r, NSString *s, NSDictionary *how) {
    QmFlat *l = [[QmFlat alloc] initWithFrame:r];
    l.draw = ^(NSRect b) { write(s, b, how); };
    [v addSubview:l];
}
static QmPick *picker(NSRect r, NSString *name, NSString *id) {
    QmPick *p = [[QmPick alloc] initWithFrame:r pullsDown:NO];
    p.bordered = NO;
    p.pick = ^(NSString *value) { send(id, @"pick", value); };
    p.target = p;
    p.action = @selector(picked:);
    p.accessibilityLabel = name;
    return p;
}
static QmLevel *rail(NSRect r, double max, NSString *name, void (^slide)(int)) {
    QmLevel *s = [[QmLevel alloc] initWithFrame:r];
    s.minValue = 0;
    s.maxValue = max;
    s.continuous = YES;
    s.slide = slide;
    s.target = s;
    s.action = @selector(slid:);
    s.accessibilityLabel = name;
    return s;
}
static void setMute(QmPress *b, NSString *name, bool off) {
    b.title = page[@"words"][off ? @"unmute" : @"mute"];
    b.chosen = off;
    b.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", name, b.title];
    b.needsDisplay = YES;
}

// Builds one row and returns how to change it later.
static void (^build(QmFlat *v, NSDictionary *row))(NSDictionary *) {
    NSString *k = row[@"k"], *id = row[@"id"], *title = row[@"title"];
    CGFloat h = rowHeight(row), right = kInner - kValue;
    if ([k isEqual:@"line"]) {
        v.draw = ^(NSRect b) { plate(NSMakeRect(0, 8, b.size.width, 1), 0, look(@"rule"), nil); };
    } else if ([k isEqual:@"note"]) {
        NSTextField *l = [NSTextField wrappingLabelWithString:title];
        l.font = font(12, false);
        l.textColor = look([row[@"bad"] boolValue] ? @"red" : @"muted");
        l.frame = NSMakeRect(-2, 5, kInner + 4, h - 8);
        [v addSubview:l];
    } else if ([k isEqual:@"pick"]) {
        words(v, NSMakeRect(0, 3, 98, 28), title, style(12, false, look(@"muted")));
        QmPick *p = picker(NSMakeRect(102, 3, kInner - 102, 28), title, id);
        [v addSubview:p];
        return ^(NSDictionary *r) { [p choices:r[@"choices"] value:r[@"value"]]; };
    } else if ([k isEqual:@"level"]) {
        __block NSString *value = @"";
        QmFlat *n = [[QmFlat alloc] initWithFrame:NSMakeRect(right, 4, kValue, 26)];
        n.draw = ^(NSRect b) {
            plate(b, 8, look(@"field"), look(@"line"));
            write(value, b, style(12, true, look(@"text"), NSTextAlignmentCenter));
        };
        [v addSubview:n];
        QmPress *mute = [QmPress box:@"" frame:NSMakeRect(right - 5 - kMute, 4, kMute, 26) press:^{ send(id, @"mute", @""); }];
        [v addSubview:mute];
        QmLevel *s = rail(NSMakeRect(-7, 4, right - kMute - 4, 26), 100, title, ^(int now) {
            value = percent(now);
            n.needsDisplay = YES;
            send(id, @"level", @(now).stringValue);
        });
        [v addSubview:s];
        return ^(NSDictionary *r) {
            s.doubleValue = [r[@"value"] intValue];
            [(QmRailCell *)s.cell setMuted:[r[@"muted"] boolValue]];
            s.needsDisplay = n.needsDisplay = YES;
            value = percent([r[@"value"] intValue]);
            setMute(mute, title, [r[@"muted"] boolValue]);
            mute.enabled = ![r[@"fixed"] boolValue];
        };
    } else if ([k isEqual:@"switch"]) {
        words(v, NSMakeRect(0, 0, kInner - 50, h), title, style(13, true, look(@"text")));
        QmToggle *b = [[QmToggle alloc] initWithFrame:NSMakeRect(kInner - 34, (h - 20) / 2, 34, 20)];
        b.buttonType = NSButtonTypePushOnPushOff;
        b.bordered = NO;
        b.title = @"";
        b.flip = ^{ send(id, @"press", @""); };
        b.target = b;
        b.action = @selector(flipped:);
        b.accessibilityLabel = title;
        [v addSubview:b];
        return ^(NSDictionary *r) {
            b.state = [r[@"on"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
            b.needsDisplay = YES;
        };
    } else if ([k isEqual:@"button"] || [k isEqual:@"main"]) {
        bool main = [k isEqual:@"main"];
        void (^press)(void) = ^{
            if (![row[@"stay"] boolValue]) hide();
            send(id, @"press", @"");
        };
        QmPress *b = [QmPress title:title frame:main ? NSMakeRect(0, 2, kInner, 38) : NSMakeRect(-6, 1, kInner + 12, h - 3) press:press];
        b.boxed = main;
        if (main) b.dot = look(@"red");
        b.sub = row[@"sub"];
        b.icon = glyph(row[@"icon"]);
        b.iconSize = 18;
        b.iconX = main ? 16 : 17;
        b.textX = main ? 30 : 36;
        if (row[@"tint"]) b.tint = ink(row[@"tint"]);
        [v addSubview:b];
        if (!main) v.draw = ^(NSRect r) { plate(NSMakeRect(0, r.size.height - 1, r.size.width, 1), 0, look(@"rule"), nil); };
        return ^(NSDictionary *r) {
            b.title = r[@"title"];
            b.needsDisplay = YES;
        };
    } else if ([k isEqual:@"app"]) {
        NSImage *picture = [NSWorkspace.sharedWorkspace iconForFile:id];
        __block NSString *name = title;
        __block bool active = false;
        QmFlat *head = [[QmFlat alloc] initWithFrame:NSMakeRect(0, 2, right - kMute - 5 - 28, 26)];
        head.draw = ^(NSRect b) {
            [picture drawInRect:NSMakeRect(0, 4, 18, 18) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
            NSDictionary *how = style(13, true, look(@"text"));
            CGFloat wide = MIN([name sizeWithAttributes:how].width + 2, b.size.width - 25 - 10);
            write(name, NSMakeRect(25, 0, wide, 26), how);
            if (active) plate(NSMakeRect(25 + wide + 4, 11, 5, 5), 2.5, look(@"accent"), nil);
        };
        [v addSubview:head];
        NSMenu *menu = [NSMenu new];
        __block __weak QmPress *anchor;
        QmPress *more = [QmPress title:page[@"words"][@"more"] frame:NSMakeRect(right - kMute - 5 - 27, 3, 24, 24) press:^{
            [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, 27) inView:anchor];
        }];
        anchor = more;
        more.middle = true;
        more.icon = glyph(page[@"more"]);
        more.iconSize = 16;
        more.toolTip = more.title;
        more.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, more.title];
        [v addSubview:more];
        QmPress *mute = [QmPress box:@"" frame:NSMakeRect(right - 5 - kMute, 2, kMute, 26) press:^{ send(id, @"mute", @""); }];
        [v addSubview:mute];
        QmPress *n = [QmPress box:@"" frame:NSMakeRect(right, 2, kValue, 26) press:^{ send(id, @"level", @"100"); }];
        n.toolTip = page[@"words"][@"full"];
        [v addSubview:n];
        QmLevel *s = rail(NSMakeRect(-7, 30, kInner + 14, 22), 200, title, ^(int value) {
            n.title = percent(value);
            send(id, @"level", @(value).stringValue);
        });
        s.toolTip = page[@"words"][@"twice"];
        [v addSubview:s];
        __block NSArray *listed;
        return ^(NSDictionary *r) {
            int value = [r[@"value"] intValue];
            bool off = [r[@"muted"] boolValue];
            s.doubleValue = value;
            [(QmRailCell *)s.cell setMuted:off];
            [(QmRailCell *)s.cell setBoost:[r[@"active"] boolValue] && !off];
            s.needsDisplay = YES;
            n.title = percent(value);
            n.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, n.title];
            setMute(mute, title, off);
            active = [r[@"active"] boolValue];
            NSArray *now = @[ r[@"choices"], r[@"route"] ];
            if (![now isEqual:listed]) {
                listed = now;
                name = title;
                [menu removeAllItems];
                [menu addItem:[NSMenuItem sectionHeaderWithTitle:page[@"words"][@"route"]]];
                auto add = ^(NSString *text, NSString *action, NSString *value) {
                    NSMenuItem *m = [[NSMenuItem alloc] initWithTitle:text action:@selector(chosen:) keyEquivalent:@""];
                    m.representedObject = @[ id, action, value ];
                    m.target = panel;
                    [menu addItem:m];
                    return m;
                };
                for (NSArray *c in r[@"choices"]) {
                    bool on = [c[0] isEqual:r[@"route"]];
                    add(c[1], @"route", c[0]).state = on ? NSControlStateValueOn : NSControlStateValueOff;
                    if (on && [c[0] length]) name = [NSString stringWithFormat:@"%@ → %@", title, c[1]];
                }
                [menu addItem:NSMenuItem.separatorItem];
                add(page[@"words"][@"reset"], @"reset", @"");
                add(page[@"words"][@"front"], @"front", @"");
            }
            head.toolTip = name;
            head.needsDisplay = YES;
        };
    }
    return ^(NSDictionary *) {};
}

// What decides about the layout. The same shape only gets new values.
static NSString *shapeOf(NSDictionary *p) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@|%@|%@|%@|%d", p[@"tab"], p[@"heading"], [p[@"words"] description], [p[@"colors"] description], p[@"state"] != NSNull.null];
    for (NSDictionary *r in p[@"rows"]) {
        [s appendFormat:@"\n%@|%@", r[@"k"], r[@"id"] ?: @""];
        if ([r[@"k"] isEqual:@"note"]) [s appendString:r[@"title"]];
    }
    return s;
}
static QmPress *sideRow(QmFlat *to, CGFloat y, NSArray *what, void (^press)(void)) {
    QmPress *b = [QmPress title:what[1] frame:NSMakeRect(7, y, kSide - 14, kPitch - 1) press:press];
    b.icon = glyph(what[0]);
    b.iconSize = 16;
    b.iconX = 16;
    b.textX = 32;
    [to addSubview:b];
    return b;
}
static void fill(QmFlat *all, CGFloat height) {
    [all.subviews.copy makeObjectsPerformSelector:@selector(removeFromSuperview)];
    all.draw = ^(NSRect b) {
        [look(@"bg") setFill];
        NSRectFillUsingOperation(NSMakeRect(kSide, 0, b.size.width - kSide, b.size.height), NSCompositingOperationSourceOver);
        [look(@"side") setFill];
        NSRectFillUsingOperation(NSMakeRect(0, 0, kSide, b.size.height), NSCompositingOperationSourceOver);
        plate(NSMakeRect(kSide, 0, 1, b.size.height), 0, look(@"rule"), nil);
        [look(@"line") setStroke];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:9.5 yRadius:9.5] stroke];
        [mark drawInRect:NSMakeRect(15, 12, 21, 21) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        write(@"QUANT", NSMakeRect(45, 0, 70, kHead), @{NSFontAttributeName : [NSFont fontWithName:@"HelveticaNeue-Bold" size:16.6] ?: font(16, true), NSForegroundColorAttributeName : look(@"text")});
    };
    NSArray *tabs = page[@"tabs"];
    for (NSUInteger i = 0; i < tabs.count; i++) {
        QmPress *b = sideRow(all, kHead + i * kPitch, tabs[i], ^{ send(@"tabs", @"tab", @(i).stringValue); });
        b.chosen = [page[@"tab"] unsignedIntegerValue] == i;
    }
    updates = [NSMutableArray new];
    NSArray *foot = page[@"foot"];
    CGFloat y = height - 6 - foot.count * kPitch;
    for (NSUInteger i = 0; i < foot.count; i++)
        sideRow(all, y + i * kPitch, @[ foot[i][1], foot[i][2] ], ^{
            hide();
            send(foot[i][0], @"press", @"");
        });
    if (page[@"state"] != NSNull.null) {
        // What runs now, as in the window. It leads to the page with recording.
        QmFlat *pill = [[QmFlat alloc] initWithFrame:NSMakeRect(7, y - 31, kSide - 14, 25)];
        pill.draw = ^(NSRect b) {
            NSArray *state = page[@"state"];
            if ((id)state == NSNull.null) return;
            NSColor *c = look(state[0]);
            plate(b, 7, [c colorWithAlphaComponent:0.12], nil);
            plate(NSMakeRect(9, 9.5, 6, 6), 3, c, nil);
            write(state[1], NSMakeRect(18, 0, b.size.width - 22, 25), style(11.5, true, c, NSTextAlignmentCenter));
        };
        [all addSubview:pill];
    }

    CGFloat x = kSide + 14;
    words(all, NSMakeRect(x, 0, kInner - 34, kHead), page[@"heading"], style(16.5, true, look(@"text")));
    QmPress *open = [QmPress title:page[@"open"][2] frame:NSMakeRect(kWidth - 38, 10, 26, 26) press:^{
        hide();
        send(page[@"open"][0], @"press", @"");
    }];
    open.middle = true;
    open.icon = glyph(page[@"open"][1]);
    open.iconSize = 15;
    open.toolTip = open.title;
    [all addSubview:open];

    QmFlat *rows = [[QmFlat alloc] initWithFrame:NSZeroRect];
    CGFloat at = 2;
    for (NSDictionary *row in page[@"rows"]) {
        QmFlat *v = [[QmFlat alloc] initWithFrame:NSMakeRect(14, at, kInner, rowHeight(row))];
        void (^update)(NSDictionary *) = build(v, row);
        update(row);
        [updates addObject:update];
        [rows addSubview:v];
        at += rowHeight(row);
    }
    [rows setFrameSize:NSMakeSize(kWidth - kSide - 2, at + 10)];
    list = [[NSScrollView alloc] initWithFrame:NSMakeRect(kSide + 1, kHead, kWidth - kSide - 2, height - kHead - 1)];
    list.drawsBackground = NO;
    list.scrollerStyle = NSScrollerStyleOverlay;
    list.hasVerticalScroller = YES;
    list.verticalScrollElasticity = NSScrollElasticityAutomatic;
    list.automaticallyAdjustsContentInsets = NO;
    list.documentView = rows;
    [all addSubview:list];
}
static void show(NSDictionary *next, bool rebuild) {
    NSNumber *before = page[@"tab"];
    page = next;
    NSString *now = shapeOf(page);
    if (!rebuild && [now isEqual:shape]) {
        NSArray *rows = page[@"rows"];
        for (NSUInteger i = 0; i < rows.count; i++) updates[i](rows[i]);
        panel.contentView.needsDisplay = YES;
        for (NSView *v in panel.contentView.subviews) v.needsDisplay = YES;
        return;
    }
    // The list of apps may change while the user is somewhere in the middle of it.
    NSPoint at = [before isEqual:page[@"tab"]] ? list.contentView.bounds.origin : NSZeroPoint;
    shape = now;
    NSStatusBarButton *button = status.button;
    NSRect icon = [button.window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
    NSRect screen = (button.window.screen ?: NSScreen.mainScreen).visibleFrame;
    CGFloat top = MIN(NSMinY(icon), NSMaxY(screen)) - 6, height = MIN(kHeight, top - NSMinY(screen) - 8);
    CGFloat x = MAX(NSMinX(screen) + 8, MIN(NSMidX(icon) - kWidth / 2, NSMaxX(screen) - kWidth - 8));
    [panel setFrame:NSMakeRect(x, top - height, kWidth, height) display:NO];
    fill((QmFlat *)panel.contentView, height);
    qm_window_glass((intptr_t)(__bridge void *)panel, [page[@"glass"] boolValue], [page[@"shade"] unsignedIntValue]);
    if (at.y > 0) [list.documentView scrollPoint:at];
    [panel invalidateShadow];
    [panel display];
}
static void prepare(const uint8_t *logo, int size) {
    if (panel) return;
    mark = [[NSImage alloc] initWithData:[NSData dataWithBytes:logo length:size]];
    panel = [[QmBar alloc] initWithContentRect:NSMakeRect(0, 0, kWidth, kHeight)
                                     styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                       backing:NSBackingStoreBuffered
                                         defer:NO];
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorTransient;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    panel.contentView = [QmFlat new];
    // As the main window: the frame too, because the glass lies in it.
    for (NSView *v in @[ panel.contentView, panel.contentView.superview ]) {
        v.wantsLayer = YES;
        v.layer.cornerRadius = 10;
        v.layer.masksToBounds = YES;
    }
    panel.delegate = panel;
    // A click in another app closes it, also when the panel does not have the keyboard.
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown handler:^(NSEvent *) { hide(); }];
}
static void reveal(void) {
    // For checks beside the work of the user: behind other windows, without the keyboard.
    if (getenv("QUANT_QUIET")) {
        panel.level = NSNormalWindowLevel - 1;
        [panel orderBack:nil];
    } else {
        [panel makeKeyAndOrderFront:nil];
    }
    [timer invalidate];
    timer = [NSTimer scheduledTimerWithTimeInterval:0.7 repeats:YES block:^(NSTimer *) {
        if (!reading) refresh();
    }];
}
// Once at the start, so that the first click finds a finished panel. `item` is the NSStatusItem.
extern "C" void qm_bar_prepare(void *item, const uint8_t *logo, int size, QmBarRead read, QmBarAct change) {
    prepare(logo, size);
    status = (__bridge NSStatusItem *)item;
    readPage = read;
    act = change;
    fetch(^(NSDictionary *next) {
        if (!panel.isVisible) show(next, true);
    });
}
// A click on the icon.
extern "C" void qm_bar_toggle(void) {
    if (!panel) return;
    if (panel.isVisible) return hide();
    // The press on the icon has just closed it.
    if (NSProcessInfo.processInfo.systemUptime - closed < 0.35) return;
    if (!page) {
        fetch(^(NSDictionary *next) {
            show(next, true);
            reveal();
        });
        return;
    }
    // The last page at once, because Core Audio may take a while. The new values follow.
    show(page, true);
    reveal();
    refresh();
}
