import SwiftUI
import SwitchboardCore

/// Settings ▸ Self-driving: whether the view shows, the PostHog project, the reviewers whose reports it lists, the
/// flags filter's tags, and how to add the key.
struct SelfDrivingSetupView: View {
  /// The fields' text as the pane last loaded or saved it.
  struct Fields: Equatable {
    var enabled = false
    var projectId = ""
    /// One reviewer's user UUID per line.
    var reviewers = ""
    /// Separated by commas, as `IssueSetupView.text` writes them.
    var tags = ""

    init() {}

    init(_ list: SelfDrivingList) {
      enabled = list.enabled
      projectId = "\(list.projectId)"
      reviewers = list.reviewers.joined(separator: "\n")
      tags = IssueSetupView.text(list.tags)
    }
  }

  @EnvironmentObject var model: BoardModel
  @State private var fields = Fields()
  /// The values that the fields loaded, or nil before sbd's first answer. The pane can open before it.
  @State private var loaded: Fields?
  /// sbd's refusal of the last save.
  @State private var saveError: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Toggle("Show the Self-driving view", isOn: $fields.enabled)
      GroupBox("PostHog") {
        VStack(alignment: .leading, spacing: 6) {
          TextField("Project ID", text: $fields.projectId)
          Text("Reviewers' user UUIDs, one per line").font(.caption).foregroundStyle(.secondary)
          TextEditor(text: $fields.reviewers)
            .font(.system(.body, design: .monospaced))
            .frame(height: 64)
            .accessibilityLabel("Reviewers")
          TextField("Tags", text: $fields.tags, prompt: Text("Tags, separated by commas"))
          Text(
            "The view lists the reports that PostHog suggests for these reviewers. Its flags filter keeps the reports with one of these tags."
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        .padding(Spacing.xSmall)
      }
      HStack {
        if let problem = projectProblem ?? saveError {
          Text(problem).font(.caption).foregroundStyle(.red)
        }
        Spacer()
        Button("Save") { save() }
          .disabled(fields == loaded || projectProblem != nil)
          .keyboardShortcut(.defaultAction)
      }
      .announcesRefusal(saveError)
      GroupBox("API Key") { SelfDrivingKeySetup(list: model.selfDrivingList).padding(Spacing.xSmall) }
    }
    .padding(20)
    .frame(width: 600)
    .onAppear { reload() }
    // The Settings window keeps the pane between opens, so a change through `sb self-driving` shows in it.
    .onChange(of: model.selfDrivingList.map(Fields.init)) { reload() }
  }

  /// The rule that the project ID field breaks, shown before Save. sbd refuses an ID of 0 or less itself.
  private var projectProblem: String? {
    Int(fields.projectId.trimmingCharacters(in: .whitespaces)) == nil ? "The project ID is a whole number" : nil
  }

  /// Takes sbd's settings into the fields, unless the user has edited a field since the last load or save.
  private func reload() {
    guard let list = model.selfDrivingList, loaded == nil || fields == loaded else { return }
    loaded = Fields(list)
    fields = Fields(list)
  }

  private func save() {
    guard let projectId = Int(fields.projectId.trimmingCharacters(in: .whitespaces)) else { return }
    let saved = fields
    saveError = nil
    model.saveSelfDrivingSettings(
      enabled: saved.enabled, projectId: projectId, reviewers: Self.lines(saved.reviewers),
      tags: IssueSetupView.list(saved.tags, loaded: model.selfDrivingList?.tags)
    ) { error in
      guard let error else { return }
      saveError = error
      // A refusal leaves config.json as it was, so the loaded values go back to sbd's, and Save works again.
      loaded = model.selfDrivingList.map(Fields.init)
    }
    loaded = saved
  }

  /// The non-empty lines of a field, trimmed.
  static func lines(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
      !$0.isEmpty
    }
  }
}
