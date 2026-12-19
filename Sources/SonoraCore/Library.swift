import Foundation

public enum Problem: String, LocalizedError {
  case invalid = "Invalid or unsupported media."
  case mismatch = "Verification failed."
  case disconnected = "Connection closed. Reconnect to resume."
  case missing = "No licensed lyrics match."
  case setup = "Check the provider credentials and installation."
  public var errorDescription: String? { rawValue }
}

public struct Song: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var ext: String
  public var bytes: Int64
  public var title: String
  public var artist = "Unknown Artist"
  public var album = "Unknown Album"
  public var genre = "Other"
  public var duration: Double = 0
  public var added = Date()
  public var played: Date?
  public var plays = 0
  public var favorite = false
  public var spotify: String?
  public var artwork: Data?
  public var lyrics: Lyrics?
  public var synced = false
  public var albumArtist: String?
  // Some MP3 imports flatten several artist values into one slash-delimited
  // string in both artist tags. Preserve the original tags for track credits.
  private static let guestSeparator = try! NSRegularExpression(
    pattern: #"(?i)\s*[\(\[]?\b(?:feat(?:uring)?|ft|with)\.?\s+|[,;、|\x00]\s*|\s+(?:[&x]|and)\s+|\s*/\s*"#)

  public var albumCredit: String {
    let tag = albumArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let credit = tag.isEmpty ? artist.trimmingCharacters(in: .whitespacesAndNewlines) : tag
    guard album != "Unknown Album", !album.isEmpty,
      let match = Self.guestSeparator.firstMatch(
        in: credit, range: NSRange(credit.startIndex..., in: credit)),
      let separator = Range(match.range, in: credit)
    else { return credit }
    let lead = credit[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    return lead.isEmpty ? credit : lead
  }
  public var albumKey: String {
    album.trimmingCharacters(in: .whitespacesAndNewlines) + " · " + albumCredit
  }
  public init(id: String, ext: String, bytes: Int64, title: String) {
    self.id = id
    self.ext = ext
    self.bytes = bytes
    self.title = title
  }
  public var valid: Bool {
    id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      && ["aac", "mp3", "wav", "aif", "aiff", "m4a", "flac", "caf", "mp4", "alac"].contains(ext)
      && bytes > 0 && bytes <= 8_589_934_592 && duration.isFinite && duration > 0
  }
}
// Input is in library order. The newest song supplies the grid artwork and
// display spelling, while each album keeps its tracks in the same order.
public struct AlbumIndex {
  public private(set) var groups: [String: [Song]] = [:]
  public private(set) var recent: [String] = []
  public private(set) var keys: [String: String] = [:]

  public init(_ songs: [Song]) {
    var names: [String: String] = [:]
    for song in songs {
      let candidate = song.albumKey
      let identity = candidate.lowercased()
      let key = names[identity] ?? candidate
      names[identity] = key
      keys[song.id] = key
      if groups[key] == nil { recent.append(key) }
      groups[key, default: []].append(song)
    }
  }
}

public struct Playlist: Codable, Identifiable, Hashable, Sendable {
  public var id = UUID()
  public var name: String
  public var ids: [String] = []
  public var source: String?
  public var synced = false
  public init(_ name: String) { self.name = name }
  public mutating func add(_ id: String) {
    if !ids.contains(id) { ids.append(id) }
  }
}
public struct Library: Codable, Sendable {
  public var songs: [String: Song] = [:]
  public var lists: [Playlist] = []
  public var selection = Selection()
  public var lastSync: Date?
  public init() {}
  public mutating func migrateAlbumSelections() {
    let saved = selection.albums
    guard !saved.isEmpty else { return }
    let index = AlbumIndex(songs.values.sorted { $0.added > $1.added })
    for song in songs.values {
      guard let key = index.keys[song.id] else { continue }
      for credit in [song.artist, song.albumArtist ?? "", song.albumCredit] {
        let old = song.album + " · " + credit
        if old != key, saved.contains(old), index.groups[old] == nil {
          selection.albums.remove(old)
          selection.albums.insert(key)
        }
      }
    }
  }
  public mutating func insert(_ song: Song) {
    if var old = songs[song.id] {
      if !song.synced { old.synced = false }
      songs[song.id] = old
    } else {
      songs[song.id] = song
      if selection.addNew && !song.synced { selection.ids.insert(song.id) }
    }
  }
  public mutating func remove(_ ids: Set<String>) {
    for id in ids { songs[id] = nil }
    selection.ids.subtract(ids)
    for i in lists.indices { lists[i].ids.removeAll { ids.contains($0) } }
  }
  public mutating func receive(_ song: Song) {
    var copy = song
    if let old = songs[song.id] {
      guard old.synced else {
        if old.lyrics == nil, let lyrics = song.lyrics { songs[song.id]?.lyrics = lyrics }
        return
      }
      copy.lyrics = song.lyrics ?? old.lyrics
      copy.favorite = old.favorite
      copy.played = old.played
      copy.plays = old.plays
      copy.added = old.added
    }
    copy.synced = true
    songs[copy.id] = copy
  }
  public func removals(keeping: Set<String>) -> Set<String> {
    Set(songs.values.filter { $0.synced }.map(\.id)).subtracting(keeping)
  }
}
public struct Selection: Codable, Sendable {
  public var ids: Set<String> = []
  public var albums: Set<String> = []
  public var artists: Set<String> = []
  public var lists: Set<UUID> = []
  public var auto = false
  public var addNew = false
  public var prune = false
  public var confirm = true
  public var wifiOnly = true
  public init() {}
  public mutating func setAll<ID: Hashable>(
    _ selected: Bool, in category: WritableKeyPath<Selection, Set<ID>>, available: Set<ID>
  ) {
    self[keyPath: category] = selected ? available : []
  }
  public func manifest(_ library: Library) -> Manifest {
    let playlists = library.lists.filter { lists.contains($0.id) }
    let selected = ids.union(playlists.flatMap(\.ids))
    let selectedAlbums = Set(albums.map { $0.lowercased() })
    let tracks = library.songs.values.filter {
      selected.contains($0.id) || artists.contains($0.artist)
        || (!selectedAlbums.isEmpty && selectedAlbums.contains($0.albumKey.lowercased()))
    }
    return Manifest(
      ids: tracks.map(\.id).sorted(), lists: playlists, prune: prune, confirm: confirm)
  }
}
public struct Manifest: Codable, Sendable {
  public var ids: [String]
  public var lists: [Playlist]
  public var prune: Bool
  public var confirm: Bool
}

public enum Loop: String, CaseIterable, Codable { case off, all, one }
public struct Queue: Codable {
  public var ids: [String] = []
  public var index = 0
  public var position = 0.0
  public var mode = Loop.off
  public var current: String? { ids.indices.contains(index) ? ids[index] : nil }
  public init() {}
  public mutating func step(_ delta: Int, ended: Bool = false) -> Bool {
    guard !ids.isEmpty else { return false }
    position = 0
    if ended && mode == .one { return true }
    let next = index + delta
    if ids.indices.contains(next) {
      index = next
    } else if mode == .all {
      index = next < 0 ? ids.count - 1 : 0
    } else {
      return false
    }
    return true
  }
}
