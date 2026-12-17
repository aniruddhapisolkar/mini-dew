// Activity the message pump's bound follows (DewMessagePump.mm, DewPumpBound.h). For 2 s after, the pump keeps its 33 ms
// busy bound. Marked by:
// - input: -[DewEngineApplication sendEvent:], and the app's own sendEvent: before paths that return without calling super
//   (+[DewEngineApplication notePumpActivityForEvent:]);
// - a shell motion starting or ending (+[DewBrowser setGhostMovesHeld:forWindow:]);
// - a browser created (-[DewBrowser createWithURL:], Client::OnBeforePopup), a navigation started (load, back, forward,
//   reload; Client::OnBeforeBrowse for a main frame) and a load starting or stopping (Client::OnLoadingStateChange);
// - the app: a dew command (except read-only commands like `dew status`) and a link from another app
//   (DewPumpNoteActivity in DewEngineApplication.h).
// The function is declared publicly in DewEngineApplication.h too, for the app.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif
/// One clock read and a relaxed store; any thread.
void DewPumpNoteActivity(void);
/// Notes a short new-tab / page-load burst so full-slice CEF work continues quickly without waiting 33 ms.
void DewPumpNoteFastLoadBurst(void);
/// Marks a visible main-frame navigation about to start (before OnLoadingStateChange(true) arrives) so the
/// 6 ms busy fallback covers the pre-load handoff window; automatically expires or clears once loading ends.
void DewPumpNotePendingNavigation(void);
/// Tracks visible actively loading browsers (`+1` when loading starts/shows, `-1` when done/hidden/closed).
/// `fresh_load` refreshes the burst safety cap only when a new load starts, not when switching back to a slow tab.
void DewPumpNoteBrowserLoadingDelta(int delta, int fresh_load);
#ifdef __cplusplus
}
#endif
