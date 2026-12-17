// Service and shared workers' user agent per site (pending Chromium patch 0076).
//
// "User agent" gives a site's pages another browser's user agent and client hints through the page's DevTools session;
// Chromium starts service and shared workers with the engine's own. The patch's export takes the same values per site,
// and a worker starts with its site's. Without the export nothing changes.

#import "DewInternal.h"

#include <dlfcn.h>

namespace {

using WorkerUserAgentsFn = int (*)(int offTheRecord, const char* json);

WorkerUserAgentsFn Export() {
  static const WorkerUserAgentsFn fn = [] {
    void* image = dew::FrameworkImage();
    return image ? reinterpret_cast<WorkerUserAgentsFn>(dlsym(image, "dew_worker_user_agents_v1")) : nullptr;
  }();
  return fn;
}

using SiteUserAgentNavigationsFn = int (*)(int on);

SiteUserAgentNavigationsFn NavigationsExport() {
  static const SiteUserAgentNavigationsFn fn = [] {
    void* image = dew::FrameworkImage();
    return image ? reinterpret_cast<SiteUserAgentNavigationsFn>(dlsym(image, "dew_site_user_agent_navigations_v1")) : nullptr;
  }();
  return fn;
}

}  // namespace

@implementation DewEngineCore (WorkerUserAgents)

+ (BOOL)siteUserAgentNavigationsSupported {
  return NavigationsExport() != nullptr;
}

+ (void)setSiteUserAgentNavigations:(BOOL)on {
  if (SiteUserAgentNavigationsFn fn = NavigationsExport()) {
    fn(on ? 1 : 0);
  }
}

+ (BOOL)workerUserAgentsSupported {
  return Export() != nullptr;
}

+ (BOOL)setWorkerUserAgentsJSON:(NSString*)json offTheRecord:(BOOL)offTheRecord {
  WorkerUserAgentsFn fn = Export();
  return fn && fn(offTheRecord ? 1 : 0, json.UTF8String) == 1;
}

@end
