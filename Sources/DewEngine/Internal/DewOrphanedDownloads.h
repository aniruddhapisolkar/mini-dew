// Which downloads the engine has to read from Chrome itself (DewEngineCore.mm, -watchOrphanedDownloads): CEF reports a
// download only through the page that started it, and not after that page closes. Header-only, so the engine's unit
// tests run it without the framework (Tests/DewEngineTests/OrphanedDownloadsTests.mm).
#pragma once

#include <set>
#include <vector>

namespace dew {

struct DownloadPage {
  int page = 0;                      // the CEF browser that started it (0: none the engine knew)
  bool awaiting_destination = false; // "Ask me first" still waiting for a folder: nothing started yet
  bool page_closed = false;          // its page closed (OnBeforeClose), even while its DewBrowser is still listed
};

// Orphaned: started, and its page is gone (closed, or never one of the engine's live pages).
inline bool DownloadIsOrphaned(const DownloadPage& d, const std::set<int>& live_pages) {
  return !d.awaiting_destination && (d.page_closed || live_pages.count(d.page) == 0);
}

// The poll runs only while one is: a download on a page that's still open is reported by CEF.
inline bool AnyDownloadOrphaned(const std::vector<DownloadPage>& downloads, const std::set<int>& live_pages) {
  for (const DownloadPage& d : downloads) {
    if (DownloadIsOrphaned(d, live_pages)) {
      return true;
    }
  }
  return false;
}

}  // namespace dew
