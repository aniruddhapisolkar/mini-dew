// Passkeys from a phone (QR code / caBLE) or a security key: Chromium runs the WebAuthn request, and Chromium patch 0029
// hands its dialog's steps to the app, which shows its own card over the page.
// Without the patch the renderer helper's gate keeps every WebAuthn request from Chromium: sites see no passkeys.
#import "DewInternal.h"

#include <dlfcn.h>
#include <string.h>

#include <string>
#include <vector>

using namespace dew;

namespace {

struct PasskeyExports {
  void (*setHandler)(bool (*open)(int, int), void (*changed)(int), void (*closed)(int, bool)) = nullptr;
  int (*state)(int dialogID, char* out, size_t outSize) = nullptr;
  bool (*action)(int dialogID, int action, int index) = nullptr;
  bool (*pin)(int dialogID, const char* pin) = nullptr;
};

const PasskeyExports& Exports() {
  static const PasskeyExports exports = [] {
    PasskeyExports e;
    void* handle = FrameworkImage();
    if (!handle) {
      return e;
    }
    e.setHandler = (void (*)(bool (*)(int, int), void (*)(int), void (*)(int, bool)))
        dew::EngineExport(handle, "webauthn_set_handler");
    e.state = (int (*)(int, char*, size_t))dew::EngineExport(handle, "webauthn_state");
    e.action = (bool (*)(int, int, int))dew::EngineExport(handle, "webauthn_action");
    e.pin = (bool (*)(int, const char*))dew::EngineExport(handle, "webauthn_pin");
    if (!e.setHandler || !e.state || !e.action || !e.pin) {
      e = PasskeyExports();
    }
    return e;
  }();
  return exports;
}

// Shown dialogs by id (weak: the app's request object is what keeps it).
NSMapTable<NSNumber*, DewPasskeyRequest*>* Requests() {
  static NSMapTable* requests = [NSMapTable strongToWeakObjectsMapTable];
  return requests;
}

constexpr int kCancel = 0;

}  // namespace

@interface DewPasskeyRequest ()
- (instancetype)initWithIdentifier:(int)identifier;
- (void)stateChanged;
- (void)closedByEngine:(BOOL)succeeded;
@end

@implementation DewPasskeyRequest {
  int _identifier;
  NSDictionary<NSString*, id>* _state;
  BOOL _closed;
  BOOL _cancelled;  // the app canceled it: nothing more goes to the engine
  BOOL _succeeded;
  NSString* _loggedStep;
}

- (instancetype)initWithIdentifier:(int)identifier {
  if ((self = [super init])) {
    _identifier = identifier;
    _state = [self readState];
    [self logStep];
  }
  return self;
}

- (void)dealloc {
  // Dropped while open: the page's request is canceled, not left waiting (once: not again after a Cancel).
  if (!_closed && !_cancelled) {
    Exports().action(_identifier, kCancel, 0);
  }
}

- (NSDictionary*)readState {
  const PasskeyExports& e = Exports();
  int length = e.state(_identifier, nullptr, 0);
  if (length < 0) {
    return _state ?: @{};
  }
  std::vector<char> buffer((size_t)length + 1);
  if (e.state(_identifier, buffer.data(), buffer.size()) != length) {
    return _state ?: @{};
  }
  NSData* data = [NSData dataWithBytes:buffer.data() length:(size_t)length];
  id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [value isKindOfClass:NSDictionary.class] ? value : (_state ?: @{});
}

// The step and what it is for (never a PIN, an account name or the QR code's text).
- (void)logStep {
  NSString* step = [_state[@"step"] isKindOfClass:NSString.class] ? _state[@"step"] : @"?";
  if ([step isEqualToString:_loggedStep]) {
    return;
  }
  _loggedStep = step;
  Log("passkey dialog %d: %s (%s, step %d)", _identifier, step.UTF8String,
      [_state[@"create"] boolValue] ? "create" : "get", [_state[@"stepNumber"] intValue]);
}

- (NSDictionary<NSString*, id>*)state {
  return _state ?: @{};
}

