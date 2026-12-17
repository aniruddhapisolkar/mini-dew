#import "DewClient.h"
#import "DewPumpActivity.h"

#include <dlfcn.h>
#include <vector>

#include "include/cef_command_ids.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_helpers.h"

namespace dew {

DewDisposition DispositionFromCef(cef_window_open_disposition_t d) {
  switch (d) {
    case CEF_WOD_CURRENT_TAB:
    case CEF_WOD_SINGLETON_TAB:
    case CEF_WOD_SWITCH_TO_TAB:
      return DewDispositionCurrentTab;
    case CEF_WOD_NEW_FOREGROUND_TAB:
      return DewDispositionNewForegroundTab;
    case CEF_WOD_NEW_BACKGROUND_TAB:
      return DewDispositionNewBackgroundTab;
    case CEF_WOD_NEW_POPUP:
      return DewDispositionNewPopup;
    case CEF_WOD_NEW_WINDOW:
    case CEF_WOD_OFF_THE_RECORD:
    case CEF_WOD_NEW_SPLIT_VIEW:
      return DewDispositionNewWindow;
    case CEF_WOD_NEW_PICTURE_IN_PICTURE:
      return DewDispositionPictureInPicture;
    default:
      return DewDispositionOther;
  }
}

namespace {

DewPermissionKinds KindsFromPromptTypes(uint32_t t) {
  DewPermissionKinds k = 0;
  if (t & CEF_PERMISSION_TYPE_CAMERA_STREAM) k |= DewPermissionCamera;
  if (t & CEF_PERMISSION_TYPE_CAMERA_PAN_TILT_ZOOM) k |= DewPermissionCamera;
  if (t & CEF_PERMISSION_TYPE_MIC_STREAM) k |= DewPermissionMicrophone;
  if (t & CEF_PERMISSION_TYPE_GEOLOCATION) k |= DewPermissionGeolocation;
  if (t & CEF_PERMISSION_TYPE_NOTIFICATIONS) k |= DewPermissionNotifications;
  if (t & CEF_PERMISSION_TYPE_CLIPBOARD) k |= DewPermissionClipboard;
  if (t & CEF_PERMISSION_TYPE_MIDI_SYSEX) k |= DewPermissionMidi;
  if (t & CEF_PERMISSION_TYPE_IDLE_DETECTION) k |= DewPermissionIdleDetection;
  if (t & CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS) k |= DewPermissionMultipleDownloads;
  if (t & (CEF_PERMISSION_TYPE_STORAGE_ACCESS | CEF_PERMISSION_TYPE_TOP_LEVEL_STORAGE_ACCESS)) k |= DewPermissionStorageAccess;
  if (t & CEF_PERMISSION_TYPE_LOCAL_FONTS) k |= DewPermissionLocalFonts;
  if (t & CEF_PERMISSION_TYPE_WINDOW_MANAGEMENT) k |= DewPermissionWindowManagement;
  if (t & CEF_PERMISSION_TYPE_REGISTER_PROTOCOL_HANDLER) k |= DewPermissionProtocolHandler;
  if (t & CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL) k |= DewPermissionScreenCapture;
  if (t & (CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS_DEPRECATED | CEF_PERMISSION_TYPE_LOCAL_NETWORK)) k |= DewPermissionLocalNetwork;
  if (t & CEF_PERMISSION_TYPE_LOOPBACK_NETWORK) k |= DewPermissionLoopbackNetwork;
  if (t & CEF_PERMISSION_TYPE_SENSORS) k |= DewPermissionSensors;
  if (!k && t) k |= DewPermissionOther;
  return k;
}

DewPermissionKinds KindsFromMedia(uint32_t t) {
  DewPermissionKinds k = 0;
  if (t & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) k |= DewPermissionMicrophone;
  if (t & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) k |= DewPermissionCamera;
  if (t & (CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE | CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE)) k |= DewPermissionScreenCapture;
  return k;
}

// Chrome context-menu items that would open Chrome UI / new Chrome tabs or windows, or need Chrome UI we
// don't host. Dew adds its own equivalents via BrowserHandleDelegate.contextMenuActionsFor ("Search <engine> for" a
// selection takes the place of Chrome's: SelectionItemsIndex). Chromium patch 0057's
// update keeps a copy for docked DevTools' menu, which never comes here (DewRemoveEmbedderUnsupportedItems): change both.
const int kRemovedMenuIds[] = {
    IDC_CONTENT_CONTEXT_OPENLINKNEWTAB,
    IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW,
    IDC_CONTENT_CONTEXT_OPENLINKOFFTHERECORD,
    IDC_CONTENT_CONTEXT_OPENLINKINPROFILE,
    IDC_CONTENT_CONTEXT_OPENLINKBOOKMARKAPP,
    IDC_CONTENT_CONTEXT_OPENLINKSPLITVIEW,
    IDC_CONTENT_CONTEXT_OPENLINK_ISOLATED,
    IDC_CONTENT_CONTEXT_OPENIMAGENEWTAB,
    IDC_CONTENT_CONTEXT_OPEN_ORIGINAL_IMAGE_NEW_TAB,
    IDC_CONTENT_CONTEXT_OPENAVNEWTAB,
    IDC_CONTENT_CONTEXT_SEARCHWEBFORIMAGE,
    IDC_CONTENT_CONTEXT_SEARCHLENSFORIMAGE,
    IDC_CONTENT_CONTEXT_SEARCHLENSFORVIDEOFRAME,
    IDC_CONTENT_CONTEXT_SEARCHWEBFORVIDEOFRAME,
    IDC_CONTENT_CONTEXT_LENS_REGION_SEARCH,
    IDC_CONTENT_CONTEXT_LENS_OVERLAY,
#ifdef IDC_CONTENT_CONTEXT_ASK_GOOGLE_ABOUT_THIS_PAGE
    // Chromium 156: "Ask Google about this page" and the "Search with Google" submenu holding it and the Lens region
    // search come with the Lens items (render_view_context_menu.cc AppendRegionSearchItem).
    IDC_CONTENT_CONTEXT_ASK_GOOGLE_ABOUT_THIS_PAGE,
    IDC_CONTENT_CONTEXT_CONTEXTUAL_TASKS_SUBMENU,
#endif
    IDC_CONTENT_CONTEXT_GOTOURL,
    IDC_CONTENT_CONTEXT_SEARCHWEBFOR,
    IDC_CONTENT_CONTEXT_SEARCHWEBFORNEWTAB,
    IDC_CONTENT_CONTEXT_TRANSLATE,
    IDC_CONTENT_CONTEXT_GENERATE_QR_CODE,
    IDC_CONTENT_CONTEXT_SHARING_SUBMENU,
    IDC_CONTENT_CONTEXT_OPEN_IN_READING_MODE,
    IDC_CONTENT_CONTEXT_SAVE_TO_MEMORY_BANKS,
    IDC_CONTENT_CONTEXT_RELOAD_GLIC,
    IDC_ROUTE_MEDIA,
    IDC_SEND_TAB_TO_SELF,
    IDC_CONTENT_CONTEXT_OPENLINKWITH,
};

void RemoveUnsupportedItems(CefRefPtr<CefMenuModel> model) {
  for (int id : kRemovedMenuIds) {
    while (model->Remove(id)) {
    }
  }
  // "Open with" app submenu range.
  for (int id = IDC_CONTENT_CONTEXT_OPEN_WITH1; id < IDC_CONTENT_CONTEXT_OPEN_WITH1 + 20; ++id) {
    model->Remove(id);
  }
  // Collapse leading/trailing/duplicate separators.
  bool last_sep = true;
  for (size_t i = 0; i < model->GetCount();) {
    bool sep = model->GetTypeAt(i) == MENUITEMTYPE_SEPARATOR;
    if (sep && last_sep) {
      model->RemoveAt(i);
      continue;
    }
    last_sep = sep;
    ++i;
  }
  while (model->GetCount() && model->GetTypeAt(model->GetCount() - 1) == MENUITEMTYPE_SEPARATOR) {
    model->RemoveAt(model->GetCount() - 1);
  }
}

DewContextMenuContext* ContextFromParams(CefRefPtr<CefContextMenuParams> params) {
  DewContextMenuContext* ctx = [[DewContextMenuContext alloc] init];
  ctx.linkURL = ToURL(params->GetLinkUrl());
  if (params->GetMediaType() == CM_MEDIATYPE_IMAGE) {
    ctx.imageURL = ToURL(params->GetSourceUrl());
  }
  NSString* sel = ToNS(params->GetSelectionText());
  ctx.selectionText = sel.length ? sel : nil;
  ctx.isEditable = params->IsEditable();
  ctx.pageURL = ToURL(params->GetPageUrl());
  ctx.point = CGPointMake(params->GetXCoord(), params->GetYCoord());
  return ctx;
}

constexpr int kUserMenuBase = MENU_ID_USER_FIRST + 100;

// Where the selection's items go (Dew's "Search <engine> for"): in the place of Chrome's own search item, or of its
// "Go to <address>" for a selection that reads as one, both removed next (kRemovedMenuIds); without either, after
// Select All in a field or after Copy. -1: no such place (they join Dew's items at the top).
int SelectionItemsIndex(CefRefPtr<CefMenuModel> model) {
  for (int id : {IDC_CONTENT_CONTEXT_SEARCHWEBFOR, IDC_CONTENT_CONTEXT_GOTOURL}) {
    if (int at = model->GetIndexOf(id); at >= 0) {
      return at;
    }
  }
  for (int id : {IDC_CONTENT_CONTEXT_SELECTALL, IDC_CONTENT_CONTEXT_COPY}) {
    if (int at = model->GetIndexOf(id); at >= 0) {
      return at + 1;
    }
  }
  return -1;
}

// An item's title as the menu model takes it: `&` marks a mnemonic there, so a literal one is doubled (a selection's
// "Q&A" keeps its `&`).
std::string MenuModelLabel(NSString* title) {
  return ToStd([title stringByReplacingOccurrencesOfString:@"&" withString:@"&&"]);
}

}  // namespace

// A browser whose request context is off the record (a private page's, or one Chrome created in it): nothing of its
// pages (URLs, origins, console text, downloads' files) goes to dew-engine.log, which stays on disk (nothing of
// private browsing is tracked). Chromium's own chromium.log leaves their console out too (`LogConsoleMessage`).
bool IsOffTheRecord(DewBrowser* b, CefRefPtr<CefBrowser> browser) {
  if (b && b.profileKind == DewProfileKindIncognito) {
    return true;
  }
  CefRefPtr<CefBrowserHost> host = browser ? browser->GetHost() : nullptr;
  CefRefPtr<CefRequestContext> context = host ? host->GetRequestContext() : nullptr;
  return context && !context->IsGlobal() && IsOffTheRecordCachePath(context->GetCachePath());
}

namespace {

std::string Lowercased(std::string s) {
  for (char& c : s) {
    c = (char)tolower((unsigned char)c);
  }
  return s;
}

// Up to the first of `stops`, at most `cap` bytes.
std::string Prefix(const std::string& s, const char* stops, size_t cap) {
  return s.substr(0, std::min(s.find_first_of(stops), cap));
}

}  // namespace

// dew-engine.log stays on disk in every build, so a published build keeps only the site of a page
// address. A development build keeps the whole address.
std::string LogAddressForm(const std::string& url, bool offTheRecord, bool fullAddress) {
  if (offTheRecord) {
    return "(private)";
  }
  if (fullAddress || url.empty()) {
    return url;
  }
  const size_t colon = url.find(':');
  bool scheme = colon != std::string::npos && colon > 0 && isalpha((unsigned char)url[0]);
  for (size_t i = 1; scheme && i < colon; i++) {
    const char c = url[i];
    scheme = isalnum((unsigned char)c) || c == '+' || c == '-' || c == '.';
  }
  if (!scheme) {
    return "(not a URL)";
  }
  const std::string name = Lowercased(url.substr(0, colon));
  const std::string rest = url.substr(colon + 1);
  // An address wrapping another (blob:https://site/uuid): the inner one's site.
  if (name == "blob" || name == "filesystem" || name == "view-source") {
    return name + ":" + LogAddressForm(rest, false, false);
  }
  if (name == "file") {
    return "file://";  // never a path of the user's files
  }
  if (name == "data") {
    return "data:" + Prefix(rest, ";,", 64);  // the media type, never the payload
  }
  if (name == "about") {
    return "about:" + Prefix(rest, "?#", 64);  // about:blank, about:srcdoc
  }
  const bool special = name == "http" || name == "https" || name == "ws" || name == "wss" || name == "ftp";
  size_t start = 0;
  if (special) {
    start = rest.find_first_not_of("/\\");
  } else if (rest.compare(0, 2, "//") == 0) {
    start = 2;  // chrome://, chrome-extension://<id>, devtools://
  } else {
    return name + ":";  // mailto:, tel:, javascript: … nothing after the scheme
  }
  std::string authority =
      start == std::string::npos ? "" : Prefix(rest.substr(start), special ? "/?#\\" : "/?#", std::string::npos);
  if (size_t at = authority.rfind('@'); at != std::string::npos) {
    authority = authority.substr(at + 1);  // no user name or password, however long (before any cut)
  }
  authority = authority.substr(0, 300);  // a host is at most 253 bytes, plus a port
  std::string host = authority, port;
  const size_t portColon = authority.rfind(':'), bracket = authority.rfind(']');  // [::1]:8080
  if (portColon != std::string::npos && (bracket == std::string::npos || portColon > bracket)) {
    host = authority.substr(0, portColon);
    port = authority.substr(portColon + 1);
  }
  const char* defaultPort = name == "http" || name == "ws" ? "80" : name == "https" || name == "wss" ? "443" : name == "ftp" ? "21" : "";
  if (port == defaultPort) {
    port.clear();
  }
  return name + "://" + Lowercased(host) + (port.empty() ? "" : ":" + port);
}

std::string LogAddress(bool offTheRecord, const CefString& url) {
  return LogAddressForm(url.ToString(), offTheRecord, kEngineLogFullAddresses);
}

std::string LogFileForm(const std::string& path, bool offTheRecord, bool fullPath) {
  if (offTheRecord) {
    return "(private)";
  }
  if (fullPath) {
    return path;
  }
  const size_t slash = path.rfind('/'), dot = path.rfind('.');
  const bool extension = dot != std::string::npos && (slash == std::string::npos || dot > slash + 1) && path.size() - dot <= 10;
  return extension ? "(file)" + path.substr(dot) : "(file)";
}

std::string LogFile(bool offTheRecord, const std::string& path) {
  return LogFileForm(path, offTheRecord, kEngineLogFullAddresses);
}

CefRefPtr<Client> Client::DefaultClient() {
  static CefRefPtr<Client> client = new Client(nil, Kind::kDefault);
  return client;
}

Client::Client(DewBrowser* browser, Kind kind) : browser_(browser), kind_(kind) {}

DewBrowser* Client::Resolve(CefRefPtr<CefBrowser> browser) const {
  if (kind_ == Kind::kDevTools || kind_ == Kind::kPictureInPicture) {
    return nil;
  }
  DewBrowser* b = browser_;
  if (b && (b.cefIdentifier == 0 || b.cefIdentifier == browser->GetIdentifier())) {
    return b;
  }
  return [[DewEngineCore current] browserForCefIdentifier:browser->GetIdentifier()];
}

bool Client::OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      CefProcessId source_process,
                                      CefRefPtr<CefProcessMessage> message) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return false;
  }
  [b onProcessMessage:message->GetName().ToString() args:message->GetArgumentList() frame:frame];
  return true;
}

