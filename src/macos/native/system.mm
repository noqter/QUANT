// Text recognition, PDF pages, Trash, pasteboard files and installed games.
#import "common.h"
#import <PDFKit/PDFKit.h>
#import <Vision/Vision.h>

extern "C" void qm_free(void *p) { free(p); }

static CGImageRef imageFrom(const uint8_t *rgba, int w, int h) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CFDataRef data = CFDataCreate(nullptr, rgba, (CFIndex)w * h * 4);
    CGDataProviderRef source = CGDataProviderCreateWithCFData(data);
    CGImageRef img = CGImageCreate(w, h, 8, 32, (size_t)w * 4, space,
                                   (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big,
                                   source, nullptr, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(source);
    CFRelease(data);
    CGColorSpaceRelease(space);
    return img;
}

// The recognized lines from top to bottom, or null with the reason in `error`.
extern "C" char *qm_ocr(const uint8_t *rgba, int w, int h, const char *lang, char **error) {
    @autoreleasepool {
        if (w < 3 || h < 3) return strdup("");
        VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.usesLanguageCorrection = YES;
        NSArray<NSString *> *known = [request supportedRecognitionLanguagesAndReturnError:nil] ?: @[];
        NSMutableArray<NSString *> *wanted = [NSMutableArray new];
        NSString *code = text(lang);
        BOOL any = [code isEqualToString:@"auto"];
        for (NSString *want in any ? NSLocale.preferredLanguages : @[ code ]) {
            NSString *base = [want componentsSeparatedByString:@"-"].firstObject;
            for (NSString *k in known)
                if (![wanted containsObject:k] && ([k isEqualToString:want] || [[k componentsSeparatedByString:@"-"].firstObject isEqualToString:base])) {
                    [wanted addObject:k];
                    break;
                }
        }
        if (![wanted containsObject:@"en-US"]) [wanted addObject:@"en-US"];
        request.recognitionLanguages = wanted;
        request.automaticallyDetectsLanguage = any;
        CGImageRef img = imageFrom(rgba, w, h);
        NSError *failure = nil;
        BOOL ok = [[[VNImageRequestHandler alloc] initWithCGImage:img options:@{}] performRequests:@[ request ] error:&failure];
        CGImageRelease(img);
        if (!ok) {
            if (error) *error = copyText(failure.localizedDescription ?: @"Vision");
            return nullptr;
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray new];
        for (VNRecognizedTextObservation *item in request.results) {
            VNRecognizedText *best = [item topCandidates:1].firstObject;
            if (best) [lines addObject:best.string];
        }
        return copyText([lines componentsJoinedByString:@"\n"]);
    }
}

// How much each pixel belongs to the foreground, 0 to 255. Null without a foreground, or with the reason in `error`.
extern "C" uint8_t *qm_foreground(const uint8_t *rgba, int w, int h, char **error) {
    @autoreleasepool {
        CGImageRef img = imageFrom(rgba, w, h);
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:img options:@{}];
        CGImageRelease(img);
        VNGenerateForegroundInstanceMaskRequest *request = [VNGenerateForegroundInstanceMaskRequest new];
        NSError *failure = nil;
        BOOL ok = [handler performRequests:@[ request ] error:&failure];
        VNInstanceMaskObservation *found = request.results.firstObject;
        CVPixelBufferRef mask = nullptr;
        if (ok && found) mask = [found generateScaledMaskForImageForInstances:found.allInstances fromRequestHandler:handler error:&failure];
        if (failure && error) *error = copyText(failure.localizedDescription);
        if (!mask) return nullptr;
        CVPixelBufferLockBaseAddress(mask, kCVPixelBufferLock_ReadOnly);
        uint8_t *out = nullptr;
        if ((int)CVPixelBufferGetWidth(mask) == w && (int)CVPixelBufferGetHeight(mask) == h &&
            CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float) {
            out = (uint8_t *)malloc((size_t)w * h);
            const char *base = (const char *)CVPixelBufferGetBaseAddress(mask);
            for (int y = 0; out && y < h; y++) {
                const float *row = (const float *)(base + y * CVPixelBufferGetBytesPerRow(mask));
                for (int x = 0; x < w; x++) out[(size_t)y * w + x] = (uint8_t)lroundf(fminf(fmaxf(row[x], 0), 1) * 255);
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(mask);
        return out;
    }
}

// Pages in the document, -1 when it cannot be opened or needs a password.
extern "C" int qm_pdf_pages(const char *path) {
    @autoreleasepool {
        PDFDocument *pdf = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:text(path)]];
        return !pdf || pdf.isLocked ? -1 : (int)pdf.pageCount;
    }
}
// One page as RGBA on white. The longer side has `limit` pixels.
extern "C" uint8_t *qm_pdf_draw(const char *path, int index, int limit, int *w, int *h) {
    @autoreleasepool {
        PDFDocument *pdf = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:text(path)]];
        PDFPage *page = pdf.isLocked ? nil : [pdf pageAtIndex:index];
        if (!page) return nullptr;
        CGRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
        if (page.rotation % 180 != 0) box.size = CGSizeMake(box.size.height, box.size.width);
        double scale = limit / MAX(MAX(box.size.width, box.size.height), 1.0);
        *w = MAX(1, (int)(box.size.width * scale));
        *h = MAX(1, (int)(box.size.height * scale));
        uint8_t *out = (uint8_t *)malloc((size_t)*w * *h * 4);
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(out, *w, *h, 8, (size_t)*w * 4, space,
                                                 (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!ctx) {
            free(out);
            return nullptr;
        }
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, *w, *h));
        CGContextScaleCTM(ctx, scale, scale);
        [page drawWithBox:kPDFDisplayBoxCropBox toContext:ctx];
        CGContextRelease(ctx);
        return out;
    }
}