- (BOOL)isClosed {
  return _closed;
}

- (BOOL)didSucceed {
  return _succeeded;
}

- (void)stateChanged {
  if (_closed) {
    return;
  }
  _state = [self readState];
  [self logStep];
  if (self.onChange) {
    self.onChange();
  }
}

- (void)closedByEngine:(BOOL)succeeded {
  if (_closed) {
    return;
  }
  _closed = YES;
  _succeeded = succeeded;
  Log("passkey dialog %d: closed (%s)", _identifier, succeeded ? "succeeded" : "no passkey");
  if (self.onChange) {
    self.onChange();
  }
  if (self.onClose) {
    self.onClose(succeeded);
  }
}

- (BOOL)performAction:(NSInteger)action index:(NSInteger)index {
  if (_closed || _cancelled) {
    return NO;
  }
  // The engine can close the dialog (closedByEngine:) before this returns. A Cancel given while the engine is still
  // opening the dialog runs a moment later (patch 0029); either way nothing more goes to the engine after it.
  const int identifier = _identifier;
  const BOOL done = Exports().action(identifier, (int)action, (int)index);
  if (action == kCancel && done) {
    _cancelled = YES;
  }
  Log("passkey dialog %d: action %ld%s", identifier, (long)action, done ? "" : " refused");
  return done;
}

- (BOOL)enterPIN:(NSString*)pin {
  if (_closed || _cancelled || !pin) {
    return NO;
  }
  // A copy the engine reads at once, wiped after.
  NSData* utf8 = [pin dataUsingEncoding:NSUTF8StringEncoding];
  std::vector<char> buffer(utf8.length + 1, 0);
  memcpy(buffer.data(), utf8.bytes, utf8.length);
  const BOOL done = Exports().pin(_identifier, buffer.data());
  for (volatile char* c = buffer.data(); c < buffer.data() + buffer.size(); ++c) {
    *c = 0;
  }
  Log("passkey dialog %d: PIN %s", _identifier, done ? "given" : "refused");
  return done;
}

@end

namespace {

// Chromium's dialog for the page `browserID`: the app shows it (false: the request is canceled).
bool OnPasskeyOpen(int dialogID, int browserID) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  if (!browser || browser.isInternal || browser.isClosed ||
      ![delegate respondsToSelector:@selector(browser:requestsPasskey:)]) {
    Log("passkey dialog %d on browser %d: no page to ask", dialogID, browserID);
    return false;
  }
  DewPasskeyRequest* request = [[DewPasskeyRequest alloc] initWithIdentifier:dialogID];
  [Requests() setObject:request forKey:@(dialogID)];
  Log("passkey dialog %d on browser %d", dialogID, browserID);
  [delegate browser:browser requestsPasskey:request];
  return true;
}

void OnPasskeyChanged(int dialogID) {
  [[Requests() objectForKey:@(dialogID)] stateChanged];
}

void OnPasskeyClosed(int dialogID, bool succeeded) {
  DewPasskeyRequest* request = [Requests() objectForKey:@(dialogID)];
  [Requests() removeObjectForKey:@(dialogID)];
  [request closedByEngine:succeeded];
}

}  // namespace

namespace dew {

// The app shows Chromium's passkey dialog: the patch is there and DEW_ENGINE_NO_PASSKEY_DIALOG isn't set.
bool PasskeyDialogSupported() {
  return Exports().setHandler != nullptr && !getenv("DEW_ENGINE_NO_PASSKEY_DIALOG");
}

// Chromium patch 0069: Chromium doesn't ask macOS whether it's set up for passkeys while the system passkey sheet is
// off (no browser passkey entitlement). Nothing to turn on; the self-tests read it.
bool SystemPasskeyCheckGateExported() {
  static const bool exported = dew::EngineExport("system_passkey_check_gate_v1") != nullptr;
  return exported;
}

void PreparePasskeyDialog() {
  if (!PasskeyDialogSupported()) {
    // The renderer helper's gate keeps every WebAuthn flow from Chromium's own UI.
    unsetenv("DEW_ENGINE_PASSKEY_DIALOG");
    Log("passkey dialog: %s; WebAuthn requests stop in the page",
        Exports().setHandler ? "off (DEW_ENGINE_NO_PASSKEY_DIALOG)" : "no patch 0029 exports");
    return;
  }
  setenv("DEW_ENGINE_PASSKEY_DIALOG", "1", 1);
  Log("passkey dialog: modal sign-ins and creates go to Chromium, whose steps the app shows (patch 0029)");
}

void InstallPasskeyDialogHandler() {
  const PasskeyExports& e = Exports();
  if (!PasskeyDialogSupported()) {
    return;
  }
  e.setHandler(&OnPasskeyOpen, &OnPasskeyChanged, &OnPasskeyClosed);
  Log("passkey dialog: the app shows phone and security key steps (patch 0029)");
}

}  // namespace dew

