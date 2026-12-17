// Device choosers (WebUSB, WebHID, Web Serial, Web Bluetooth) and File System Access questions that Chromium would show
// in bubbles and tab-modal dialogs of its own (in a page's hidden ghost window, never key): Chromium patch 0018 hands
// them to the app, which shows its own. Without the patch Chromium still shows its own.
#import "DewInternal.h"

#include <dlfcn.h>

#include <vector>

using namespace dew;

namespace {

struct SiteQuestionExports {
  void (*setChooserHandler)(bool (*open)(int, int), void (*changed)(int), void (*closed)(int)) = nullptr;
  int (*chooserState)(int chooserID, char* out, size_t outSize) = nullptr;
  bool (*chooserSelect)(int chooserID, const int* indices, int count) = nullptr;
  bool (*chooserCancel)(int chooserID, bool dismissed) = nullptr;
  bool (*chooserRescan)(int chooserID) = nullptr;
  void (*setQuestionHandler)(bool (*ask)(int, int, const char*)) = nullptr;
  bool (*questionAnswer)(int questionID, int answer) = nullptr;
};

const SiteQuestionExports& Exports() {
  static const SiteQuestionExports exports = [] {
    SiteQuestionExports e;
    void* handle = FrameworkImage();
    if (!handle) {
      return e;
    }
    e.setChooserHandler = (void (*)(bool (*)(int, int), void (*)(int), void (*)(int)))
        dew::EngineExport(handle, "chooser_set_handler");
    e.chooserState = (int (*)(int, char*, size_t))dew::EngineExport(handle, "chooser_state");
    e.chooserSelect = (bool (*)(int, const int*, int))dew::EngineExport(handle, "chooser_select");
    e.chooserCancel = (bool (*)(int, bool))dew::EngineExport(handle, "chooser_cancel");
    e.chooserRescan = (bool (*)(int))dew::EngineExport(handle, "chooser_rescan");
    e.setQuestionHandler = (void (*)(bool (*)(int, int, const char*)))dew::EngineExport(handle, "question_set_handler");
    e.questionAnswer = (bool (*)(int, int))dew::EngineExport(handle, "question_answer");
    if (!e.setChooserHandler || !e.chooserState || !e.chooserSelect || !e.chooserCancel || !e.chooserRescan ||
        !e.setQuestionHandler || !e.questionAnswer) {
      e = SiteQuestionExports();
    }
    return e;
  }();
  return exports;
}

NSDictionary* ParseJSON(const char* json, size_t length) {
  NSData* data = [NSData dataWithBytes:json length:length];
  id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

// Shown choosers by id (weak: the app's request object owns the answer).
NSMapTable<NSNumber*, DewDeviceChooserRequest*>* Choosers() {
  static NSMapTable* choosers = [NSMapTable strongToWeakObjectsMapTable];
  return choosers;
}

}  // namespace

@interface DewDeviceChooserRequest ()
- (instancetype)initWithIdentifier:(int)identifier;
- (void)stateChanged;
- (void)closedByEngine;
@end

@implementation DewDeviceChooserRequest {
  int _identifier;
  NSDictionary<NSString*, id>* _state;
  BOOL _finished;
}

- (instancetype)initWithIdentifier:(int)identifier {
  if ((self = [super init])) {
    _identifier = identifier;
    _state = [self readState];
  }
  return self;
}

- (void)dealloc {
  if (!_finished) {
    Exports().chooserCancel(_identifier, true);
  }
}

- (NSDictionary*)readState {
  const SiteQuestionExports& e = Exports();
  int length = e.chooserState(_identifier, nullptr, 0);
  if (length < 0) {
    return _state ?: @{};
  }
  std::vector<char> buffer((size_t)length + 1);
  if (e.chooserState(_identifier, buffer.data(), buffer.size()) != length) {
    return _state ?: @{};
  }
  return ParseJSON(buffer.data(), (size_t)length);
}

- (NSDictionary<NSString*, id>*)state {
  return _state ?: @{};
}

- (BOOL)isFinished {
  return _finished;
}

- (void)stateChanged {
  if (_finished) {
    return;
  }
  _state = [self readState];
  if (self.onChange) {
    self.onChange();
  }
}

- (void)closedByEngine {
  if (_finished) {
    return;
  }
  _finished = YES;
  Log("device chooser %d: closed by the page", _identifier);
  if (self.onClose) {
    self.onClose();
  }
}

- (void)selectIndices:(NSArray<NSNumber*>*)indices {
  if (_finished) {
    return;
  }
  std::vector<int> selected;
  for (NSNumber* index in indices) {
    selected.push_back(index.intValue);
  }
  if (Exports().chooserSelect(_identifier, selected.data(), (int)selected.size())) {
    _finished = YES;
    Log("device chooser %d: %zu chosen", _identifier, selected.size());
  } else {
    Log("device chooser %d: choice of %zu refused", _identifier, selected.size());
  }
}

- (void)cancel {
  if (!_finished) {
    _finished = YES;
    Exports().chooserCancel(_identifier, false);
    Log("device chooser %d: canceled", _identifier);
  }
}

- (void)dismiss {
  if (!_finished) {
    _finished = YES;
    Exports().chooserCancel(_identifier, true);
    Log("device chooser %d: dismissed", _identifier);
  }
}

- (void)rescan {
  if (!_finished) {
    Exports().chooserRescan(_identifier);
  }
}

@end

@interface DewSiteQuestion ()
- (instancetype)initWithIdentifier:(int)identifier question:(NSDictionary*)question;
@end

@implementation DewSiteQuestion {
  int _identifier;
  NSDictionary<NSString*, id>* _question;
  BOOL _answered;
}

- (instancetype)initWithIdentifier:(int)identifier question:(NSDictionary*)question {
  if ((self = [super init])) {
    _identifier = identifier;
    _question = [question copy];
  }
  return self;
}

- (void)dealloc {
  if (!_answered) {
    Exports().questionAnswer(_identifier, -1);
  }
}

- (NSDictionary<NSString*, id>*)question {
  return _question;
}

- (BOOL)hasAnswered {
  return _answered;
}

- (void)answer:(NSInteger)answer {
  if (_answered) {
    return;
  }
  _answered = YES;
  Exports().questionAnswer(_identifier, (int)answer);
  Log("site question %d (%s): answered %ld", _identifier, [_question[@"kind"] description].UTF8String, (long)answer);
}

@end

namespace {

// Chromium asks for a chooser for the page `browserID`: the app shows it (false: canceled at once).
bool OnChooserOpen(int chooserID, int browserID) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  if (!browser || browser.isInternal || browser.isClosed ||
      ![delegate respondsToSelector:@selector(browser:requestsDeviceChooser:)]) {
    Log("device chooser %d on browser %d: no page to ask", chooserID, browserID);
    return false;
  }
  DewDeviceChooserRequest* request = [[DewDeviceChooserRequest alloc] initWithIdentifier:chooserID];
  [Choosers() setObject:request forKey:@(chooserID)];
  Log("device chooser %d on browser %d", chooserID, browserID);
  [delegate browser:browser requestsDeviceChooser:request];
  return true;
}

void OnChooserChanged(int chooserID) {
  [[Choosers() objectForKey:@(chooserID)] stateChanged];
}

void OnChooserClosed(int chooserID) {
  DewDeviceChooserRequest* request = [Choosers() objectForKey:@(chooserID)];
  [Choosers() removeObjectForKey:@(chooserID)];
  [request closedByEngine];
}

bool OnQuestion(int questionID, int browserID, const char* json) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  NSDictionary* question = json ? ParseJSON(json, strlen(json)) : @{};
  if (!browser || browser.isInternal || browser.isClosed || ![question[@"kind"] isKindOfClass:NSString.class] ||
      ![delegate respondsToSelector:@selector(browser:asksSiteQuestion:)]) {
    Log("site question %d on browser %d: no page to ask", questionID, browserID);
    return false;
  }
  Log("site question %d (%s) on browser %d", questionID, [question[@"kind"] UTF8String], browserID);
  [delegate browser:browser asksSiteQuestion:[[DewSiteQuestion alloc] initWithIdentifier:questionID question:question]];
  return true;
}

}  // namespace

namespace dew {

bool SiteQuestionsSupported() {
  return Exports().setChooserHandler != nullptr;
}

void InstallSiteQuestionHandlers() {
  const SiteQuestionExports& e = Exports();
  if (!e.setChooserHandler) {
    Log("device choosers / file access questions: no patch 0018 exports; Chromium shows its own (hidden) dialogs");
    return;
  }
  e.setChooserHandler(&OnChooserOpen, &OnChooserChanged, &OnChooserClosed);
  e.setQuestionHandler(&OnQuestion);
}

}  // namespace dew
