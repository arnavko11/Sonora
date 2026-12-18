import XCTest
@testable import SonoraCore

final class CoreTests:XCTestCase {
    func testSelectionAndSafePrune() {
        var db = Library()
        var a = Song(id:"a",ext:"wav",bytes:1,title:"Intro")
        db.insert(a)
        a.id = "b"
        db.receive(a)
        db.receive(a)
        XCTAssertEqual(db.songs.count,2)
        var list = Playlist("Set")
        list.add("a")
        list.add("a")
        db.lists = [list]
        db.selection.lists.insert(list.id)
        let manifest = db.selection.manifest(db)
        XCTAssertEqual(manifest.ids,["a"])
        XCTAssertEqual(db.removals(keeping:[]),["b"])
        db.insert(a)
        XCTAssertTrue(db.removals(keeping:[]).isEmpty)
        db.remove(["a"])
        XCTAssertTrue(db.lists[0].ids.isEmpty)
    }
    func testQueue() throws {
        var queue = Queue()
        queue.ids = ["a","b"]
        queue.mode = .one
        XCTAssertTrue(queue.step(1,ended:true))
        XCTAssertEqual(queue.current,"a")
        XCTAssertTrue(queue.step(1))
        XCTAssertFalse(queue.step(1))
        queue.mode = .all
        XCTAssertTrue(queue.step(1))
        XCTAssertEqual(try JSONDecoder().decode(Queue.self,from:JSONEncoder().encode(queue)).current,"a")
    }
    func testLyricsCacheAndTiming() throws {
        var lyrics = Lyrics(source:"test",lines:[Line("a",1),Line("b",3)])
        try lyrics.validate(duration:5)
        let saved = try JSONDecoder().decode(Lyrics.self,from:JSONEncoder().encode(lyrics))
        XCTAssertNil(saved.active(0))
        XCTAssertEqual(saved.active(3),1)
        try lyrics.validate(duration:2)
        XCTAssertNil(lyrics.active(3))
    }
    func testRejectUnsafePaths() {
        var song = Song(id:String(repeating:"a",count:64),ext:"wav",bytes:10,title:"Track")
        song.duration = 1
        XCTAssertTrue(song.valid)
        song.ext = "../file"
        XCTAssertFalse(song.valid)
    }
}
