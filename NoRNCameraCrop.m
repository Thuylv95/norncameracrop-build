#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <math.h>

static const void *kTrimmedCGImageAssocKey = &kTrimmedCGImageAssocKey;
static __thread BOOL g_inPhotoDataHook = NO;

// Trạng thái hook RNCamera / RNImageUtils / Preview
static BOOL g_hookedCropCls = NO;
static BOOL g_hookedCropInst = NO;
static BOOL g_hookedForceUpCls = NO;
static BOOL g_hookedWriteImgCls = NO;
static BOOL g_hookedTakePic = NO;
static BOOL g_hookedTakePicOrient = NO;
static BOOL g_hookedPreview = NO;
static BOOL g_hookedCapturePhoto = NO;

// Con trỏ hàm gốc
static UIImage *(*orig_cropImageToRect_cls)(id, SEL, UIImage *, CGRect) = NULL;
static UIImage *(*orig_cropImageToRect_inst)(id, SEL, UIImage *, CGRect) = NULL;
static UIImage *(*orig_forceUpOrientation_cls)(id, SEL, UIImage *) = NULL;
static NSString *(*orig_writeImageToPath_cls)(id, SEL, NSData *, NSString *) = NULL;
static void (*orig_takePicture)(id, SEL, NSDictionary *, id, id) = NULL;
static void (*orig_takePictureOrient)(id, SEL, NSDictionary *, id, id) = NULL;
static CGRect (*orig_metadataRect)(id, SEL, CGRect) = NULL;
static void (*orig_capturePhoto)(id, SEL, id, id) = NULL;

// Con trỏ hàm gốc ở cửa ra cuối cùng AVCapturePhoto / AVCaptureStillImageOutput (nằm trên C.dylib)
static NSData *(*orig_fileDataRep)(id, SEL) = NULL;
static NSData *(*orig_fileDataRepCustom)(id, SEL, id) = NULL;
static NSData *(*orig_fileDataRepReplace)(id, SEL, id, id, CVPixelBufferRef, id) = NULL;
static CGImageRef (*orig_cgImageRep)(id, SEL) = NULL;
static NSData *(*orig_jpegStillData)(id, SEL, void *) = NULL;

static void ensureCaptureOutputHooksAreOutermost(void);

// ============================================================================
// PHẦN 1: Chuẩn hóa hướng ảnh & cắt bỏ 2 dải đen đối xứng (trên/dưới, trái/phải)
// ============================================================================

static UIImage *normalizeImageUp(UIImage *img) {
    if (!img || img.imageOrientation == UIImageOrientationUp) {
        return img;
    }
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    CGSize pixelSize = CGSizeMake((CGFloat)llround(img.size.width * img.scale),
                                  (CGFloat)llround(img.size.height * img.scale));
    if (pixelSize.width < 1.0 || pixelSize.height < 1.0) {
        return img;
    }
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:pixelSize format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0.0, 0.0, pixelSize.width, pixelSize.height)];
    }];
}

