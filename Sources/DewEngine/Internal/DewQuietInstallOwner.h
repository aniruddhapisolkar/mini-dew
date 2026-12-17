// Which import install a website or blank page Chrome opened is credited to (`-[DewEngineCore quietInstallOwningTabURL:]`),
// as a pure decision. CEF-free, for DewEngineCore.mm and DewEngineTests.
#pragma once

#import <Foundation/Foundation.h>

namespace dew::quietinstalls {

// `sitesUntilMs`: the installs whose window for websites is open, by extension id, to when it closes. The store's
// answer opens it and the install's end moves it on, each to that moment plus the same span, so the latest close is
// the install heard from last: of two overlapping installs (an import installs one after another), the later one,
// whose onInstalled most likely opened the page. A tie goes to the lower id, so the answer never depends on the
// dictionary's order. Nil when none is open.
inline NSString* _Nullable SiteOwner(NSDictionary<NSString*, NSNumber*>* _Nullable sitesUntilMs) {
  NSString* owner = nil;
  double latest = 0;
  for (NSString* identifier in sitesUntilMs) {
    const double until = sitesUntilMs[identifier].doubleValue;
    if (!owner || until > latest || (until == latest && [identifier compare:owner] == NSOrderedAscending)) {
      owner = identifier;
      latest = until;
    }
  }
  return owner;
}

}  // namespace dew::quietinstalls