// MARK: LifeSpan

bool Client::OnBeforePopup(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           int popup_id,
                           const CefString& target_url,
                           const CefString& target_frame_name,
                           WindowOpenDisposition target_disposition,
                           bool user_gesture,
                           const CefPopupFeatures& f,
                           CefWindowInfo& windowInfo,
                           CefRefPtr<CefClient>& client,
                           CefBrowserSettings& settings,
                           CefRefPtr<CefDictionaryValue>& extra_info,
                           bool* no_javascript_access) {
  DewPumpNoteActivity();  // a page opens a browser: the message pump keeps its busy bound for 2 s (DewPumpBound.h)
  DewBrowser* b = Resolve(browser);
  Log("OnBeforePopup url=%s disp=%d gesture=%d popup_id=%d", LogAddress(IsOffTheRecord(b, browser), target_url).c_str(),
      target_disposition, user_gesture, popup_id);
  if (!b) {
    return true;  // Never let Chrome create stray windows for unknown openers.
  }
  // CEF fills `settings` from the opener's before this call: a popup (and a Document PiP) starts on the page base, not
  // on whatever the opener's browser was made with (`dew::PageBaseColor`).
  settings.background_color = dew::PageBaseColor();
  if (target_disposition == CEF_WOD_NEW_PICTURE_IN_PICTURE) {
    // Document Picture-in-Picture: Chrome hosts it in its own always-on-top PiP window.
    CefRefPtr<Client> pip = new Client(nil, Kind::kPictureInPicture);
    pip->SetPiPOpener(b);
    client = pip;
    return false;
  }
  DewPopupFeatures* features = [[DewPopupFeatures alloc] init];
  features.hasX = f.xSet;
  features.x = f.x;
  features.hasY = f.ySet;
  features.y = f.y;
  features.hasWidth = f.widthSet;
  features.width = f.width;
  features.hasHeight = f.heightSet;
  features.height = f.height;
  features.isPopup = f.isPopup;
  DewOpenDecision decision = [b onBeforePopupURL:ToURL(target_url)
                                    disposition:DispositionFromCef(target_disposition)
                                       features:features
                                    userGesture:user_gesture
                                        popupId:popup_id
                                         client:client
                                      extraInfo:extra_info];
  if (decision == DewOpenDecisionAllow) {
    *no_javascript_access = false;
    return false;
  }
  return true;
}

