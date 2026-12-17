import Foundation

/// Profiles (`BrowserProfile`): made, renamed, recoloured, made the default and deleted in
/// Preferences › Profiles; a workspace is put on one there and in its settings popover (`setProfile(_:for:)`).
extension BrowserActions {
  /// A new profile, signed in nowhere yet, with the next free color. A name another profile has gets a number.
  @discardableResult
  public func createProfile(name: String, color: ProfileColor? = nil) -> BrowserProfile {
    makeProfile(name: name, color: color, id: UUID())
  }

  /// "New Profile" in a workspace's settings: a new profile named after the workspace, which moves to it. Never with an
  /// id used before: a deleted profile's data must not come back.
  @discardableResult
  public func createProfile(for ws: Workspace) -> BrowserProfile {
    let title = ws.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let profile = makeProfile(name: title.isEmpty ? "Profile" : title, color: nil, id: UUID())
    setProfile(profile.id, for: ws)
    return profile
  }

  // MARK: Per-page profiles (Settings › Advanced › Experimental)

  /// Puts pages on a profile of their own (`BrowserTab.profileID`): nil, or their workspace's profile, has them follow
  /// their workspace again. Pages that can't have one (`BrowserLibrary.takesPageProfiles`, favorites) are left as they
  /// are. Their loaded pages move to the new profile at once, a page off screen when it's next shown
  /// (`BrowserLibrary.onPageProfilesChange`). Not undoable, as a workspace's profile change isn't.
  public func setPageProfile(_ profileID: UUID?, for tabs: [BrowserTab]) {
    for tab in tabs {
      guard !tab.isFavorite, let ws = tab.workspace, BrowserLibrary.takesPageProfiles(ws) else { continue }
      let follows = profileID == nil || profileID == (ws.profileID ?? BrowserProfile.personalID)
      tab.profileID = follows ? nil : profileID
    }
  }

  /// "New Profile" in a page's Profile menu: a new profile named after the first page's site ("github.com"), else
  /// "Profile", which the pages move to. Never with an id used before.
  @discardableResult
  public func createProfile(forPages tabs: [BrowserTab]) -> BrowserProfile {
    let site = tabs.first?.url?.host().flatMap(BrowserProfile.site(from:))
    let profile = makeProfile(name: site ?? "Profile", color: nil, id: UUID())
    setPageProfile(profile.id, for: tabs)
    return profile
  }

  /// A page opened from `source` (a link opened as a page, a pop-up or Peek kept as one) loads in `source`'s own
  /// profile while it has one, so a sign-in pop-up and `window.opener` stay in one cookie jar. Before the page gets a
  /// browser of its own.
  public func inheritPageProfile(_ page: BrowserTab, from source: BrowserTab?) {
    guard let source, let own = library.ownProfileID(of: source), page.profileID == nil else { return }
    setPageProfile(own, for: [page])
  }

  private func makeProfile(name: String, color: ProfileColor?, id: UUID) -> BrowserProfile {
    let profile = BrowserProfile(id: id, name: BrowserProfile.uniqueName(name, avoiding: library.profiles.map(\.name)),
                                 color: color ?? ProfileColor.next(after: library.profiles.map(\.color)))
    library.addProfile(profile)
    return profile
  }

  /// An empty name keeps the old one; a name another profile has gets a number.
  public func renameProfile(_ id: UUID, to name: String) {
    guard var profile = library.profile(withID: id) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != profile.name else { return }
    profile.name = BrowserProfile.uniqueName(trimmed, avoiding: library.profiles.filter { $0.id != id }.map(\.name))
    library.updateProfile(profile)
  }

  public func setProfileColor(_ id: UUID, to color: ProfileColor) {
    guard var profile = library.profile(withID: id), profile.color != color else { return }
    profile.color = color
    library.updateProfile(profile)
  }

  /// The profile new workspaces get. Existing workspaces stay where they are.
  public func setDefaultProfile(_ id: UUID) {
    guard library.profile(withID: id) != nil else { return }
    library.defaultProfileID = id
  }

  /// Where a deleted profile's workspaces and favorites go: the default profile, Personal when it's the one deleted.
  public func profileTakingOver(from id: UUID) -> BrowserProfile {
    library.defaultProfileID == id ? library.personalProfile : library.defaultProfile
  }

