#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <math.h>

// Trạng thái hook RNCamera / RNImageUtils / Preview
static BOOL g_hookedCropCls = NO;
static BOOL g_hookedCropInst = NO;
static BOOL g_hookedForceUpCls = NO;
static BOOL g_hookedWriteImgCls = NO;
static BOOL g_hookedTakePic = NO;
static BOOL g_hookedTakePicOrient = NO;
static BOOL g_hookedPreview = NO;

// Trạng thái hook MaxCamFrameRenderer (trong C.dylib / FakeCam)
static BOOL g_hookedMaxCamNatMatch = NO;
static BOOL g_hookedMaxCamComposed = NO;
static BOOL g_hookedMaxCamRenderUI = NO;
static BOOL g_hookedMaxCamRenderJPEG = NO;

static UIImage *(*orig_cropImageToRect_cls)(id, SEL, UIImage *, CGRect) = NULL;
static UIImage *(*orig_cropImageToRect_inst)(id, SEL, UIImage *, CGRect) = NULL;
static UIImage *(*orig_forceUpOrientation_cls)(id, SEL, UIImage *) = NULL;
static NSString *(*orig_writeImageToPath_cls)(id, SEL, NSData *, NSString *) = NULL;
static void (*orig_takePicture)(id, SEL, NSDictionary *, id, id) = NULL;
static void (*orig_takePictureOrient)(id, SEL, NSDictionary *, id, id) = NULL;
static CGRect (*orig_metadataRect)(id, SEL, CGRect) = NULL;

static CGSize (*orig_naturalSourceSizeForPosition)(id, SEL, NSInteger) = NULL;
static CGSize (*orig_naturalSourceSizeMatching)(id, SEL, NSInteger, CGSize) = NULL;
static id (*orig_composedUprightCIImage)(id, SEL, CGSize, NSInteger) = NULL;
static UIImage *(*orig_renderUIImageWithSize)(id, SEL, CGSize, NSInteger) = NULL;
static NSData *(*orig_renderJPEGDataWithSize)(id, SEL, CGSize, double, NSInteger) = NULL;

// ============================================================================
// PHẦN 1: Giữ đúng kích thước / tỷ lệ ảnh gốc ngay tại nguồn xuất ảnh C.dylib
// ============================================================================

static CGSize computeMatchedSourceSize(id renderer, CGSize requestedSize, NSInteger position) {
    if (!renderer || !orig_naturalSourceSizeForPosition) {
        return requestedSize;
    }
    CGSize nat = orig_naturalSourceSizeForPosition(renderer, @selector(naturalSourceSizeForPosition:), position);
    if (nat.width < 16.0 || nat.height < 16.0 || !isfinite(nat.width) || !isfinite(nat.height)) {
        return requestedSize;
    }
    CGFloat reqLong = fmax(requestedSize.width, requestedSize.height);
    CGFloat natLong = fmax(nat.width, nat.height);
    if (reqLong < 16.0 || !isfinite(reqLong)) {
        reqLong = natLong;
    }
    // Giữ nguyên tỷ lệ gốc (ngang ra ngang, dọc ra dọc) và không phóng lớn vượt độ phân giải ảnh gốc
    CGFloat targetLong = (natLong >= 640.0) ? fmin(reqLong, natLong) : reqLong;
    CGFloat scale = targetLong / natLong;
    NSInteger outW = (NSInteger)llround(nat.width * scale);
    NSInteger outH = (NSInteger)llround(nat.height * scale);
    if (outW < 16) outW = 16;
    if (outH < 16) outH = 16;
    outW = (outW + 1) & ~1;
    outH = (outH + 1) & ~1;
    return CGSizeMake((CGFloat)outW, (CGFloat)outH);
}

static CGSize hook_naturalSourceSizeMatching(id self, SEL _cmd, NSInteger position, CGSize targetAspect) {
    if (orig_naturalSourceSizeForPosition) {
        CGSize nat = orig_naturalSourceSizeForPosition(self, @selector(naturalSourceSizeForPosition:), position);
        if (nat.width >= 16.0 && nat.height >= 16.0 && isfinite(nat.width) && isfinite(nat.height)) {
            return nat;
        }
    }
    return orig_naturalSourceSizeMatching ? orig_naturalSourceSizeMatching(self, _cmd, position, targetAspect) : targetAspect;
}

