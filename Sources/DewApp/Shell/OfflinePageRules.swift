import DewCore
import WebKit

/// The compiled content rule list an offline page's web view loads with (`OfflinePagePolicy.blockList`): Find the
/// Raccoon's, and the views in Dew Agent's answers.
@MainActor
enum OfflinePageRules {
  private static var ruleList: WKContentRuleList?
  private static var waiting: [(WKContentRuleList?) -> Void] = []

  /// The compiled rule list (once a launch). Nothing loads without it.
  static func withRuleList(_ body: @escaping (WKContentRuleList?) -> Void) {
    if let ruleList { return body(ruleList) }
    waiting.append(body)
    guard waiting.count == 1 else { return }
    WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "dew.agent.view.block",
                                                            encodedContentRuleList: OfflinePagePolicy.blockList) { list, error in
      if let error { NSLog("Offline page: the rule list didn't compile, so these pages don't load: %@", "\(error)") }
      Task { @MainActor in
        ruleList = list
        let calls = waiting
        waiting = []
        for call in calls { call(list) }
      }
    }
  }
}
