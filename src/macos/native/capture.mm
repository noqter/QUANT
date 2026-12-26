// Screen capture (ScreenCaptureKit), hardware encoding (VideoToolbox) and the MP4 writer (AVAssetWriter).
#import "common.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <atomic>
#include <deque>
#include <dlfcn.h>
#include <mutex>
#include <vector>

// Error codes understood by failure() in the Rust side.
enum {
    VX_FAIL = -1,
    VX_SIZE = -3,
    VX_GONE = -8,
    VX_STOPPED = -12,
    VX_EXCLUDE = -13,
    VX_LOCKED = -10001,
    VX_DENIED = (int)0x80070005,
    VX_STALLED = (int)0x887a0026,
    VX_NOMONITOR = (int)0x887a0002,
};

struct Params {
    uint32_t monitor;
    uint64_t window;
    uint32_t fps, mbps, height;
    int32_t cursor, test, codec, preset, full, hdr;
};

// The one QUANT window that must not appear in the running capture, 0 for none.
static std::atomic<uint32_t> excluded{0};
extern "C" void qm_capture_exclude(uint32_t window) { excluded = window; }

static bool locked() {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return !session || [session[@"CGSSessionScreenIsLocked"] boolValue];
}
static bool windowExists(uint32_t id) {
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, id));
    return list.count > 0;
}
extern "C" uint32_t qm_capture_owner(uint32_t id) {
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, id));
    return id ? [list.firstObject[(__bridge NSString *)kCGWindowOwnerPID] unsignedIntValue] : 0;
}
static int streamCode(NSError *e, uint32_t window) {
    if (window && !windowExists(window)) return VX_GONE;
    if (e.code == SCStreamErrorUserDeclined) return VX_DENIED;
    // Stopped from the menu bar. The caller finishes the files and does not restart.
    if (e.code == SCStreamErrorUserStopped) return VX_STOPPED;
    return locked() ? VX_LOCKED : VX_STALLED;
}

static SCShareableContent *shareable(NSError **error) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SCShareableContent *content = nil;
    __block NSError *failed = nil;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:NO
                                                 completionHandler:^(SCShareableContent *c, NSError *e) {
                                                     content = c;
                                                     failed = e;
                                                     dispatch_semaphore_signal(done);
                                                 }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) return nil;
    if (error) *error = failed;
    return content;
}

@interface QmFrames : NSObject <SCStreamOutput, SCStreamDelegate> {
  @public
    std::mutex lock;
    CVPixelBufferRef latest;
    uint64_t generation;
    int error;
    uint32_t window;
}
@end
@implementation QmFrames
- (void)dealloc {
    CVPixelBufferRelease(latest);
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) return;
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (!buffer || !list || !CFArrayGetCount(list)) return;
    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
    if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
    std::lock_guard<std::mutex> guard(lock);
    CVPixelBufferRelease(latest);
    latest = CVPixelBufferRetain(buffer);
    generation++;
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)e {
    int code = streamCode(e, window);
    std::lock_guard<std::mutex> guard(lock);
    error = code;
}
@end

struct Packet {
    std::vector<uint8_t> data;
    int64_t ts = 0;
    int key = 0;
};
struct Vx {
    Params p{};
    uint32_t width = 0, height = 0, sourceW = 0, sourceH = 0;
    bool hevc = false;
    VTCompressionSessionRef encoder = nullptr;
    std::mutex lock;
    std::deque<Packet> packets;
    Packet current;
    int encodeError = 0;

    SCStream *stream = nil;
    QmFrames *frames = nil;
    dispatch_queue_t queue = nil;
    uint32_t display = 0;
    CGRect bounds = CGRectZero;
    size_t modeW = 0, modeH = 0;
    uint32_t excludedNow = 0;
    uint64_t seen = 0, index = 0;
    CFAbsoluteTime checked = 0;

