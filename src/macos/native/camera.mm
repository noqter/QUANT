// One ordered H.264 stream per connection. Only the rendered preview may skip frames.
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#include <algorithm>
#include <new>

namespace {
struct AccessUnit {
    NSData *sps = nil, *pps = nil;
    NSMutableData *avcc = nil;
    size_t slices = 0;

    bool append(const uint8_t *p, size_t n) {
        if (n < 2 || (p[0] & 0x80)) return false;
        int type = p[0] & 31;
        bool reference = (p[0] & 0x60) != 0;
        switch (type) {
        case 7:
        case 8:
            // Each IDR carries exactly one baseline SPS and PPS, in that order.
            if (slices || !reference || n < 4 || n > 65535) return false;
            if (type == 7) {
                if (sps || p[1] != 66) return false;
                sps = [NSData dataWithBytes:p length:n];
            } else {
                if (!sps || pps) return false;
                pps = [NSData dataWithBytes:p length:n];
            }
            return true;
        case 1:
        case 5: {
            // first_mb_in_slice == 0 starts with a one bit. Reject a second picture.
            bool first = (p[1] & 0x80) != 0;
            if (n < 3 || first != (slices == 0) || slices >= 8192) return false;
            if (type == 5 ? (!pps || !reference) : sps != nil) return false;
            uint32_t length = CFSwapInt32HostToBig((uint32_t)n);
            [avcc appendBytes:&length length:4];
            [avcc appendBytes:p length:n];
            ++slices;
            return true;
        }
        case 6: case 9: case 12: return true; // SEI, delimiter, filler
        default: return false;
        }
    }

    bool parse(const uint8_t *bytes, size_t len) {
        if (!bytes || len < 5 || len > 640000) return false;
        avcc = [NSMutableData dataWithCapacity:len];
        // Consume both three- and four-byte prefixes, excluding any trailing zero bytes.
        size_t start = 0, zeros = 0;
        for (size_t i = 0; i < len; ++i) {
            if (!bytes[i]) {
                ++zeros;
                continue;
            }
            if (bytes[i] == 1 && zeros >= 2) {
                if (start && !append(bytes + start, i - zeros - start)) return false;
                start = i + 1;
            } else if (!start) return false;
            zeros = 0;
        }
        return start && append(bytes + start, len - zeros - start) && slices;
    }
};

struct Camera {
    VTDecompressionSessionRef session = nullptr;
    CMVideoFormatDescriptionRef format = nullptr;
    NSData *sps = nil, *pps = nil, *jpeg = nil;
    CIImage *latest = nil;
    CIContext *context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);

    ~Camera() {
        reset();
        CGColorSpaceRelease(rgb);
    }
    void clearFrame() {
        latest = nil;
        jpeg = nil;
    }
    void reset() {
        clearFrame();
        if (session) {
            VTDecompressionSessionInvalidate(session);
            CFRelease(session);
            session = nullptr;
        }
        if (format) CFRelease(format);
        format = nullptr;
        sps = pps = nil;
    }

