// The panel under the menu bar icon. It is native, because the main window does not draw while it is
// hidden, and it takes the keyboard without bringing QUANT to the front.
// Rust describes the page as JSON rows and gets every change back as (row, action, value).
#import "common.h"

typedef char *(*QmBarRead)(void);
typedef void (*QmBarAct)(const char *row, const char *action, const char *value);

static const CGFloat kWidth = 332, kArrow = 9, kMargin = 12, kPad = 10, kInner = kWidth - 2 * kMargin - 2 * kPad;
static const CGFloat kAppLeft = 40, kRoute = 112;

static NSColor *white(CGFloat a) { return [NSColor colorWithWhite:1 alpha:a]; }
static NSColor *accent = NSColor.controlAccentColor;
// An SF Symbol, or an icon of QUANT as SVG.
static NSImage *symbol(NSString *name, CGFloat size) {
    if ([name hasPrefix:@"<svg"]) {
        NSImage *image = [[NSImage alloc] initWithData:[name dataUsingEncoding:NSUTF8StringEncoding]];
        image.size = NSMakeSize(size + 5, size + 5);
        [image setTemplate:YES];
        return image;
    }
    return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]
        imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]];
}
static NSTextField *label(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:s ?: @""];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.lineBreakMode = NSLineBreakByTruncatingMiddle;
    return l;
}

// ---- Controls ----

@interface QmFlat : NSView
@end
@implementation QmFlat
- (BOOL)isFlipped { return YES; }
@end

// A row of a list: every icon in the middle of the same column, every title at the same edge.
@interface QmRowCell : NSButtonCell
@end
@implementation QmRowCell
- (void)drawImage:(NSImage *)image withFrame:(NSRect)r inView:(NSView *)v {
    r.origin.x = 21 - r.size.width / 2;
    [super drawImage:image withFrame:r inView:v];
}
- (NSRect)drawTitle:(NSAttributedString *)title withFrame:(NSRect)r inView:(NSView *)v {
    r.origin.x = 40;
    r.size.width = v.bounds.size.width - 48;
    return [super drawTitle:title withFrame:r inView:v];
}
@end

// A flat button that lights up under the mouse.
@interface QmPress : NSButton
@property(copy) void (^press)(void);
@property(nonatomic) CGFloat rest;
@end
@implementation QmPress
+ (QmPress *)symbol:(NSString *)name size:(CGFloat)size title:(NSString *)title rest:(CGFloat)rest press:(void (^)(void))press {
    return [[QmPress new] symbol:name size:size title:title rest:rest press:press];
}
- (QmPress *)symbol:(NSString *)name size:(CGFloat)size title:(NSString *)title rest:(CGFloat)rest press:(void (^)(void))press {
    QmPress *b = self;
    b.bordered = NO;
    b.title = title ?: @"";
    b.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    if (name.length) b.image = symbol(name, size);
    b.imagePosition = !name.length ? NSNoImage : title.length ? NSImageLeading : NSImageOnly;
    b.imageHugsTitle = YES;
    b.contentTintColor = white(0.72);
    b.wantsLayer = YES;
    b.layer.cornerRadius = 8;
    b.rest = rest;
    b.press = press;
    b.target = b;
    b.action = @selector(pressed:);
    [b addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                    options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                      owner:b
                                                   userInfo:nil]];
    return b;
}
- (void)setRest:(CGFloat)rest {
    _rest = rest;
    self.layer.backgroundColor = white(rest).CGColor;
}
- (void)mouseEntered:(NSEvent *)e { self.layer.backgroundColor = white(self.rest + 0.07).CGColor; }
- (void)mouseExited:(NSEvent *)e { self.layer.backgroundColor = white(self.rest).CGColor; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)pressed:(id)sender { self.press(); }
@end

@interface QmPick : NSPopUpButton
@property(copy) void (^pick)(NSString *value);
@end
@implementation QmPick
+ (QmPick *)pick:(void (^)(NSString *))pick {
    QmPick *p = [[QmPick alloc] initWithFrame:NSZeroRect pullsDown:NO];
    p.controlSize = NSControlSizeSmall;
    p.font = [NSFont systemFontOfSize:12];
    p.pick = pick;
    p.target = p;
    p.action = @selector(picked:);
    [p.cell setLineBreakMode:NSLineBreakByTruncatingTail];
    return p;
}
- (void)choices:(NSArray *)list value:(NSString *)value {
    [self removeAllItems];
    for (NSArray *c in list) {
        // addItemWithTitle: would drop a second device of the same name.
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:c[1] action:nil keyEquivalent:@""];
        item.representedObject = c[0];
        [self.menu addItem:item];
        if ([c[0] isEqual:value]) [self selectItem:item];
    }
}
- (void)picked:(id)sender { self.pick(self.selectedItem.representedObject); }
@end

