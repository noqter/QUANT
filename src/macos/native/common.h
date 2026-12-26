// Shared helpers. Global coordinates are points with the origin at the top left
// of the main display, the same as in Quartz events and window lists.
#pragma once
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>

struct QmRect {
    int32_t left, top, right, bottom;
};
static inline QmRect fromRect(CGRect r) {
    return {(int32_t)lround(CGRectGetMinX(r)), (int32_t)lround(CGRectGetMinY(r)), (int32_t)lround(CGRectGetMaxX(r)),
            (int32_t)lround(CGRectGetMaxY(r))};
}
static inline CGRect toRect(QmRect r) { return CGRectMake(r.left, r.top, r.right - r.left, r.bottom - r.top); }
// AppKit has the origin at the bottom left of the main display.
static inline CGRect flip(CGRect r) {
    r.origin.y = CGDisplayBounds(CGMainDisplayID()).size.height - r.origin.y - r.size.height;
    return r;
}
static inline NSString *text(const char *s) { return [NSString stringWithUTF8String:s ?: ""] ?: @""; }
static inline char *copyText(NSString *s) { return strdup(s.UTF8String ?: ""); }
static inline void fill(char *out, size_t size, NSString *s) {
    if (![s getCString:out maxLength:size encoding:NSUTF8StringEncoding]) {
        // Too long: cut whole characters until it fits.
        while (s.length && [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >= size)
            s = [s substringToIndex:[s rangeOfComposedCharacterSequenceAtIndex:s.length - 1].location];
        if (![s getCString:out maxLength:size encoding:NSUTF8StringEncoding]) out[0] = 0;
    }
}
static inline void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// A layer that people see on the display and no capture gets.
AVSampleBufferDisplayLayer *protectedLayer(void);
void showBuffer(AVSampleBufferDisplayLayer *layer, CVPixelBufferRef buffer);
NSPanel *overlayPanel(CGRect frame);
