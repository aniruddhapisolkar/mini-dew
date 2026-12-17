// CEF sub-process entry point (GPU, renderer, utility, plugin, alerts helpers).
// The renderer-side CefApp (JS bridges) lives in helper_app.{h,mm}.
#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"
#if defined(CEF_USE_SANDBOX)
#include "include/cef_sandbox_mac.h"
#endif
#include "helper_app.h"

int main(int argc, char* argv[]) {
#if defined(CEF_USE_SANDBOX)
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
#endif
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }
  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefApp> app = dew::CreateHelperApp();
  return CefExecuteProcess(main_args, app, nullptr);
}
