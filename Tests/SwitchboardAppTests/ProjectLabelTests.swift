import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Whether `text` holds the word "group", "groups", or "ungrouped" in any case.
private func namesGroup(_ text: String) -> Bool {
  text.lowercased().split { !$0.isLetter }.contains { ["group", "groups", "ungrouped"].contains($0) }
}

/// The app's words for a named set of sessions say "project". Swift identifiers and stored keys keep "group".
@MainActor
@Suite struct ProjectLabels {
  @Test func theProjectLaneKindIsTitledProject() {
    #expect(BoardLanes.group.title == "Project")
  }

  @Test func theRepoLaneKindKeepsItsTitle() {
    #expect(BoardLanes.repo.title == "Repo")
  }

  @Test func theGroupScopeNamesTheProjectFilter() {
    #expect(SessionFilter.Scope.groups.filterName == "the project filter")
  }

  @Test(arguments: [
    (SessionFilter.Scope.orgs, "orgs"), (.groups, "projects"), (.both, "orgs and projects"),
  ])
  func eachScopeNamesWhatItSelects(_ scope: SessionFilter.Scope, _ selection: String) {
    #expect(scope.selection == selection)
  }

  @Test func theFilterBarNamesTheProjectFilter() {
    #expect(FilterBar.text(hidden: 3, scope: .groups) == "3 sessions hidden by the project filter")
  }

  @Test func theHidesAllTitleNamesTheProjectFilter() {
    #expect(FilterHidesAll.title(scope: .groups) == "The project filter hides every session")
  }

  @Test func aDoneSessionTheProjectFilterHidesSaysSo() {
    #expect(BoardModel.hiddenReason(.groups) == "hidden by the project filter")
  }

  @Test func aDoneSessionBeforeSbdListsProjectsSaysSo() {
    #expect(BoardModel.unlistedGroupsReason == "sbd hasn't listed the projects yet")
  }

  @Test func deletingAProjectNamesTheNoProjectLane() {
    #expect(GroupDeletion.message(group("g1", ["s1", "s2"]), hasChat: false).contains(BoardRows.ungroupedTitle))
  }

  @Test func theStartChatHelpNamesTheProject() {
    #expect(ChatButtonText(.none, lastMessageAt: nil).help == "Start a chat that manages this project's sessions")
  }

  @Test func theUnlinkHelpNamesTheProject() {
    #expect(BoardModel.unlinkHelp.contains("Its project, account, and waits stay."))
  }

  @Test func theProjectAccountMoveMessageNamesTheProject() {
    let message = GroupAccountMenu.moveMessage([needsItem("a")])

    #expect(message.contains("Sessions that join the project later move too."), "\(message)")
  }

  @Test func theLinkRowOfAProjectsOwnLinkNamesTheProject() {
    var project = group("g1", [])
    project.links = [ExternalLink(id: "l1", title: "RFC", url: "https://example.com/rfc", by: .you, t: 0)]

    #expect(LinkRows(group: project, liveSessions: [:], now: 0).rows.map(\.ownerName) == ["project"])
  }
}

/// ⇧⌘G and ⇧⌘N bind through the menu item's title, so the shortcut table and the menu must name the same title.
@Suite struct ProjectShortcutTitles {
  @Test func theNewProjectMenuItemFindsTheNewGroupEntry() {
    #expect(AppShortcut.entry(menuTitle: "New Project") == .newGroup)
  }

  /// The menu no longer shows "New Group", so a leftover claim on it would leave ⇧⌘G unbound.
  @Test func theOldNewGroupTitleFindsNoEntry() {
    #expect(AppShortcut.entry(menuTitle: "New Group") == nil)
  }

  @Test(arguments: ["New Session in Project…", "New Session in Flags…"])
  func theNewSessionInProjectItemFindsItsEntry(_ title: String) {
    #expect(AppShortcut.entry(menuTitle: title) == .newSessionInGroup)
  }

  @Test(arguments: [
    (AppShortcut.newGroup, "New project"), (.newSessionInGroup, "New session in the selected project"),
    (.filterSessions, "Filter sessions by org or project"),
  ])
  func theOverlayNamesTheProject(_ entry: AppShortcut, _ title: String) {
    #expect(entry.title == title)
  }

  @Test(arguments: AppShortcut.allCases)
  func noShortcutTitleSaysGroup(_ entry: AppShortcut) {
    #expect(!namesGroup(entry.title), "\(entry.title)")
    #expect(!entry.menuTitles.contains(where: namesGroup), "\(entry.menuTitles)")
  }
}

/// The few view labels a hosted view exposes without a window on screen.
@MainActor
@Suite struct ProjectLabelViews {
  func labels(_ hosted: HostedView) -> [String] { hosted.elements.map(\.label) }

  @Test func theNewProjectButtonSaysNewProject() {
    let hosted = HostedView(NewGroupRow().environmentObject(offlineModel()))

    #expect(labels(hosted).contains { $0.contains("New Project") }, "\(labels(hosted))")
  }

  @Test func theNewProjectNameFieldIsLabeledForAProject() {
    let model = offlineModel()
    model.namingGroup = true

    let hosted = HostedView(NewGroupRow().environmentObject(model))

    #expect(labels(hosted).contains("New project name"), "\(labels(hosted))")
  }
}

/// Names that bin/test-gui, UserDefaults, and sbd read stay "group", so the rename leaves stored settings working.
@MainActor
@Suite struct ProjectRenameKeepsStoredKeys {
  @Test func theProjectLaneKindKeepsItsStoredRawValue() {
    #expect(BoardLanes.group.rawValue == "group")
  }

  @Test func theLaneSettingKeepsItsKey() {
    #expect(BoardLanes.storageKey == "boardLanes")
  }

  @Test func theProjectFilterSettingKeepsItsKey() {
    #expect(BoardModel.groupFilterKey == "groupFilter")
  }
}
