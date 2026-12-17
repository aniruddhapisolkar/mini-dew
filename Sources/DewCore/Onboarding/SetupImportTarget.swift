/// The part of the setup preview (`SetupPreviewSpec`) an import row's data lands in (its badge marks it there).
public enum SetupImportTarget: Hashable, Sendable {
  case workspaces, pinnedPages, favorites, folders
}
