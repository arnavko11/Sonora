import AVFoundation
import CryptoKit
import ImageIO
import SonoraCore
import SwiftUI
import UniformTypeIdentifiers

#if !SONORA_IOS15
import SwiftData

@Model final class Record {
  @Attribute(.unique) var key: String
  @Attribute(.externalStorage) var payload: Data
  init(_ key: String, _ payload: Data) {
    self.key = key
    self.payload = payload
  }
}

#endif

enum Media {
  static func hash(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var digest = SHA256()
    while let block = try handle.read(upToCount: 512 * 1024), !block.isEmpty {
      try Task.checkCancellation()
      digest.update(data: block)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
  static func size(_ url: URL) -> Int64 {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
      ?? 0
  }
  static func extract(_ url: URL) async throws -> Song {
    let asset = AVURLAsset(url: url)
    guard try await asset.load(.isPlayable),
      try await !asset.loadTracks(withMediaType: .audio).isEmpty
    else { throw Problem.invalid }
    var song = Song(
      id: try hash(url), ext: url.pathExtension.lowercased(), bytes: size(url),
      title: url.deletingPathExtension().lastPathComponent)
    song.duration = try await asset.load(.duration).seconds
    guard song.valid else { throw Problem.invalid }
    let metadata = try await asset.load(.metadata)
    for item in metadata {
      if item.identifier == .iTunesMetadataAlbumArtist || item.identifier == .id3MetadataBand {
        song.albumArtist = try? await item.load(.stringValue)
        continue
      }
      switch item.commonKey {
      case .commonKeyTitle: song.title = (try? await item.load(.stringValue)) ?? song.title
      case .commonKeyArtist: song.artist = (try? await item.load(.stringValue)) ?? song.artist
      case .commonKeyAlbumName: song.album = (try? await item.load(.stringValue)) ?? song.album
      case .commonKeyArtwork:
        if let data = try? await item.load(.dataValue),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceThumbnailMaxPixelSize: 900,
            ] as CFDictionary)
        {
          let output = NSMutableData()
          if let writer = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil)
          {
            CGImageDestinationAddImage(writer, image, nil)
            if CGImageDestinationFinalize(writer) { song.artwork = output as Data }
          }
        }
      default:
        if item.identifier?.rawValue.lowercased().contains("gnre") == true
          || item.identifier?.rawValue.contains("TCON") == true
        {
          song.genre = (try? await item.load(.stringValue)) ?? song.genre
        }
      }
    }
    return song
  }
}

