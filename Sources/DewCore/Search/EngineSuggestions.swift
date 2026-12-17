import Foundation

/// A suggestions source that answers for the engine a search goes to (the bar's gray completion). What's typed goes
/// only to that engine's own suggestion service, never to Google unless Google is the engine.
public protocol EngineSuggestionsFetching: SearchSuggestionsFetching {
  func suggestions(for query: String, engine: SearchEngine) async throws -> [String]
}

/// Each engine's own suggestion service (`SuggestionService`): Google, DuckDuckGo, Bing and Ecosia. ChatGPT, Perplexity,
/// a custom engine and the site engines have none: no web suggestions, and nothing is sent.
public struct WebSuggestionsClient: EngineSuggestionsFetching {
  public let loader: any HTTPDataLoading
  public let countryCode: String
  public let language: String

  public init(loader: any HTTPDataLoading = URLSessionLoader(), countryCode: String = GoogleCountryCode.current, language: String = "en") {
    self.loader = loader
    self.countryCode = countryCode
    self.language = language
  }

  /// The engine's suggestion address for `query`, or nil when it has no service.
  public func url(for query: String, engine: SearchEngine) -> URL? {
    engine.suggestionService?.url(for: query, countryCode: countryCode, language: language)
  }

  public func suggestions(for query: String, engine: SearchEngine) async throws -> [String] {
    guard let service = engine.suggestionService else { return [] }
    return try await service.suggestions(for: query, loader: loader, countryCode: countryCode, language: language)
  }

  /// Without an engine named: none (the bar always names its engine), so nothing goes to a service by default.
  public func suggestions(for query: String) async throws -> [String] { [] }
}

extension SearchEngine {
  /// The engine's own suggestion service, nil for one without (ChatGPT, Perplexity, custom and site engines).
  public var suggestionService: SuggestionService? {
    switch self {
    case .google: return .google
    case .duckDuckGo: return .duckDuckGo
    case .bing: return .bing
    case .ecosia: return .ecosia
    default: return nil
    }
  }
}
