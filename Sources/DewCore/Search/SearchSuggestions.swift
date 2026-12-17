import Foundation

/// Fetches query completions for the command bar's inline autocomplete.
public protocol SearchSuggestionsFetching: Sendable {
  func suggestions(for query: String) async throws -> [String]
}

/// Injectable HTTP loader (tests use a fake; the app uses `URLSession`).
public protocol HTTPDataLoading: Sendable {
  func data(from url: URL) async throws -> (Data, URLResponse)
}

public struct URLSessionLoader: HTTPDataLoading {
  let session: URLSession
  public init(session: URLSession = .shared) { self.session = session }
  public func data(from url: URL) async throws -> (Data, URLResponse) { try await session.data(from: url) }
}

/// A search engine's own suggestion service, each answering in the OpenSearch shape (`["query", ["s1", "s2", …], …]`).
/// What's typed goes only to the service of the engine a search goes to, never to Google unless Google is the engine;
/// an engine without one (ChatGPT, Perplexity, You.com, a custom or site engine) has no service, and
/// nothing is sent. Shared by the Mac (`WebSuggestionsClient`) and the iOS app (`LiveSuggestions`).
public enum SuggestionService: String, CaseIterable, Sendable {
  case google, duckDuckGo, bing, ecosia

  /// The service's address for `query`. Google's: HTTPS (App Transport Security would block plain HTTP), and
  /// `client=firefox` names the answer's shape (`output=firefox` alone now gets a 400).
  public func url(for query: String, countryCode: String, language: String) -> URL {
    let base: String
    let items: [URLQueryItem]
    switch self {
    case .google:
      base = "https://suggestqueries.google.com/complete/search"
      items = [URLQueryItem(name: "client", value: "firefox"), URLQueryItem(name: "hl", value: language),
               URLQueryItem(name: "q", value: query), URLQueryItem(name: "gl", value: countryCode)]
    case .duckDuckGo:
      base = "https://duckduckgo.com/ac/"
      items = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "type", value: "list")]
    case .bing:
      base = "https://www.bing.com/osjson.aspx"
      items = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "language", value: "\(language)-\(countryCode.uppercased())")]
    case .ecosia:
      base = "https://ac.ecosia.org/autocomplete"
      items = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "type", value: "list")]
    }
    var components = URLComponents(string: base)!
    components.queryItems = items
    return components.url!
  }

  /// The service's suggestions for `query` through `loader`. A non-2xx answer, or one that isn't the shape (Bing's empty
  /// 204), throws: the caller shows none.
  public func suggestions(for query: String, loader: any HTTPDataLoading, countryCode: String, language: String) async throws -> [String] {
    let (data, response) = try await loader.data(from: url(for: query, countryCode: countryCode, language: language))
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
    return try Self.parse(data)
  }

  /// `["query", ["s1", "s2", …], …]`.
  public static func parse(_ data: Data) throws -> [String] {
    guard let array = try JSONSerialization.jsonObject(with: data) as? [Any], array.count >= 2, let suggestions = array[1] as? [String] else {
      throw URLError(.cannotParseResponse)
    }
    return suggestions
  }
}

/// No-op (private workspaces, tests, snapshots).
public struct NoSuggestionsClient: SearchSuggestionsFetching {
  public init() {}
  public func suggestions(for query: String) async throws -> [String] { [] }
}
