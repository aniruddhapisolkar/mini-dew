// Umbrella header for DewEngine. Public headers must not include CEF (C++) headers.
// The Dew* classes are the ObjC core used by the Swift adapter; the app should only use the
// `BrowserEngine` returned by `DewEngineBootstrap.start(options:)`.
#import <Cocoa/Cocoa.h>

FOUNDATION_EXPORT double DewEngineVersionNumber;
FOUNDATION_EXPORT const unsigned char DewEngineVersionString[];

#import <DewEngine/DewEngineApplication.h>
#import <DewEngine/DewTypes.h>
#import <DewEngine/DewBlockedPages.h>
#import <DewEngine/DewBrowser.h>
#import <DewEngine/DewBrowser+Picture.h>
#import <DewEngine/DewEngineCore.h>
