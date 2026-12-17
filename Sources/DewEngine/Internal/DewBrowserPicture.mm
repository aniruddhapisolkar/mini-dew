// The page's picture for its comeback after being freed to save memory (DewBrowser+Picture.h).
#import <DewEngine/DewBrowser+Picture.h>
#import "DewInternal.h"

#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

// A capture Chromium still holds for this page (until its answer or the DevTools call's own 20 s limit, past the
// caller's timeout): no other is asked meanwhile, so they never pile up and land together.
static const char kPictureOutstanding = 0;

namespace {
struct DewPictureCopyContext {
  void (^block)(NSMutableData* _Nullable pixels, int width, int height);
};

static void DewPictureCopyTrampoline(void* rawCtx,
                                    const uint8_t* rgba,
                                    int width,
                                    int height,
                                    int /*surfacePixelWidth*/) {
  @autoreleasepool {
    auto* ctx = static_cast<DewPictureCopyContext*>(rawCtx);
    void (^block)(NSMutableData* _Nullable, int, int) = ctx->block;
    delete ctx;
    NSMutableData* pixelData = nil;
    if (rgba && width > 0 && height > 0) {
      const size_t bytes = static_cast<size_t>(width) * static_cast<size_t>(height) * 4u;
      pixelData = [NSMutableData dataWithBytes:rgba length:bytes];
    }
    if (!block) {
      return;
    }
    if ([NSThread isMainThread]) {
      block(pixelData, width, height);
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        block(pixelData, width, height);
      });
    }
  }
}

static NSData* EncodeRGBAToJPEG(NSMutableData* pixels, size_t pw, size_t ph, NSColorSpace* screenSpace, double quality) {
  if (!pixels || pw == 0 || ph == 0 || pixels.length < pw * ph * 4u) {
    return nil;
  }
  // Flatten premultiplied RGBA over opaque white in-place so JPEG encoding avoids a second full-frame CGBitmapContext
  // allocation while still rendering semi-transparent/unpainted areas white rather than black.
  uint8_t* bytes = static_cast<uint8_t*>(pixels.mutableBytes);
  const size_t totalPixels = pw * ph;
  for (size_t i = 0; i < totalPixels; ++i) {
    uint8_t* p = bytes + i * 4u;
    const uint8_t a = p[3];
    if (a != 255) {
      const uint32_t inv = 255u - a;
      p[0] = (uint8_t)MIN(255u, (uint32_t)p[0] + inv);
      p[1] = (uint8_t)MIN(255u, (uint32_t)p[1] + inv);
      p[2] = (uint8_t)MIN(255u, (uint32_t)p[2] + inv);
      p[3] = 255;
    }
  }
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGColorSpaceRef candidate = screenSpace.CGColorSpace;
  CGColorSpaceRef srcSpace =
      (candidate && CGColorSpaceGetModel(candidate) == kCGColorSpaceModelRGB &&
       CGColorSpaceGetNumberOfComponents(candidate) == 3)
          ? candidate
          : srgb;
  // Standard sRGB/Display P3 and compact built-in display profiles embed <= 4 KB ICC metadata and can be encoded
  // straight from the in-place flattened buffer without a second full-frame CGBitmapContext allocation; huge custom
  // LUT monitor profiles fall back to sRGB conversion so they don't bloat every comeback JPEG.
  BOOL directEncode = (srcSpace == srgb);
  if (!directEncode) {
    CFDataRef icc = CGColorSpaceCopyICCData(srcSpace);
    directEncode = (!icc || CFDataGetLength(icc) <= 4096);
    if (icc) {
      CFRelease(icc);
    }
  }
  CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
  CGImageRef srcImg = provider
                          ? CGImageCreate(pw, ph, 8, 32, pw * 4, srcSpace,
                                          (uint32_t)kCGImageAlphaNoneSkipLast | (uint32_t)kCGBitmapByteOrder32Big,
                                          provider, nullptr, false, kCGRenderingIntentDefault)
                          : nullptr;
  if (provider) {
    CGDataProviderRelease(provider);
  }
  if (!srcImg) {
    CGColorSpaceRelease(srgb);
    return nil;
  }
  CGImageRef img = nullptr;
  if (directEncode) {
    img = CGImageRetain(srcImg);
  } else {
    CGContextRef ctx = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb, kCGImageAlphaNoneSkipLast);
    if (ctx) {
      CGContextSetBlendMode(ctx, kCGBlendModeCopy);
      CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), srcImg);
      img = CGBitmapContextCreateImage(ctx);
      CGContextRelease(ctx);
    }
  }
  CGImageRelease(srcImg);
  CGColorSpaceRelease(srgb);
  if (!img) {
    return nil;
  }
  NSMutableData* data = [NSMutableData data];
  CGImageDestinationRef dest =
      CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, nullptr);
  if (dest) {
    NSDictionary* options = @{(__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @(quality)};
    CGImageDestinationAddImage(dest, img, (__bridge CFDictionaryRef)options);
    if (!CGImageDestinationFinalize(dest)) {
      data = nil;
    }
    CFRelease(dest);
  } else {
    data = nil;
  }
  CGImageRelease(img);
  return data.length ? data : nil;
}
}  // namespace

