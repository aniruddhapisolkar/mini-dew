// Quit marks (DEW_QUIT_MARKS=1): the engine's side of the app's `QuitMarks` (DewCore), the same
// `dew quit: <mark> <ms since process start> ms` line on stderr. Any thread. Off: one cached getenv check, nothing printed.
// Implemented in DewQuitMarks.mm (outside Internal: no CEF).
#pragma once

namespace dew {
void QuitMark(const char* name);
}  // namespace dew
