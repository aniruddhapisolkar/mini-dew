// The labels scripts/build-codec-cef.sh writes into the engine framework's Info.plist: Dew<Name> (DewChromiumPatches,
// DewEngineBuild, …). CEF-free, for DewEngineCore.mm and its tests.
#pragma once

#import <Foundation/Foundation.h>

namespace dew {

// The engine Info.plist `info`'s label `name` (@"ChromiumPatches"): Dew<name>. Nil without it.
inline id EngineInfoLabel(NSDictionary* info, NSString* name) {
  return info[[@"Dew" stringByAppendingString:name]];
}

// The Chromium patches `info` lists, by name; empty for a stock engine or no plist.
inline NSArray<NSString*>* EngineInfoPatches(NSDictionary* info) {
  id value = EngineInfoLabel(info, @"ChromiumPatches");
  return [value isKindOfClass:NSArray.class] ? value : @[];
}

}  // namespace dew
