#import "common.h"
#include <libproc.h>
#include <vector>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>

// Colour matrix over a whole display: a click-through window whose backdrop layer filters what is
// behind it. CABackdropLayer and CAFilter are private classes without entitlements; the window server
// drops the window when the process ends, so the effect can never outlive QUANT.
typedef struct {
    float v[20];
} QmMatrix;

static NSMutableDictionary<NSNumber *, NSWindow *> *filters;

static id makeFilter(const float *m) {
    Class type = NSClassFromString(@"CAFilter");
    SEL make = NSSelectorFromString(@"filterWithType:");
    if (![type respondsToSelector:make]) return nil;
    id (*call)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))[type methodForSelector:make];
    id filter = call(type, make, @"colorMatrix");
    QmMatrix value;
    memcpy(value.v, m, sizeof value.v);
    [filter setValue:[NSValue valueWithBytes:&value objCType:"{CAColorMatrix=ffffffffffffffffffff}"]
              forKey:@"inputColorMatrix"];
    return filter;
}

extern "C" bool qm_filter_available() { return NSClassFromString(@"CABackdropLayer") && NSClassFromString(@"CAFilter"); }

// matrix: 4 rows (output R, G, B, A) of 5 columns (input R, G, B, A, bias). NULL removes the filter.
extern "C" bool qm_filter(uint32_t display, const float *matrix) {
    if (!qm_filter_available()) return false;
    QmMatrix copy = {};
    if (matrix) memcpy(copy.v, matrix, sizeof copy.v);
    bool on = matrix != nullptr;
    onMain(^{
        if (!filters) filters = [NSMutableDictionary new];
        NSWindow *window = filters[@(display)];
        NSScreen *screen = nil;
        for (NSScreen *s in NSScreen.screens)
            if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display) screen = s;
        if (!on || !screen) {
            [window orderOut:nil];
            [filters removeObjectForKey:@(display)];
            return;
        }
        if (!window) {
            window = [[NSWindow alloc] initWithContentRect:screen.frame
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
            window.releasedWhenClosed = NO;
            window.opaque = NO;
            window.backgroundColor = NSColor.clearColor;
            window.hasShadow = NO;
            window.ignoresMouseEvents = YES;
            window.level = NSScreenSaverWindowLevel + 1;
            window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                                        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
            window.contentView.wantsLayer = YES;
            CALayer *backdrop = [NSClassFromString(@"CABackdropLayer") new];
            [backdrop setValue:@YES forKey:@"windowServerAware"];
            backdrop.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
            [window.contentView.layer addSublayer:backdrop];
            filters[@(display)] = window;
        }
        [window setFrame:screen.frame display:NO];
        CALayer *backdrop = window.contentView.layer.sublayers.firstObject;
        backdrop.frame = window.contentView.bounds;
        id filter = makeFilter(copy.v);
        backdrop.filters = filter ? @[ filter ] : @[];
        [window orderFrontRegardless];
    });
    return true;
}

extern "C" bool qm_is_package(const char *path) {
    @autoreleasepool {
        NSNumber *package = nil;
        NSURL *url = [NSURL fileURLWithPath:text(path)];
        return [url getResourceValue:&package forKey:NSURLIsPackageKey error:nil] && package.boolValue;
    }
}

// Lines: bundle id, name, version, developer, team, then one application group per line.
extern "C" char *qm_bundle(const char *path) {
    @autoreleasepool {
        NSString *app = text(path);
        NSDictionary *info =
            [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"]];
        if (!info) return nullptr;
        auto value = ^NSString *(id v) {
            if (![v isKindOfClass:NSString.class]) return @"";
            return [[v componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
        };
        NSString *developer = @"", *team = @"";
        NSArray *groups = nil;
        SecStaticCodeRef code = nullptr;
        if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:app], kSecCSDefaultFlags, &code) ==
            errSecSuccess) {
            CFDictionaryRef signing = nullptr;
            if (SecCodeCopySigningInformation(code, kSecCSSigningInformation | kSecCSRequirementInformation, &signing) ==
                errSecSuccess) {
                NSDictionary *s = CFBridgingRelease(signing);
                team = value(s[(__bridge NSString *)kSecCodeInfoTeamIdentifier]);
                NSArray *certificates = s[(__bridge NSString *)kSecCodeInfoCertificates];
                if (certificates.count) {
                    NSString *subject = CFBridgingRelease(
                        SecCertificateCopySubjectSummary((__bridge SecCertificateRef)certificates.firstObject));
                    developer = value(subject);
                }
                NSDictionary *rights = s[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
                id list = rights[@"com.apple.security.application-groups"];
                if ([list isKindOfClass:NSArray.class]) groups = list;
            }
            CFRelease(code);
        }
        NSString *name = value(info[@"CFBundleDisplayName"]);
        if (!name.length) name = value(info[@"CFBundleName"]);
        if (!name.length) name = app.lastPathComponent.stringByDeletingPathExtension;
        NSMutableArray *lines = [@[
            value(info[@"CFBundleIdentifier"]), name, value(info[@"CFBundleShortVersionString"]), developer, team
        ] mutableCopy];
        for (id group in groups) [lines addObject:value(group)];
        return copyText([lines componentsJoinedByString:@"\n"]);
    }
}

// ---- Network ----

// Local ports of the TCP and UDP sockets of a process.
extern "C" int qm_ports(int pid, uint16_t *out, int cap) {
    int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nullptr, 0);
    if (size <= 0) return 0;
    std::vector<proc_fdinfo> list(size / sizeof(proc_fdinfo) + 32);
    size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, list.data(), int(list.size() * sizeof(proc_fdinfo)));
    int n = 0;
    for (int i = 0; i < size / int(sizeof(proc_fdinfo)) && n < cap; i++) {
        if (list[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        socket_fdinfo s;
        if (proc_pidfdinfo(pid, list[i].proc_fd, PROC_PIDFDSOCKETINFO, &s, sizeof(s)) != sizeof(s)) continue;
        int port = s.psi.soi_kind == SOCKINFO_TCP  ? s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport
                   : s.psi.soi_kind == SOCKINFO_IN ? s.psi.soi_proto.pri_in.insi_lport
                                                   : 0;
        if (port) out[n++] = ntohs(uint16_t(port));
    }
    return n;
}
