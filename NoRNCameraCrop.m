#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <math.h>

static BOOL g_hookedCropCls = NO;
static BOOL g_hookedCropInst = NO;
static BOOL g_hookedTakePic = NO;
static BOOL g_hookedTakePicOrient = NO;
static BOOL g_hookedPreview = NO;

static UIImage *(*orig_cropImageToRect_cls)(id, SEL, UIImage *, CGRect) = NULL;
static UIImage *(*orig_cropImageToRect_inst)(id, SEL, UIImage *, CGRect) = NULL;
static void (*orig_takePicture)(id, SEL, NSDictionary *, id, id) = NULL;
static void (*orig_takePictureOrient)(id, SEL, NSDictionary *, id, id) = NULL;
static CGRect (*orig_metadataRect)(id, SEL, CGRect) = NULL;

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

static UIImage *hook_cropImageToRect_cls(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        NSLog(@"[NoRNCameraCrop] Bypassed +[RNImageUtils cropImage:toRect:] size=%.0fx%.0f",
              image.size.width, image.size.height);
        return image;
    }
    return orig_cropImageToRect_cls ? orig_cropImageToRect_cls(self, _cmd, image, rect) : nil;
}

static UIImage *hook_cropImageToRect_inst(id self, SEL _cmd, UIImage *image, CGRect rect) {
    if (image) {
        NSLog(@"[NoRNCameraCrop] Bypassed -[RNImageUtils cropImage:toRect:] size=%.0fx%.0f",
              image.size.width, image.size.height);
        return image;
    }
    return orig_cropImageToRect_inst ? orig_cropImageToRect_inst(self, _cmd, image, rect) : nil;
}

static void hook_takePicture(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
    NSDictionary *safeOpts = sanitizeTakePictureOptions(options);
    if (orig_takePicture) {
        orig_takePicture(self, _cmd, safeOpts, resolve, reject);
    }
}

static void hook_takePictureOrient(id self, SEL _cmd, NSDictionary *options, id resolve, id reject) {
    NSDictionary *safeOpts = sanitizeTakePictureOptions(options);
    if (orig_takePictureOrient) {
        orig_takePictureOrient(self, _cmd, safeOpts, resolve, reject);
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
    if (!g_hookedPreview) {
        Method mPreview = class_getInstanceMethod([AVCaptureVideoPreviewLayer class],
                                                  @selector(metadataOutputRectOfInterestForRect:));
        if (mPreview) {
            orig_metadataRect = (CGRect (*)(id, SEL, CGRect))method_getImplementation(mPreview);
            method_setImplementation(mPreview, (IMP)hook_metadataRect);
            g_hookedPreview = YES;
        }
    }

    Class rnImageUtils = objc_getClass("RNImageUtils");
    if (rnImageUtils) {
        if (!g_hookedCropCls) {
            Method mCropCls = class_getClassMethod(rnImageUtils, @selector(cropImage:toRect:));
            if (mCropCls) {
                orig_cropImageToRect_cls = (UIImage *(*)(id, SEL, UIImage *, CGRect))method_getImplementation(mCropCls);
                method_setImplementation(mCropCls, (IMP)hook_cropImageToRect_cls);
                g_hookedCropCls = YES;
                NSLog(@"[NoRNCameraCrop] Hooked +[RNImageUtils cropImage:toRect:]");
            }
        }
        if (!g_hookedCropInst) {
            Method mCropInst = class_getInstanceMethod(rnImageUtils, @selector(cropImage:toRect:));
            if (mCropInst) {
                orig_cropImageToRect_inst = (UIImage *(*)(id, SEL, UIImage *, CGRect))method_getImplementation(mCropInst);
                method_setImplementation(mCropInst, (IMP)hook_cropImageToRect_inst);
                g_hookedCropInst = YES;
                NSLog(@"[NoRNCameraCrop] Hooked -[RNImageUtils cropImage:toRect:]");
            }
        }
    }

    Class rnCamera = objc_getClass("RNCamera");
    if (rnCamera) {
        if (!g_hookedTakePic) {
            Method mTakePic = class_getInstanceMethod(rnCamera, @selector(takePicture:resolve:reject:));
            if (mTakePic) {
                orig_takePicture = (void (*)(id, SEL, NSDictionary *, id, id))method_getImplementation(mTakePic);
                method_setImplementation(mTakePic, (IMP)hook_takePicture);
                g_hookedTakePic = YES;
                NSLog(@"[NoRNCameraCrop] Hooked -[RNCamera takePicture:resolve:reject:]");
            }
        }
        if (!g_hookedTakePicOrient) {
            Method mTakePicOrient = class_getInstanceMethod(rnCamera, @selector(takePictureWithOrientation:resolve:reject:));
            if (mTakePicOrient) {
                orig_takePictureOrient = (void (*)(id, SEL, NSDictionary *, id, id))method_getImplementation(mTakePicOrient);
                method_setImplementation(mTakePicOrient, (IMP)hook_takePictureOrient);
                g_hookedTakePicOrient = YES;
                NSLog(@"[NoRNCameraCrop] Hooked -[RNCamera takePictureWithOrientation:resolve:reject:]");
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
}
