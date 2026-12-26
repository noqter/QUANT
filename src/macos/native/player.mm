// Playback for the preview (AVPlayer in a view over the egui surface) and exact frames (AVAssetReader).
#import "common.h"
#import <QuartzCore/QuartzCore.h>

// Clicks go to the egui view below.
@interface QmVideoView : NSView
@end
@implementation QmVideoView
- (NSView *)hitTest:(NSPoint)point {
    return nil;
}
@end

@interface QmPlayer : NSObject
@property(strong) AVPlayer *player;
@property(strong) QmVideoView *view;
@property double duration;
@end
@implementation QmPlayer
@end

struct QmPlayerState {
    double position, duration;
    float volume;
    bool playing, muted, failed;
};

// The asset when AVFoundation can decode the wanted kind of track, else nil.
static AVURLAsset *playable(const char *path, bool video) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:text(path)] options:nil];
    if (!asset.playable) return nil;
    for (AVAssetTrack *track in [asset tracksWithMediaType:video ? AVMediaTypeVideo : AVMediaTypeAudio])
        if (track.decodable) return asset;
    return nil;
}

extern "C" void *qm_player_open(const char *path, bool video) {
    @autoreleasepool {
        AVURLAsset *asset = playable(path, video);
        if (!asset) return nil;
        QmPlayer *p = [QmPlayer new];
        p.player = [AVPlayer playerWithPlayerItem:[AVPlayerItem playerItemWithAsset:asset]];
        p.player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
        double duration = CMTimeGetSeconds(asset.duration);
        p.duration = isfinite(duration) ? MAX(duration, 0) : 0;
        return (void *)CFBridgingRetain(p);
    }
}

extern "C" void qm_player_close(void *h) {
    @autoreleasepool {
        QmPlayer *p = CFBridgingRelease(h);
        [p.player pause];
        [p.player replaceCurrentItemWithPlayerItem:nil];
        QmVideoView *view = p.view;
        if (view) onMain(^{ [view removeFromSuperview]; });
    }
}

extern "C" void qm_player_play(void *h, bool on) {
    AVPlayer *player = ((__bridge QmPlayer *)h).player;
    if (on) [player play];
    else [player pause];
}

extern "C" void qm_player_seek(void *h, double seconds) {
    [((__bridge QmPlayer *)h).player seekToTime:CMTimeMakeWithSeconds(seconds, 90000)
                                toleranceBefore:kCMTimeZero
                                 toleranceAfter:kCMTimeZero];
}

extern "C" void qm_player_volume(void *h, float volume, bool muted) {
    AVPlayer *player = ((__bridge QmPlayer *)h).player;
    player.volume = volume;
    player.muted = muted;
}

extern "C" QmPlayerState qm_player_state(void *h) {
    @autoreleasepool {
        QmPlayer *p = (__bridge QmPlayer *)h;
        double position = CMTimeGetSeconds(p.player.currentTime);
        return {isfinite(position) ? MAX(position, 0) : 0,
                p.duration,
                p.player.volume,
                p.player.rate != 0,
                (bool)p.player.muted,
                p.player.currentItem.status == AVPlayerItemStatusFailed};
    }
}

// Frame in points from the top left of the window content. No size hides the video.
extern "C" void qm_player_place(void *h, intptr_t window, double x, double y, double w, double h_) {
    QmPlayer *p = (__bridge QmPlayer *)h;
    onMain(^{
        if (w <= 0 || h_ <= 0 || !window) {
            p.view.hidden = YES;
            return;
        }
        NSView *parent = ((__bridge NSWindow *)(void *)window).contentView;
        if (!p.view) {
            AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:p.player];
            layer.videoGravity = AVLayerVideoGravityResizeAspect;
            layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
            p.view = [QmVideoView new];
            p.view.layer = layer;
            p.view.wantsLayer = YES;
        }
        if (p.view.superview != parent) [parent addSubview:p.view positioned:NSWindowAbove relativeTo:nil];
        p.view.frame = NSMakeRect(x, parent.isFlipped ? y : parent.bounds.size.height - y - h_, w, h_);
        p.view.hidden = NO;
    });
}

@interface QmReader : NSObject
@property(strong) AVURLAsset *asset;
@property(strong) AVAssetTrack *track;
@property(strong) AVAssetReader *reader;
@property(strong) AVAssetReaderTrackOutput *output;
@property double last, until;
@property bool eof;
@end
@implementation QmReader
@end

extern "C" void *qm_frames_open(const char *path) {
    @autoreleasepool {
        AVURLAsset *asset = playable(path, true);
        if (!asset) return nil;
        QmReader *r = [QmReader new];
        r.asset = asset;
        r.track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        return (void *)CFBridgingRetain(r);
    }
}

extern "C" void qm_frames_close(void *h) {
    @autoreleasepool {
        QmReader *r = CFBridgingRelease(h);
        [r.reader cancelReading];
    }
}