    ~Vx() {
        if (stream) {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [stream stopCaptureWithCompletionHandler:^(NSError *) { dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        }
        if (encoder) {
            VTCompressionSessionCompleteFrames(encoder, kCMTimeInvalid);
            VTCompressionSessionInvalidate(encoder);
            CFRelease(encoder);
        }
    }
};

static void encoded(void *refcon, void *, OSStatus status, VTEncodeInfoFlags, CMSampleBufferRef sample) {
    Vx *d = (Vx *)refcon;
    if (status != noErr) {
        std::lock_guard<std::mutex> guard(d->lock);
        d->encodeError = status;
        return;
    }
    if (!sample) return; // dropped by the encoder
    Packet out;
    out.key = 1;
    if (CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(sample, false))
        if (CFArrayGetCount(list))
            out.key = !CFDictionaryContainsKey((CFDictionaryRef)CFArrayGetValueAtIndex(list, 0), kCMSampleAttachmentKey_NotSync);
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    out.ts = CMTimeConvertScale(pts, 10000000, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
    static const uint8_t start[] = {0, 0, 0, 1};
    if (out.key) {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
        size_t count = 1;
        for (size_t i = 0; i < count; i++) {
            const uint8_t *set = nullptr;
            size_t size = 0;
            OSStatus s = d->hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &set, &size, &count, nullptr)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &set, &size, &count, nullptr);
            if (s != noErr) break;
            out.data.insert(out.data.end(), start, start + 4);
            out.data.insert(out.data.end(), set, set + size);
        }
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t total = CMBlockBufferGetDataLength(block);
    std::vector<uint8_t> avcc(total);
    if (CMBlockBufferCopyDataBytes(block, 0, total, avcc.data()) != noErr) return;
    for (size_t at = 0; at + 4 <= total;) {
        size_t size = (size_t)avcc[at] << 24 | avcc[at + 1] << 16 | avcc[at + 2] << 8 | avcc[at + 3];
        at += 4;
        if (size > total - at) break;
        out.data.insert(out.data.end(), start, start + 4);
        out.data.insert(out.data.end(), avcc.begin() + at, avcc.begin() + at + size);
        at += size;
    }
    std::lock_guard<std::mutex> guard(d->lock);
    d->packets.push_back(std::move(out));
}

static OSStatus openEncoder(Vx *d, bool full) {
    CMVideoCodecType codec = full || d->p.codec == 2 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    // The 4:4:4 profile is not in the public headers.
    CFStringRef *main444 = (CFStringRef *)dlsym(RTLD_DEFAULT, "kVTProfileLevel_HEVC_Main444_AutoLevel");
    if (full && !main444) return kVTPropertyNotSupportedErr;
    NSDictionary *spec = @{
        (__bridge id)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder : d->p.codec == 4 ? @NO : @YES
    };
    VTCompressionSessionRef s = nullptr;
    OSStatus status = VTCompressionSessionCreate(nullptr, d->width, d->height, codec, (__bridge CFDictionaryRef)spec, nullptr,
                                                 nullptr, encoded, d, &s);
    if (status != noErr) return status;
    CFStringRef profile = full ? *main444
                        : codec == kCMVideoCodecType_HEVC ? kVTProfileLevel_HEVC_Main_AutoLevel
                                                          : kVTProfileLevel_H264_High_AutoLevel;
    status = VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel, profile);
    auto set = [&](CFStringRef key, CFTypeRef value) { VTSessionSetProperty(s, key, value); };
    set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef) @(INT32_MAX));
    set(kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef) @(d->p.fps));
    set(kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef) @(d->p.mbps * 1000000LL));
    set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
    set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
    set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    if (d->p.preset != 1)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, d->p.preset == 0 ? kCFBooleanTrue : kCFBooleanFalse);
    if (status == noErr) status = VTCompressionSessionPrepareToEncodeFrames(s);
    if (status != noErr) {
        VTCompressionSessionInvalidate(s);
        CFRelease(s);
        return status;
    }
    d->encoder = s;
    d->hevc = codec == kCMVideoCodecType_HEVC;
    return noErr;
}

// The same limits as on Windows: up to 1080p is a maximum, 1440p and 2160p are exact.
static bool outputSize(Vx *d) {
    d->width = d->sourceW;
    d->height = d->sourceH;
    uint32_t h = d->p.height;
    if (h && (h < d->sourceH || h >= 1440)) {
        d->height = h & ~1u;
        d->width = (uint32_t)((double)d->sourceW * d->height / d->sourceH + 0.5) & ~1u;
    }
    return d->width >= 64 && d->height >= 64 && d->width <= 8192 && d->height <= 8192;
}