static UIImage *stripBakedBlackBars(UIImage *image, BOOL *didTrimOut) {
    if (didTrimOut) {
        *didTrimOut = NO;
    }
    if (!image || !image.CGImage) {
        return image;
    }

    CGImageRef cgImg = image.CGImage;
    size_t fullW = CGImageGetWidth(cgImg);
    size_t fullH = CGImageGetHeight(cgImg);
    if (fullW < 64 || fullH < 64) {
        return image;
    }

    size_t maxDim = 320;
    size_t tw = fullW;
    size_t th = fullH;
    if (fullW > maxDim || fullH > maxDim) {
        if (fullW >= fullH) {
            tw = maxDim;
            th = (size_t)llround((double)fullH * (double)maxDim / (double)fullW);
        } else {
            th = maxDim;
            tw = (size_t)llround((double)fullW * (double)maxDim / (double)fullH);
        }
        if (tw < 16) tw = 16;
        if (th < 16) th = 16;
    }

    uint8_t *buf = (uint8_t *)calloc(tw * th * 4, 1);
    if (!buf) {
        return image;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf,
                                             tw,
                                             th,
                                             8,
                                             tw * 4,
                                             cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(buf);
        return image;
    }

    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)tw, (CGFloat)th), cgImg);
    CGContextRelease(ctx);

    const uint8_t blackThresh = 22;

    // 1. Quét dải đen Trên & Dưới
    size_t sx0 = (size_t)(tw * 0.05);
    size_t sx1 = (size_t)(tw * 0.95);
    if (sx1 <= sx0) { sx0 = 0; sx1 = tw; }
    size_t rowMaxOutliers = (sx1 - sx0) / 50; // cho phép tối đa 2% nhiễu nén JPEG

    size_t topBars = 0;
    for (size_t y = 0; y < th; y++) {
        size_t outliers = 0;
        const uint8_t *rowPtr = buf + (y * tw * 4);
        for (size_t x = sx0; x < sx1; x++) {
            const uint8_t *px = rowPtr + (x * 4);
            if (px[0] > blackThresh || px[1] > blackThresh || px[2] > blackThresh) {
                if (++outliers > rowMaxOutliers) break;
            }
        }
        if (outliers <= rowMaxOutliers) topBars++; else break;
    }

    size_t botBars = 0;
    for (size_t i = 0; i < th; i++) {
        size_t y = th - 1 - i;
        size_t outliers = 0;
        const uint8_t *rowPtr = buf + (y * tw * 4);
        for (size_t x = sx0; x < sx1; x++) {
            const uint8_t *px = rowPtr + (x * 4);
            if (px[0] > blackThresh || px[1] > blackThresh || px[2] > blackThresh) {
                if (++outliers > rowMaxOutliers) break;
            }
        }
        if (outliers <= rowMaxOutliers) botBars++; else break;
    }

    // 2. Quét dải đen Trái & Phải
    size_t sy0 = (size_t)(th * 0.05);
    size_t sy1 = (size_t)(th * 0.95);
    if (sy1 <= sy0) { sy0 = 0; sy1 = th; }
    size_t colMaxOutliers = (sy1 - sy0) / 50;

    size_t leftBars = 0;
    for (size_t x = 0; x < tw; x++) {
        size_t outliers = 0;
        for (size_t y = sy0; y < sy1; y++) {
            const uint8_t *px = buf + ((y * tw + x) * 4);
            if (px[0] > blackThresh || px[1] > blackThresh || px[2] > blackThresh) {
                if (++outliers > colMaxOutliers) break;
            }
        }
        if (outliers <= colMaxOutliers) leftBars++; else break;
    }

    size_t rightBars = 0;
    for (size_t i = 0; i < tw; i++) {
        size_t x = tw - 1 - i;
        size_t outliers = 0;
        for (size_t y = sy0; y < sy1; y++) {
            const uint8_t *px = buf + ((y * tw + x) * 4);
            if (px[0] > blackThresh || px[1] > blackThresh || px[2] > blackThresh) {
                if (++outliers > colMaxOutliers) break;
            }
        }
        if (outliers <= colMaxOutliers) rightBars++; else break;
    }

    free(buf);

    BOOL tbValid = ((double)topBars >= (double)th * 0.04 &&
                    (double)botBars >= (double)th * 0.04 &&
                    llabs((long long)topBars - (long long)botBars) <= (long long)((double)th * 0.08) + 2 &&
                    (topBars + botBars) < th &&
                    (double)(th - topBars - botBars) >= (double)th * 0.30);

    BOOL lrValid = ((double)leftBars >= (double)tw * 0.04 &&
                    (double)rightBars >= (double)tw * 0.04 &&
                    llabs((long long)leftBars - (long long)rightBars) <= (long long)((double)tw * 0.08) + 2 &&
                    (leftBars + rightBars) < tw &&
                    (double)(tw - leftBars - rightBars) >= (double)tw * 0.30);

    if (!tbValid && !lrValid) {
        return image;
    }

    const size_t pad = 1;
    CGRect cropRect = CGRectZero;
    if (tbValid) {
        size_t yStart = (topBars + pad < th) ? (topBars + pad) : topBars;
        size_t yEnd = (th > botBars + pad) ? (th - botBars - pad) : (th - botBars);
        if (yEnd <= yStart) return image;
        CGFloat cy0 = floor((double)yStart * (double)fullH / (double)th);
        CGFloat cy1 = ceil((double)yEnd * (double)fullH / (double)th);
        if (cy0 < 0.0) cy0 = 0.0;
        if (cy1 > (CGFloat)fullH) cy1 = (CGFloat)fullH;
        if (cy1 - cy0 < 32.0) return image;
        cropRect = CGRectMake(0.0, cy0, (CGFloat)fullW, cy1 - cy0);
    } else {
        size_t xStart = (leftBars + pad < tw) ? (leftBars + pad) : leftBars;
        size_t xEnd = (tw > rightBars + pad) ? (tw - rightBars - pad) : (tw - rightBars);
        if (xEnd <= xStart) return image;
        CGFloat cx0 = floor((double)xStart * (double)fullW / (double)tw);
        CGFloat cx1 = ceil((double)xEnd * (double)fullW / (double)tw);
        if (cx0 < 0.0) cx0 = 0.0;
        if (cx1 > (CGFloat)fullW) cx1 = (CGFloat)fullW;
        if (cx1 - cx0 < 32.0) return image;
        cropRect = CGRectMake(cx0, 0.0, cx1 - cx0, (CGFloat)fullH);
    }

    CGImageRef croppedCG = CGImageCreateWithImageInRect(cgImg, cropRect);
    if (!croppedCG) {
        return image;
    }

    UIImage *trimmed = [UIImage imageWithCGImage:croppedCG
                                           scale:image.scale
                                     orientation:image.imageOrientation];
    CGImageRelease(croppedCG);

    if (trimmed) {
        if (didTrimOut) *didTrimOut = YES;
        return trimmed;
    }
    return image;
}

