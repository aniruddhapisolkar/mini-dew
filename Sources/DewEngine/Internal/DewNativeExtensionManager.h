// The native extension manager (Chromium patch 0086, `dew_native_extension_manager_v2`) or the hidden chrome://extensions
// page, and the decisions around it, as pure code. CEF-free, for DewNativeExtensionManagerExports.mm, DewExtensions.mm,
// DewProfileExtensions.mm and DewEngineTests.
#pragma once

#import <Foundation/Foundation.h>

#include <stdint.h>
#include <string.h>

#include <map>
#include <set>
#include <string>
#include <vector>

NS_ASSUME_NONNULL_BEGIN

namespace dew::extmanager {

// Patch 0086's exports, by their names without the dew_ prefix (DewPatchExports.h): the marker, then the calls.
constexpr const char* kMarkerExport = "native_extension_manager_v2";
constexpr const char* kListExport = "extension_manager_list_v2";
constexpr const char* kWatchExport = "extension_manager_watch_v2";
constexpr const char* kUnwatchExport = "extension_manager_unwatch_v2";
constexpr const char* kOperateExport = "extension_manager_operate_v2";
constexpr const char* kCancelExport = "extension_manager_cancel_v2";

// The deadlines. The engine's job gives up (changes nothing) 20 s after the call, on its own monotonic clock; the
// app stops waiting at 30 s and cancels the job. The gap covers the 5 s an incognito change waits for Chrome's reload
// after it changed the profile, so a change the engine made is always answered before the app gives up.
constexpr int kEngineDeadlineMs = 20000;
constexpr int kReloadWaitMs = 5000;
constexpr double kAppDeadlineSeconds = 30;

// Every export is there and the marker says 1: an engine missing any one of them (an older 0086 draft, a partial
// build) is treated as having none.
inline bool ExportsComplete(int markerValue, const void* _Nullable list, const void* _Nullable watch,
                            const void* _Nullable unwatch, const void* _Nullable operate, const void* _Nullable cancel) {
  return markerValue == 1 && list && watch && unwatch && operate && cancel;
}

// Where the extension list, its changes and enable / disable / uninstall / incognito come from.
enum class Backend {
  kNative,      // patch 0086's exports: no hidden page
  kHiddenPage,  // a hidden chrome://extensions page per profile (Chrome window, WebUI renderer, DevTools session)
};

// The A/B launch switch, DEW_ENGINE_NO_NATIVE_EXT_MANAGER: set (to anything but "" or "0"), the hidden page as before.
inline bool OptedOut(const char* _Nullable optOut) {
  return optOut && *optOut && strcmp(optOut, "0") != 0;
}

// `exported`: the running engine has every patch 0086 export (ExportsComplete). Without them (an engine before 0086),
// the hidden page, unchanged.
inline Backend ChooseBackend(bool exported, const char* _Nullable optOut) {
  return exported && !OptedOut(optOut) ? Backend::kNative : Backend::kHiddenPage;
}

// What an update of a disabled extension asks for beyond what it was granted, as the hidden page worked it out: its
// permission warnings not among its granted permissions' messages, all of them when that leaves none (a granted host
// permission phrased differently).
inline NSArray<NSString*>* AddedPermissions(NSArray* _Nullable warnings, NSArray* _Nullable granted) {
  NSMutableArray<NSString*>* all = [NSMutableArray array];
  for (id message in [warnings isKindOfClass:NSArray.class] ? warnings : @[]) {
    if ([message isKindOfClass:NSString.class]) {
      [all addObject:message];
    }
  }
  NSArray* grantedList = [granted isKindOfClass:NSArray.class] ? granted : @[];
  NSMutableArray<NSString*>* added = [NSMutableArray array];
  for (NSString* message in all) {
    if (![grantedList containsObject:message]) {
      [added addObject:message];
    }
  }
  return added.count ? added : all;
}

// The native list's JSON as the items the hidden page's script returned (DewExtensions.mm's applyExtensionItems:, the
// workspace sync's list): the same fields, `added` only for an escalated one that isn't enabled. Nil when it isn't a
// JSON array.
inline NSArray<NSDictionary*>* _Nullable ItemsFromNativeList(NSString* _Nullable json) {
  NSData* data = [json dataUsingEncoding:NSUTF8StringEncoding];
  id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![parsed isKindOfClass:NSArray.class]) {
    return nil;
  }
  NSMutableArray<NSDictionary*>* items = [NSMutableArray array];
  for (id entry in parsed) {
    if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"id"] isKindOfClass:NSString.class]) {
      continue;
    }
    NSMutableDictionary* item = [entry mutableCopy];
    const BOOL escalated = [item[@"escalated"] isKindOfClass:NSNumber.class] && [item[@"escalated"] boolValue];
    if (escalated && ![item[@"state"] isEqual:@"ENABLED"]) {
      item[@"added"] = AddedPermissions(item[@"warnings"], item[@"perms"]);
    } else {
      [item removeObjectForKey:@"added"];
    }
    [items addObject:item];
  }
  return items;
}