@interface QmToggle : NSSwitch
@property(copy) void (^flip)(void);
@end
@implementation QmToggle
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)flipped:(id)sender { self.flip(); }
@end

// ---- The panel ----

@interface QmBar : NSPanel <NSWindowDelegate>
@end

@interface QmBubble : QmFlat
@property CGFloat arrow;
@end
@implementation QmBubble
- (void)drawRect:(NSRect)dirty {
    NSRect r = NSInsetRect(self.bounds, 0.5, 0.5);
    r.origin.y += kArrow;
    r.size.height -= kArrow;
    CGFloat x = self.arrow, y = NSMinY(r), c = 16;
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(NSMinX(r) + c, y)];
    [p lineToPoint:NSMakePoint(x - 13, y)];
    [p curveToPoint:NSMakePoint(x, y - kArrow) controlPoint1:NSMakePoint(x - 6, y) controlPoint2:NSMakePoint(x - 4, y - kArrow)];
    [p curveToPoint:NSMakePoint(x + 13, y) controlPoint1:NSMakePoint(x + 4, y - kArrow) controlPoint2:NSMakePoint(x + 6, y)];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), y) toPoint:NSMakePoint(NSMaxX(r), NSMaxY(r)) radius:c];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), NSMaxY(r)) toPoint:NSMakePoint(NSMinX(r), NSMaxY(r)) radius:c];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), NSMaxY(r)) toPoint:NSMakePoint(NSMinX(r), y) radius:c];
    [p appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), y) toPoint:NSMakePoint(NSMaxX(r), y) radius:c];
    [p closePath];
    [[NSColor colorWithRed:0.075 green:0.075 blue:0.086 alpha:1] setFill];
    [p fill];
    [white(0.16) setStroke];
    [p stroke];
}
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
static NSDictionary *page;
static NSString *shape;
static NSMutableArray<void (^)(NSDictionary *)> *updates;

static void show(NSDictionary *next, bool rebuild);

static dispatch_queue_t queue(void) {
    static dispatch_queue_t q = dispatch_queue_create("cz.breakthepattern.quant.bar", DISPATCH_QUEUE_SERIAL);
    return q;
}
static void refresh(void) {
    NSUInteger at = sent;
    dispatch_async(queue(), ^{
        char *raw = readPage();
        NSData *data = [NSData dataWithBytesNoCopy:raw length:strlen(raw) freeWhenDone:YES];
        NSDictionary *next = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            // Not under an open menu or a slider that is being dragged.
            bool busy = NSEvent.pressedMouseButtons & 1 || [NSRunLoop.mainRunLoop.currentMode isEqual:NSEventTrackingRunLoopMode];
            if (next && panel.isVisible && at == sent && !busy) show(next, false);
        });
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
@end

@interface QmLevel : NSSlider
@property(copy) void (^slide)(int value);
@end
@implementation QmLevel
+ (QmLevel *)max:(double)max slide:(void (^)(int))slide {
    QmLevel *s = [QmLevel new];
    s.minValue = 0;
    s.maxValue = max;
    s.controlSize = NSControlSizeSmall;
    s.continuous = YES;
    s.slide = slide;
    s.target = s;
    s.action = @selector(slid:);
    return s;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)slid:(id)sender {
    int v = (int)lround(self.doubleValue);
    // An app rests at 100 %, in the middle.
    if (self.maxValue > 100 && abs(v - 100) < 3) self.doubleValue = v = 100;
    self.slide(v);
}
@end

// ---- Rows ----

static CGFloat rowHeight(NSDictionary *row) {
    NSString *k = row[@"k"];
    if ([k isEqual:@"app"]) return 55;
    if ([k isEqual:@"line"]) return 15;
    if ([k isEqual:@"button"]) return 38;
    if ([k isEqual:@"note"]) {
        NSRect r = [row[@"title"] boundingRectWithSize:NSMakeSize(kInner - 4, 400)
                                               options:NSStringDrawingUsesLineFragmentOrigin
                                            attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:11.5]}];
        return ceil(r.size.height) + 14;
    }
    return 30;
}
static void iconAt(NSView *to, NSString *name, NSRect r) {
    NSImageView *i = [NSImageView imageViewWithImage:symbol(name, 13)];
    i.contentTintColor = white(0.6);
    i.frame = r;
    [to addSubview:i];
}
static NSString *percent(int n) { return [NSString stringWithFormat:@"%d %%", n]; }