static id hook_composedUprightCIImage(id self, SEL _cmd, CGSize size, NSInteger position) {
    CGSize matched = computeMatchedSourceSize(self, size, position);
    return orig_composedUprightCIImage ? orig_composedUprightCIImage(self, _cmd, matched, position) : nil;
}

static UIImage *hook_renderUIImageWithSize(id self, SEL _cmd, CGSize size, NSInteger position) {
    CGSize matched = computeMatchedSourceSize(self, size, position);
    return orig_renderUIImageWithSize ? orig_renderUIImageWithSize(self, _cmd, matched, position) : nil;
}

static NSData *hook_renderJPEGDataWithSize(id self, SEL _cmd, CGSize size, double quality, NSInteger position) {
    CGSize matched = computeMatchedSourceSize(self, size, position);
    return orig_renderJPEGDataWithSize ? orig_renderJPEGDataWithSize(self, _cmd, matched, quality, position) : nil;
}

// ============================================================================
// PHẦN 2: Lớp dự phòng cắt viền đen đối xứng + chặn cắt khung RNCamera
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

    const uint8_t blackThresh = 16;

    size_t sx0 = (size_t)(tw * 0.05);
    size_t sx1 = (size_t)(tw * 0.95);
    if (sx1 <= sx0) { sx0 = 0; sx1 = tw; }
    size_t rowMaxOutliers = (sx1 - sx0) / 100;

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

    size_t sy0 = (size_t)(th * 0.05);
    size_t sy1 = (size_t)(th * 0.95);
    if (sy1 <= sy0) { sy0 = 0; sy1 = th; }
    size_t colMaxOutliers = (sy1 - sy0) / 100;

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

    BOOL tbValid = ((double)topBars >= (double)th * 0.05 &&
                    (double)botBars >= (double)th * 0.05 &&
                    llabs((long long)topBars - (long long)botBars) <= (long long)((double)th * 0.06) + 2 &&
                    (topBars + botBars) < th &&
                    (double)(th - topBars - botBars) >= (double)th * 0.35);

    BOOL lrValid = ((double)leftBars >= (double)tw * 0.05 &&
                    (double)rightBars >= (double)tw * 0.05 &&
                    llabs((long long)leftBars - (long long)rightBars) <= (long long)((double)tw * 0.06) + 2 &&
                    (leftBars + rightBars) < tw &&
                    (double)(tw - leftBars - rightBars) >= (double)tw * 0.35);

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
                NSString *uri = dict[@"uri"];
                if ([uri isKindOfClass:[NSString class]] && uri.length > 0) {
                    NSURL *url = [uri hasPrefix:@"file://"] ? [NSURL URLWithString:uri] : [NSURL fileURLWithPath:uri];
                    NSString *path = url.path;
                    if (path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                        NSData *rawData = [NSData dataWithContentsOfFile:path];
                        UIImage *img = rawData ? [UIImage imageWithData:rawData] : nil;
                        BOOL didTrim = NO;
                        UIImage *trimmed = stripBakedBlackBars(img, &didTrim);
                        if (didTrim && trimmed) {
                            UIImage *upright = normalizeImageUp(trimmed);
                            NSData *jpegData = UIImageJPEGRepresentation(upright, 0.92);
                            if (jpegData && [jpegData writeToFile:path atomically:YES]) {
                                NSMutableDictionary *mut = [dict mutableCopy];
                                NSInteger newW = (NSInteger)llround(upright.size.width * upright.scale);
                                NSInteger newH = (NSInteger)llround(upright.size.height * upright.scale);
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
        }
        origResolve(finalResult);
    };
    return [wrapped copy];
}

static UIImage *hook_cropImageToRect_cls(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        return stripBakedBlackBars(image, NULL);
    }
    return orig_cropImageToRect_cls ? orig_cropImageToRect_cls(self, _cmd, image, rect) : nil;
}

static UIImage *hook_cropImageToRect_inst(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        return stripBakedBlackBars(image, NULL);
    }
    return orig_cropImageToRect_inst ? orig_cropImageToRect_inst(self, _cmd, image, rect) : nil;
}

static UIImage *hook_forceUpOrientation_cls(id self, SEL _cmd, UIImage *image) {
    UIImage *upright = orig_forceUpOrientation_cls ? orig_forceUpOrientation_cls(self, _cmd, image) : image;
    return stripBakedBlackBars(upright, NULL);
}