// Xử lý dữ liệu ảnh JPEG ngay tại cửa ra AVCapturePhoto / AVCaptureStillImageOutput:
// - Nếu KHÔNG có dải đen: giữ nguyên 100% rawData gốc.
// - Nếu CÓ dải đen (vd ảnh ngang chụp khi cầm máy dọc): xoay upright (EXIF=1), cắt sạch dải đen rồi trả JPEG mới.
static NSData *processCapturedJPEGData(NSData *rawData) {
    if (![rawData isKindOfClass:[NSData class]] || rawData.length < 1024) {
        return rawData;
    }
    @autoreleasepool {
        UIImage *img = [UIImage imageWithData:rawData];
        if (!img) {
            return rawData;
        }
        UIImage *upright = normalizeImageUp(img);
        BOOL didTrim = NO;
        UIImage *trimmed = stripBakedBlackBars(upright, &didTrim);
        if (didTrim && trimmed) {
            NSData *cleanJPEG = UIImageJPEGRepresentation(trimmed, 0.92);
            if (cleanJPEG.length > 0) {
                return cleanJPEG;
            }
        }
    }
    return rawData;
}

// ============================================================================
// PHẦN 2: Hook trực tiếp cửa ra AVCapturePhoto & AVCaptureStillImageOutput
// ============================================================================

static NSData *hook_fileDataRep(id self, SEL _cmd) {
    if (!orig_fileDataRep) return nil;
    if (g_inPhotoDataHook) return orig_fileDataRep(self, _cmd);
    g_inPhotoDataHook = YES;
    NSData *raw = orig_fileDataRep(self, _cmd);
    NSData *res = processCapturedJPEGData(raw);
    g_inPhotoDataHook = NO;
    return res;
}