// MARK: - Dew's own passkey store (patch 0067)
//
// Dew answers WebAuthn as the Mac's platform authenticator (docs/passkeys-dew-store.md): Chromium's calls (`list`,
// `make`, `get`) come to the app's handler (DewPasskeyStore), which asks for Touch ID and answers with what DewCore's
// authenticator makes; a conditional (autofill) request's passkeys go to the page's delegate for Dew's own list under
// the field, never to Chrome's dropdown. Without the exports nothing changes: Chrome's own profile authenticator (which
// needs a keychain group Dew doesn't have) stays as it was, and the gate keeps passkey autofill in the page.

namespace {

struct PasskeyStoreExports {
  void (*setHandler)(void (*request)(int, const char*, const char*), void (*cancel)(int), bool (*available)()) = nullptr;
  void (*answer)(int token, const char* json) = nullptr;
  void (*setConditionalHandler)(void (*passkeys)(int, const char*), void (*ended)(int)) = nullptr;
  bool (*select)(int browserID, const char* credentialID) = nullptr;
  bool (*other)(int browserID) = nullptr;
};

const PasskeyStoreExports& StoreExports() {
  static const PasskeyStoreExports exports = [] {
    PasskeyStoreExports e;
    void* handle = FrameworkImage();
    if (!dew::EngineExport(handle, "passkeys_v1")) {
      return e;
    }
    e.setHandler = (void (*)(void (*)(int, const char*, const char*), void (*)(int), bool (*)()))dew::EngineExport(
        handle, "passkeys_set_handler");
    e.answer = (void (*)(int, const char*))dew::EngineExport(handle, "passkeys_answer");
    e.setConditionalHandler =
        (void (*)(void (*)(int, const char*), void (*)(int)))dew::EngineExport(handle, "passkeys_set_conditional_handler");
    e.select = (bool (*)(int, const char*))dew::EngineExport(handle, "passkeys_conditional_select");
    e.other = (bool (*)(int))dew::EngineExport(handle, "passkeys_conditional_other");
    if (!e.setHandler || !e.answer || !e.setConditionalHandler || !e.select || !e.other) {
      e = PasskeyStoreExports();
    }
    return e;
  }();
  return exports;
}

void (^g_storeRequest)(NSInteger, NSString*, NSData*);
void (^g_storeCancel)(NSInteger);
BOOL (^g_storeAvailable)(void);

void AnswerError(int token) {
  StoreExports().answer(token, "{\"status\":\"error\"}");
}

// Chromium's call `token`: the app's store answers it (no store yet: an error, so the page's call fails at once).
void OnStoreRequest(int token, const char* kind, const char* json) {
  NSString* name = kind ? @(kind) : @"";
  NSData* body = json ? [NSData dataWithBytes:json length:strlen(json)] : [NSData data];
  Log("passkey store: %s call %d", name.UTF8String, token);
  if (!g_storeRequest) {
    AnswerError(token);
    return;
  }
  g_storeRequest(token, name, body);
}

void OnStoreCancel(int token) {
  Log("passkey store: call %d canceled", token);
  if (g_storeCancel) {
    g_storeCancel(token);
  }
}

bool OnStoreAvailable() {
  return g_storeAvailable ? g_storeAvailable() : false;
}

void OnConditionalPasskeys(int browserID, const char* json) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  NSData* data = json ? [NSData dataWithBytes:json length:strlen(json)] : nil;
  NSDictionary* state = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  NSArray* passkeys = [state isKindOfClass:NSDictionary.class] && [state[@"passkeys"] isKindOfClass:NSArray.class]
                          ? state[@"passkeys"]
                          : @[];
  // Counts only: never an account name.
  Log("passkey autofill on browser %d: %lu passkeys", browserID, (unsigned long)passkeys.count);
  if (browser && !browser.isClosed && [delegate respondsToSelector:@selector(browser:offersPasskeys:otherDevice:)]) {
    [delegate browser:browser offersPasskeys:passkeys otherDevice:[state[@"otherDevice"] boolValue]];
  }
}