static bool restart(QmReader *r, double at) {
    [r.reader cancelReading];
    r.reader = [AVAssetReader assetReaderWithAsset:r.asset error:nil];
    r.output = [AVAssetReaderTrackOutput
        assetReaderTrackOutputWithTrack:r.track
                         outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)}];
    r.output.alwaysCopiesSampleData = NO;
    if (!r.reader || ![r.reader canAddOutput:r.output]) return false;
    [r.reader addOutput:r.output];
    // A second early, so the frame that covers the time is read too.
    CMTime start = CMTimeMakeWithSeconds(MAX(at - 1, 0), 90000);
    // A track that starts late reads as black up to its first frame.
    for (AVAssetTrackSegment *segment in r.track.segments) {
        if (segment.empty) continue;
        start = CMTimeMaximum(start, segment.timeMapping.target.start);
        break;
    }
    r.reader.timeRange = CMTimeRangeMake(start, kCMTimePositiveInfinity);
    r.last = -1;
    r.until = 0;
    r.eof = false;
    return [r.reader startReading];
}

// 1 new RGBA frame (free it with free), 0 same frame, -1 no frames, -2 bad size, -3 cannot read.
extern "C" int qm_frames_read(void *h, double at, uint8_t **out, int *width, int *height) {
    @autoreleasepool {
        QmReader *r = (__bridge QmReader *)h;
        if (!r.reader || at < r.last - 0.001 || at > r.until + 1) {
            if (!restart(r, at)) return -3;
        }
        if (r.eof || at < r.until) return 0;
        CMSampleBufferRef found = nullptr;
        for (int i = 0; i < 600; i++) {
            CMSampleBufferRef sample = [r.output copyNextSampleBuffer];
            if (!sample) {
                if (r.reader.status == AVAssetReaderStatusFailed) {
                    if (found) CFRelease(found);
                    return -3;
                }
                r.eof = true;
                break;
            }
            if (!CMSampleBufferGetImageBuffer(sample)) {
                CFRelease(sample);
                continue;
            }
            double time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
            double span = CMTimeGetSeconds(CMSampleBufferGetDuration(sample));
            if (!(span > 0)) span = r.track.nominalFrameRate > 0 ? 1. / r.track.nominalFrameRate : 1. / 30;
            r.last = time;
            r.until = time + span;
            if (found) CFRelease(found);
            found = sample;
            if (r.until > at) break;
        }
        if (!found) return r.last < 0 ? -1 : 0;
        // Before the first frame the time asked for counts, or every call would seek again.
        r.last = MIN(r.last, at);
        CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(found);
        size_t w = CVPixelBufferGetWidth(buffer), hh = CVPixelBufferGetHeight(buffer);
        int result = -2;
        if (w && hh && w <= 8192 && hh <= 8192 && w * hh <= 33554432 &&
            CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
            const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(buffer);
            size_t stride = CVPixelBufferGetBytesPerRow(buffer);
            // Phone videos carry their rotation in the track.
            CGAffineTransform t = r.track.preferredTransform;
            int turn = t.b > 0.5 ? 1 : t.a < -0.5 ? 2 : t.b < -0.5 ? 3 : 0;
            size_t dw = turn & 1 ? hh : w, dh = turn & 1 ? w : hh;
            uint8_t *pixels = (uint8_t *)malloc(dw * dh * 4);
            if (pixels) {
                for (size_t y = 0; y < hh; y++) {
                    const uint8_t *src = base + y * stride;
                    for (size_t x = 0; x < w; x++, src += 4) {
                        size_t dx = turn == 0 ? x : turn == 1 ? hh - 1 - y : turn == 2 ? w - 1 - x : y;
                        size_t dy = turn == 0 ? y : turn == 1 ? x : turn == 2 ? hh - 1 - y : w - 1 - x;
                        uint8_t *dst = pixels + (dy * dw + dx) * 4;
                        dst[0] = src[2];
                        dst[1] = src[1];
                        dst[2] = src[0];
                        dst[3] = 255;
                    }
                }
                *out = pixels;
                *width = (int)dw;
                *height = (int)dh;
                result = 1;
            }
            CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        }
        CFRelease(found);
        return result;
    }
}

// Evenly spaced small RGBA pictures of a video, each with its number. `got` answers false to stop.
extern "C" void qm_strip(const char *path, int count, int height, bool (*got)(void *, int, const uint8_t *, int, int), void *data) {
    @autoreleasepool {
        AVURLAsset *asset = playable(path, true);
        double length = CMTimeGetSeconds(asset.duration);
        if (!asset || !isfinite(length) || length <= 0) return;
        AVAssetImageGenerator *source = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        source.appliesPreferredTrackTransform = YES;
        source.maximumSize = CGSizeMake(0, height);
        // Any frame near the time will do. Exact ones would decode everything since the last keyframe.
        source.requestedTimeToleranceBefore = source.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(length / count / 2, 90000);
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        for (int i = 0; i < count; i++) {
            @autoreleasepool {
                CGImageRef picture = [source copyCGImageAtTime:CMTimeMakeWithSeconds((i + 0.5) * length / count, 90000) actualTime:nil error:nil];
                if (!picture) continue;
                size_t w = CGImageGetWidth(picture), h = CGImageGetHeight(picture);
                NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
                CGContextRef canvas = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
                if (canvas) CGContextDrawImage(canvas, CGRectMake(0, 0, w, h), picture);
                CGImageRelease(picture);
                bool more = !canvas || got(data, i, (const uint8_t *)pixels.bytes, (int)w, (int)h);
                if (canvas) CGContextRelease(canvas);
                if (!more) break;
            }
        }
        CGColorSpaceRelease(space);
    }
}