void Client::OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onBeforePopupAborted:popup_id];
  }
}

void Client::OnBeforeDevToolsPopup(CefRefPtr<CefBrowser> browser,
                                   CefWindowInfo& windowInfo,
                                   CefRefPtr<CefClient>& client,
                                   CefBrowserSettings& settings,
                                   CefRefPtr<CefDictionaryValue>& extra_info,
                                   bool* use_default_window) {
  // DevTools gets a normal, visible Chrome-style window (never a ghost).
  client = new Client(nil, Kind::kDevTools);
}

// Every CefBrowser alive in this process (ours, popups, adopted Chrome-created ones, DevTools, Document PiP), so
// shutdown can close all of them and wait until Chromium has torn them down before CefShutdown.
static std::map<int, CefRefPtr<CefBrowser>>& LiveBrowsers() {
  static std::map<int, CefRefPtr<CefBrowser>> browsers;
  return browsers;
}

size_t LiveBrowserCount() {
  return LiveBrowsers().size();
}

void CloseAllLiveBrowsers() {
  std::vector<CefRefPtr<CefBrowser>> all;
  for (auto& it : LiveBrowsers()) {
    all.push_back(it.second);
  }
  for (auto& b : all) {
    b->GetHost()->CloseBrowser(true);
  }
}

std::string LiveBrowserSummary() {
  std::string out;
  for (auto& it : LiveBrowsers()) {
    CefRefPtr<CefFrame> f = it.second->GetMainFrame();
    // Logged at shutdown: a private page's address never (`IsOffTheRecord`), nor one whose context is already gone and
    // can't tell.
    CefRefPtr<CefBrowserHost> host = it.second->GetHost();
    std::string url = !f ? "?"
                      : !host || !host->GetRequestContext() ? "(unknown)"
                      : LogAddress(IsOffTheRecord(nil, it.second), f->GetURL()).substr(0, 80);
    out += std::to_string(it.first) + ":" + url + " ";
  }
  return out;
}

void Client::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  DewPumpNoteFastLoadBurst();
  LaunchMark("engine.firstBrowserCreated");
  Log("OnAfterCreated id=%d kind=%d", browser->GetIdentifier(), (int)kind_);
  LiveBrowsers()[browser->GetIdentifier()] = browser;
  // Created while quitting (e.g. by an extension): closed right away so it can't outlive CefShutdown. One Chrome made
  // during an account switch (kDefault) is adopted, then closed (-adoptUnparentedBrowser:): closing it here crashes Chromium.
  DewEngineCore* engine = [DewEngineCore current];
  if (kind_ == Kind::kDefault ? engine.isShuttingDown : engine.isQuitting) {
    browser->GetHost()->CloseBrowser(true);
    if (kind_ == Kind::kDefault) {
      return;
    }
  }
  if (kind_ == Kind::kPictureInPicture) {
    if (DewBrowser* opener = pip_opener_) {
      [opener onProcessMessage:"dew.docpip" args:nullptr frame:nullptr];
    }
    return;
  }
  if (kind_ == Kind::kDevTools) {
    return;
  }
  // Extension action changes (setIcon, setBadgeText, …) of this page's profile reach the app (patch 0013; once per
  // profile).
  WatchExtensionActions(browser->GetIdentifier());
  // A frame's refused requestStorageAccess() reaches its page (patch 0054; once, a no-op without it).
  InstallStorageAccessSignals();
  if (kind_ == Kind::kDefault) {
    if (![[DewEngineCore current] browserForCefIdentifier:browser->GetIdentifier()]) {
      [[DewEngineCore current] adoptUnparentedBrowser:browser];
    }
    return;
  }
  if (DewBrowser* b = browser_) {
    [b onAfterCreated:browser];
  }
}

bool Client::DoClose(CefRefPtr<CefBrowser> browser) {
  return false;
}

void Client::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
  Log("OnBeforeClose id=%d", browser->GetIdentifier());
  LiveBrowsers().erase(browser->GetIdentifier());
  [[DewEngineCore current] downloadPageClosed:browser->GetIdentifier()];
  if (kind_ == Kind::kPictureInPicture) {
    if (DewBrowser* opener = pip_opener_) {
      [opener onProcessMessage:"dew.docpip.closed" args:nullptr frame:nullptr];
    }
    return;
  }
  if (DewBrowser* b = Resolve(browser)) {
    [b onBeforeClose];
  }
}

// MARK: Display

void Client::OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) {
  if (!frame->IsMain()) {
    return;
  }
  if (DewBrowser* b = Resolve(browser)) {
    [b onAddressChange:ToURL(url)];
  }
}

void Client::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onTitleChange:ToNS(title)];
  }
}

void Client::OnFaviconURLChange(CefRefPtr<CefBrowser> browser, const std::vector<CefString>& icon_urls) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return;
  }
  NSMutableArray<NSURL*>* urls = [NSMutableArray array];
  for (const auto& u : icon_urls) {
    if (NSURL* url = ToURL(u)) {
      [urls addObject:url];
    }
  }
  [b onFaviconURLs:urls];
}

void Client::OnFullscreenModeChange(CefRefPtr<CefBrowser> browser, bool fullscreen) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onFullscreen:fullscreen];
  }
}

void Client::OnStatusMessage(CefRefPtr<CefBrowser> browser, const CefString& value) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onStatusMessage:ToNS(value)];
  }
}

bool Client::OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                              cef_log_severity_t level,
                              const CefString& message,
                              const CefString& source,
                              int line) {
#if DEBUG
  // Development builds only: a page's console text stays out of a published build's log (privacy).
  if (!IsOffTheRecord(Resolve(browser), browser)) {
    Log("console[%d] %s (%s:%d)", browser->GetIdentifier(), message.ToString().c_str(), LogAddress(false, source).c_str(), line);
  }
#endif
  return false;
}

void Client::OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onLoadingProgress:progress];
  }
}

void Client::OnMediaAccessChange(CefRefPtr<CefBrowser> browser, bool has_video_access, bool has_audio_access) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onMediaAccessVideo:has_video_access audio:has_audio_access];
  }
}

bool Client::OnAutoResize(CefRefPtr<CefBrowser> browser, const CefSize& new_size) {
  if (DewBrowser* b = Resolve(browser)) {
    CefRefPtr<CefListValue> args = CefListValue::Create();
    args->SetInt(0, new_size.width);
    args->SetInt(1, new_size.height);
    [b onProcessMessage:"dew.autoresize" args:args frame:nullptr];
    return true;
  }
  return false;
}