static SCContentFilter *displayFilter(SCShareableContent *content, SCDisplay *display, uint32_t without, bool *found) {
    NSMutableArray<SCWindow *> *list = [NSMutableArray array];
    for (SCWindow *w in content.windows)
        if (without && w.windowID == without) [list addObject:w];
    *found = !without || list.count;
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:list];
    if (@available(macOS 14.2, *)) filter.includeMenuBar = YES;
    return filter;
}

static int openStream(Vx *d, bool full) {
    if (!CGPreflightScreenCaptureAccess()) {
        if (!getenv("QUANT_QUIET")) CGRequestScreenCaptureAccess();
        return VX_DENIED;
    }
    if (locked()) return VX_LOCKED;
    NSError *error = nil;
    SCShareableContent *content = shareable(&error);
    if (!content) return error.code == SCStreamErrorUserDeclined ? VX_DENIED : VX_STALLED;
    SCContentFilter *filter = nil;
    uint32_t window = (uint32_t)d->p.window;
    if (window) {
        for (SCWindow *w in content.windows)
            if (w.windowID == window) filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
        if (!filter) return VX_GONE;
    } else {
        CGDirectDisplayID ids[16];
        uint32_t count = 0;
        CGGetActiveDisplayList(16, ids, &count);
        if (d->p.monitor >= count) return VX_NOMONITOR;
        d->display = ids[d->p.monitor];
        d->bounds = CGDisplayBounds(d->display);
        if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d->display)) {
            d->modeW = CGDisplayModeGetPixelWidth(mode);
            d->modeH = CGDisplayModeGetPixelHeight(mode);
            CGDisplayModeRelease(mode);
        }
        SCDisplay *display = nil;
        for (SCDisplay *s in content.displays)
            if (s.displayID == d->display) display = s;
        if (!display) return VX_STALLED;
        d->excludedNow = excluded;
        bool found = false;
        filter = displayFilter(content, display, d->excludedNow, &found);
        if (!found) return VX_EXCLUDE;
    }
    d->sourceW = (uint32_t)lround(filter.contentRect.size.width * filter.pointPixelScale) & ~1u;
    d->sourceH = (uint32_t)lround(filter.contentRect.size.height * filter.pointPixelScale) & ~1u;
    if (!outputSize(d)) return VX_SIZE;

    SCStreamConfiguration *c = [SCStreamConfiguration new];
    c.width = d->width;
    c.height = d->height;
    // A little under one frame: an exact 1/fps drops refreshes that arrive slightly early.
    c.minimumFrameInterval = CMTimeMake(9, (int32_t)MAX(d->p.fps, 1u) * 10);
    c.queueDepth = 8;
    c.showsCursor = d->p.cursor != 0;
    c.scalesToFit = YES;
    c.preservesAspectRatio = YES;
    c.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    c.ignoreShadowsSingleWindow = YES;
    c.pixelFormat = full ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    c.colorSpaceName = kCGColorSpaceSRGB;
    if (!full) c.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    d->frames = [QmFrames new];
    d->frames->window = window;
    d->queue = dispatch_queue_create("quant.capture", dispatch_queue_attr_make_with_qos_class(nil, QOS_CLASS_USER_INTERACTIVE, 0));
    d->stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:d->frames];
    if (![d->stream addStreamOutput:d->frames type:SCStreamOutputTypeScreen sampleHandlerQueue:d->queue error:&error])
        return VX_FAIL;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failed = nil;
    [d->stream startCaptureWithCompletionHandler:^(NSError *e) {
        failed = e;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) return VX_STALLED;
    return failed ? streamCode(failed, window) : 0;
}

