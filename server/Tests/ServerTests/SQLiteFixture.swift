import Foundation
@testable import WovenLibrary

/// An SQLite file as another program writes it, for tests that read one.
struct SQLiteFixture {
  let url: URL

  init(_ url: URL) throws {
    self.url = url
    try execute("PRAGMA journal_mode = WAL")
  }

  func execute(_ sql: String) throws {
    try Connection(path: url.path, readOnly: false).execute(sql)
  }
}