static NSData *hook_fileDataRepCustom(id self, SEL _cmd, id customizer) {
    if (!orig_fileDataRepCustom) return nil;
    if (g_inPhotoDataHook) return orig_fileDataRepCustom(self, _cmd, customizer);
    g_inPhotoDataHook = YES;
    NSData *raw = orig_fileDataRepCustom(self, _cmd, customizer);
    NSData *res = processCapturedJPEGData(raw);
    g_inPhotoDataHook = NO;
    return res;
}

static NSData *hook_fileDataRepReplace(id self, SEL _cmd, id meta, id thumbFmt, CVPixelBufferRef thumbPix, id depth) {
    if (!orig_fileDataRepReplace) return nil;
    if (g_inPhotoDataHook) return orig_fileDataRepReplace(self, _cmd, meta, thumbFmt, thumbPix, depth);
    g_inPhotoDataHook = YES;
    NSData *raw = orig_fileDataRepReplace(self, _cmd, meta, thumbFmt, thumbPix, depth);
    NSData *res = processCapturedJPEGData(raw);
    g_inPhotoDataHook = NO;
    return res;
}

static CGImageRef hook_cgImageRep(id self, SEL _cmd) {
    if (!orig_cgImageRep) return NULL;
    CGImageRef rawCG = orig_cgImageRep(self, _cmd);
    if (!rawCG) return NULL;
    @autoreleasepool {
        UIImage *tmp = [UIImage imageWithCGImage:rawCG];
        BOOL didTrim = NO;
        UIImage *trimmed = stripBakedBlackBars(tmp, &didTrim);
        if (didTrim && trimmed && trimmed.CGImage) {
            objc_setAssociatedObject(self, kTrimmedCGImageAssocKey, trimmed, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return trimmed.CGImage;
        }
    }
    return rawCG;
}

static NSData *hook_jpegStillData(id self, SEL _cmd, void *sampleBuffer) {
    if (!orig_jpegStillData) return nil;
    if (g_inPhotoDataHook) return orig_jpegStillData(self, _cmd, sampleBuffer);
    g_inPhotoDataHook = YES;
    NSData *raw = orig_jpegStillData(self, _cmd, sampleBuffer);
    NSData *res = processCapturedJPEGData(raw);
    g_inPhotoDataHook = NO;
    return res;
}

static void hook_capturePhoto(id self, SEL _cmd, id settings, id delegate) {
    // Đảm bảo ngay trước mỗi lần bấm chụp, hook của mình luôn nằm ngoài cùng trên C.dylib
    ensureCaptureOutputHooksAreOutermost();
    if (orig_capturePhoto) {
        orig_capturePhoto(self, _cmd, settings, delegate);
    }
}

static void ensureCaptureOutputHooksAreOutermost(void) {
    Class avPhoto = objc_getClass("AVCapturePhoto");
    if (avPhoto) {
        Method m1 = class_getInstanceMethod(avPhoto, @selector(fileDataRepresentation));
        if (m1) {
            IMP cur = method_getImplementation(m1);
            if (cur && cur != (IMP)hook_fileDataRep) {
                orig_fileDataRep = (NSData *(*)(id, SEL))cur;
                method_setImplementation(m1, (IMP)hook_fileDataRep);
            }
        }
        Method m2 = class_getInstanceMethod(avPhoto, @selector(fileDataRepresentationWithCustomizer:));
        if (m2) {
            IMP cur = method_getImplementation(m2);
            if (cur && cur != (IMP)hook_fileDataRepCustom) {
                orig_fileDataRepCustom = (NSData *(*)(id, SEL, id))cur;
                method_setImplementation(m2, (IMP)hook_fileDataRepCustom);
            }
        }
        SEL selReplace = sel_registerName("fileDataRepresentationWithReplacementMetadata:replacementEmbeddedThumbnailPhotoFormat:replacementEmbeddedThumbnailPixelBuffer:replacementDepthData:");
        Method m3 = class_getInstanceMethod(avPhoto, selReplace);
        if (m3) {
            IMP cur = method_getImplementation(m3);
            if (cur && cur != (IMP)hook_fileDataRepReplace) {
                orig_fileDataRepReplace = (NSData *(*)(id, SEL, id, id, CVPixelBufferRef, id))cur;
                method_setImplementation(m3, (IMP)hook_fileDataRepReplace);
            }
        }
        Method m4 = class_getInstanceMethod(avPhoto, @selector(CGImageRepresentation));
        if (m4) {
            IMP cur = method_getImplementation(m4);
            if (cur && cur != (IMP)hook_cgImageRep) {
                orig_cgImageRep = (CGImageRef (*)(id, SEL))cur;
                method_setImplementation(m4, (IMP)hook_cgImageRep);
            }
        }
    }

    Class avStill = objc_getClass("AVCaptureStillImageOutput");
    if (avStill) {
        SEL selJpeg = sel_registerName("jpegStillImageNSDataRepresentation:");
        Method mStill = class_getClassMethod(avStill, selJpeg);
        if (mStill) {
            IMP cur = method_getImplementation(mStill);
            if (cur && cur != (IMP)hook_jpegStillData) {
                orig_jpegStillData = (NSData *(*)(id, SEL, void *))cur;
                method_setImplementation(mStill, (IMP)hook_jpegStillData);
            }
        }
    }
}

// ============================================================================
// PHẦN 3: Giữ chống cắt khung 1.63x của RNCamera + dự phòng lớp file
// ============================================================================

static NSDictionary *sanitizeTakePictureOptions(NSDictionary *options) {
    if (!options) {
        return @{@"cropToPreview": @NO};
    }
    if (![options isKindOfClass:[NSDictionary class]]) {
        return options;
    }
    NSMutableDictionary *mutableOpts = [options mutableCopy];
    [mutableOpts removeObjectForKey:@"rectOfInterest"];
    mutableOpts[@"cropToPreview"] = @NO;
    return mutableOpts;
}

static NSString *resolveLocalPathFromURI(NSString *uri) {
    if (![uri isKindOfClass:[NSString class]] || uri.length == 0) {
        return nil;
    }
    if ([uri hasPrefix:@"file://"]) {
        NSString *raw = [uri substringFromIndex:7];
        NSString *decoded = [raw stringByRemovingPercentEncoding];
        return decoded.length > 0 ? decoded : raw;
    }
    return uri;
}

static id wrapResolveBlock(id resolve) {
    if (!resolve) {
        return nil;
    }
    void (^origResolve)(id) = (void (^)(id))resolve;
    void (^wrapped)(id) = ^(id result) {
        id finalResult = result;
        @autoreleasepool {
            if ([result isKindOfClass:[NSDictionary class]]) {
                NSDictionary *dict = (NSDictionary *)result;
                NSString *path = resolveLocalPathFromURI(dict[@"uri"]);
                if (path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    NSData *rawData = [NSData dataWithContentsOfFile:path];
                    UIImage *img = rawData ? [UIImage imageWithData:rawData] : nil;
                    UIImage *upright = normalizeImageUp(img);
                    BOOL didTrim = NO;
                    UIImage *trimmed = stripBakedBlackBars(upright, &didTrim);
                    if (didTrim && trimmed) {
                        NSData *jpegData = UIImageJPEGRepresentation(trimmed, 0.92);
                        if (jpegData && [jpegData writeToFile:path atomically:YES]) {
                            NSMutableDictionary *mut = [dict mutableCopy];
                            NSInteger newW = (NSInteger)llround(trimmed.size.width * trimmed.scale);
                            NSInteger newH = (NSInteger)llround(trimmed.size.height * trimmed.scale);
                            mut[@"width"] = @(newW);
                            mut[@"height"] = @(newH);
                            if ([mut[@"base64"] isKindOfClass:[NSString class]]) {
                                mut[@"base64"] = [jpegData base64EncodedStringWithOptions:0];
                            }
                            if ([mut[@"exif"] isKindOfClass:[NSDictionary class]]) {
                                NSMutableDictionary *exif = [mut[@"exif"] mutableCopy];
                                exif[@"Orientation"] = @(1);
                                exif[@"PixelXDimension"] = @(newW);
                                exif[@"PixelYDimension"] = @(newH);
                                mut[@"exif"] = exif;
                            }
                            finalResult = mut;
                        }
                    }
                }
            }
        }
        origResolve(finalResult);
    };
    return [wrapped copy];
}

static UIImage *hook_cropImageToRect_cls(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        UIImage *upright = normalizeImageUp(image);
        BOOL didTrim = NO;
        UIImage *trimmed = stripBakedBlackBars(upright, &didTrim);
        return didTrim ? trimmed : image;
    }
    return orig_cropImageToRect_cls ? orig_cropImageToRect_cls(self, _cmd, image, rect) : nil;
}