extern "C" int vx_open(const Params *p, void **result, uint32_t *width, uint32_t *height, int32_t *codec) {
    @autoreleasepool {
        Vx *d = new Vx;
        d->p = *p;
        // Full colour needs HEVC; other encoder choices keep normal colour.
        bool full = p->full && p->codec >= 0 && p->codec <= 2;
        int code = 0;
        if (p->test > 0) {
            d->sourceW = p->test & ~1;
            d->sourceH = (p->test * 9 / 16) & ~1;
            if (!outputSize(d)) code = VX_SIZE;
        } else {
            code = openStream(d, full);
        }
        // A stream already running in BGRA also feeds the normal encoder.
        if (!code && full && openEncoder(d, true) != noErr) full = false;
        if (!code && !d->encoder) code = openEncoder(d, false);
        if (code) {
            delete d;
            return code;
        }
        *width = d->width;
        *height = d->height;
        *codec = full ? 0x102 : p->codec == 4 ? 4 : d->hevc ? 2 : 1;
        *result = d;
        return 0;
    }
}

// Generated picture: RGB 51,128 and a moving blue, plus a white block as the cursor.
static CVPixelBufferRef testFrame(Vx *d) {
    CVPixelBufferRef buffer = nullptr;
    NSDictionary *options = @{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
    if (CVPixelBufferCreate(nullptr, d->width, d->height, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)options, &buffer))
        return nullptr;
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    uint32_t blue = (uint32_t)(d->index % 30) * 255 / 30;
    uint32_t color = 0xff000000u | 51u << 16 | 128u << 8 | blue;
    for (uint32_t y = 0; y < d->height; y++) memset_pattern4(base + y * stride, &color, d->width * 4);
    if (d->p.cursor) {
        uint32_t x = (uint32_t)((d->index % d->sourceW) * d->width / d->sourceW);
        for (uint32_t y = d->height - MIN(d->height, 10u); y < d->height; y++)
            for (uint32_t i = x; i < MIN(x + 10, d->width); i++) ((uint32_t *)(base + y * stride))[i] = 0xffffffff;
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    d->index++;
    return buffer;
}

// Once a second: what the stream does not report by itself.
static int health(Vx *d) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - d->checked < 1) return 0;
    d->checked = now;
    if (locked()) return VX_LOCKED;
    if (d->p.window) return windowExists((uint32_t)d->p.window) ? 0 : VX_GONE;
    if (!CGDisplayIsActive(d->display) || !CGRectEqualToRect(CGDisplayBounds(d->display), d->bounds)) return VX_STALLED;
    bool changed = false;
    if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d->display)) {
        changed = CGDisplayModeGetPixelWidth(mode) != d->modeW || CGDisplayModeGetPixelHeight(mode) != d->modeH;
        CGDisplayModeRelease(mode);
    }
    return changed ? VX_STALLED : 0;
}

// Swaps the running filter when QUANT must appear or disappear.
static int applyExclusion(Vx *d) {
    uint32_t want = excluded;
    if (d->p.window || want == d->excludedNow) return 0;
    SCShareableContent *content = shareable(nullptr);
    SCDisplay *display = nil;
    for (SCDisplay *s in content.displays)
        if (s.displayID == d->display) display = s;
    if (!display) return VX_EXCLUDE;
    bool found = false;
    SCContentFilter *filter = displayFilter(content, display, want, &found);
    if (!found) return VX_EXCLUDE;
    uint64_t before;
    {
        std::lock_guard<std::mutex> guard(d->frames->lock);
        before = d->frames->generation;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failed = nil;
    [d->stream updateContentFilter:filter
                 completionHandler:^(NSError *e) {
                     failed = e;
                     dispatch_semaphore_signal(done);
                 }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) || failed) return VX_EXCLUDE;
    d->excludedNow = want;
    // Wait briefly for a picture made with the new filter. A still screen sends none.
    for (int i = 0; i < 20; i++) {
        {
            std::lock_guard<std::mutex> guard(d->frames->lock);
            if (d->frames->generation > before + 1) break;
        }
        usleep(5000);
    }
    return 0;
}

