import Foundation

/// "Quick Actions" (`*.new` URLs) listed under the command bar's "New" filter.
public enum QuickCreateCommand: String, CaseIterable, Sendable {
  case tweet
  case mediumPost, substack
  case notionDoc, googleDoc, word
  case googleSheet, excel
  case pitch, googleSlides, powerpoint
  case googleCalendarEvent
  case googleMeetCall
  case gitRepo, spotifyPlaylist, codePenSandBox, canvaProject, linearIssue, stripeInvoice, bitlyLink, asanaTask, mondayBoard
  case openTableResevation, discordCommunity, slackWorkspace
  case dashlanePassword
  case figma, figJam
  case replit

  public var name: String {
    switch self {
    case .tweet: return "Tweet"
    case .mediumPost: return "Medium post"
    case .notionDoc: return "Notion document"
    case .googleDoc: return "Google Doc"
    case .word: return "Word document"
    case .googleSheet: return "Google Sheet"
    case .excel: return "Excel spreadsheet"
    case .pitch: return "Pitch presentation"
    case .googleSlides: return "Google Slides presentation"
    case .powerpoint: return "PowerPoint presentation"
    case .googleCalendarEvent: return "Google Calendar event"
    case .googleMeetCall: return "Google Meet call"
    case .gitRepo: return "Git repo"
    case .spotifyPlaylist: return "Spotify playlist"
    case .codePenSandBox: return "CodePen sandbox"
    case .canvaProject: return "Canva project"
    case .stripeInvoice: return "Stripe invoice"
    case .bitlyLink: return "BitLy link"
    case .asanaTask: return "Asana task"
    case .linearIssue: return "Linear issue"
    case .mondayBoard: return "Monday board"
    case .openTableResevation: return "OpenTable reservation"
    case .discordCommunity: return "Discord community"
    case .slackWorkspace: return "Slack workspace"
    case .dashlanePassword: return "Password"
    case .figma: return "Figma file"
    case .figJam: return "FigJam board"
    case .replit: return "Repl"
    case .substack: return "Substack post"
    }
  }

  public var commandTitle: String { "New \(name)" }

  public enum Category: String, CaseIterable, Sendable {
    case dew, document, spreadsheet, presentation, call, event, social, blog, work, projectManagement, developerTools, designTools, community, `default`

    public var title: String {
      switch self {
      case .dew: return "Dew"
      case .social: return "Social"
      case .blog: return "Blog"
      case .document: return "Document"
      case .spreadsheet: return "Spreadsheet"
      case .presentation: return "Presentation"
      case .event: return "Event"
      case .call: return "Call"
      case .developerTools: return "Coding"
      case .projectManagement: return "Project management"
      case .designTools: return "Design tools"
      case .work: return "Work"
      case .community: return "Community"
      case .default: return "Other"
      }
    }
  }

  public var category: Category {
    switch self {
    case .tweet: return .social
    case .mediumPost, .substack: return .blog
    case .notionDoc, .googleDoc, .word: return .document
    case .googleSheet, .excel: return .spreadsheet
    case .pitch, .googleSlides, .powerpoint: return .presentation
    case .openTableResevation, .googleCalendarEvent: return .event
    case .googleMeetCall: return .call
    case .gitRepo, .codePenSandBox, .replit: return .developerTools
    case .asanaTask, .linearIssue, .mondayBoard: return .projectManagement
    case .stripeInvoice, .bitlyLink: return .work
    case .canvaProject, .figma, .figJam: return .designTools
    case .discordCommunity, .slackWorkspace: return .community
    default: return .default
    }
  }

  public var url: URL {
    let string: String
    switch self {
    case .tweet: string = "https://twitter.com/compose/tweet"
    case .mediumPost: string = "https://story.new"
    case .notionDoc: string = "https://notion.new"
    case .googleDoc: string = "https://doc.new"
    case .word: string = "https://docx.new"
    case .googleSheet: string = "https://sheet.new"
    case .excel: string = "https://excel.new"
    case .pitch: string = "https://pitch.new"
    case .googleSlides: string = "https://slide.new"
    case .powerpoint: string = "https://powerpoint.new"
    case .googleCalendarEvent: string = "https://cal.new"
    case .googleMeetCall: string = "https://meet.new"
    case .gitRepo: string = "https://repo.new"
    case .spotifyPlaylist: string = "https://playlist.new"
    case .codePenSandBox: string = "https://pen.new"
    case .canvaProject: string = "https://design.new"
    case .stripeInvoice: string = "https://invoice.new"
    case .bitlyLink: string = "https://link.new"
    case .asanaTask: string = "https://task.new"
    case .linearIssue: string = "https://linear.new"
    case .mondayBoard: string = "https://monday.new"
    case .openTableResevation: string = "https://reservation.new"
    case .discordCommunity: string = "https://discord.new"
    case .slackWorkspace: string = "https://slack.new"
    case .dashlanePassword: string = "https://password.new"
    case .figma: string = "https://figma.new"
    case .figJam: string = "https://figjam.new"
    case .replit: string = "https://replit.com/new"
    case .substack: string = "https://substack.new"
    }
    return URL(string: string) ?? URL(string: "https://dewbrowser.com")!
  }

  /// Words that find the command besides its title and category: the site's name where the title doesn't say it
  /// ("replit" for New Repl), and what else people call the thing.
  public var extraKeywords: String? {
    switch self {
    case .figJam: return "figma whiteboard"
    case .replit: return "replit code"
    default: return nil
    }
  }

  public var newFeature: Bool {
    switch self {
    case .tweet, .notionDoc: return true
    default: return false
    }
  }

  public var iconOverrideURL: URL? {
    switch self {
    case .googleDoc: return URL(string: "https://ssl.gstatic.com/docs/documents/images/kix-favicon7.ico")
    case .googleSheet: return URL(string: "https://ssl.gstatic.com/docs/spreadsheets/favicon3.ico")
    case .googleCalendarEvent: return URL(string: "https://calendar.google.com/googlecalendar/images/favicons_2020q4/calendar_23.ico")
    case .googleMeetCall: return URL(string: "https://www.google.com/s2/favicons?sz=64&domain=meet.google.com")
    case .googleSlides: return URL(string: "https://ssl.gstatic.com/docs/presentations/images/favicon5.ico")
    case .word: return URL(string: "https://c1-word-view-15.cdn.office.net/wv/resources/1033/FavIcon_Word.ico")
    case .powerpoint: return URL(string: "https://c1-powerpoint-15.cdn.office.net/p/resources/1033/FavIcon_Ppt.ico")
    case .excel: return URL(string: "https://c5-excel-15.cdn.office.net/x/_layouts/resources/FavIcon_Excel.ico")
    default: return nil
    }
  }

  public var faviconPageURL: URL {
    switch self {
    case .mediumPost: return URL(string: "https://medium.com")!
    case .linearIssue: return URL(string: "https://linear.app/")!
    case .openTableResevation: return URL(string: "https://www.opentable.co.uk/")!
    case .discordCommunity: return URL(string: "https://discord.com/")!
    case .slackWorkspace: return URL(string: "https://slack.com/")!
    case .substack: return URL(string: "https://substack.com/")!
    case .pitch: return URL(string: "https://pitch.com/")!
    default: return url
    }
  }

  public var icon: IconSpec {
    if let iconOverrideURL { return .image(iconOverrideURL, fallback: "plus") }
    return .favicon(page: faviconPageURL, fallback: "plus")
  }
}