static UIImage *hook_cropImageToRect_inst(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        UIImage *upright = normalizeImageUp(image);
        BOOL didTrim = NO;
        UIImage *trimmed = stripBakedBlackBars(upright, &didTrim);
        return didTrim ? trimmed : image;
    }
    return orig_cropImageToRect_inst ? orig_cropImageToRect_inst(self, _cmd, image, rect) : nil;
}

static UIImage *hook_forceUpOrientation_cls(id self, SEL _cmd, UIImage *image) {
    UIImage *upright = orig_forceUpOrientation_cls ? orig_forceUpOrientation_cls(self, _cmd, image) : image;
    return stripBakedBlackBars(upright, NULL);
}

static NSString *hook_writeImageToPath_cls(id self, SEL _cmd, NSData *imageData, NSString *path) {
    NSData *cleanData = processCapturedJPEGData(imageData);
    return orig_writeImageToPath_cls ? orig_writeImageToPath_cls(self, _cmd, cleanData, path) : nil;
}

static void hook_takePicture(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
    ensureCaptureOutputHooksAreOutermost();
    NSDictionary *safeOpts = sanitizeTakePictureOptions(options);
    id safeResolve = wrapResolveBlock(resolve);
    if (orig_takePicture) {
        orig_takePicture(self, _cmd, safeOpts, safeResolve, reject);
    }
}