@implementation DewBrowser (Picture)

- (void)capturePictureWithQuality:(NSInteger)quality
                          timeout:(NSTimeInterval)timeout
                       completion:(void (^)(NSData*, NSSize, NSDictionary<NSString*, NSNumber*>*))completion {
  // Never a private page's (nothing of it is kept), nor the engine's own helper browsers'.
  if (self.profileKind == DewProfileKindIncognito || self.isInternal) {
    completion(nil, NSZeroSize, @{});
    return;
  }
  // Nor while it has protected video: a capture takes it off its own layer on screen for that frame (a blink; see
  // -sampleTopColorFromSurface:).
  if (self.hasProtectedVideo) {
    completion(nil, NSZeroSize, @{@"protectedVideo" : @YES});
    return;
  }
  if ([objc_getAssociatedObject(self, &kPictureOutstanding) boolValue]) {
    completion(nil, NSZeroSize, @{@"outstanding" : @YES});
    return;
  }
  objc_setAssociatedObject(self, &kPictureOutstanding, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  const CFAbsoluteTime asked = CFAbsoluteTimeGetCurrent();
  __weak DewBrowser* weakSelf = self;
  __block BOOL done = NO;
  __block dispatch_source_t timeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  void (^finish)(NSData*, NSSize, NSDictionary*) = ^(NSData* jpeg, NSSize size, NSDictionary* timings) {
    if (done) {
      return;
    }
    done = YES;
    if (DewBrowser* s = weakSelf) {
      objc_setAssociatedObject(s, &kPictureOutstanding, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (timeoutTimer) {
      dispatch_source_set_event_handler(timeoutTimer, nil);
      dispatch_source_cancel(timeoutTimer);
      timeoutTimer = nil;
    }
    completion(jpeg, size, timings);
  };
  // A hidden page draws no frames: its capture would wait for one (the DevTools call's own limit is 20 s). Cancellable
  // timer avoids an orphaned main-queue wakeup after fast Viz copies finish.
  dispatch_source_set_timer(timeoutTimer,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.1, timeout) * NSEC_PER_SEC)),
                            DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 20);
  dispatch_source_set_event_handler(timeoutTimer, ^{
    finish(nil, NSZeroSize, @{@"total" : @((CFAbsoluteTimeGetCurrent() - asked) * 1000), @"timedOut" : @YES});
  });
  dispatch_resume(timeoutTimer);

  // Patch 0037: copy directly from Viz via RenderWidgetHostView::CopyFromSurface and encode JPEG off-main.
  // Eliminates DevTools RenderFrameDevToolsAgentHost allocation, attach/detach renderer IPC wakeups, and base64 churn.
  static const BOOL kNoNativePictureCopy = getenv("DEW_ENGINE_NO_NATIVE_TOP_COPY") != nullptr;
  CefRefPtr<CefBrowser> cef = self.cefBrowser;
  if (!kNoNativePictureCopy && cef && dew::CopySurfaceRegionSupported()) {
    NSColorSpace* screenSpace = (self.hostView.window.screen ?: NSScreen.mainScreen).colorSpace;
    const double jpegQuality = MAX(1, MIN(100, quality)) / 100.0;
    const int timeoutMs = (int)MAX(100L, MIN(10000L, llround(MAX(0.1, timeout) * 1000.0)));
    auto* ctx = new DewPictureCopyContext{^(NSMutableData* pixels, int w, int h) {
      const CFAbsoluteTime came = CFAbsoluteTimeGetCurrent();
      if (!pixels || w <= 0 || h <= 0 || done) {
        if (DewBrowser* s = weakSelf) {
          objc_setAssociatedObject(s, &kPictureOutstanding, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        finish(nil, NSZeroSize, @{@"total" : @((came - asked) * 1000)});
        return;
      }
      const size_t pw = (size_t)w;
      const size_t ph = (size_t)h;
      const double main = (CFAbsoluteTimeGetCurrent() - came) * 1000;
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSData* jpeg = EncodeRGBAToJPEG(pixels, pw, ph, screenSpace, jpegQuality);
        const double encode = (CFAbsoluteTimeGetCurrent() - started) * 1000;
        dispatch_async(dispatch_get_main_queue(), ^{
          if (DewBrowser* s = weakSelf) {
            objc_setAssociatedObject(s, &kPictureOutstanding, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
          }
          const BOOL ok = jpeg.length > 0;
          finish(ok ? jpeg : nil, ok ? NSMakeSize((CGFloat)pw, (CGFloat)ph) : NSZeroSize, @{
            @"total" : @((CFAbsoluteTimeGetCurrent() - asked) * 1000),
            @"main" : @(main),
            @"decode" : @(encode),
            @"bytes" : @(jpeg.length),
            @"json" : @0,
          });
        });
      });
    }};
    // Cap GPU readback to <= 1920 px wide (preserving exact aspect ratio) so Retina displays stay sharp while avoiding
    // 20-40 MB full-5K/6K surface readbacks and redundant JPEG bytes during Fresh Idle and multi-tab settle.
    const NSSize logicalBounds = self.hostView.bounds.size;
    const CGFloat scale = self.hostView.window.backingScaleFactor > 0 ? self.hostView.window.backingScaleFactor : 2.0;
    int outW = 0, outH = 0;
    if (logicalBounds.width >= 1.0 && logicalBounds.height >= 1.0) {
      const double nativeW = logicalBounds.width * scale;
      const double nativeH = logicalBounds.height * scale;
      constexpr double kMaxWidth = 1920.0;
      if (nativeW > kMaxWidth) {
        const double ratio = kMaxWidth / nativeW;
        outW = (int)llround(kMaxWidth);
        outH = MAX(1, (int)llround(nativeH * ratio));
      }
    }
    if (dew::CopySurfaceRegion(cef->GetIdentifier(), 0, 0, 0, 0, outW, outH, timeoutMs, ctx, DewPictureCopyTrampoline)) {
      return;
    }
    // Surface not currently available for direct Viz copy (e.g. post-0036 eviction or initial frame); fall through
    // to DevTools Page.captureScreenshot which waits for Viz to produce a frame.
    delete ctx;
  }

  NSString* params = [NSString stringWithFormat:@"{\"format\":\"jpeg\",\"quality\":%ld,\"fromSurface\":true}",
                                                (long)MAX(1, MIN(100, quality))];
  [self executeDevToolsMethod:@"Page.captureScreenshot"
                   paramsJSON:params
                   completion:^(NSString* json, NSString* error) {
                     // Chromium has let go of it (answered, failed, or the DevTools call's limit).
                     if (DewBrowser* s = weakSelf) {
                       objc_setAssociatedObject(s, &kPictureOutstanding, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                     }
                     const CFAbsoluteTime came = CFAbsoluteTimeGetCurrent();
                     if (!json || done) {
                       finish(nil, NSZeroSize, @{@"total" : @((came - asked) * 1000)});
                       return;
                     }
                     const NSUInteger jsonLength = json.length;
                     const double main = (CFAbsoluteTimeGetCurrent() - came) * 1000;
                     dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                       const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
                       NSData* jpeg = nil;
                       NSSize size = NSZeroSize;
                       NSData* body = [json dataUsingEncoding:NSUTF8StringEncoding];
                       NSDictionary* d = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
                       NSString* base64 = [d isKindOfClass:NSDictionary.class] ? d[@"data"] : nil;
                       if ([base64 isKindOfClass:NSString.class]) {
                         jpeg = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
                       }
                       // Its size from the JPEG's header (nothing decoded).
                       if (jpeg.length) {
                         CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, nullptr);
                         if (source) {
                           NSDictionary* props =
                               (__bridge_transfer NSDictionary*)CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr);
                           size = NSMakeSize([props[(__bridge NSString*)kCGImagePropertyPixelWidth] doubleValue],
                                             [props[(__bridge NSString*)kCGImagePropertyPixelHeight] doubleValue]);
                           CFRelease(source);
                         }
                       }
                       const double decode = (CFAbsoluteTimeGetCurrent() - started) * 1000;
                       dispatch_async(dispatch_get_main_queue(), ^{
                         const BOOL ok = jpeg.length > 0 && size.width > 0 && size.height > 0;
                         finish(ok ? jpeg : nil, ok ? size : NSZeroSize, @{
                           @"total" : @((CFAbsoluteTimeGetCurrent() - asked) * 1000),
                           @"main" : @(main),
                           @"decode" : @(decode),
                           @"bytes" : @(jpeg.length),
                           @"json" : @(jsonLength),
                         });
                       });
                     });
                   }];
}

@end
