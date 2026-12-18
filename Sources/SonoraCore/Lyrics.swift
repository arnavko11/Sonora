import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
public struct Line: Codable, Hashable, Sendable {
    public let text: String
    public let seconds: Double?
    public init(_ text: String, _ seconds: Double? = nil) { self.text = text; self.seconds = seconds }
}
public struct Lyrics: Codable, Hashable, Sendable {
    public var source: String
    public var lines: [Line]
    public init(source: String, lines: [Line]) { self.source = source; self.lines = lines }
    public func active(_ time: Double) -> Int? {
        lines.lastIndex { ($0.seconds ?? .infinity) <= time }
    }
    public mutating func validate(duration: Double) throws {
        guard !lines.isEmpty, lines.contains(where: { !$0.text.isEmpty }) else { throw Problem.missing }
        let times = lines.compactMap(\.seconds)
        if times.count != lines.count || times.contains(where: { !(0...duration).contains($0) })
            || zip(times,times.dropFirst()).contains(where: { $0 >= $1 }) {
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
        self.endpoint = endpoint; geniusToken = token; self.session = session
    }
    struct Response: Decodable {
        var title, artist: String
        var offlineAndTransferAllowed: Bool
        var lyrics: Lyrics
    }
    func request(_ url: String, query: [String:String], token: String = "") async throws -> Data {
        guard var parts = URLComponents(string: url), parts.scheme == "https", parts.host != nil else { throw Problem.setup }
        parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw Problem.setup }
        var req = URLRequest(url: url)
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data,response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw Problem.invalid }
        if http.statusCode == 404 { throw Problem.missing }
        guard http.statusCode == 200, data.count < 1_000_000 else { throw Problem.setup }
        return data
    }
    public func fetch(_ song: Song) async throws -> Lyrics {
        var query = ["title":song.title,"artist":song.artist]
        func matches(_ a: String?, _ b: String) -> Bool { a?.localizedCaseInsensitiveCompare(b) == .orderedSame }
        if !geniusToken.isEmpty {
            let data = try await request("https://api.genius.com/search", query:["q":song.artist+" "+song.title],token: geniusToken)
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let response = root?["response"] as? [String:Any]
            let hits = response?["hits"] as? [[String:Any]] ?? []
            for hit in hits {
                guard let result = hit["result"] as? [String:Any],
                      let artist = result["primary_artist"] as? [String:Any],
                      matches(artist["name"] as? String,song.artist), matches(result["title"] as? String,song.title),
                      let id = result["id"] as? Int else { continue }
                query["geniusID"] = String(id)
                break
            }
        }
        let data = try await request(endpoint, query: query)
        var result = try JSONDecoder().decode(Response.self, from: data)
        guard result.offlineAndTransferAllowed, matches(result.title,song.title), matches(result.artist,song.artist) else { throw Problem.missing }
        try result.lyrics.validate(duration: song.duration)
        return result.lyrics
    }
}