void OnConditionalEnded(int browserID) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  if (browser && [delegate respondsToSelector:@selector(browserPasskeysEnded:)]) {
    [delegate browserPasskeysEnded:browser];
  }
}

}  // namespace

namespace dew {

bool g_passkeyStoreWanted = false;

// The engine has 0067 (and 0029, whose card shows the steps), the app wants it, and DEW_ENGINE_NO_PASSKEY_STORE isn't set.
bool PasskeyStoreSupported() {
  return g_passkeyStoreWanted && StoreExports().setHandler != nullptr && PasskeyDialogSupported()
    && !getenv("DEW_ENGINE_NO_PASSKEY_STORE");
}

// Before CefInitialize (PreparePasskeyDialog's place): the store answers from Chromium's first request, and passkey
// autofill goes to Chromium (DEW_ENGINE_PASSKEY_STORE: the gate's `conditional` flow, in patch 0067 and the helper).
void InstallPasskeyStoreHandler(bool wanted) {
  g_passkeyStoreWanted = wanted;
  const PasskeyStoreExports& e = StoreExports();
  if (!PasskeyStoreSupported()) {
    unsetenv("DEW_ENGINE_PASSKEY_STORE");
    Log("passkey store: %s", !e.setHandler ? "no patch 0067 exports; Dew keeps no passkeys" : wanted ? "off" : "not this app's");
    return;
  }
  e.setHandler(&OnStoreRequest, &OnStoreCancel, &OnStoreAvailable);
  e.setConditionalHandler(&OnConditionalPasskeys, &OnConditionalEnded);
  setenv("DEW_ENGINE_PASSKEY_STORE", "1", 1);
  Log("passkey store: Dew's own passkeys answer as this Mac's (patch 0067); autofill in Dew's list");
}

}  // namespace dew

@implementation DewPasskeyStore

+ (BOOL)isSupported {
  return dew::PasskeyStoreSupported();
}

+ (void)setRequestHandler:(void (^)(NSInteger, NSString*, NSData*))request
                   cancel:(void (^)(NSInteger))cancel
                available:(BOOL (^)(void))available {
  g_storeRequest = [request copy];
  g_storeCancel = [cancel copy];
  g_storeAvailable = [available copy];
}

+ (void)answer:(NSInteger)token json:(NSData*)json {
  const PasskeyStoreExports& e = StoreExports();
  if (!e.answer) {
    return;
  }
  std::string body((const char*)json.bytes, json.length);
  e.answer((int)token, body.c_str());
}

@end

@implementation DewBrowser (DewPasskeys)

- (BOOL)selectPasskey:(NSString*)credentialID {
  const PasskeyStoreExports& e = StoreExports();
  if (!e.select || self.cefIdentifier == 0 || !credentialID) {
    return NO;
  }
  const BOOL done = e.select((int)self.cefIdentifier, credentialID.UTF8String);
  Log("passkey autofill on browser %ld: pick %s", (long)self.cefIdentifier, done ? "taken" : "refused");
  return done;
}

- (BOOL)usePasskeyFromAnotherDevice {
  const PasskeyStoreExports& e = StoreExports();
  return e.other && self.cefIdentifier != 0 && e.other((int)self.cefIdentifier);
}

@end
