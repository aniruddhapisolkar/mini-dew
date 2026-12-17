// The page's picture for its comeback after being freed to save memory (`PagePictures` in DewCore).
// Must not include C++ or CEF headers (imported by Swift).
#import <DewEngine/DewBrowser.h>

NS_ASSUME_NONNULL_BEGIN

@interface DewBrowser (Picture)
/// The page as it's shown now, as a JPEG at the screen's pixels (`quality` 1–100). Chromium draws a frame, copies it and
/// encodes it off its UI thread (CDP `Page.captureScreenshot` from the surface, no clip: a clip resizes the page's view);
/// the base64 is decoded off the main thread. nil when the page draws nothing within `timeout` (a hidden page draws
/// nothing), is private or internal, or the capture fails; at once while Chromium still holds this page's previous request
/// (it can outlive `timeout`: one request per page at a time). `timings`: `total` ms (asked → here), `main` ms (this method's
/// own work on the main thread once the result came; the result's string is made before it), `decode` ms (off the main
/// thread), `bytes` (the JPEG), `json` (the result's length in characters).
- (void)capturePictureWithQuality:(NSInteger)quality
                          timeout:(NSTimeInterval)timeout
                       completion:(void (^)(NSData* _Nullable jpeg, NSSize pixelSize,
                                            NSDictionary<NSString*, NSNumber*>* timings))completion;
@end

NS_ASSUME_NONNULL_END
