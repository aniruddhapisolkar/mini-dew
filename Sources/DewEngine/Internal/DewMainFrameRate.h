// High refresh rate in a renderer (Chromium patch 0027, dew_main_frame_full_rate_v1): which rate the renderer helper
// (helper_app.mm) gives its pages at start and after the browser's changes. CEF-free, for the helper and its tests.
#pragma once

namespace dew {

// The rate a renderer starts at: 1 full, 0 held to 60 Hz, -1 leave the engine's (the browser sent no rate: no live
// switch). `launch_switch_full` is the browser's kMainFrameFullRateSwitch value ("1") when `has_launch_switch`.
// A PDF renderer (Chromium's --pdf-renderer) always runs at full rate (2026-12-07): its PDF only moves on main frames
// (a position:fixed <embed> PDFium paints), so 60 Hz on a faster display halved its scrolling, while at rest it asks
// for no frames at all. The browser can't tell it apart at launch: Chromium adds --pdf-renderer after CEF's
// OnBeforeChildProcessLaunch, and CEF gives Dew no frame of it for the live changes.
inline int RendererLaunchMainFrameRate(bool has_launch_switch, bool launch_switch_full, bool pdf_renderer) {
  if (pdf_renderer) {
    return 1;
  }
  if (!has_launch_switch) {
    return -1;
  }
  return launch_switch_full ? 1 : 0;
}

// The rate after the browser's live change to `full` (kMsgMainFrameRate): a PDF renderer stays at full rate. Defensive:
// CEF sends no frame message to a PDF renderer today (see above), so this only matters if that ever changes.
inline bool RendererMainFrameFullRate(bool full, bool pdf_renderer) {
  return full || pdf_renderer;
}

}  // namespace dew
