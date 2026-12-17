#pragma once
#include "include/cef_app.h"

namespace dew {
// Returns the CefApp used in sub-processes. Its CefRenderProcessHandler installs
// Dew page bridges (window.dew) and extension-popup shims.
CefRefPtr<CefApp> CreateHelperApp();
}  // namespace dew
