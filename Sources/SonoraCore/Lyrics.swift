import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
public struct Line: Codable, Hashable, Sendable {
  public let text: String
  public let seconds: Double?
  public init(_ text: String, _ seconds: Double? = nil) {
    self.text = text
    self.seconds = seconds
  }
}
public struct Lyrics: Codable, Hashable, Sendable {
  public var source: String
  public var lines: [Line]
  public init(source: String, lines: [Line]) {
    self.source = source
    self.lines = lines
  }
  public func active(_ time: Double) -> Int? {
    lines.lastIndex { ($0.seconds ?? .infinity) <= time }
  }
  public mutating func validate(duration: Double) throws {
    guard !lines.isEmpty, lines.contains(where: { !$0.text.isEmpty }) else { throw Problem.missing }
    let times = lines.compactMap(\.seconds)
    if times.count != lines.count || times.contains(where: { !(0...duration).contains($0) })
      || zip(times, times.dropFirst()).contains(where: { $0 >= $1 })
    {
      lines = lines.map { Line($0.text) }
    }
  }
}
public protocol LyricsProvider {
  func fetch(_ song: Song) async throws -> Lyrics
}
public struct LicensedProvider: LyricsProvider {
  public var endpoint: String
  public var geniusToken: String
  public var session: URLSession
  public init(endpoint: String, token: String, session: URLSession = .shared) {
    self.endpoint = endpoint
    geniusToken = token
    self.session = session
  }
  struct Response: Decodable {
    var title, artist: String
    var offlineAndTransferAllowed: Bool
    var lyrics: Lyrics
  }
  func request(_ url: String, query: [String: String], token: String = "") async throws -> Data {
    guard var parts = URLComponents(string: url), parts.scheme == "https", parts.host != nil else {
      throw Problem.setup
    }
    parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
    guard let url = parts.url else { throw Problem.setup }
    var req = URLRequest(url: url)
    if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    let (data, response) = try await session.data(for: req)
    guard let http = response as? HTTPURLResponse else { throw Problem.invalid }
    if http.statusCode == 404 { throw Problem.missing }
    guard http.statusCode == 200, data.count < 1_000_000 else { throw Problem.setup }
    return data
  }
  public func fetch(_ song: Song) async throws -> Lyrics {
    var query = ["title": song.title, "artist": song.artist]
    func matches(_ a: String?, _ b: String) -> Bool {
      a?.localizedCaseInsensitiveCompare(b) == .orderedSame
    }
    if !geniusToken.isEmpty {
      let data = try await request(
        "https://api.genius.com/search", query: ["q": song.artist + " " + song.title],
        token: geniusToken)
      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      let response = root?["response"] as? [String: Any]
      let hits = response?["hits"] as? [[String: Any]] ?? []
      for hit in hits {
        guard let result = hit["result"] as? [String: Any],
          let artist = result["primary_artist"] as? [String: Any],
          matches(artist["name"] as? String, song.artist),
          matches(result["title"] as? String, song.title),
          let id = result["id"] as? Int
        else { continue }
        query["geniusID"] = String(id)
        break
      }
    }
    let data = try await request(endpoint, query: query)
    var result = try JSONDecoder().decode(Response.self, from: data)
    guard result.offlineAndTransferAllowed, matches(result.title, song.title),
      matches(result.artist, song.artist)
    else { throw Problem.missing }
    try result.lyrics.validate(duration: song.duration)
    return result.lyrics
  }
}

public struct PublicLyricsProvider: LyricsProvider {
  public init() {}

  struct Result {
    let trackName, artistName: String
    let duration: Double
    let syncedLyrics, plainLyrics: String?

    init?(_ row: Any) {
      guard let fields = row as? [String: Any],
        let title = (fields["trackName"] ?? fields["name"]) as? String,
        let artist = fields["artistName"] as? String,
        let seconds = (fields["duration"] as? Double) ?? (fields["duration"] as? String).flatMap(Double.init),
        seconds.isFinite, seconds > 0
      else { return nil }
      trackName = title
      artistName = artist
      duration = seconds
      syncedLyrics = fields["syncedLyrics"] as? String
      plainLyrics = fields["plainLyrics"] as? String
    }
  }