bool Client::OnContentsBoundsChange(CefRefPtr<CefBrowser> browser, const CefRect& new_bounds) {
  // Pages can't move/resize Dew tabs (window.resizeTo / moveTo): Chromium never moves its own window here. A pop-up
  // window Chromium made (the default client: FedCM's IdP sign-in pop-up, sized 500 pt wide by
  // FedCmModalDialogView::ResizeAndFocusPopupWindow; an extension's popup window's own window.resizeTo) asks its card
  // for that size instead (`-[DewBrowser contentsBoundsRequested:]`; kept until it's adopted, as FedCM asks before).
  if (kind_ == Kind::kDefault && new_bounds.width > 0 && new_bounds.height > 0) {
    [[DewEngineCore current] contentsBoundsRequested:NSMakeSize(new_bounds.width, new_bounds.height)
                                forCefIdentifier:browser->GetIdentifier()];
  }
  return true;
}

// MARK: Load

void Client::OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool isLoading, bool canGoBack, bool canGoForward) {
  if (DewBrowser* b = Resolve(browser)) {
    if (b.isVisible) {
      DewPumpNoteActivity();  // visible load starts or stops: keep the busy bound for 2 s (DewPumpBound.h)
    }
    [b onLoadingState:isLoading canGoBack:canGoBack canGoForward:canGoForward];
  }
}

void Client::OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) {
  if (!frame->IsMain()) {
    return;
  }
  LaunchMark("engine.firstLoadStart");
  if (DewBrowser* b = Resolve(browser)) {
    [b onLoadStartMainFrame:ToURL(frame->GetURL())];
  }
}

void Client::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) {
  if (!frame->IsMain()) {
    return;
  }
  LaunchMark("engine.firstLoadEnd");
  if (DewBrowser* b = Resolve(browser)) {
    [b onLoadEndMainFrame:httpStatusCode];
    [b onMainFrameLoadEnded:frame];
  }
}

void Client::OnLoadError(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         ErrorCode errorCode,
                         const CefString& errorText,
                         const CefString& failedUrl) {
  if (!frame->IsMain()) {
    return;
  }
  Log("OnLoadError %d %s %s", errorCode, errorText.ToString().c_str(),
      LogAddress(IsOffTheRecord(Resolve(browser), browser), failedUrl).c_str());
  if (errorCode == ERR_ABORTED) {
    // Navigations replaced by another navigation / downloads: no error for the page, only the
    // news that it was canceled (a crash reload that never loads is forgotten, TabRuntime).
    if (DewBrowser* b = Resolve(browser)) {
      [b onMainFrameNavigationAborted:ToURL(failedUrl)];
      [b onMainFrameNavigationCancelled];
    }
    return;
  }
  if (DewBrowser* b = Resolve(browser)) {
    [b onLoadError:errorCode text:ToNS(errorText) url:ToURL(failedUrl)];
  }
}

// MARK: Request

namespace {

NSString* TransitionName(cef_transition_type_t t) {
  switch (t & TT_SOURCE_MASK) {
    case TT_LINK: return @"link";
    case TT_EXPLICIT: return @"typed";
    case TT_AUTO_BOOKMARK: return @"auto_bookmark";
    case TT_AUTO_SUBFRAME: return @"auto_subframe";
    case TT_MANUAL_SUBFRAME: return @"manual_subframe";
    case TT_FORM_SUBMIT: return @"form_submit";
    case TT_RELOAD: return @"reload";
    case TT_GENERATED: return @"generated";
    case TT_AUTO_TOPLEVEL: return @"auto_toplevel";
    case TT_KEYWORD: return @"keyword";
    default: return @"other";
  }
}

bool IsWebScheme(NSString* scheme) {
  static NSSet* web = [NSSet setWithArray:@[
    @"http", @"https", @"file", @"data", @"blob", @"about", @"javascript", @"chrome", @"chrome-extension",
    @"chrome-untrusted", @"devtools", @"view-source", @"filesystem", @"ws", @"wss", @"chrome-error",
    @"chrome-search", @"chrome-native", @"isolated-app"
  ]];
  return [web containsObject:scheme.lowercaseString];
}

}  // namespace

bool Client::OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefRequest> request,
                            bool user_gesture,
                            bool is_redirect) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return false;
  }
  const bool main = frame->IsMain();
  if (main && b.isVisible) {
    DewPumpNoteActivity();  // visible main-frame navigation starts: keep the busy bound for 2 s (DewPumpBound.h)
  }
  if (!main && !is_redirect && b.skipsSimpleSubframePolicy && !b.speculativePreload) {
    const std::string raw = request->GetURL().ToString();
    if ((raw.size() > 7 && strncasecmp(raw.c_str(), "http://", 7) == 0) ||
        (raw.size() > 8 && strncasecmp(raw.c_str(), "https://", 8) == 0)) {
      // Fast path: non-redirect http(s) subframes always allow without allocating NSURL/NSString/method.
      return false;
    }
  }
  NSURL* url = ToURL(request->GetURL());
  if (!url) {
    return false;
  }
  const bool post = request->GetMethod().ToString() == "POST";
  // A Chromium page or DevTools' front end reached some other way than Dew's own load (an extension's tabs.update, a
  // tab Chrome made): what opens a stand-in opens that instead, and a tab Chrome made on a New Tab page opens
  // about:blank (`DewBlockedPages.h`). Dew's own DevTools never comes here (its client resolves no page), and nothing but
  // Dew reaches chrome-untrusted://.
  NSString* lowerScheme = url.scheme.lowercaseString;
  if (main && ([lowerScheme isEqualToString:@"chrome"] || [lowerScheme isEqualToString:@"devtools"])) {
    const bool standIn = BlockedPageStandIn(url) != nil;
    const bool newTab = !standIn && [b isChromeMadeFirstPage] && IsEngineNewTabPage(url);
    if (standIn || newTab) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (b.isClosed) {
          return;
        }
        if (newTab) {
          [b openBlankForChromeNewTabPage];
        } else {
          [b loadURL:url];
        }
      });
      return true;
    }
  }
  if (main && is_redirect) {
    // The pending navigation goes on at its new address, also when it's canceled here (its abort names that address).
    [b onMainFrameNavigationStarted:url redirect:YES post:post];
  }
  CefRefPtr<CefPostData> body = request->GetPostData();
  DewNavigationPolicy policy = [b decidePolicyForURL:url
                                        isMainFrame:main
                                        userGesture:user_gesture
                                         isRedirect:is_redirect
                                         transition:TransitionName(request->GetTransitionType())
                                             method:ToNS(request->GetMethod())
                                            hasBody:body && body->GetElementCount() > 0
                                        backForward:(request->GetTransitionType() & TT_FORWARD_BACK_FLAG) != 0];
  if (policy != DewNavigationPolicyAllow) {
    return true;
  }
  NSString* scheme = url.scheme;
  if (scheme.length && !IsWebScheme(scheme)) {
    // External application scheme (zoommtg:, slack:, mailto:, ...): never let Chrome show its own
    // "Open <App>?" dialog; the app prompts ("Opening <App>" + Always allow).
    NSURL* handlerApp = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:url];
    if (!handlerApp) {
      return false;  // Chromium shows ERR_UNKNOWN_URL_SCHEME.
    }
    NSURL* origin = ToURL(frame->GetURL());
    DewPromptRequest* req = [DewPromptRequest externalProtocolWithURL:url
                                                             origin:origin
                                                        userGesture:user_gesture
                                                            handler:^(BOOL open, BOOL remember) {
                                                              if (open) {
                                                                [NSWorkspace.sharedWorkspace openURL:url];
                                                              }
                                                            }];
    dispatch_async(dispatch_get_main_queue(), ^{
      [b onPrompt:req];
    });
    return true;
  }
  if (main && !is_redirect) {
    [b onMainFrameNavigationStarted:url redirect:NO post:post];
  }
  if (main && b.isVisible) {
    DewPumpNoteFastLoadBurst();
    DewPumpNotePendingNavigation();
  }
  return false;
}

bool Client::GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                                const CefString& origin_url,
                                bool isProxy,
                                const CefString& host,
                                int port,
                                const CefString& realm,
                                const CefString& scheme,
                                CefRefPtr<CefAuthCallback> callback) {
  // IO thread: hop to the main thread for the app prompt.
  int browser_id = browser ? browser->GetIdentifier() : 0;
  std::string origin = origin_url.ToString();
  std::string realm_s = realm.ToString();
  __weak DewBrowser* bound = browser_;
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* b = bound;
    if (!b || (b.cefIdentifier && b.cefIdentifier != browser_id)) {
      b = [[DewEngineCore current] browserForCefIdentifier:browser_id];
    }
    DewPromptRequest* req = [DewPromptRequest httpAuthWithOrigin:[NSURL URLWithString:[NSString stringWithUTF8String:origin.c_str()]]
                                                         realm:[NSString stringWithUTF8String:realm_s.c_str()]
                                                       isProxy:isProxy
                                                      callback:callback];
    if (b) {
      [b onPrompt:req];
    } else {
      [req cancel];
    }
  });
  return true;
}

