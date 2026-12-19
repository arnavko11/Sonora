import XCTest

@testable import SonoraCore

final class CoreTests: XCTestCase {
  func testNitrousWithoutSoloTrack() throws {
    var first = Song(id: "1", ext: "mp3", bytes: 1, title: "LEAVE THIS MOMENT")
    first.artist = "Don Toliver/Malcolm Todd"
    first.album = "NITROUS"
    var second = Song(id: "2", ext: "mp3", bytes: 1, title: "SURREAL")
    second.album = first.album
    second.artist = "Don Toliver/SAILORR"
    let key = "NITROUS · Don Toliver"
    for tagged in [false, true] {
      if tagged {
        first.albumArtist = first.artist
        second.albumArtist = second.artist
      }
      var db = Library()
      db.insert(first)
      db.insert(second)
      db.selection.albums = ["NITROUS · Don Toliver/Malcolm Todd"]
      db = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(db))
      db.migrateAlbumSelections()
      let index = AlbumIndex(Array(db.songs.values))
      XCTAssertEqual(index.recent, [key])
      XCTAssertEqual(Set(index.groups[key]?.map(\.artist) ?? []), [first.artist, second.artist])
      XCTAssertEqual(db.selection.albums, [key])
      XCTAssertEqual(db.selection.manifest(db).ids, ["1", "2"])
    }
  }

  func testAlbumSpellingDifferencesAndUnrelatedReleases() {
    var a = Song(id: "a", ext: "mp3", bytes: 1, title: "A")
    a.artist = "Don Toliver/Malcolm Todd"
    a.album = "Nitrous"
    var b = a
    b.id = "b"
    b.album = " NITROUS "
    b.artist = "DON TOLIVER and SAILORR"
    var c = a
    c.id = "c"
    c.artist = "Other"
    let index = AlbumIndex([a, b, c])
    XCTAssertEqual(index.recent, ["Nitrous · Don Toliver", "Nitrous · Other"])
    XCTAssertEqual(index.groups[a.albumKey]?.map(\.id), ["a", "b"])
  }

  func testFeaturedCreditsStayOnAlbum() throws {
    var song = Song(id: "a", ext: "mp3", bytes: 1, title: "Song")
    song.album = "First"
    song.artist = "Nova"
    let key = song.albumKey
    for credit in ["Nova feat. Guest", "Nova (Ft. Guest)", "Nova featuring Guest",
                   "Nova, Guest", "Nova & Guest", "Nova; Guest", "Nova (with Guest)"] {
      song.artist = credit
      XCTAssertEqual(song.albumKey, key)
      XCTAssertEqual(song.artist, credit)
    }
    song.artist = "Other"
    XCTAssertNotEqual(song.albumKey, key)
    song.albumArtist = "Nova"
    let copy = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(song))
    XCTAssertEqual(copy.albumKey, key)
    XCTAssertEqual(copy.artist, "Other")
  }

  func testSavedFeaturedAlbumSelectionIncludesWholeRelease() {
    var db = Library()
    var song = Song(id: "a", ext: "mp3", bytes: 1, title: "Solo")
    song.album = "First"
    song.artist = "Nova"
    db.insert(song)
    song.id = "b"
    song.artist = "Nova feat. Guest"
    db.insert(song)
    db.selection.albums = ["First · Nova feat. Guest"]
    db.migrateAlbumSelections()
    XCTAssertEqual(db.selection.albums, ["First · Nova"])
    XCTAssertEqual(db.selection.manifest(db).ids, ["a", "b"])
  }

  func testSelectionAndSafePrune() {
    var db = Library()
    var a = Song(id: "a", ext: "wav", bytes: 1, title: "Intro")
    db.insert(a)
    a.id = "b"
    db.receive(a)
    db.receive(a)
    XCTAssertEqual(db.songs.count, 2)
    var list = Playlist("Set")
    list.add("a")
    list.add("a")
    db.lists = [list]
    db.selection.lists.insert(list.id)
    let manifest = db.selection.manifest(db)
    XCTAssertEqual(manifest.ids, ["a"])
    XCTAssertEqual(db.removals(keeping: []), ["b"])
    db.insert(a)
    XCTAssertTrue(db.removals(keeping: []).isEmpty)
    db.remove(["a"])
    XCTAssertTrue(db.lists[0].ids.isEmpty)
  }
  func testSelectAllPerSyncCategory() {
    var db = Library()
    for id in ["a", "b"] {
      var song = Song(id: id, ext: "mp3", bytes: 1, title: id)
      song.artist = "Artist " + id
      song.album = "Album " + id
      db.insert(song)
      var list = Playlist(id)
      list.add(id)
      db.lists.append(list)
    }
    var selection = Selection()
    selection.setAll(true, in: \.lists, available: Set(db.lists.map(\.id)))
    XCTAssertEqual(selection.manifest(db).lists.count, 2)
    XCTAssertEqual(selection.manifest(db).ids, ["a", "b"])
    for (path, ids) in [(\Selection.artists, Set(db.songs.values.map(\.artist))),
                        (\Selection.albums, Set(db.songs.values.map(\.albumKey))),
                        (\Selection.ids, Set(db.songs.keys))] {
      selection[keyPath: path] = [ids.first!]
      selection.setAll(true, in: path, available: ids)
      XCTAssertEqual(selection[keyPath: path], ids)
      XCTAssertEqual(selection.manifest(db).ids, ["a", "b"])
      selection.setAll(false, in: path, available: ids)
      XCTAssertTrue(selection[keyPath: path].isEmpty)
      XCTAssertEqual(selection.lists.count, 2)
    }
    selection.setAll(false, in: \.lists, available: Set(db.lists.map(\.id)))
    XCTAssertTrue(selection.manifest(db).ids.isEmpty)
  }

  func testQueue() throws {
    var queue = Queue()
    queue.ids = ["a", "b"]
    queue.mode = .one
    XCTAssertTrue(queue.step(1, ended: true))
    XCTAssertEqual(queue.current, "a")
    XCTAssertTrue(queue.step(1))
    XCTAssertFalse(queue.step(1))
    queue.mode = .all
    XCTAssertTrue(queue.step(1))
    XCTAssertEqual(
      try JSONDecoder().decode(Queue.self, from: JSONEncoder().encode(queue)).current, "a")
  }
  func testLyricsCacheAndTiming() throws {
    var lyrics = Lyrics(source: "test", lines: [Line("a", 1), Line("b", 3)])
    try lyrics.validate(duration: 5)
    let saved = try JSONDecoder().decode(Lyrics.self, from: JSONEncoder().encode(lyrics))
    XCTAssertNil(saved.active(0))
    XCTAssertEqual(saved.active(3), 1)
    try lyrics.validate(duration: 2)
    XCTAssertNil(lyrics.active(3))
  }
  func testRejectUnsafePaths() {
    var song = Song(id: String(repeating: "a", count: 64), ext: "wav", bytes: 10, title: "Track")
    song.duration = 1
    XCTAssertTrue(song.valid)
    song.ext = "../file"
    XCTAssertFalse(song.valid)
  }
}