// A list asked for one account's profile is only used while that account is open and that folder is still its shared
// profile: an account switch (`forgetExtensionsOfProfiles`, which bumps the generation) between the ask and the reply
// drops it, so the last account's extensions never come back into the next one's list.
inline bool ListReplyIsCurrent(uint64_t askedGeneration, uint64_t currentGeneration, NSString* _Nullable askedPath,
                               NSString* _Nullable currentPath) {
  return askedGeneration == currentGeneration && askedPath.length && [askedPath isEqualToString:currentPath ?: @""];
}

// The workspace sync removes copies only on a shared list read for the account still open, during this sync: the
// serial read together with the snapshot it works from (never a later one) is past the one before its refresh.
// Installs and enables don't need it: they only add what the list has.
inline bool SyncMayRemove(uint64_t generationAtStart, uint64_t generationNow, uint64_t serialAtStart,
                          uint64_t serialNow) {
  return generationAtStart == generationNow && serialNow > serialAtStart;
}

// The hidden-page permission accept must read a fresh, valid list for the same account and profile: a failed refresh
// leaves the older cache intact, which could still show the prompt's version after the extension updated.
inline bool PageAcceptListIsFresh(bool refreshApplied, uint64_t askedGeneration, uint64_t currentGeneration,
                                  NSString* _Nullable askedPath, NSString* _Nullable currentPath) {
  return refreshApplied && ListReplyIsCurrent(askedGeneration, currentGeneration, askedPath, currentPath);
}

// Patch 0086's watch events (dew_extension_manager.h's DEW_EXTENSION_WATCH_*).
enum WatchEvent : int {
  kWatchEnded = 0,    // its profile went: the watch is over
  kWatchReady = 1,    // the extension system is ready (the list asked with the watch waited for this too)
  kWatchChanged = 2,  // something the list shows changed, after ready: always refreshed
};

// Only a change refreshes: READY carries none (the engine never folds a change into it), ENDED ends the watch.
inline bool WatchEventRefreshes(int event) {
  return event == kWatchChanged;
}

// Patch 0086's operations (dew_extension_manager.h's DEW_EXTENSION_OP_*).
enum Operation : int {
  kEnable = 1,
  kDisable = 2,
  kUninstall = 3,  // the app already asked the person
  kIncognitoOn = 4,
  kIncognitoOff = 5,
  kAcceptPermissions = 6,  // the new permissions of one version, which the person accepted
};

// Patch 0086's operation results (dew_extension_manager.h).
enum OperationStatus : int {
  kOperationNotStarted = 0,  // the app's: the export refused to start, or no answer in time (the job canceled)
  kOperationDone = 1,
  kOperationUnchanged = 2,
  kOperationFailed = 3,
  kOperationProfileGone = 4,
  kOperationNotBack = 5,   // incognito access changed; the extension not enabled again within 5 s
  kOperationCancelled = 6,  // canceled before it ran: nothing changed
  kOperationNeedsPage = 7,  // an enable only chrome://extensions runs (requirements recheck, supervised approval)
};

// An operation's error for callers that take nil as success (as the hidden page's calls did).
inline NSString* _Nullable OperationError(int status, NSString* _Nullable error) {
  switch (status) {
    case kOperationDone:
    case kOperationUnchanged:
    case kOperationNotBack:
      return nil;
    case kOperationProfileGone:
      return @"profile gone";
    case kOperationCancelled:
      return @"canceled: no answer in time";
    default:
      return error.length ? error : @"extension management unavailable";
  }
}