bool Client::OnCertificateError(CefRefPtr<CefBrowser> browser,
                                cef_errorcode_t cert_error,
                                const CefString& request_url,
                                CefRefPtr<CefSSLInfo> ssl_info,
                                CefRefPtr<CefCallback> callback) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return false;
  }
  NSString* desc = [NSString stringWithFormat:@"net error %d", (int)cert_error];
  switch (cert_error) {
    case ERR_CERT_COMMON_NAME_INVALID: desc = @"ERR_CERT_COMMON_NAME_INVALID"; break;
    case ERR_CERT_DATE_INVALID: desc = @"ERR_CERT_DATE_INVALID"; break;
    case ERR_CERT_AUTHORITY_INVALID: desc = @"ERR_CERT_AUTHORITY_INVALID"; break;
    case ERR_CERT_REVOKED: desc = @"ERR_CERT_REVOKED"; break;
    case ERR_CERT_INVALID: desc = @"ERR_CERT_INVALID"; break;
    default: break;
  }
  // Pending patch 0024: a host that only allows secure connections (HSTS) gets no way past the error, as in Chrome.
  // Without the export, every error can be continued past, as before.
  static const auto isStrict = reinterpret_cast<bool (*)()>(
      dew::EngineExport(FrameworkImage(), "certificate_error_is_strict_v1"));
  const BOOL strict = isStrict && isStrict();
  // The certificate the warning shows: Continue anyway lets through only that one (`TabRuntime.answerCertificateQuestion`).
  NSData* der = nil;
  if (ssl_info) {
    if (CefRefPtr<CefX509Certificate> cert = ssl_info->GetX509Certificate()) {
      if (CefRefPtr<CefBinaryValue> bytes = cert->GetDEREncoded()) {
        NSMutableData* data = [NSMutableData dataWithLength:bytes->GetSize()];
        bytes->GetData(data.mutableBytes, data.length, 0);
        der = data;
      }
    }
  }
  DewPromptRequest* req = [DewPromptRequest certificateErrorWithURL:ToURL(request_url)
                                                             code:cert_error
                                                      description:desc
                                                           strict:strict
                                                serverCertificate:der
                                                         callback:callback];
  [b onPrompt:req];
  return true;
}

bool Client::OnSelectClientCertificate(CefRefPtr<CefBrowser> browser,
                                       bool isProxy,
                                       const CefString& host,
                                       int port,
                                       const X509CertificateList& certificates,
                                       CefRefPtr<CefSelectClientCertificateCallback> callback) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return false;
  }
  DewPromptRequest* req = [DewPromptRequest clientCertificateForHost:ToNS(host) isProxy:isProxy certificates:certificates callback:callback];
  [b onPrompt:req];
  return true;
}

bool Client::OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefFrame> frame,
                              const CefString& target_url,
                              WindowOpenDisposition target_disposition,
                              bool user_gesture) {
  DewBrowser* b = Resolve(browser);
  Log("OnOpenURLFromTab url=%s disp=%d", LogAddress(IsOffTheRecord(b, browser), target_url).c_str(), target_disposition);
  if (target_disposition == CEF_WOD_CURRENT_TAB || target_disposition == CEF_WOD_SAVE_TO_DISK) {
    return false;
  }
  // FedCM's IdP pop-up (patch 0055): Chromium makes it, so FedCM keeps its WebContents and
  // IdentityProvider.close() in it closes it; it comes back as an unparented browser that Dew shows as a pop-up card
  // over the page (adoptUnparentedBrowser:). 0055 says so only inside FedCmModalDialogView::ShowPopupWindow's
  // OpenURLFromTab, which calls this on the UI thread: any other URL opened here (a Chrome feature's own window, a
  // ⌘-click, FedCM's privacy and terms links) stays Dew's.
  if (FedCmPopupOpening()) {
    Log("OnOpenURLFromTab: FedCM's sign-in pop-up, Chromium opens it");
    // Shown over the page that asked (the app's card), not over whichever page has the focus.
    [[DewEngineCore current] noteFedCmPopupURL:ToURL(target_url) opener:b];
    return false;
  }
  if (!b) {
    return true;
  }
  // Never let Chrome open its own tabs/windows: the app decides (and we create the browser).
  [b onOpenURLFromTab:ToURL(target_url) disposition:DispositionFromCef(target_disposition) userGesture:user_gesture];
  return true;
}

void Client::OnRenderViewReady(CefRefPtr<CefBrowser> browser) {
  LaunchMark("engine.firstRenderViewReady");
  if (DewBrowser* b = Resolve(browser)) {
    [b onProcessMessage:"dew.renderviewready" args:nullptr frame:nullptr];
  }
}

void Client::OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                       TerminationStatus status,
                                       int error_code,
                                       const CefString& error_string) {
  Log("OnRenderProcessTerminated id=%d status=%d", browser->GetIdentifier(), status);
  if (DewBrowser* b = Resolve(browser)) {
    [b onRenderProcessTerminated:status];
  }
}

// Chromium's hang monitor: a page's renderer hasn't taken an input for 15 s. Always handled here (true), so Chrome's own
// "Page unresponsive" dialog never opens (it would go to the browser's hidden ghost window). A page of ours asks the
// person (`DewBrowser`); any other browser (an extension popup, DevTools) just keeps waiting. Chromium drops the report
// while a DevTools session is attached to the page, which every page of ours has: DewBrowser's own watch reports those.
bool Client::OnRenderProcessUnresponsive(CefRefPtr<CefBrowser> browser,
                                         CefRefPtr<CefUnresponsiveProcessCallback> callback) {
  Log("OnRenderProcessUnresponsive id=%d", browser->GetIdentifier());
  if (DewBrowser* b = Resolve(browser)) {
    [b onRenderProcessUnresponsive:callback];
  }
  return true;
}

void Client::OnRenderProcessResponsive(CefRefPtr<CefBrowser> browser) {
  Log("OnRenderProcessResponsive id=%d", browser->GetIdentifier());
  if (DewBrowser* b = Resolve(browser)) {
    [b onRenderProcessResponsive];
  }
}

// MARK: Permissions

bool Client::OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
                                            CefRefPtr<CefFrame> frame,
                                            const CefString& requesting_origin,
                                            uint32_t requested_permissions,
                                            CefRefPtr<CefMediaAccessCallback> callback) {
  DewBrowser* b = Resolve(browser);
  Log("OnRequestMediaAccessPermission origin=%s perms=0x%x", LogAddress(IsOffTheRecord(b, browser), requesting_origin).c_str(),
      requested_permissions);
  if (!b) {
    callback->Cancel();
    return true;
  }
  DewMediaKinds kinds = 0;
  if (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) kinds |= DewMediaMicrophone;
  if (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) kinds |= DewMediaCamera;
  if (requested_permissions & CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE) kinds |= DewMediaScreenVideo;
  if (requested_permissions & CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE) kinds |= DewMediaScreenAudio;
  // Camera / microphone follow the site's permission in Chrome (an earlier "Allow", Website settings): a blocked kind
  // refuses the request, allowed kinds aren't asked again, all allowed → no prompt (the site's camera /
  // microphone setting). Chrome keys it by the top-level page, also for a frame's request. A
  // top-level document without a web URL (about:blank inheriting its opener's origin) has no site here: asked every
  // time, nothing recorded (CEF may stand the main frame in for an unknown asking frame, so its origin can't be trusted
  // as the key).
  CefRefPtr<CefFrame> main = browser->GetMainFrame();
  const std::string site = MediaSiteURL(ToURL(main ? main->GetURL() : CefString()));
  CefRefPtr<CefRequestContext> context = browser->GetHost()->GetRequestContext();
  DewEngineCore* engine = [DewEngineCore current];
  if (kinds & (DewMediaCamera | DewMediaMicrophone)) {
    // Known before it is answered: a Website settings change meanwhile reaches it (and outdates a late answer).
    [engine noteMediaOrigin:site profile:b.profileKind profileID:b.profileIdentifier];
  }
  // Blocked (the site's setting, the default, a private page's inheritance): refused without a prompt unless the app's
  // settings for the site say otherwise (`mediaBlocked`).
  BOOL blocked = [engine mediaKinds:kinds setTo:DewContentSettingValueBlock siteURL:site context:context] != 0;
  DewMediaKinds askKinds = kinds & ~[engine mediaKinds:kinds setTo:DewContentSettingValueAllow siteURL:site context:context];
  __weak DewBrowser* weak = b;
  // The prompt names the site that owns the permission (as Chrome does), not a frame asking inside it.
  NSURL* shown = site.empty() ? ToURL(requesting_origin) : [NSURL URLWithString:ToNS(site)];
  DewPromptRequest* req = [DewPromptRequest mediaCaptureWithOrigin:shown
                                                           kinds:kinds
                                                        askKinds:askKinds
                                                       requested:requested_permissions
                                                         siteURL:site
                                                         blocked:blocked
                                                         browser:b
                                                        callback:callback
                                                         granted:^(DewMediaKinds granted) {
                                                           [weak noteMediaGranted:granted];
                                                         }];
  // Patch 0053: a getDisplayMedia request the app answers with the source the person picks (only while asked here).
  if (kinds & DewMediaScreenVideo) {
    if (uint64_t display = dew::DisplayCaptureCurrentRequest()) {
      [req setDisplayCaptureRequest:display hints:dew::DisplayCaptureHints(display)];
    }
  }
  [b onPrompt:req];
  return true;
}