static void hook_takePictureOrient(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
    ensureCaptureOutputHooksAreOutermost();
    NSDictionary *safeOpts = sanitizeTakePictureOptions(options);
    id safeResolve = wrapResolveBlock(resolve);
    if (orig_takePictureOrient) {
        orig_takePictureOrient(self, _cmd, safeOpts, safeResolve, reject);
    }
}

static CGRect hook_metadataRect(AVCaptureVideoPreviewLayer *self, SEL _cmd, CGRect rectInLayerCoordinates) {
    CGRect bounds = self.bounds;
    BOOL isFullPreviewBounds =
        fabs(rectInLayerCoordinates.size.width - bounds.size.width) < 2.0 &&
        fabs(rectInLayerCoordinates.size.height - bounds.size.height) < 2.0;

    if (isFullPreviewBounds) {
        return CGRectMake(0.0, 0.0, 1.0, 1.0);
    }
    return orig_metadataRect ? orig_metadataRect(self, _cmd, rectInLayerCoordinates) : CGRectMake(0.0, 0.0, 1.0, 1.0);
}

static void installNoRNCameraCropHooks(void) {
    // 1. Hook trigger chụp ảnh AVCapturePhotoOutput để luôn đặt lại hook AVCapturePhoto ngoài cùng
    Class avPhotoOut = objc_getClass("AVCapturePhotoOutput");
    if (avPhotoOut && !g_hookedCapturePhoto) {
        Method mCap = class_getInstanceMethod(avPhotoOut, @selector(capturePhotoWithSettings:delegate:));
        if (mCap) {
            orig_capturePhoto = (void (*)(id, SEL, id, id))method_getImplementation(mCap);
            method_setImplementation(mCap, (IMP)hook_capturePhoto);
            g_hookedCapturePhoto = YES;
        }
    }

    // 2. Hook trực tiếp AVCapturePhoto & AVCaptureStillImageOutput
    ensureCaptureOutputHooksAreOutermost();

    // 3. Hook AVCaptureVideoPreviewLayer
    if (!g_hookedPreview) {
        Method mPreview = class_getInstanceMethod([AVCaptureVideoPreviewLayer class],
                                                  @selector(metadataOutputRectOfInterestForRect:));
        if (mPreview) {
            orig_metadataRect = (CGRect (*)(id, SEL, CGRect))method_getImplementation(mPreview);
            method_setImplementation(mPreview, (IMP)hook_metadataRect);
            g_hookedPreview = YES;
        }
    }

    // 4. Hook RNImageUtils
    Class rnImageUtils = objc_getClass("RNImageUtils");
    if (rnImageUtils) {
        if (!g_hookedCropCls) {
            Method mCropCls = class_getClassMethod(rnImageUtils, @selector(cropImage:toRect:));
            if (mCropCls) {
                orig_cropImageToRect_cls = (UIImage *(*)(id, SEL, UIImage *, CGRect))method_getImplementation(mCropCls);
                method_setImplementation(mCropCls, (IMP)hook_cropImageToRect_cls);
                g_hookedCropCls = YES;
            }
        }
        if (!g_hookedCropInst) {
            Method mCropInst = class_getInstanceMethod(rnImageUtils, @selector(cropImage:toRect:));
            if (mCropInst) {
                orig_cropImageToRect_inst = (UIImage *(*)(id, SEL, UIImage *, CGRect))method_getImplementation(mCropInst);
                method_setImplementation(mCropInst, (IMP)hook_cropImageToRect_inst);
                g_hookedCropInst = YES;
            }
        }
        if (!g_hookedForceUpCls) {
            Method mForceUp = class_getClassMethod(rnImageUtils, @selector(forceUpOrientation:));
            if (mForceUp) {
                orig_forceUpOrientation_cls = (UIImage *(*)(id, SEL, UIImage *))method_getImplementation(mForceUp);
                method_setImplementation(mForceUp, (IMP)hook_forceUpOrientation_cls);
                g_hookedForceUpCls = YES;
            }
        }
        if (!g_hookedWriteImgCls) {
            Method mWrite = class_getClassMethod(rnImageUtils, @selector(writeImage:toPath:));
            if (mWrite) {
                orig_writeImageToPath_cls = (NSString *(*)(id, SEL, NSData *, NSString *))method_getImplementation(mWrite);
                method_setImplementation(mWrite, (IMP)hook_writeImageToPath_cls);
                g_hookedWriteImgCls = YES;
            }
        }
    }

    // 5. Hook RNCamera
    Class rnCamera = objc_getClass("RNCamera");
    if (rnCamera) {
        if (!g_hookedTakePic) {
            Method mTakePic = class_getInstanceMethod(rnCamera, @selector(takePicture:resolve:reject:));
            if (mTakePic) {
                orig_takePicture = (void (*)(id, SEL, NSDictionary *, id, id))method_getImplementation(mTakePic);
                method_setImplementation(mTakePic, (IMP)hook_takePicture);
                g_hookedTakePic = YES;
            }
        }
        if (!g_hookedTakePicOrient) {
            Method mTakePicOrient = class_getInstanceMethod(rnCamera, @selector(takePictureWithOrientation:resolve:reject:));
            if (mTakePicOrient) {
                orig_takePictureOrient = (void (*)(id, SEL, NSDictionary *, id, id))method_getImplementation(mTakePicOrient);
                method_setImplementation(mTakePicOrient, (IMP)hook_takePictureOrient);
                g_hookedTakePicOrient = YES;
            }
        }
    }
}

__attribute__((constructor))
static void initNoRNCameraCrop(void) {
    installNoRNCameraCropHooks();

    dispatch_async(dispatch_get_main_queue(), ^{
        installNoRNCameraCropHooks();
    });

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        installNoRNCameraCropHooks();
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        installNoRNCameraCropHooks();
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        installNoRNCameraCropHooks();
    });
}