static NSString *hook_writeImageToPath_cls(id self, SEL _cmd, NSData *imageData, NSString *path) {
    NSData *dataToWrite = imageData;
    @autoreleasepool {
        if ([imageData isKindOfClass:[NSData class]] && imageData.length > 0) {
            UIImage *img = [UIImage imageWithData:imageData];
            BOOL didTrim = NO;
            UIImage *trimmed = stripBakedBlackBars(img, &didTrim);
            if (didTrim && trimmed) {
                UIImage *upright = normalizeImageUp(trimmed);
                NSData *reencoded = UIImageJPEGRepresentation(upright, 0.92);
                if (reencoded.length > 0) {
                    dataToWrite = reencoded;
                }
            }
        }
    }
    return orig_writeImageToPath_cls ? orig_writeImageToPath_cls(self, _cmd, dataToWrite, path) : nil;
}

static void hook_takePicture(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
    NSDictionary *safeOpts = sanitizeTakePictureOptions(options);
    id safeResolve = wrapResolveBlock(resolve);
    if (orig_takePicture) {
        orig_takePicture(self, _cmd, safeOpts, safeResolve, reject);
    }
}

static void hook_takePictureOrient(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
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
    // 1. Hook MaxCamFrameRenderer trong C.dylib (xuất ảnh tĩnh đúng tỷ lệ gốc, bỏ viền đen)
    Class maxCamRenderer = objc_getClass("MaxCamFrameRenderer");
    if (maxCamRenderer) {
        if (!orig_naturalSourceSizeForPosition) {
            Method mNat = class_getInstanceMethod(maxCamRenderer, @selector(naturalSourceSizeForPosition:));
            if (mNat) {
                orig_naturalSourceSizeForPosition = (CGSize (*)(id, SEL, NSInteger))method_getImplementation(mNat);
            }
        }
        if (!g_hookedMaxCamNatMatch) {
            Method mNatMatch = class_getInstanceMethod(maxCamRenderer, @selector(naturalSourceSizeForPosition:matchingTargetAspect:));
            if (mNatMatch) {
                orig_naturalSourceSizeMatching = (CGSize (*)(id, SEL, NSInteger, CGSize))method_getImplementation(mNatMatch);
                method_setImplementation(mNatMatch, (IMP)hook_naturalSourceSizeMatching);
                g_hookedMaxCamNatMatch = YES;
            }
        }
        if (!g_hookedMaxCamComposed) {
            Method mComp = class_getInstanceMethod(maxCamRenderer, @selector(composedUprightCIImageWithSize:forPosition:));
            if (mComp) {
                orig_composedUprightCIImage = (id (*)(id, SEL, CGSize, NSInteger))method_getImplementation(mComp);
                method_setImplementation(mComp, (IMP)hook_composedUprightCIImage);
                g_hookedMaxCamComposed = YES;
            }
        }
        if (!g_hookedMaxCamRenderUI) {
            Method mRenderUI = class_getInstanceMethod(maxCamRenderer, @selector(renderUIImageWithSize:forPosition:));
            if (mRenderUI) {
                orig_renderUIImageWithSize = (UIImage *(*)(id, SEL, CGSize, NSInteger))method_getImplementation(mRenderUI);
                method_setImplementation(mRenderUI, (IMP)hook_renderUIImageWithSize);
                g_hookedMaxCamRenderUI = YES;
            }
        }
        if (!g_hookedMaxCamRenderJPEG) {
            Method mRenderJPEG = class_getInstanceMethod(maxCamRenderer, @selector(renderJPEGDataWithSize:quality:forPosition:));
            if (mRenderJPEG) {
                orig_renderJPEGDataWithSize = (NSData *(*)(id, SEL, CGSize, double, NSInteger))method_getImplementation(mRenderJPEG);
                method_setImplementation(mRenderJPEG, (IMP)hook_renderJPEGDataWithSize);
                g_hookedMaxCamRenderJPEG = YES;
            }
        }
    }

    // 2. Hook AVCaptureVideoPreviewLayer
    if (!g_hookedPreview) {
        Method mPreview = class_getInstanceMethod([AVCaptureVideoPreviewLayer class],
                                                  @selector(metadataOutputRectOfInterestForRect:));
        if (mPreview) {
            orig_metadataRect = (CGRect (*)(id, SEL, CGRect))method_getImplementation(mPreview);
            method_setImplementation(mPreview, (IMP)hook_metadataRect);
            g_hookedPreview = YES;
        }
    }

    // 3. Hook RNImageUtils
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

    // 4. Hook RNCamera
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