  static func key(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      .filter { $0.isLetter || $0.isNumber }
  }

  // Drop only trailing featured credits. Preserve version labels such as Remix and Live.
  static func title(_ text: String) -> String {
    text.replacingOccurrences(
      of: #"(?i)\s*[\[(](?:feat(?:uring)?|ft)\.?\s+[^)\]]+[)\]]\s*$"#,
      with: "", options: .regularExpression)
  }

  static func primary(_ text: String) -> String {
    text.replacingOccurrences(
      of: #"(?i)(?:[,;]\s+|\s+(?:feat(?:uring)?\.?|ft\.?|&)\s+).+$"#,
      with: "", options: .regularExpression)
  }

  static func parse(_ data: Data, song: Song) throws -> Lyrics {
    // A null duration or incomplete record must not discard all the other matches.
    guard let response = try? JSONSerialization.jsonObject(with: data) else { throw Problem.missing }
    let results = ((response as? [Any]) ?? [response]).compactMap(Result.init)
    let target = key(title(song.title))
    let artist = key(primary(song.artist))
    guard !target.isEmpty, !artist.isEmpty else { throw Problem.missing }
    let matches = results.filter {
      abs($0.duration - song.duration) <= 8 && key(title($0.trackName)) == target
        && key(primary($0.artistName)) == artist
    }.sorted { abs($0.duration - song.duration) < abs($1.duration - song.duration) }
    var fallback: Lyrics?
    for result in matches {
      var lines: [Line] = []
      for row in (result.syncedLyrics ?? "").components(separatedBy: .newlines) {
        guard row.first == "[", let end = row.firstIndex(of: "]") else { continue }
        let parts = row[..<end].dropFirst().split(separator: ":")
        guard parts.count == 2, let minutes = Double(parts[0]), let seconds = Double(parts[1]),
          minutes >= 0, (0..<60).contains(seconds)
        else { continue }
        let text = row[row.index(after: end)...].trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { lines.append(Line(text, minutes * 60 + seconds)) }
      }
      var lyrics = Lyrics(source: "LRCLIB", lines: lines)
      if !lines.isEmpty {
        try lyrics.validate(duration: song.duration)
        if lyrics.lines.first?.seconds != nil && abs(result.duration - song.duration) <= 4 {
          return lyrics
        }
        lyrics.lines = lyrics.lines.map { Line($0.text) }
      }
      if fallback == nil {
        let plain = (result.plainLyrics ?? "").components(separatedBy: .newlines)
          .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !plain.isEmpty { lyrics.lines = plain.map { Line($0) } }
        if !lyrics.lines.isEmpty { fallback = lyrics }
      }
    }
    if let fallback { return fallback }
    throw Problem.missing
  }

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpAdditionalHeaders = ["User-Agent": "SONORA/1.0 (https://github.com/arnavko11/Sonora)"]
    config.timeoutIntervalForRequest = 12
    return URLSession(configuration: config)
  }()

  public func fetch(_ song: Song) async throws -> Lyrics {
    let client = LicensedProvider(endpoint: "", token: "", session: Self.session)
    let artist = Self.primary(song.artist)
    let title = Self.title(song.title)
    let search = ["track_name": title, "artist_name": artist]
    var requests = [("search", search)]
    if song.album != "Unknown Album", !song.album.isEmpty, song.duration.isFinite {
      var exact = ["track_name": song.title, "artist_name": song.artist]
      exact["album_name"] = song.album
      exact["duration"] = String(format: "%.0f", song.duration)
      requests.append(("get-cached", exact))
    }
    requests.append(("search", ["q": artist + " " + title]))
    for (route, query) in requests {
      do {
        let data = try await client.request("https://lrclib.net/api/" + route, query: query)
        return try Self.parse(data, song: song)
      } catch Problem.missing { continue }
    }
    throw Problem.missing
  }
}