  /// `deleteProfile` from Settings, once its open pages with unsaved changes said they may be left (`askBeforeLeaving`):
  /// its workspaces' and favorites', which open again in the profile taking over, and pages set to it on their own,
  /// which open again in their workspace's.
  public func deleteProfileAsking(_ id: UUID) {
    guard id != BrowserProfile.personalID, let profile = library.profile(withID: id) else { return }
    let ownPages = library.workspaces.flatMap(\.tabs).filter { library.ownProfileID(of: $0) == id }
    let pages = library.workspaces(onProfile: id).flatMap(\.tabs) + library.favorites(in: .profile(id)) + ownPages
    askBeforeLeaving(pages, .deleteProfile(name: profile.name)) { [weak self] in self?.deleteProfile(id) }
  }

  /// A workspace's Incognito switch (`editWorkspace(isPrivate:)`), once its open pages with unsaved changes, which open
  /// again in the other cookies, said they may be left (`askBeforeLeaving`). Stay leaves it as it was.
  public func setPrivateAsking(_ isPrivate: Bool, for ws: Workspace) {
    guard isPrivate != ws.isPrivate, !ws.isPlayground else { editWorkspace(ws, isPrivate: isPrivate, userInitiated: false); return }
    let cookies = isPrivate ? "Incognito" : library.profile(of: ws).name
    askBeforeLeaving(ws.tabs, .incognito(on: isPrivate, toProfile: cookies)) { [weak self, weak ws] in
      guard let self, let ws else { return }
      self.editWorkspace(ws, isPrivate: isPrivate, userInitiated: false)
    }
  }

  /// `setProfile` from a workspace's profile picker, once its open pages with unsaved changes, which open again in the
  /// new profile (not those set to a profile of their own), said they may be left (`askBeforeLeaving`). Stay leaves the
  /// workspace on its profile.
  public func setProfileAsking(_ profileID: UUID?, for ws: Workspace) {
    let target = library.profile(withID: profileID ?? BrowserProfile.personalID)
    guard let target, target.id != library.profile(of: ws).id else { setProfile(profileID, for: ws); return }
    let pages = ws.tabs.filter { library.ownProfileID(of: $0) == nil }
    askBeforeLeaving(pages, .changeProfile(toProfile: target.name)) { [weak self, weak ws] in
      guard let self, let ws else { return }
      self.setProfile(profileID, for: ws)
    }
  }

  /// Deletes a profile (never Personal; Preferences › Profiles asks first, it can't be undone). Its workspaces, open and
  /// archived (and incognito ones, whose profile it was for later), move to `profileTakingOver(from:)`, their open pages
  /// with them, and so do its favorites, as many as that set has room for. Then its data is deleted (cookies and cache at
  /// once, the rest of its folder at the next launch, `BrowserEngine.deleteProfileData`).
  public func deleteProfile(_ id: UUID) {
    guard id != BrowserProfile.personalID, let profile = library.profile(withID: id) else { return }
    let target = profileTakingOver(from: id)
    for ws in library.workspaces(onProfile: id) { setProfile(target.id, for: ws) }
    let targetScope = FavoriteScope(profileID: target.id)
    for tab in library.favorites(in: .profile(id)) {
      if library.activeFavorite === tab { leaveFavorite() }
      fx.unload(tab)
      sendFavoriteHome(tab)
      library.removeFavorite(tab)
      // The set taking them over keeps them up to the ceiling, not "Favorite rows": a deleted profile loses no favorite
      // a set can still hold.
      library.insertFavorite(tab, in: targetScope)
    }
    library.removeProfile(id)
    // Threads started on it keep their pages in Agents, now without sign-ins, as a missing profile would block browsing
    // until replaced: their open pages leave its cookie jar at once.
    // (`TabRuntime.ensureBrowser` makes none for them: they're unloaded, not opened again elsewhere.)
    if library.agentThreads.contains(where: { $0.sourceProfileID == id }), let hub = library.workspaces.first(where: \.isAgents) {
      fx.workspaceProfileDidChange(hub)
      fx.present(toast: .init(title: "Chats from \(profile.name) can't browse", subtitle: "Their pages in \(Workspace.agentsTitle) load nothing without its sign-ins.",
                              icon: "person.crop.circle.badge.exclamationmark", primary: true, showsUndo: false))
    }
    fx.deleteProfileData(profile.engineProfile)
  }
}