// An engine call with a deadline: one answer, whichever of the engine and the deadline comes first. At the deadline
// the engine's job is canceled (`cancel`), so a job that hadn't run never changes the profile after the caller was told
// it failed; a late engine answer is dropped.
class PendingCall {
 public:
  // The engine's job id (0: it didn't start).
  void Started(uint64_t job) { job_ = job; }
  // The engine answered: true when this is the answer to deliver.
  bool EngineAnswered() { return Answer(); }
  // The deadline passed: true when the caller gets the failure now; the job is canceled first.
  bool DeadlinePassed(void (*_Nullable cancel)(uint64_t job)) {
    if (answered_) {
      return false;
    }
    if (job_ && cancel) {
      cancel(job_);
    }
    return Answer();
  }
  bool answered() const { return answered_; }

 private:
  bool Answer() {
    if (answered_) {
      return false;
    }
    answered_ = true;
    return true;
  }
  uint64_t job_ = 0;
  bool answered_ = false;
};

// Holds on the hidden chrome://extensions page the native manager still opens on demand (packed test installs, test
// update checks, the developer report, an enable that needs a supervised approval): it closes only once nothing holds
// it, 30 s after the last release, and only the page that was open then (CloseMayRun). Each hold has its own token, so
// a release that comes late (after an account switch reset the holds) never takes away a newer hold.
class TemporaryPageHolds {
 public:
  // The token for this hold's one release.
  uint64_t Hold() {
    const uint64_t token = ++next_token_;
    live_.insert(token);
    epoch_++;  // a close armed earlier won't run
    return token;
  }
  // Returns the epoch to arm the close for, or 0 while something still holds it (or the token isn't live: released
  // already, or from before a reset).
  uint64_t Release(uint64_t token) {
    if (!live_.erase(token)) {
      return 0;
    }
    return live_.empty() ? ++epoch_ : 0;
  }
  // The close armed for `epoch` may run: nothing took the page since.
  bool CloseMayRun(uint64_t epoch) const { return epoch && live_.empty() && epoch == epoch_; }
  // Account switch: the page closes with the profile; holds taken before are void.
  void Reset() {
    live_.clear();
    epoch_++;
  }
  size_t holds() const { return live_.size(); }

 private:
  std::set<uint64_t> live_;
  uint64_t next_token_ = 0;
  uint64_t epoch_ = 0;
};

// The workspace removals sent to the engine and not answered yet, by job: the engine runs a job once the profile's
// extension system is ready, a task later than the sync's own check, so their reason going away in between (an account
// switch, the extension back in the shared profile) cancels them in the engine before they change anything.
class PendingRemovals {
 public:
  void Add(uint64_t job, NSString* extensionID) {
    if (job) {
      jobs_[job] = extensionID.UTF8String ?: "";
    }
  }
  void Remove(uint64_t job) { jobs_.erase(job); }
  // Account switch: every one of them, to cancel.
  std::vector<uint64_t> TakeAll() {
    std::vector<uint64_t> all;
    for (const auto& [job, extension] : jobs_) {
      all.push_back(job);
    }
    jobs_.clear();
    return all;
  }
  // A fresh shared list: those whose extension is in it again, to cancel.
  std::vector<uint64_t> TakeBackIn(NSSet<NSString*>* sharedIDs) {
    std::vector<uint64_t> back;
    for (auto it = jobs_.begin(); it != jobs_.end();) {
      if ([sharedIDs containsObject:@(it->second.c_str())]) {
        back.push_back(it->first);
        it = jobs_.erase(it);
      } else {
        ++it;
      }
    }
    return back;
  }
  size_t count() const { return jobs_.size(); }

 private:
  std::map<uint64_t, std::string> jobs_;
};

// A workspace copy gone from the shared profile is removed only while the account the sync started for is still open
// and the shared list (as it is now, right before the removal) still doesn't have it: an extension that came back to
// the shared profile while earlier steps ran is kept.
inline bool RemovalStillWanted(uint64_t generationAtStart, uint64_t generationNow, bool inSharedListNow) {
  return generationAtStart == generationNow && !inSharedListNow;
}

}  // namespace dew::extmanager

NS_ASSUME_NONNULL_END