bool Client::OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser,
                                    uint64_t prompt_id,
                                    const CefString& requesting_origin,
                                    uint32_t requested_permissions,
                                    CefRefPtr<CefPermissionPromptCallback> callback) {
  DewBrowser* b = Resolve(browser);
  Log("OnShowPermissionPrompt origin=%s perms=0x%x", LogAddress(IsOffTheRecord(b, browser), requesting_origin).c_str(),
      requested_permissions);
  if (!b) {
    callback->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
  }
  DewPermissionRequest* req = [[DewPermissionRequest alloc] initPromptWithOrigin:ToURL(requesting_origin)
                                                                         kinds:KindsFromPromptTypes(requested_permissions)
                                                                      promptId:prompt_id
                                                                       context:browser->GetHost()->GetRequestContext()
                                                                      callback:callback];
  [b onPermissionRequest:req];
  return true;
}

void Client::OnDismissPermissionPrompt(CefRefPtr<CefBrowser> browser,
                                       uint64_t prompt_id,
                                       cef_permission_request_result_t result) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onDismissPermissionPrompt:prompt_id];
  }
}

// MARK: Downloads

bool Client::CanDownload(CefRefPtr<CefBrowser> browser, const CefString& url, const CefString& request_method) {
  return true;
}

bool Client::OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefDownloadItem> download_item,
                              const CefString& suggested_name,
                              CefRefPtr<CefBeforeDownloadCallback> callback) {
  return [[DewEngineCore current] handleDownloadBefore:browser item:download_item suggested:suggested_name callback:callback];
}

void Client::OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                               CefRefPtr<CefDownloadItem> download_item,
                               CefRefPtr<CefDownloadItemCallback> callback) {
  [[DewEngineCore current] handleDownloadUpdated:browser item:download_item callback:callback];
}

// MARK: JS dialogs

bool Client::OnJSDialog(CefRefPtr<CefBrowser> browser,
                        const CefString& origin_url,
                        JSDialogType dialog_type,
                        const CefString& message_text,
                        const CefString& default_prompt_text,
                        CefRefPtr<CefJSDialogCallback> callback,
                        bool& suppress_message) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    suppress_message = true;
    return false;
  }
  DewJSDialogKind kind = dialog_type == JSDIALOGTYPE_CONFIRM  ? DewJSDialogKindConfirm
                        : dialog_type == JSDIALOGTYPE_PROMPT ? DewJSDialogKindPrompt
                                                             : DewJSDialogKindAlert;
  DewJSDialogRequest* req = [[DewJSDialogRequest alloc] initWithKind:kind
                                                            origin:ToURL(origin_url)
                                                           message:ToNS(message_text)
                                                     defaultPrompt:ToNS(default_prompt_text)
                                                          isReload:NO
                                                          callback:callback];
  return [b onJSDialog:req];
}

bool Client::OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                                  const CefString& message_text,
                                  bool is_reload,
                                  CefRefPtr<CefJSDialogCallback> callback) {
  DewBrowser* b = Resolve(browser);
  // A page the app is closing, forced or not (a Peek's, a pop-up's): Chrome's tab close runs its beforeunload too, but
  // the app asked first or doesn't ask.
  if (b && b.closeRequestedByApp) {
    callback->Continue(true, CefString());
    return true;
  }
  if (b) {
    DewJSDialogRequest* req = [[DewJSDialogRequest alloc] initWithKind:DewJSDialogKindBeforeUnload
                                                              origin:b.url
                                                             message:ToNS(message_text)
                                                       defaultPrompt:@""
                                                            isReload:is_reload
                                                            callback:callback];
    if ([b onJSDialog:req]) {
      return true;
    }
    [req cancelFromEngine];
  }
  // No beforeunload prompts: proceed with the navigation/close.
  callback->Continue(true, CefString());
  return true;
}

// CEF's JavaScriptDialogManager says a pending dialog is over (the page committed in another process, the page is going
// away; also right after every answered dialog): it forgets it, and the client dismisses it (Chrome's own dialogs close
// and answer "cancel" then, TabModalDialogManager::CancelDialogs).
void Client::OnResetDialogState(CefRefPtr<CefBrowser> browser) {
  if (DewBrowser* b = Resolve(browser)) {
    [b cancelPendingJSDialog];
  }
}

// MARK: Keyboard

bool Client::OnPreKeyEvent(CefRefPtr<CefBrowser> browser,
                           const CefKeyEvent& event,
                           CefEventHandle os_event,
                           bool* is_keyboard_shortcut) {
  DewBrowser* b = Resolve(browser);
  NSEvent* ns = (__bridge NSEvent*)os_event;
  if (!b || !ns) {
    return false;
  }
  if (event.type == KEYEVENT_KEYUP) {
    if (swallowed_keys_.erase(event.native_key_code)) {
      return true;
    }
    [b notePersonInput];  // the key's handlers have it by now (asked after it, DewBrowser)
    return false;
  }
  if (event.type == KEYEVENT_CHAR) {
    return swallowed_keys_.count(event.native_key_code) > 0;
  }
  // A new press of a key whose taken press never came up here (its key-up went where the keyboard moved: the address
  // bar, another page): that press is over, and this one's key-up is the page's.
  swallowed_keys_.erase(event.native_key_code);
  if ([b onKeyEvent:ns pre:YES]) {
    swallowed_keys_.insert(event.native_key_code);
    return true;
  }
  if (event.type == KEYEVENT_RAWKEYDOWN) {
    [b notePersonInput];  // the key goes to the page: a page that doesn't take it in time is "not responding"
    if (b.isEditableFocused) {
      [b leaseExtensionsTyping:YES];  // before the page has it
    }
  }
  return false;
}

bool Client::OnKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent& event, CefEventHandle os_event) {
  DewBrowser* b = Resolve(browser);
  NSEvent* ns = (__bridge NSEvent*)os_event;
  if (!b || !ns || event.type != KEYEVENT_RAWKEYDOWN) {
    return false;
  }
  return [b onKeyEvent:ns pre:NO];
}

// MARK: Focus

void Client::OnTakeFocus(CefRefPtr<CefBrowser> browser, bool next) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onTakeFocus:next];
  }
}

bool Client::OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) {
  if (DewBrowser* b = Resolve(browser)) {
    return [b onSetFocusFromSource:source];
  }
  return false;
}

void Client::OnGotFocus(CefRefPtr<CefBrowser> browser) {
  if (DewBrowser* b = Resolve(browser)) {
    [b onGotFocus];
  }
}

// MARK: Context menu

