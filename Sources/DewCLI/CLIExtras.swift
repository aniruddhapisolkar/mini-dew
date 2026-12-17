import Foundation

/// What the private repository adds to `dew` (`Private/`, docs/public-repo.md): where the switch that lets agents in is,
/// and what it lets in, in the app with AI. Found by name at run time (`cliExtras`); the public repository's `dew` has
/// none, and serves MCP (`dew mcp`) and connects agents (`dew connect`) without it.
@MainActor
protocol DewCLIExtras: AnyObject {
  init()
  /// Where the switch that lets `dew` drive Dew is, as the tool's messages name it.
  var switchPlace: String { get }
  /// What that switch lets in, as the tool's messages say it.
  var allowed: String { get }
}

@MainActor let cliExtras: (any DewCLIExtras)? = (NSClassFromString("DewCLIPrivateExtras") as? any DewCLIExtras.Type)?.init()

/// Where the switch is: Settings › Advanced in the public build, Settings › AI with Dew Agent.
@MainActor var switchPlace: String { cliExtras?.switchPlace ?? "Settings › Advanced › Outside agents" }