extern "C" bool qm_trash(const char *path) {
    @autoreleasepool {
        return [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:text(path)] resultingItemURL:nil error:nil];
    }
}

// Finder and chat apps paste these as files.
extern "C" bool qm_copy_files(const char *const *paths, int count) {
    @autoreleasepool {
        NSMutableArray<NSURL *> *urls = [NSMutableArray new];
        for (int i = 0; i < count; i++) [urls addObject:[NSURL fileURLWithPath:text(paths[i])]];
        NSPasteboard *board = NSPasteboard.generalPasteboard;
        [board clearContents];
        return [board writeObjects:urls];
    }
}

// Executables of installed apps that declare a games category, one per line.
extern "C" char *qm_games(void) {
    @autoreleasepool {
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *home = NSHomeDirectory();
        NSArray<NSString *> *roots = @[
            @"/Applications", [home stringByAppendingPathComponent:@"Applications"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common"]
        ];
        NSMutableArray<NSString *> *games = [NSMutableArray new];
        for (NSString *root in roots) {
            BOOL steam = [root hasSuffix:@"steamapps/common"];
            NSMutableArray<NSString *> *apps = [NSMutableArray new];
            for (NSString *name in [files contentsOfDirectoryAtPath:root error:nil]) {
                NSString *path = [root stringByAppendingPathComponent:name];
                if ([name.pathExtension isEqualToString:@"app"]) {
                    [apps addObject:path];
                    continue;
                }
                for (NSString *inner in [files contentsOfDirectoryAtPath:path error:nil])
                    if ([inner.pathExtension isEqualToString:@"app"]) [apps addObject:[path stringByAppendingPathComponent:inner]];
            }
            for (NSString *path in apps) {
                NSBundle *bundle = [NSBundle bundleWithPath:path];
                NSString *kind = [bundle objectForInfoDictionaryKey:@"LSApplicationCategoryType"];
                if (bundle.executablePath && (steam || ([kind isKindOfClass:NSString.class] && [kind hasSuffix:@"games"])))
                    [games addObject:bundle.executablePath];
            }
        }
        return copyText([games componentsJoinedByString:@"\n"]);
    }
}