#if !SONORA_IOS15
@Observable
#endif
@MainActor public final class Store {
  #if SONORA_IOS15
  private var sortedSongs: [Song]?
  private var albumIndex: AlbumIndex?
  private var lookups: [String: Task<Void, Never>] = [:]
  #else
  @ObservationIgnored private var sortedSongs: [Song]?
  @ObservationIgnored private var albumIndex: AlbumIndex?
  @ObservationIgnored private var lookups: [String: Task<Void, Never>] = [:]
  #endif
  #if SONORA_IOS15
  @Published
  #endif
  var library = Library() {
    didSet {
      sortedSongs = nil
      albumIndex = nil
    }
  }
  #if SONORA_IOS15
  @Published
  #endif
  var error: String?
  #if SONORA_IOS15
  @Published
  #endif
  var status = ""
  #if SONORA_IOS15
  @Published
  #endif
  var lyricsState: [String: String] = [:]
  let root: URL
  #if SONORA_IOS15
  private let database: PhoneDatabase
  #else
  private let database: ModelContainer
  private var records: [String: Record] = [:]
  private let encoder = JSONEncoder()
  #endif
  // Observe library even on a cache hit. Navigation and playback ticks can
  // re-evaluate these views many times without changing the library.
  var songs: [Song] {
    let source = library.songs
    if let sortedSongs { return sortedSongs }
    let sorted = source.values.sorted { $0.added > $1.added }
    sortedSongs = sorted
    return sorted
  }
  var albums: AlbumIndex {
    let sorted = songs
    if let albumIndex { return albumIndex }
    let index = AlbumIndex(sorted)
    albumIndex = index
    return index
  }
  init(
    directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SONORA"), memory: Bool = false
  ) throws {
    root = directory
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #if SONORA_IOS15
    database = try PhoneDatabase(directory: root, memory: memory)
    library = try database.read()
    #else
    let config =
      memory
      ? ModelConfiguration(isStoredInMemoryOnly: true)
      : ModelConfiguration(url: directory.appendingPathComponent("Library.store"), cloudKitDatabase: .none)
    database = try ModelContainer(for: Record.self, configurations: config)
    database.mainContext.autosaveEnabled = false
    let decoder = JSONDecoder()
    for row in try database.mainContext.fetch(FetchDescriptor<Record>()) {
      records[row.key] = row
      if row.key == "library" { library = try decoder.decode(Library.self, from: row.payload) }
    }
    for (key, row) in records where key != "library" {
      let song = try decoder.decode(Song.self, from: row.payload)
      guard song.valid, song.id == key else { throw Problem.invalid }
      library.songs[key] = song
    }
    #endif
    library.migrateAlbumSelections()
  }
  func file(_ song: Song) -> URL { root.appendingPathComponent(song.id + "." + song.ext) }
  func partial(_ song: Song) -> URL { root.appendingPathComponent(song.id + ".partial") }
  func commit(_ change: (inout Library) -> Void) throws {
    var next = library
    change(&next)
    #if SONORA_IOS15
    try database.save(next, replacing: library)
    #else
    let context = database.mainContext
    var index = records
    func write<T: Encodable>(_ key: String, _ value: T) throws {
      let data = try encoder.encode(value)
      if let row = index[key] {
        row.payload = data
      } else {
        let row = Record(key, data)
        context.insert(row)
        index[key] = row
      }
    }
    do {
      for (key, value) in next.songs where library.songs[key] != value { try write(key, value) }
      for key in library.songs.keys where next.songs[key] == nil {
        if let row = index.removeValue(forKey: key) { context.delete(row) }
      }
      var header = next
      header.songs = [:]
      try write("library", header)
      try context.save()
      records = index
    } catch {
      context.rollback()
      throw error
    }
    #endif
    for id in Array(lyricsState.keys) {
      if next.songs[id] == nil || library.songs[id]?.title != next.songs[id]?.title
        || library.songs[id]?.artist != next.songs[id]?.artist
      {
        lookups.removeValue(forKey: id)?.cancel()
        lyricsState[id] = nil
      }
    }
    library = next
  }
  func update(_ change: (inout Library) -> Void) {
    do { try commit(change) } catch { self.error = error.localizedDescription }
  }
  func delete(_ ids: Set<String>) throws {
    let files = ids.compactMap { library.songs[$0] }.map(file)
    try commit { $0.remove(ids) }
    for file in files where FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }
  func install(_ url: URL, spotify: String? = nil, list: UUID? = nil) async throws -> Song {
    let staging = root.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
    defer { try? FileManager.default.removeItem(at: staging) }
    try await Task.detached { try FileManager.default.copyItem(at: url, to: staging) }.value
    var song = try await Media.extract(staging)
    try Task.checkCancellation()
    if song.title == staging.deletingPathExtension().lastPathComponent {
      song.title = url.deletingPathExtension().lastPathComponent
    }
    song.spotify = spotify
    if let old = library.songs[song.id] { song.ext = old.ext }
    let target = file(song)
    let created = !FileManager.default.fileExists(atPath: target.path)
    if created {
      try FileManager.default.moveItem(at: staging, to: target)
    }
    do {
      try commit { db in
        db.insert(song)
        if let list, let i = db.lists.firstIndex(where: { $0.id == list }) {
          db.lists[i].add(song.id)
        }
      }
    } catch {
      if created && library.songs[song.id] == nil {
        try? FileManager.default.removeItem(at: target)
      }
      throw error
    }
    if spotify != nil, !lyricsEndpoint.isEmpty { lookup(song) }
    return song
  }
  func importFiles(_ urls: [URL]) async {
    var count = 0
    for url in urls {
      let access = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      var files = [url]
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
        files =
          (FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])?.allObjects as? [URL] ?? [])
          .filter {
            UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) == true
          }
      }
      for item in files {
        status = item.lastPathComponent
        do {
          _ = try await install(item)
          count += 1
        } catch { self.error = item.lastPathComponent + " • " + error.localizedDescription }
      }
    }
    status = "Processed \(count) files"
  }
  var lyricsEndpoint: String {
    (UserDefaults.standard.string(forKey: "lyricsURL") ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  @discardableResult
  func lookup(_ song: Song, provider: LyricsProvider? = nil) -> Task<Void, Never> {
    if let task = lookups[song.id] { return task }
    let service: LyricsProvider
    if let provider { service = provider }
    else if lyricsEndpoint.isEmpty { service = PublicLyricsProvider() }
    else { service = LicensedProvider(endpoint: lyricsEndpoint, token: Vault.read("genius") ?? "") }
    lyricsState[song.id] = "Searching"
    let task = Task { @MainActor in
      defer {
        if !Task.isCancelled { lookups[song.id] = nil }
      }
      do {
        let lyrics = try await service.fetch(song)
        guard !Task.isCancelled, library.songs[song.id]?.title == song.title,
          library.songs[song.id]?.artist == song.artist else { return }
        try commit { $0.songs[song.id]?.lyrics = lyrics }
        lyricsState[song.id] = "Found"
      } catch {
        guard !Task.isCancelled else { return }
        if case Problem.missing = error {
          lyricsState[song.id] = "No matching lyrics found"
        } else {
          lyricsState[song.id] = "Lyrics unavailable. Try again later."
        }
      }
    }
    lookups[song.id] = task
    return task
  }
}

#if SONORA_IOS15
extension Store: ObservableObject {}
#endif
