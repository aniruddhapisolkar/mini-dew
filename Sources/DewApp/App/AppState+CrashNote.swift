import AppKit
import DewCore

extension AppState {
  /// The note after a crash was acted on (`CrashNoteCard`): Show report opens Finder with the report selected (pick
  /// 14; its folder when the report is gone), ✕ just closes it. Either way it's gone for good (`CrashNote.actedOn`).
  func actOnCrashNote(_ note: CrashNote, showReport: Bool) {
    CrashNote.actedOn(note, in: machineDefaults)
    crashNote = CrashNote.pending(in: machineDefaults)
    guard showReport, let location = note.reportLocation() else { return }
    CrashNoteFinder.show(location.url, location.isReport)
  }

  /// Report it: the send sheet, its crash report ticked. The note stays until the report is sent (`crashNoteReported`).
  func reportCrashNote(_ note: CrashNote) {
    commandSystem?.env.modals.present(.report(ReportRequest(kind: .problem, crashReportPath: note.reportPath, fromCrashNote: true)))
  }

  /// The crash note's report was sent: the note goes, as after Show report.
  func crashNoteReported() {
    guard let note = crashNote else { return }
    CrashNote.actedOn(note, in: machineDefaults)
    crashNote = CrashNote.pending(in: machineDefaults)
  }
}

@MainActor
enum CrashNoteFinder {
  /// Shows the report in Finder, selected (or opens the folder it was in). E2E records what it was asked instead.
  static var show: (_ url: URL, _ isReport: Bool) -> Void = { url, isReport in
    if isReport {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
      NSWorkspace.shared.open(url)
    }
  }
}
