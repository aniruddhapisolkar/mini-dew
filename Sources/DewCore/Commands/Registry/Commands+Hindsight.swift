import Foundation

/// Hindsight's commands: forget a page, a site, the last hour or today; pause and resume;
/// what was kept of a page; export. Shown only while Hindsight is on.
extension Commands {
  static var hindsight: [CommandDefinition] {
    func on(_ env: CommandEnvironment) -> (any HindsightControlling)? {
      guard let hindsight = env.context.hindsight, hindsight.preferences.settings.isOn else { return nil }
      return hindsight
    }
    func page(_ env: CommandEnvironment) -> URL? {
      guard let url = env.context.primaryTab?.url, url.scheme == "http" || url.scheme == "https" else { return nil }
      return url
    }
    func toast(_ inv: CommandInvocation, _ title: String, _ subtitle: String? = nil) {
      inv.context.showToast(ToastRequest(title: title, subtitle: subtitle, icon: "text.magnifyingglass"))
    }
    // Its key can't be reached (Settings › AI › Hindsight says so): the forget waits and is applied as it opens.
    let waitingSubtitle = "It can't reach its key now, and forgets as soon as it can."
    let icon = IconSpec.symbol("text.magnifyingglass")
    return [
      CommandDefinition(.hindsightShowKept, row: { env in
        guard on(env) != nil else { return nil }
        return CommandRow(title: "What Hindsight kept of this page", subtitle: pageSubtitle(env, secondary: false, selectionAware: false),
                          icon: icon, disabled: page(env) == nil, category: .settingsPrivacy, keywords: "text saved remember", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env), let url = page(inv.env) else { return }
        Task { if await !hindsight.showKept(url: url) { toast(inv, "Hindsight hasn't kept this page", "Pages are kept once you've read them for 10 seconds.") } }
      },

      CommandDefinition(.hindsightForgetPage, row: { env in
        guard on(env) != nil else { return nil }
        return CommandRow(title: "Forget this page in Hindsight", subtitle: pageSubtitle(env, secondary: false, selectionAware: false),
                          icon: icon, disabled: page(env) == nil, category: .settingsPrivacy, keywords: "delete remove text", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env), let url = page(inv.env) else { return }
        Task {
          switch await hindsight.forget(urls: [url]) {
          case .waiting: toast(inv, "Hindsight will forget this page", waitingSubtitle)
          case .forgot(0): toast(inv, "Nothing kept of this page")
          case .forgot: toast(inv, "Forgotten", "Hindsight keeps it again if you read it again.")
          }
        }
      },

      CommandDefinition(.hindsightExcludeSite, row: { env in
        guard on(env) != nil else { return nil }
        let site = page(env).flatMap { AgentSite.site(of: $0) }
        return CommandRow(title: "Don't keep this site in Hindsight", subtitle: site, icon: icon, disabled: site == nil, category: .settingsPrivacy,
                          keywords: "exclude never forget delete", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env), let url = page(inv.env), let site = AgentSite.site(of: url) else { return }
        Task {
          let forgot = await hindsight.exclude(siteOf: url)
          // Where the skipped sites are listed: Settings › AI, in a build with it.
          let listed = DewExtras.hasPrivateFeatures ? " Settings › AI lists the sites it skips." : ""
          toast(inv, "Hindsight won't keep \(site)", forgot == .waiting
                ? "What it kept goes once it can reach its key.\(listed)" : "What it kept is gone.\(listed)")
        }
      },

      CommandDefinition(.hindsightPauseHour, row: { env in
        guard let hindsight = on(env), !hindsight.preferences.settings.isPaused() else { return nil }
        return CommandRow(title: "Pause Hindsight for an hour", icon: icon, category: .settingsPrivacy, keywords: "stop off", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env) else { return }
        hindsight.pause(until: Date().addingTimeInterval(3600))
        toast(inv, "Hindsight is paused for an hour")
      },

      CommandDefinition(.hindsightPauseTomorrow, row: { env in
        guard let hindsight = on(env), !hindsight.preferences.settings.isPaused() else { return nil }
        return CommandRow(title: "Pause Hindsight until tomorrow", icon: icon, category: .settingsPrivacy, keywords: "stop off", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env) else { return }
        let tomorrow = Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400))
        hindsight.pause(until: tomorrow)
        toast(inv, "Hindsight is paused until tomorrow")
      },

      CommandDefinition(.hindsightResume, row: { env in
        guard let hindsight = on(env), hindsight.preferences.settings.isPaused() else { return nil }
        return CommandRow(title: "Resume Hindsight", icon: icon, category: .settingsPrivacy, keywords: "unpause start", priority: .medium)
      }) { inv in
        guard let hindsight = on(inv.env) else { return }
        hindsight.pause(until: nil)
        toast(inv, "Hindsight is on again")
      },

      CommandDefinition(.hindsightForgetHour, row: { env in
        guard on(env) != nil else { return nil }
        return CommandRow(title: "Forget the last hour in Hindsight", icon: icon, category: .settingsPrivacy, keywords: "delete clear", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env) else { return }
        Task {
          switch await hindsight.forget(since: Date().addingTimeInterval(-3600)) {
          case .waiting: toast(inv, "Hindsight will forget the last hour", waitingSubtitle)
          case .forgot(0): toast(inv, "Nothing kept in the last hour")
          case .forgot: toast(inv, "Forgot the last hour", "History stays.")
          }
        }
      },

      CommandDefinition(.hindsightForgetToday, row: { env in
        guard on(env) != nil else { return nil }
        return CommandRow(title: "Forget today in Hindsight", icon: icon, category: .settingsPrivacy, keywords: "delete clear", priority: .low)
      }) { inv in
        guard let hindsight = on(inv.env) else { return }
        Task {
          switch await hindsight.forget(since: Calendar.current.startOfDay(for: Date())) {
          case .waiting: toast(inv, "Hindsight will forget today", waitingSubtitle)
          case .forgot(0): toast(inv, "Nothing kept today")
          case .forgot: toast(inv, "Forgot today", "History stays.")
          }
        }
      },

      CommandDefinition(.hindsightExport, row: { env in
        guard on(env) != nil else { return nil }
        return CommandRow(title: "Export Hindsight as Markdown", icon: icon, category: .settingsPrivacy, keywords: "obsidian logseq notes files save",
                          priority: .low)
      }) { inv in on(inv.env)?.exportMarkdown() },
    ]
  }
}