// Builds one row and returns how to change it later.
static void (^build(NSView *v, NSDictionary *row))(NSDictionary *) {
    NSString *k = row[@"k"], *id = row[@"id"], *title = row[@"title"];
    NSDictionary *words = page[@"words"];
    CGFloat h = rowHeight(row);
    if ([k isEqual:@"line"]) {
        QmFlat *line = [[QmFlat alloc] initWithFrame:NSMakeRect(0, 7, kInner, 1)];
        line.wantsLayer = YES;
        line.layer.backgroundColor = white(0.14).CGColor;
        [v addSubview:line];
    } else if ([k isEqual:@"note"]) {
        NSTextField *l = [NSTextField wrappingLabelWithString:title];
        l.font = [NSFont systemFontOfSize:11.5];
        l.textColor = [row[@"bad"] boolValue] ? NSColor.systemRedColor : white(0.55);
        l.frame = NSMakeRect(2, 5, kInner - 4, h - 8);
        [v addSubview:l];
    } else if ([k isEqual:@"pick"]) {
        iconAt(v, row[@"icon"], NSMakeRect(0, 5, 20, 20));
        NSTextField *l = label(title, 12.5, NSFontWeightMedium, white(0.72));
        l.frame = NSMakeRect(27, 7, 112, 17);
        [v addSubview:l];
        QmPick *p = [QmPick pick:^(NSString *value) { send(id, @"pick", value); }];
        p.frame = NSMakeRect(142, 4, kInner - 142, 22);
        p.accessibilityLabel = title;
        [v addSubview:p];
        return ^(NSDictionary *r) { [p choices:r[@"choices"] value:r[@"value"]]; };
    } else if ([k isEqual:@"level"]) {
        QmPress *mute = [QmPress symbol:row[@"icon"] size:13 title:nil rest:0 press:^{ send(id, @"mute", @""); }];
        mute.frame = NSMakeRect(-2, 3, 24, 24);
        [v addSubview:mute];
        NSTextField *n = label(@"", 12, NSFontWeightMedium, white(0.6));
        n.alignment = NSTextAlignmentRight;
        n.frame = NSMakeRect(kInner - 46, 7, 46, 16);
        [v addSubview:n];
        QmLevel *s = [QmLevel max:100 slide:^(int value) {
            n.stringValue = percent(value);
            send(id, @"level", @(value).stringValue);
        }];
        s.frame = NSMakeRect(27, 5, kInner - 27 - 52, 20);
        s.accessibilityLabel = title;
        [v addSubview:s];
        return ^(NSDictionary *r) {
            bool off = [r[@"muted"] boolValue];
            s.doubleValue = [r[@"value"] intValue];
            s.trackFillColor = off ? white(0.35) : accent;
            n.stringValue = percent([r[@"value"] intValue]);
            mute.image = symbol(off ? r[@"off"] : r[@"icon"], 13);
            mute.toolTip = words[off ? @"unmute" : @"mute"];
            mute.accessibilityLabel = mute.toolTip;
            mute.enabled = ![r[@"fixed"] boolValue];
        };
    } else if ([k isEqual:@"switch"]) {
        NSTextField *l = label(title, 12.5, NSFontWeightMedium, white(0.72));
        l.frame = NSMakeRect(2, 7, kInner - 60, 17);
        [v addSubview:l];
        QmToggle *b = [QmToggle new];
        b.controlSize = NSControlSizeSmall;
        b.flip = ^{ send(id, @"press", @""); };
        b.target = b;
        b.action = @selector(flipped:);
        [b sizeToFit];
        [b setFrameOrigin:NSMakePoint(kInner - b.frame.size.width, (h - b.frame.size.height) / 2)];
        b.accessibilityLabel = title;
        [v addSubview:b];
        return ^(NSDictionary *r) { b.state = [r[@"on"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff; };
    } else if ([k isEqual:@"button"]) {
        QmPress *b = [QmPress new];
        b.cell = [QmRowCell new];
        [b symbol:row[@"icon"] size:13 title:title rest:0.05 press:^{
            if (![row[@"stay"] boolValue]) hide();
            send(id, @"press", @"");
        }];
        b.alignment = NSTextAlignmentLeft;
        b.frame = NSMakeRect(0, 2, kInner, 33);
        [v addSubview:b];
        return ^(NSDictionary *r) {
            b.title = r[@"title"];
            b.image = symbol(r[@"icon"], 13);
            b.contentTintColor = [r[@"on"] boolValue] ? accent : white(0.85);
        };
    } else if ([k isEqual:@"app"]) {
        NSImageView *icon = [NSImageView imageViewWithImage:[NSWorkspace.sharedWorkspace iconForFile:id]];
        icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        icon.frame = NSMakeRect(0, 11, 30, 30);
        [v addSubview:icon];
        QmFlat *dot = [[QmFlat alloc] initWithFrame:NSMakeRect(23, 33, 8, 8)];
        dot.wantsLayer = YES;
        dot.layer.cornerRadius = 4;
        dot.layer.backgroundColor = NSColor.systemGreenColor.CGColor;
        [v addSubview:dot];
        NSTextField *name = label(title, 12.5, NSFontWeightSemibold, white(0.92));
        name.frame = NSMakeRect(kAppLeft, 6, kInner - kRoute - kAppLeft - 28, 17);
        name.toolTip = title;
        [v addSubview:name];
        NSMenu *menu = [NSMenu new];
        __block __weak QmPress *anchor;
        QmPress *more = [QmPress symbol:@"ellipsis" size:12 title:nil rest:0 press:^{
            [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, 24) inView:anchor];
        }];
        anchor = more;
        for (NSArray *item in @[ @[ words[@"reset"], @"reset" ], @[ words[@"front"], @"front" ] ]) {
            NSMenuItem *m = [[NSMenuItem alloc] initWithTitle:item[0] action:@selector(chosen:) keyEquivalent:@""];
            m.representedObject = @[ id, item[1] ];
            m.target = panel;
            [menu addItem:m];
        }
        more.toolTip = words[@"more"];
        more.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, words[@"more"]];
        more.frame = NSMakeRect(kInner - kRoute - 27, 3, 22, 22);
        [v addSubview:more];
        QmPick *route = [QmPick pick:^(NSString *value) { send(id, @"route", value); }];
        route.frame = NSMakeRect(kInner - kRoute, 3, kRoute, 22);
        route.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, words[@"route"]];
        [v addSubview:route];
        NSTextField *n = label(@"", 12, NSFontWeightMedium, white(0.6));
        n.alignment = NSTextAlignmentRight;
        n.frame = NSMakeRect(kInner - 98, 31, 48, 16);
        [v addSubview:n];
        NSColor *boost = [NSColor colorWithRed:1 green:0.64 blue:0.2 alpha:1];
        __block __weak QmLevel *bar;
        void (^paint)(int, bool) = ^(int value, bool off) {
            n.stringValue = percent(value);
            n.textColor = value > 100 ? boost : white(0.6);
            bar.trackFillColor = off ? white(0.35) : value > 100 ? boost : accent;
        };
        QmLevel *s = [QmLevel max:200 slide:^(int value) {
            paint(value, false);
            send(id, @"level", @(value).stringValue);
        }];
        bar = s;
        s.frame = NSMakeRect(kAppLeft, 29, kInner - kAppLeft - 102, 20);
        s.accessibilityLabel = title;
        [v addSubview:s];
        QmPress *back = [QmPress symbol:@"arrow.counterclockwise" size:11 title:nil rest:0 press:^{ send(id, @"level", @"100"); }];
        back.contentTintColor = boost;
        back.toolTip = back.accessibilityLabel = @"100 %";
        back.frame = NSMakeRect(kInner - 48, 28, 22, 22);
        [v addSubview:back];
        QmPress *mute = [QmPress symbol:@"speaker.wave.2" size:12 title:nil rest:0 press:^{ send(id, @"mute", @""); }];
        mute.frame = NSMakeRect(kInner - 24, 28, 24, 22);
        [v addSubview:mute];
        return ^(NSDictionary *r) {
            int value = [r[@"value"] intValue];
            bool off = [r[@"muted"] boolValue];
            s.doubleValue = value;
            paint(value, off);
            dot.hidden = ![r[@"active"] boolValue];
            back.hidden = value == 100;
            [route choices:r[@"choices"] value:r[@"route"]];
            mute.image = symbol(off ? @"speaker.slash.fill" : @"speaker.wave.2", 12);
            mute.toolTip = words[off ? @"unmute" : @"mute"];
            mute.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, mute.toolTip];
        };
    }
    return ^(NSDictionary *) {};
}