    bool configure(const AccessUnit &unit) {
        if (!unit.sps || ([sps isEqualToData:unit.sps] && [pps isEqualToData:unit.pps])) return session != nullptr;
        reset();
        sps = unit.sps;
        pps = unit.pps;
        const uint8_t *sets[] = {(const uint8_t *)sps.bytes, (const uint8_t *)pps.bytes};
        size_t sizes[] = {sps.length, pps.length};
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, 2, sets, sizes, 4, &format)) return false;
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(format);
        // Allow macroblock padding at the 1080p edge, including portrait and 4:3 streams.
        if (d.width < 1 || d.height < 1 || d.width > 1920 || d.height > 1920 ||
            d.width * d.height > 1920 * 1088) return false;
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        if (VTDecompressionSessionCreate(nullptr, format, nullptr, (__bridge CFDictionaryRef)attrs, nullptr, &session))
            return false;
        VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
        // Optional property on newer systems. Older decoders ignore unknown keys.
        VTSessionSetProperty(session, CFSTR("EnableStrictBitstreamValidation"), kCFBooleanTrue);
        return true;
    }

    CIImage *decode(const AccessUnit &unit) {
        if (!configure(unit)) return nil;
        size_t size = unit.avcc.length;
        CMBlockBufferRef block = nullptr;
        if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, size, nullptr, nullptr, 0, size, 0, &block)) return nil;
        CMSampleBufferRef sample = nullptr;
        OSStatus status = CMBlockBufferReplaceDataBytes(unit.avcc.bytes, block, 0, size);
        if (!status)
            status = CMSampleBufferCreateReady(nullptr, block, format, 1, 0, nullptr, 1, &size, &sample);
        CFRelease(block);
        if (status) return nil;
        if (!unit.sps) {
            CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
            if (attachments && CFArrayGetCount(attachments))
                CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0),
                                     kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }

        // Without asynchronous or temporal processing the callback completes before return.
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(format);
        __block CIImage *image = nil;
        status = VTDecompressionSessionDecodeFrameWithOutputHandler(session, sample, 0, nullptr,
            ^(OSStatus code, VTDecodeInfoFlags flags, CVImageBufferRef buffer, CMTime, CMTime) {
                // 1 << 4 is kVTDecodeInfo_FrameInterrupted, which the SDK of Xcode 16 does not know yet.
                if (code || !buffer || (flags & (kVTDecodeInfo_FrameDropped | (1u << 4)))) return;
                if (CVPixelBufferGetWidth(buffer) == (size_t)d.width && CVPixelBufferGetHeight(buffer) == (size_t)d.height)
                    image = [CIImage imageWithCVPixelBuffer:buffer];
            });
        CFRelease(sample);
        return status ? nil : image;
    }

    bool render(uint8_t *rgba, size_t capacity, uint32_t *width, uint32_t *height, uint32_t *pw, uint32_t *ph) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(format);
        *width = d.width;
        *height = d.height;
        // Keep the same pixel budget when the phone rotates.
        double scale = std::min({1.0, 960.0 / std::max(d.width, d.height), 540.0 / std::min(d.width, d.height)});
        *pw = std::max(1L, lround(d.width * scale));
        *ph = std::max(1L, lround(d.height * scale));
        if (capacity < *pw * *ph * 4) return false;
        CGAffineTransform resize = CGAffineTransformMakeScale((double)*pw / d.width, (double)*ph / d.height);
        CIImage *preview = [latest imageByApplyingTransform:resize];
        [context render:preview toBitmap:rgba rowBytes:*pw * 4 bounds:CGRectMake(0, 0, *pw, *ph)
                  format:kCIFormatRGBA8 colorSpace:rgb];
        return true;
    }
};
} // namespace

extern "C" void *q_camera_new() {
    @autoreleasepool { return new (std::nothrow) Camera; }
}
extern "C" void q_camera_free(void *decoder) {
    @autoreleasepool { delete static_cast<Camera *>(decoder); }
}

// RGBA capacity is in bytes. Keep just the latest decoded image for optional OBS output.
extern "C" bool q_camera_decode(void *decoder, const uint8_t *annexb, size_t len, bool key,
                                uint8_t *rgba, size_t rgba_capacity, uint32_t *width, uint32_t *height,
                                uint32_t *pw, uint32_t *ph) {
    @autoreleasepool {
        Camera *camera = static_cast<Camera *>(decoder);
        if (!camera) return false;
        camera->clearFrame();
        AccessUnit unit;
        if (rgba && width && height && pw && ph && unit.parse(annexb, len) && (unit.sps != nil) == key)
            camera->latest = camera->decode(unit);
        if (!camera->latest || !camera->render(rgba, rgba_capacity, width, height, pw, ph)) {
            camera->reset(); // A damaged reference invalidates all following predictive frames.
            return false;
        }
        return true;
    }
}

// Encode at most once per frame. The borrowed bytes stay valid until the next decode or free.
extern "C" bool q_camera_jpeg(void *decoder, const uint8_t **jpeg, size_t *jpeg_len) {
    @autoreleasepool {
        if (!jpeg || !jpeg_len) return false;
        *jpeg = nullptr;
        *jpeg_len = 0;
        Camera *camera = static_cast<Camera *>(decoder);
        if (!camera || !camera->latest) return false;
        if (!camera->jpeg) {
            NSDictionary *options = @{(id)kCGImageDestinationLossyCompressionQuality: @0.9};
            camera->jpeg = [camera->context JPEGRepresentationOfImage:camera->latest
                                                           colorSpace:camera->rgb
                                                              options:options];
        }
        if (!camera->jpeg.length) return false;
        *jpeg = (const uint8_t *)camera->jpeg.bytes;
        *jpeg_len = camera->jpeg.length;
        return true;
    }
}