void Client::OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                                 CefRefPtr<CefFrame> frame,
                                 CefRefPtr<CefContextMenuParams> params,
                                 CefRefPtr<CefMenuModel> model) {
  // DevTools in a window of its own: Chrome's menu for it, without the items Dew has no place for (Search for…, Go to…
  // on a selection would open Chrome's own tabs and windows). No page of Dew's adds to it.
  if (kind_ == Kind::kDevTools) {
    RemoveUnsupportedItems(model);
    return;
  }
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return;
  }
  NSArray<DewContextMenuAction*>* actions = [b contextActionsFor:ContextFromParams(params)];
  // A command id is its item's index in `actions` (OnContextMenuCommand asks again and maps it back).
  std::vector<NSUInteger> top;
  int selectionAt = SelectionItemsIndex(model);
  for (NSUInteger i = 0; i < actions.count && i < 100; ++i) {
    if (actions[i].withSelection && actions[i].identifier.length && selectionAt >= 0) {
      model->InsertItemAt(selectionAt++, kUserMenuBase + (int)i, MenuModelLabel(actions[i].title));
    } else {
      top.push_back(i);
    }
  }
  RemoveUnsupportedItems(model);
  if (!top.empty()) {
    if (model->GetCount()) {
      model->InsertSeparatorAt(0);
    }
    for (size_t at = 0; at < top.size(); ++at) {
      DewContextMenuAction* action = actions[top[at]];
      if (action.identifier.length == 0) {
        model->InsertSeparatorAt(at);
      } else {
        model->InsertItemAt(at, kUserMenuBase + (int)top[at], MenuModelLabel(action.title));
      }
    }
  }
  last_menu_params_ = params;
}

}  // namespace dew

// Native NSMenu for Chromium's context menu model (Chrome's own menu would be owned by the ghost window).
#import "DewContextMenuPresent.h"

@implementation DewBrowser (ShownContextMenu)
+ (NSMenu*)testShownContextMenu {
  return DewShownContextMenu;
}
@end

namespace dew {
namespace {

NSString* MenuLabel(const CefString& raw) {
  NSMutableString* out = [NSMutableString string];
  NSString* s = ToNS(raw);
  for (NSUInteger i = 0; i < s.length; ++i) {
    unichar c = [s characterAtIndex:i];
    if (c == '&') {
      if (i + 1 < s.length && [s characterAtIndex:i + 1] == '&') {
        [out appendString:@"&"];
        ++i;
      }
      continue;
    }
    [out appendFormat:@"%C", c];
  }
  return out;
}

NSMenu* BuildMenu(CefRefPtr<CefMenuModel> model, DewContextMenuTarget* target, NSMutableArray<NSString*>* titles) {
  NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
  menu.autoenablesItems = NO;
  for (size_t i = 0; i < model->GetCount(); ++i) {
    cef_menu_item_type_t type = model->GetTypeAt(i);
    if (type == MENUITEMTYPE_SEPARATOR) {
      [menu addItem:NSMenuItem.separatorItem];
      continue;
    }
    NSString* label = MenuLabel(model->GetLabelAt(i));
    [titles addObject:label];
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:label action:@selector(pick:) keyEquivalent:@""];
    item.target = target;
    item.tag = model->GetCommandIdAt(i);
    item.enabled = model->IsEnabledAt(i);
    if (type == MENUITEMTYPE_CHECK || type == MENUITEMTYPE_RADIO) {
      item.state = model->IsCheckedAt(i) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (type == MENUITEMTYPE_SUBMENU) {
      item.action = nil;
      item.submenu = BuildMenu(model->GetSubMenuAt(i), target, titles);
    }
    [menu addItem:item];
  }
  return menu;
}

}  // namespace

bool Client::RunContextMenu(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            CefRefPtr<CefMenuModel> model,
                            CefRefPtr<CefRunContextMenuCallback> callback) {
  // DevTools in a window of its own: its own menu (Copy, Edit as HTML, Store as global variable…), shown by Chrome in
  // that window as in Chrome. No page of Dew's is there to take it.
  if (kind_ == Kind::kDevTools) {
    return false;
  }
  DewBrowser* b = Resolve(browser);
  if (!b || model->GetCount() == 0) {
    callback->Cancel();
    return true;
  }
  DewContextMenuTarget* target = [[DewContextMenuTarget alloc] initWithPick:^(int command) {
    callback->Continue(command, EVENTFLAG_NONE);
  } cancel:^{
    callback->Cancel();
  }];
  NSMutableArray<NSString*>* titles = [NSMutableArray array];
  NSMenu* menu = BuildMenu(model, target, titles);
  NSView* host = b.hostView;
  NSPoint p = NSMakePoint(params->GetXCoord(), host.isFlipped ? params->GetYCoord() : host.bounds.size.height - params->GetYCoord());
  [b recordContextMenuTitles:titles];
  NSInteger autoTag = [b takeContextMenuAutoSelectForTitles:titles menu:menu];
  // Never run the menu's modal tracking loop inside a Chromium callback.
  dispatch_async(dispatch_get_main_queue(), ^{
    if (autoTag != NSNotFound) {
      NSMenuItem* item = nil;
      for (NSMenuItem* it in menu.itemArray) {
        if (it.tag == autoTag) {
          item = it;
        }
      }
      if (item) {
        [target pick:item];
      } else {
        [target finish];
      }
      return;
    }
    // The page may have left its window since the right-click (or never been in one: a background page sent a
    // right-click over DevTools): then the menu is dismissed, never shown.
    DewShowContextMenu(menu, p, host, target);
  });
  return true;
}

bool Client::OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                                  CefRefPtr<CefFrame> frame,
                                  CefRefPtr<CefContextMenuParams> params,
                                  int command_id,
                                  EventFlags event_flags) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    return false;
  }
  if (command_id >= kUserMenuBase && command_id < kUserMenuBase + 100) {
    DewContextMenuContext* ctx = ContextFromParams(params);
    NSArray<DewContextMenuAction*>* actions = [b contextActionsFor:ctx];
    NSUInteger index = (NSUInteger)(command_id - kUserMenuBase);
    if (index < actions.count) {
      [b contextActionSelected:actions[index].identifier context:ctx];
    }
    return true;
  }
  switch (command_id) {
    case IDC_VIEW_SOURCE:
      [b viewSource];
      return true;
    case IDC_PRINT:
      [b printPage];
      return true;
    default:
      return false;
  }
}

// MARK: Find

void Client::OnFindResult(CefRefPtr<CefBrowser> browser,
                          int identifier,
                          int count,
                          const CefRect& selectionRect,
                          int activeMatchOrdinal,
                          bool finalUpdate) {
  if (getenv("DEW_ENGINE_VERBOSE") || getenv("DEW_ENGINE_FIND_LOG")) {
    Log("OnFindResult id=%d count=%d ordinal=%d final=%d", identifier, count, activeMatchOrdinal, finalUpdate);
  }
  if (DewBrowser* b = Resolve(browser)) {
    [b onFindResult:count ordinal:activeMatchOrdinal final:finalUpdate];
  }
}

// MARK: Chrome commands

bool Client::OnChromeCommand(CefRefPtr<CefBrowser> browser, int command_id, cef_window_open_disposition_t disposition) {
  if ([DewEngineCore current].allowChromeCommands) {
    return false;
  }
  if (kind_ == Kind::kDevTools) {
    return false;
  }
  DewBrowser* b = Resolve(browser);
  Log("OnChromeCommand %d (blocked=%d)", command_id, b ? ![b onChromeCommand:command_id] : 1);
  if (!b) {
    return true;
  }
  // Returns true (block) unless the browser explicitly allows the command.
  return ![b onChromeCommand:command_id];
}

bool Client::IsChromeToolbarButtonVisible(cef_chrome_toolbar_button_type_t button_type) {
  // Keep the (hidden) toolbar minimal: only the extensions container matters (action popup anchors).
  return false;
}

// MARK: File dialogs

