// The Dew Chromium patches' exports by name (docs/engine-cef-patches/README.md): dew_NAME. CEF-free, for the engine
// (DewRequests.mm's EngineExport), the renderer helper (helper_app.mm) and their tests.
#pragma once

#include <dlfcn.h>

#include <string>

namespace dew {

// A Dew patch's export in `image` by its name without the prefix ("page_discard" for dew_page_discard). Null with no
// image or no such export.
inline void* PatchExport(void* image, const char* name) {
  return image ? dlsym(image, (std::string("dew_") + name).c_str()) : nullptr;
}

}  // namespace dew
