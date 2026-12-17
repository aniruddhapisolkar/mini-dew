import Foundation
import GRDB

/// Dew Agent's own tables in the library database: a run's journal, and the records of runs cut by a quit or a crash
/// with the steps they had written (this Mac's,
/// never synced). Their schema stays here, with the migrations that made them, so every build's database has the same
/// shape and a chat's rows go with it (`deleteAgentThread`).
public enum AgentTables {
  public static let runJournal = "dewAgentRunJournal"
  public static let continuation = "dewAgentContinuation"
  /// Steps written before they ran, by thread, run and call.
  public static let stepIntent = "dewAgentStepIntent"
  /// Every table here that holds a chat's rows by `threadId`.
  public static let byThread = [runJournal, continuation, stepIntent]

  static func createRunJournal(_ db: Database) throws {
    try db.create(table: runJournal, options: [.ifNotExists]) { t in
      t.column("threadId", .text).notNull()
      t.column("runId", .text).notNull()
      t.column("seq", .integer).notNull()
      t.column("kind", .text).notNull()
      t.column("body", .text).notNull()
      t.primaryKey(["threadId", "runId", "seq"])
    }
  }

  static func createContinuations(_ db: Database) throws {
    try db.create(table: continuation, options: [.ifNotExists]) { t in
      t.column("threadId", .text).notNull()
      t.column("sourceRunId", .text).notNull()
      t.column("cutAt", .double).notNull()
      t.column("state", .text).notNull()
      t.column("successorRunId", .text)
      t.column("body", .text).notNull()
      t.primaryKey(["threadId", "sourceRunId"])
    }
    try db.create(table: stepIntent, options: [.ifNotExists]) { t in
      t.column("threadId", .text).notNull()
      t.column("runId", .text).notNull()
      t.column("callId", .text).notNull()
      t.column("body", .text).notNull()
      t.primaryKey(["threadId", "runId", "callId"])
    }
  }
}