extern "C" int vx_frame(void *ptr, int flags, int64_t ts) {
    @autoreleasepool {
        Vx *d = (Vx *)ptr;
        {
            std::lock_guard<std::mutex> guard(d->lock);
            if (int e = d->encodeError) {
                // A sleeping or restarted encoder is recovered like a lost display.
                return e == kVTInvalidSessionErr || e == kVTVideoEncoderMalfunctionErr ? VX_STALLED : e;
            }
        }
        CVPixelBufferRef buffer = nullptr;
        if (d->p.test > 0) {
            buffer = testFrame(d);
            if (!buffer) return VX_FAIL;
        } else {
            if (int code = health(d)) return code;
            if (int code = applyExclusion(d)) return code;
            std::lock_guard<std::mutex> guard(d->frames->lock);
            if (d->frames->error) return d->frames->error;
            if (!d->frames->latest || (d->frames->generation == d->seen && !flags)) return 0;
            d->seen = d->frames->generation;
            buffer = CVPixelBufferRetain(d->frames->latest);
        }
        NSDictionary *options = (flags & 1) ? @{(__bridge id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
        CMTime pts = CMTimeMake(ts, 10000000);
        OSStatus status = VTCompressionSessionEncodeFrame(d->encoder, buffer, pts, kCMTimeInvalid,
                                                          (__bridge CFDictionaryRef)options, nullptr, nullptr);
        CVPixelBufferRelease(buffer);
        if (status == kVTInvalidSessionErr) return VX_STALLED;
        if (status != noErr) return status;
        // Tests read the packet as soon as this returns.
        if (d->p.test > 0) VTCompressionSessionCompleteFrames(d->encoder, pts);
        return 1;
    }
}

extern "C" int vx_packet(void *ptr, const uint8_t **bytes, uint32_t *len, int64_t *ts, int32_t *key) {
    Vx *d = (Vx *)ptr;
    std::lock_guard<std::mutex> guard(d->lock);
    if (d->packets.empty()) return 0;
    d->current = std::move(d->packets.front());
    d->packets.pop_front();
    *bytes = d->current.data.data();
    *len = (uint32_t)d->current.data.size();
    *ts = d->current.ts;
    *key = d->current.key;
    return 1;
}

extern "C" void vx_close(void *ptr) {
    @autoreleasepool {
        delete (Vx *)ptr;
    }
}

// MP4 writer. Video is passed through, PCM becomes AAC. Samples the writer is not
// ready for wait here, so one late or missing track never blocks the caller.
struct Track {
    AVAssetWriterInput *input = nil;
    std::deque<std::pair<CMSampleBufferRef, size_t>> queue;
    bool finished = false;
};
struct Mp4 {
    AVAssetWriter *writer = nil;
    Track video, audio;
    CMFormatDescriptionRef videoFormat = nullptr, audioFormat = nullptr;
    size_t pending = 0;
    bool hevc = false;
    ~Mp4() {
        if (writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
        for (Track *t : {&video, &audio})
            for (auto &s : t->queue) CFRelease(s.first);
        if (videoFormat) CFRelease(videoFormat);
        if (audioFormat) CFRelease(audioFormat);
    }
    int failure() const { return writer.error.code ? (int)writer.error.code : -1; }
};

static bool startCode(const uint8_t *p, size_t len, size_t at) {
    return at + 3 <= len && !p[at] && !p[at + 1] && p[at + 2] == 1;
}
// Calls `each` with every NAL unit of an Annex B buffer.
template <class F> static void units(const uint8_t *p, size_t len, F each) {
    size_t at = 0;
    while (at < len && !startCode(p, len, at)) at++;
    while (at < len) {
        size_t from = at + 3, to = from;
        while (to < len && !startCode(p, len, to)) to++;
        at = to;
        while (to > from && !p[to - 1]) to--;
        if (to > from) each(p + from, to - from);
    }
}
static bool parameterSet(bool hevc, uint8_t first) {
    int type = hevc ? (first >> 1) & 63 : first & 31;
    return hevc ? type >= 32 && type <= 34 : type == 7 || type == 8;
}

static void drain(Mp4 *m) {
    for (bool moved = true; moved;) {
        moved = false;
        for (Track *t : {&m->video, &m->audio}) {
            if (t->queue.empty() || t->finished || !t->input.readyForMoreMediaData) continue;
            auto s = t->queue.front();
            if (![t->input appendSampleBuffer:s.first]) return;
            t->queue.pop_front();
            m->pending -= s.second;
            CFRelease(s.first);
            moved = true;
        }
    }
}

extern "C" void qm_mp4_close(void *ptr) {
    @autoreleasepool {
        delete (Mp4 *)ptr;
    }
}

// `headers` holds the parameter sets in Annex B. `aac` is the audio bit rate, 0 for no sound.
extern "C" void *qm_mp4_open(const char *path, bool hevc, const uint8_t *headers, size_t len, uint32_t aac, int32_t *error) {
    @autoreleasepool {
        std::vector<const uint8_t *> sets;
        std::vector<size_t> sizes;
        units(headers, len, [&](const uint8_t *p, size_t n) {
            if (parameterSet(hevc, p[0])) {
                sets.push_back(p);
                sizes.push_back(n);
            }
        });
        Mp4 *m = new Mp4;
        m->hevc = hevc;
        auto fail = [&](NSInteger code) -> void * {
            *error = code ? (int32_t)code : -1;
            delete m;
            return nullptr;
        };
        CMVideoFormatDescriptionRef plain = nullptr;
        OSStatus status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(nullptr, sets.size(), sets.data(), sizes.data(), 4, nullptr, &plain)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, sets.size(), sets.data(), sizes.data(), 4, &plain);
        if (status != noErr) return fail(status);
        NSMutableDictionary *extensions = [(__bridge NSDictionary *)CMFormatDescriptionGetExtensions(plain) mutableCopy];
        [extensions addEntriesFromDictionary:@{
            (__bridge id)kCMFormatDescriptionExtension_ColorPrimaries : (__bridge id)kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            (__bridge id)kCMFormatDescriptionExtension_TransferFunction : (__bridge id)kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            (__bridge id)kCMFormatDescriptionExtension_YCbCrMatrix : (__bridge id)kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            (__bridge id)kCMFormatDescriptionExtension_FullRangeVideo : @NO,
        }];
        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(plain);
        status = CMVideoFormatDescriptionCreate(nullptr, CMFormatDescriptionGetMediaSubType(plain), size.width, size.height,
                                                (__bridge CFDictionaryRef)extensions, &m->videoFormat);
        CFRelease(plain);
        if (status != noErr) return fail(status);
        @try {
            NSError *e = nil;
            m->writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:text(path)] fileType:AVFileTypeMPEG4 error:&e];
            if (!m->writer) return fail(e.code);
            m->video.input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                outputSettings:nil
                                                              sourceFormatHint:m->videoFormat];
            m->video.input.expectsMediaDataInRealTime = YES;
            [m->writer addInput:m->video.input];
            if (aac) {
                AudioStreamBasicDescription pcm = {48000, kAudioFormatLinearPCM,
                                                   kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
                AudioChannelLayout layout = {};
                layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                if (CMAudioFormatDescriptionCreate(nullptr, &pcm, sizeof layout, &layout, 0, nullptr, nullptr, &m->audioFormat))
                    return fail(-1);
                m->audio.input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                    outputSettings:@{
                                                                        AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                                                                        AVSampleRateKey : @48000,
                                                                        AVNumberOfChannelsKey : @2,
                                                                        AVEncoderBitRateKey : @(aac),
                                                                    }
                                                                  sourceFormatHint:m->audioFormat];
                m->audio.input.expectsMediaDataInRealTime = YES;
                [m->writer addInput:m->audio.input];
            }
            if (![m->writer startWriting]) return fail(m->writer.error.code);
            [m->writer startSessionAtSourceTime:kCMTimeZero];
        } @catch (NSException *) {
            return fail(-1);
        }
        return m;
    }
}

