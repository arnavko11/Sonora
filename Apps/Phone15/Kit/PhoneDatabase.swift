import Foundation
import SQLite3
import SonoraCore

// Keep the same JSON records as Store, using the system SQLite library on iOS 15.
// Only changed songs are encoded, including when a play count changes.
final class PhoneDatabase {
  private let db: OpaquePointer
  private let encoder = JSONEncoder()

  init(directory: URL, memory: Bool) throws {
    let path = memory ? ":memory:" : directory.appendingPathComponent("Library.sqlite").path
    var connection: OpaquePointer?
    guard sqlite3_open(path, &connection) == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw CocoaError(.fileReadUnknown)
    }
    db = connection
    try run("CREATE TABLE IF NOT EXISTS records (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
  }

  deinit { sqlite3_close(db) }

  private func run(_ sql: String, key: String? = nil, data: Data? = nil) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw CocoaError(.fileWriteUnknown)
    }
    defer { sqlite3_finalize(statement) }
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    if let key, sqlite3_bind_text(statement, 1, key, -1, copy) != SQLITE_OK {
      throw CocoaError(.fileWriteUnknown)
    }
    if let data {
      let status = data.withUnsafeBytes {
        sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), copy)
      }
      guard status == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
  }

  func read() throws -> Library {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT id, payload FROM records", -1, &statement, nil) == SQLITE_OK
    else { throw Problem.invalid }
    defer { sqlite3_finalize(statement) }
    var library = Library()
    var songs: [String: Song] = [:]
    let decoder = JSONDecoder()
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW, let key = sqlite3_column_text(statement, 0),
        let bytes = sqlite3_column_blob(statement, 1) else { throw Problem.invalid }
      let id = String(cString: key)
      let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
      if id == "library" {
        library = try decoder.decode(Library.self, from: payload)
      } else {
        let song = try decoder.decode(Song.self, from: payload)
        guard song.valid, song.id == id else { throw Problem.invalid }
        songs[id] = song
      }
    }
    library.songs = songs
    return library
  }

  func save(_ next: Library, replacing old: Library) throws {
    try run("BEGIN IMMEDIATE")
    do {
      let write = "INSERT OR REPLACE INTO records VALUES (?, ?)"
      for (key, song) in next.songs where old.songs[key] != song {
        try run(write, key: key, data: encoder.encode(song))
      }
      for key in old.songs.keys where next.songs[key] == nil {
        try run("DELETE FROM records WHERE id = ?", key: key)
      }
      var header = next
      header.songs = [:]
      try run(write, key: "library", data: encoder.encode(header))
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }
}