bool Client::OnFileDialog(CefRefPtr<CefBrowser> browser,
                          FileDialogMode mode,
                          const CefString& title,
                          const CefString& default_file_path,
                          const std::vector<CefString>& accept_filters,
                          const std::vector<CefString>& accept_extensions,
                          const std::vector<CefString>& accept_descriptions,
                          CefRefPtr<CefFileDialogCallback> callback) {
  DewBrowser* b = Resolve(browser);
  if (!b) {
    callback->Cancel();
    return true;
  }
  DewFileChooserMode m = mode == FILE_DIALOG_OPEN_MULTIPLE ? DewFileChooserModeOpenMultiple
                        : mode == FILE_DIALOG_OPEN_FOLDER ? DewFileChooserModeOpenFolder
                        : mode == FILE_DIALOG_SAVE        ? DewFileChooserModeSave
                                                          : DewFileChooserModeOpen;
  NSMutableArray* types = [NSMutableArray array];
  for (const auto& f : accept_filters) {
    [types addObject:ToNS(f)];
  }
  DewPromptRequest* req = [DewPromptRequest fileChooserWithMode:m
                                                         title:ToNS(title)
                                                   defaultPath:ToNS(default_file_path)
                                                   acceptTypes:types
                                                      callback:callback];
  // Never run a nested modal loop inside a CEF callback: the app presents asynchronously.
  dispatch_async(dispatch_get_main_queue(), ^{
    [b onPrompt:req];
  });
  return true;
}

// MARK: Frames

// Renderers that did not get the scripts via extra_info (browsers created by Chrome, renderers spawned after a
// setUserScripts update) receive the current list when the frame connects; the helper keeps the newest version.
// A new frame object: "Run this page without Dew"'s site goes first, queued by CEF until the frame attaches, so it's
// in the renderer before any document of the frame commits there (developer mode; nothing while it was never on).
void Client::OnFrameCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
  if (DewBrowser* b = Resolve(browser)) {
    [b sendRunsWithoutDewToFrame:frame];
  }
}

void Client::OnFrameAttached(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, bool reattached) {
  DewEngineCore* engine = [DewEngineCore current];
  DewBrowser* b = Resolve(browser);
  // And again at attach (a frame re-attached from the back-forward cache gets the site of now).
  if (b && frame) {
    [b sendRunsWithoutDewToFrame:frame];
  }
  if (engine && frame) {
    const int scriptsVersion = engine.scriptsVersion;
    if (!b || [b needsScriptsSyncForFrame:frame version:scriptsVersion]) {
      [engine sendUserScriptsToFrame:frame];
    }
    // The High refresh rate of now (patch 0027): only needed after a live rate change (otherwise every renderer
    // already received the launch rate via kMainFrameFullRateSwitch in OnWebKitInitialized).
    [engine sendMainFrameRateIfChangedToFrame:frame];
    // And WebKit routing's protected playback watch of now (its EME hooks), over the page's creation-time extra_info.
    // Always refresh frames restored from the back-forward cache (CEF excludes cached frames from broadcasts).
    if (!b || reattached || [b needsDrmWatchSyncForVersion:engine.drmWatchVersion]) {
      [engine sendProtectedPlaybackWatchToFrame:frame];
    }
  }
  // And whether Dew shows the page: a renderer that came after the browser's creation (another site, a frame of its
  // own) has only this once visibility has changed since creation, and BFCached frames need a fresh frame-local push.
  if (b && frame && (reattached || [b needsShownSync])) {
    [b sendShownStateToFrame:frame];
  }
  if (b && frame && [b needsSpeculativePreloadSync]) {
    [b sendSpeculativePreloadStateToFrame:frame];
  }
}

void Client::OnFrameDetached(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
  DewBrowser* b = Resolve(browser);
  if (b && frame) {
    [b onProcessMessage:"dew.framedetached" args:nullptr frame:frame];
  }
}

// MARK: - BrowserViewDelegate

BrowserViewDelegate::BrowserViewDelegate(DewBrowser* browser, bool devtools) : browser_(browser), devtools_(devtools) {}

void BrowserViewDelegate::OnBrowserCreated(CefRefPtr<CefBrowserView> browser_view, CefRefPtr<CefBrowser> browser) {}

CefRefPtr<CefBrowserViewDelegate> BrowserViewDelegate::GetDelegateForPopupBrowserView(
    CefRefPtr<CefBrowserView> browser_view,
    const CefBrowserSettings& settings,
    CefRefPtr<CefClient> client,
    bool is_devtools) {
  if (is_devtools || !client) {
    return new BrowserViewDelegate(nil, true);
  }
  Client* c = static_cast<Client*>(client.get());
  if (c->kind() == Client::Kind::kBound && c->bound()) {
    return c->bound().browserViewDelegate;
  }
  return new BrowserViewDelegate(nil, true);
}

// The browser view's own background, reset to the theme's: set again (`GhostWindowDelegate::OnThemeChanged`).
void BrowserViewDelegate::OnThemeChanged(CefRefPtr<CefView> view) {
  if (DewBrowser* b = browser_) {
    [b themeResetHostBackground];
  }
}

bool BrowserViewDelegate::OnPopupBrowserViewCreated(CefRefPtr<CefBrowserView> browser_view,
                                                    CefRefPtr<CefBrowserView> popup_browser_view,
                                                    bool is_devtools) {
  if (is_devtools) {
    return false;  // default (visible) window
  }
  CefRefPtr<CefBrowser> popup = popup_browser_view->GetBrowser();
  CefRefPtr<CefClient> popup_client = popup ? popup->GetHost()->GetClient() : nullptr;
  Client* c = static_cast<Client*>(popup_client.get());
  if (c && c->kind() == Client::Kind::kBound && c->bound()) {
    DewBrowser* child = c->bound();
    [child adoptPopupBrowserView:popup_browser_view];
    return true;
  }
  Log("OnPopupBrowserViewCreated: unknown popup client; using default window");
  return false;
}

cef_chrome_toolbar_type_t BrowserViewDelegate::GetChromeToolbarType(CefRefPtr<CefBrowserView> browser_view) {
  if (devtools_) {
    return CEF_CTT_NONE;
  }
  DewEngineCore* engine = [DewEngineCore current];
  return engine.settings.chromeToolbar ? CEF_CTT_LOCATION : CEF_CTT_NONE;
}

cef_runtime_style_t BrowserViewDelegate::GetBrowserRuntimeStyle() {
  DewBrowser* b = browser_;
  if (b && b.isInternal && DewInternalBrowsersUseAlloy) {
    return CEF_RUNTIME_STYLE_ALLOY;
  }
  return CEF_RUNTIME_STYLE_CHROME;
}

// MARK: - GhostWindowDelegate

GhostWindowDelegate::GhostWindowDelegate(DewBrowser* browser, CefRefPtr<CefBrowserView> browser_view, CefRect initial_bounds)
    : browser_(browser), browser_view_(browser_view), initial_bounds_(initial_bounds) {}

static std::vector<CefRefPtr<CefWindow>>& LiveGhostWindows() {
  static std::vector<CefRefPtr<CefWindow>> windows;
  return windows;
}

size_t LiveGhostWindowCount() {
  return LiveGhostWindows().size();
}

void CloseAllGhostWindows() {
  std::vector<CefRefPtr<CefWindow>> all = LiveGhostWindows();
  for (auto& w : all) {
    if (!w->IsClosed()) {
      w->Close();
    }
  }
}

// CEF resets every view's background to the theme's when it themes the window: as a page's window is made (its browser
// view added) and at each theme change (the Mac's Light / Dark, a Chrome theme). The ghost window's and its browser
// view's are set again to the page's (`themeResetHostBackground`). They show behind a page that paints no background of
// its own (a window.open pop-up's, or a tab's with no color scheme): left at Dark mode's dark gray, such a page showed
// dark gray behind its light-mode text.
void GhostWindowDelegate::OnThemeChanged(CefRefPtr<CefView> view) {
  if (DewBrowser* b = browser_) {
    [b themeResetHostBackground];
  }
}

void GhostWindowDelegate::OnWindowCreated(CefRefPtr<CefWindow> window) {
  LiveGhostWindows().push_back(window);
  if (browser_view_) {
    window->AddChildView(browser_view_);
  }
  if (DewBrowser* b = browser_) {
    [b ghostWindowCreated:window];
  }
}

void GhostWindowDelegate::OnWindowDestroyed(CefRefPtr<CefWindow> window) {
  auto& live = LiveGhostWindows();
  for (auto it = live.begin(); it != live.end(); ++it) {
    if ((*it)->IsSame(window)) {
      live.erase(it);
      break;
    }
  }
  if (DewBrowser* b = browser_) {
    [b ghostWindowDestroyed];
  }
  browser_view_ = nullptr;
}

}  // namespace dew