static int push(Mp4 *m, Track &t, CMSampleBufferRef sample, size_t bytes) {
    t.queue.push_back({sample, bytes});
    m->pending += bytes;
    @try {
        drain(m);
    } @catch (NSException *) {
        return -1;
    }
    return m->writer.status == AVAssetWriterStatusWriting ? 0 : m->failure();
}

static CMBlockBufferRef copyBlock(const uint8_t *data, size_t len) {
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, len, nullptr, nullptr, 0, len, kCMBlockBufferAssureMemoryNowFlag, &block))
        return nullptr;
    CMBlockBufferReplaceDataBytes(data, block, 0, len);
    return block;
}

// `data` is one Annex B picture. Times are milliseconds.
extern "C" int qm_mp4_video(void *ptr, const uint8_t *data, size_t len, int64_t ms, int64_t duration, bool key) {
    @autoreleasepool {
        Mp4 *m = (Mp4 *)ptr;
        std::vector<uint8_t> avcc;
        avcc.reserve(len + 64);
        units(data, len, [&](const uint8_t *p, size_t n) {
            int type = m->hevc ? (p[0] >> 1) & 63 : p[0] & 31;
            if (parameterSet(m->hevc, p[0]) || type == (m->hevc ? 35 : 9)) return;
            uint8_t size[] = {(uint8_t)(n >> 24), (uint8_t)(n >> 16), (uint8_t)(n >> 8), (uint8_t)n};
            avcc.insert(avcc.end(), size, size + 4);
            avcc.insert(avcc.end(), p, p + n);
        });
        if (avcc.empty()) return 0;
        CMBlockBufferRef block = copyBlock(avcc.data(), avcc.size());
        if (!block) return -1;
        CMSampleTimingInfo time = {CMTimeMake(MAX(duration, 1), 1000), CMTimeMake(ms, 1000), kCMTimeInvalid};
        size_t size = avcc.size();
        CMSampleBufferRef sample = nullptr;
        OSStatus status = CMSampleBufferCreateReady(nullptr, block, m->videoFormat, 1, 1, &time, 1, &size, &sample);
        CFRelease(block);
        if (status) return status;
        if (!key) {
            CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(sample, true);
            CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(list, 0), kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
        return push(m, m->video, sample, size);
    }
}

// 48 kHz stereo s16. `at` is the index of the first sample frame.
extern "C" int qm_mp4_audio(void *ptr, const uint8_t *pcm, size_t len, int64_t at) {
    @autoreleasepool {
        Mp4 *m = (Mp4 *)ptr;
        size_t frames = len / 4;
        if (!m->audio.input || !frames) return 0;
        CMBlockBufferRef block = copyBlock(pcm, frames * 4);
        if (!block) return -1;
        CMSampleBufferRef sample = nullptr;
        OSStatus status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(nullptr, block, m->audioFormat, frames,
                                                                               CMTimeMake(at, 48000), nullptr, &sample);
        CFRelease(block);
        if (status) return status;
        return push(m, m->audio, sample, frames * 4);
    }
}

// Bytes handed over that the writer has not taken yet.
extern "C" size_t qm_mp4_pending(void *ptr) { return ((Mp4 *)ptr)->pending; }

// Writes what waits, finishes the file and frees the writer.
extern "C" int qm_mp4_finish(void *ptr, int64_t end) {
    @autoreleasepool {
        Mp4 *m = (Mp4 *)ptr;
        int result = 0;
        @try {
            CFAbsoluteTime moved = CFAbsoluteTimeGetCurrent();
            while (m->writer.status == AVAssetWriterStatusWriting) {
                size_t before = m->pending;
                drain(m);
                // A track with nothing left is closed so the writer stops waiting for it.
                for (Track *t : {&m->video, &m->audio})
                    if (t->input && !t->finished && t->queue.empty()) {
                        [t->input markAsFinished];
                        t->finished = true;
                    }
                if (!m->pending) break;
                if (m->pending != before) moved = CFAbsoluteTimeGetCurrent();
                else if (CFAbsoluteTimeGetCurrent() - moved > 30) break;
                usleep(1000);
            }
            if (m->writer.status != AVAssetWriterStatusWriting || m->pending) {
                result = m->failure();
            } else {
                [m->writer endSessionAtSourceTime:CMTimeMake(end, 1000)];
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                [m->writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                if (m->writer.status != AVAssetWriterStatusCompleted) result = m->failure();
            }
        } @catch (NSException *) {
            result = -1;
        }
        delete m;
        return result;
    }
}