@interface QmBar (Menu)
- (void)chosen:(NSMenuItem *)item;
@end
@implementation QmBar (Menu)
- (void)chosen:(NSMenuItem *)item {
    NSArray *what = item.representedObject;
    if ([what[1] isEqual:@"front"]) hide();
    send(what[0], what[1], @"");
}
@end

// What decides about the layout. The same shape only gets new values.
static NSString *shapeOf(NSDictionary *p) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@|%@", p[@"tab"], p[@"heading"]];
    for (NSDictionary *r in p[@"rows"]) {
        [s appendFormat:@"\n%@|%@", r[@"k"], r[@"id"] ?: @""];
        if ([r[@"k"] isEqual:@"note"]) [s appendString:r[@"title"]];
    }
    return s;
}
static QmFlat *box(NSRect r, CGFloat radius) {
    QmFlat *b = [[QmFlat alloc] initWithFrame:r];
    b.wantsLayer = YES;
    b.layer.cornerRadius = radius;
    b.layer.backgroundColor = white(0.045).CGColor;
    b.layer.borderColor = white(0.1).CGColor;
    b.layer.borderWidth = 1;
    return b;
}
// The whole page for a screen with `room` points below the menu bar.
static QmBubble *content(CGFloat room) {
    QmBubble *all = [[QmBubble alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 0)];
    CGFloat y = kArrow + 16, wide = kWidth - 2 * kMargin;
    NSImageView *logo = [NSImageView imageViewWithImage:mark];
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    logo.frame = NSMakeRect((kWidth - 34) / 2, y, 34, 34);
    [all addSubview:logo];
    y += 34 + 14;

    NSArray *tabs = page[@"tabs"];
    QmFlat *strip = box(NSMakeRect(kMargin, y, wide, 38), 11);
    CGFloat each = (wide - 8) / tabs.count;
    for (NSUInteger i = 0; i < tabs.count; i++) {
        bool on = [page[@"tab"] unsignedIntegerValue] == i;
        QmPress *b = [QmPress symbol:tabs[i][0] size:14 title:nil rest:0 press:^{ send(@"tabs", @"tab", @(i).stringValue); }];
        b.frame = NSMakeRect(4 + i * each, 4, each, 30);
        b.toolTip = b.accessibilityLabel = tabs[i][1];
        if (on) {
            b.contentTintColor = accent;
            b.rest = 0.1;
        }
        [strip addSubview:b];
    }
    [all addSubview:strip];
    y += 38 + 13;

    NSTextField *heading = label([page[@"heading"] uppercaseString], 11, NSFontWeightBold, white(0.5));
    heading.frame = NSMakeRect(kMargin + 1, y, wide, 15);
    [all addSubview:heading];
    y += 15 + 7;

    updates = [NSMutableArray new];
    QmFlat *rows = [[QmFlat alloc] initWithFrame:NSMakeRect(0, 0, wide, 0)];
    CGFloat at = 6;
    for (NSDictionary *row in page[@"rows"]) {
        QmFlat *v = [[QmFlat alloc] initWithFrame:NSMakeRect(kPad, at, kInner, rowHeight(row))];
        void (^update)(NSDictionary *) = build(v, row);
        update(row);
        [updates addObject:update];
        [rows addSubview:v];
        at += rowHeight(row);
    }
    at += 6;
    [rows setFrameSize:NSMakeSize(wide, at)];
    const CGFloat foot = 11 + 30 + 13;
    CGFloat shown = MIN(at, MAX(120, room - y - foot));
    QmFlat *card = box(NSMakeRect(kMargin, y, wide, shown), 11);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 1, wide, shown - 2)];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = at > shown;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    scroll.verticalScrollElasticity = at > shown ? NSScrollElasticityAllowed : NSScrollElasticityNone;
    scroll.documentView = rows;
    [card addSubview:scroll];
    [all addSubview:card];
    y += shown + 11;

    NSArray *feet = page[@"foot"];
    CGFloat w = (wide - 8 * (feet.count - 1)) / feet.count;
    for (NSUInteger i = 0; i < feet.count; i++) {
        NSArray *f = feet[i];
        QmPress *b = [QmPress symbol:f[1] size:12 title:f[2] rest:0.045 press:^{
            hide();
            send(f[0], @"press", @"");
        }];
        b.frame = NSMakeRect(kMargin + i * (w + 8), y, w, 30);
        b.layer.borderColor = white(0.1).CGColor;
        b.layer.borderWidth = 1;
        [all addSubview:b];
    }
    [all setFrameSize:NSMakeSize(kWidth, y + 30 + 13)];
    return all;
}
static void show(NSDictionary *next, bool rebuild) {
    page = next;
    NSArray *c = page[@"accent"];
    accent = [NSColor colorWithSRGBRed:[c[0] doubleValue] / 255 green:[c[1] doubleValue] / 255 blue:[c[2] doubleValue] / 255 alpha:1];
    NSString *now = shapeOf(page);
    if (!rebuild && [now isEqual:shape]) {
        NSArray *rows = page[@"rows"];
        for (NSUInteger i = 0; i < rows.count; i++) updates[i](rows[i]);
        return;
    }
    // The list may change while the user is somewhere in the middle of it.
    NSScrollView *old = panel.contentView.subviews.count > 3 ? panel.contentView.subviews[3].subviews.firstObject : nil;
    NSPoint at = [shape componentsSeparatedByString:@"\n"].firstObject.length && [[shape componentsSeparatedByString:@"\n"].firstObject isEqual:[now componentsSeparatedByString:@"\n"].firstObject]
                     ? old.contentView.bounds.origin
                     : NSZeroPoint;
    shape = now;
    NSStatusBarButton *button = status.button;
    NSRect icon = [button.window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
    NSRect screen = (button.window.screen ?: NSScreen.mainScreen).visibleFrame;
    CGFloat top = MIN(NSMinY(icon), NSMaxY(screen)) - 1;
    QmBubble *view = content(top - NSMinY(screen) - 8);
    CGFloat x = MAX(NSMinX(screen) + 8, MIN(NSMidX(icon) - kWidth / 2, NSMaxX(screen) - kWidth - 8));
    view.arrow = MAX(34, MIN(NSMidX(icon) - x, kWidth - 34));
    [panel setFrame:NSMakeRect(x, top - view.frame.size.height, kWidth, view.frame.size.height) display:NO];
    panel.contentView = view;
    [panel makeFirstResponder:nil];
    NSScrollView *scroll = view.subviews[3].subviews.firstObject;
    if (at.y > 0) [scroll.documentView scrollPoint:at];
    [panel invalidateShadow];
    [panel display];
}
static void prepare(const uint8_t *logo, int size) {
    if (panel) return;
    mark = [[NSImage alloc] initWithData:[NSData dataWithBytes:logo length:size]];
    panel = [[QmBar alloc] initWithContentRect:NSMakeRect(0, 0, kWidth, 100)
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
    panel.delegate = panel;
    // A click in another app closes it, also when the panel does not have the keyboard.
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown handler:^(NSEvent *) { hide(); }];
}
// A click on the icon. `item` is the NSStatusItem.
extern "C" void qm_bar_toggle(void *item, const uint8_t *logo, int size, QmBarRead read, QmBarAct change) {
    if (panel.isVisible) return hide();
    // The press on the icon has just closed it.
    if (NSProcessInfo.processInfo.systemUptime - closed < 0.35) return;
    prepare(logo, size);
    status = (__bridge NSStatusItem *)item;
    readPage = read;
    act = change;
    NSUInteger at = ++sent;
    dispatch_async(queue(), ^{
        char *raw = readPage();
        NSData *data = [NSData dataWithBytesNoCopy:raw length:strlen(raw) freeWhenDone:YES];
        NSDictionary *next = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!next || at != sent) return;
            show(next, true);
            // For checks beside the work of the user: behind other windows, without the keyboard.
            if (getenv("QUANT_QUIET")) {
                panel.level = NSNormalWindowLevel - 1;
                [panel orderBack:nil];
            } else {
                [panel makeKeyAndOrderFront:nil];
            }
            timer = [NSTimer scheduledTimerWithTimeInterval:0.7 repeats:YES block:^(NSTimer *) { refresh(); }];
        });
    });
}
