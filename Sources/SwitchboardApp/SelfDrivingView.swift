import AppKit
import SwiftUI
import SwitchboardCore

/// PostHog's self-driving inbox reports for the configured teams, with the current report's summary and Run on the
/// right.
struct SelfDrivingView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    VStack(spacing: 0) {
      if let list = model.selfDrivingList { SelfDrivingBanner(list: list) }
      content
    }
    .onAppear { model.refreshSelfDriving(olderThan: 60) }
  }

  @ViewBuilder private var content: some View {
    if let list = model.selfDrivingList, list.polledAt != nil || list.error != nil {
      if let error = list.error, error.code != .other, list.reports.isEmpty {
        ScrollView {
          SelfDrivingKeySetup(list: list).frame(maxWidth: 520).padding(24)
        }
        .frame(maxWidth: .infinity)
      } else {
        // Each render filters and sorts the reports once.
        let reports = model.shownReports
        ListDetailSplit(widthKey: "listWidth.selfDriving") {
          VStack(spacing: 0) {
            SelfDrivingListHeader(list: list, count: reports.count)
            Divider()
            if reports.isEmpty { NoReports(list: list) } else { ReportRows(reports: reports) }
          }
        } detail: {
          if let report = model.currentReport {
            ReportDetail(report: report).id(report.id)
          } else {
            Text("Pick a report").foregroundStyle(.secondary)
          }
        }
      }
    } else {
      ReportSkeleton()
    }
  }
}

/// The last read's error. The list below keeps the reports from the last good read.
private struct SelfDrivingBanner: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList

  var body: some View {
    if let error = list.error {
      if error.code == .other {
        WarningBanner(error.message) { Button("Retry") { model.refreshSelfDriving(olderThan: 0) } }
      } else if !list.reports.isEmpty {
        WarningBanner(error.message) { Button("Set Up Key…") { model.openSettings(.selfDriving) } }
      }
    }
  }
}

/// The title, the counts, the read's progress, the flags filter, refresh, and the link to PostHog's inbox.
private struct SelfDrivingListHeader: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList
  let count: Int

  var body: some View {
    let urgent = model.urgentReportCount
    HStack(spacing: 6) {
      Text("Self-driving").font(.headline)
      if count > 0 { Text("\(count)").monospacedDigit().foregroundStyle(.secondary) }
      if urgent > 0 {
        Text("\(urgent)").monospacedDigit().pill(.red, filled: true)
          .help("\(urgent) of the shown reports are P0 or P1")
          .accessibilityLabel("\(urgent) P0 or P1")
      }
      Spacer(minLength: 4)
      if list.reading { ProgressView().controlSize(.small).accessibilityLabel("Reading the reports") }
      Toggle("flags", isOn: $model.selfDrivingFlagsOnly)
        .toggleStyle(.button)
        .controlSize(.small)
        .help("Show only the reports tagged \(list.tags.joined(separator: ", "))")
      Button {
        model.refreshSelfDriving(olderThan: 0)
      } label: {
        Image(systemName: "arrow.clockwise")
      }
      .buttonStyle(.borderless)
      .disabled(list.reading)
      .help("Read the reports from PostHog again")
      .accessibilityLabel("Refresh")
      if let url = URL(string: list.inboxURL) {
        Link(destination: url) { Image(systemName: "arrow.up.right.square") }
          .help("Open the inbox in PostHog")
          .accessibilityLabel("Open the inbox in PostHog")
      }
    }
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, 8)
  }
}

/// The rows. j and k move around the ends, and ↓ and ↑ stop at them. Return does nothing, because a Run makes a
/// cloud task, so it takes a click on Run in PostHog.
private struct ReportRows: View {
  @EnvironmentObject var model: BoardModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var focused: Bool
  let reports: [InboxReport]

  var body: some View {
    let current = model.currentReport?.id
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          ForEach(reports) { report in
            ReportRow(report: report, current: report.id == current).id(report.id)
              .simultaneousGesture(TapGesture().onEnded { focused = true })
          }
        }
        .padding(.vertical, 6)
      }
      .listKeys(.selfDriving, $focused, model: model) {
        model.moveReport(by: $0, wrap: $1)
      } open: {
      }
      .onChange(of: model.reportJumps) {
        if let id = model.currentReport?.id { proxy.scrollTo(id, reduceMotion: reduceMotion) }
      }
    }
  }
}

private struct ReportRow: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport
  let current: Bool

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      PriorityBadge(priority: report.priority)
      VStack(alignment: .leading, spacing: 2) {
        Text(report.title)
          .fontWeight(.medium)
          .foregroundStyle(report.isSuggestedReviewer ? .primary : .secondary)
          .lineLimit(2)
        Text(([report.repoSlug] + [report.createdMs.map { ago($0) }]).compactMap { $0 }.joined(separator: " · "))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .listRowChrome(current: current)
    .onTapGesture { model.reportFocus = report.id }
    .help(
      ([report.summaryLead] + [report.tags.isEmpty ? nil : report.tags.joined(separator: ", ")]).compactMap { $0 }
        .joined(separator: "\n\n")
    )
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(current ? .isSelected : [])
  }
}

/// A report's priority on a tint of its color: P0 and P1 red, P2 yellow, P3 blue, and P4 or none gray. The text stays
/// primary, because yellow text is hard to read on a light background.
private struct PriorityBadge: View {
  let priority: String?

  var body: some View {
    Text(priority ?? "P?")
      .monospacedDigit()
      .pill(Self.color(priority), plainText: true)
      .accessibilityLabel(priority.map { "Priority \($0)" } ?? "No priority")
  }

  static func color(_ priority: String?) -> Color {
    switch priority {
    case "P0", "P1": .red
    case "P2": .yellow
    case "P3": .blue
    default: .secondary
    }
  }
}

/// The current report: its header, its summary as Markdown, who claimed it, and the footer with Run.
private struct ReportDetail: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport

  var body: some View {
    let detail = model.reportDetails[report.id]
    let loaded = try? detail?.get()
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          PriorityBadge(priority: report.priority)
          Text(SelfDriving.plainTitle(report.title)).font(.title3.bold()).textSelection(.enabled)
        }
        Text(verbatim: facts(loaded).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        if !report.tags.isEmpty {
          Text(verbatim: report.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        }
        if let loaded, let claim = Self.claim(loaded) {
          HStack(spacing: 8) {
            Text(claim)
            if let pr = loaded.implementationPRURL, let url = URL(string: pr) {
              Link("Pull Request", destination: url)
            }
          }
          .font(.caption)
        }
      }
      .padding(12)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          if case .failure(let error) = detail {
            Text(error.description).font(.caption).foregroundStyle(.red).textSelection(.enabled)
          }
          if let loaded, !loaded.summary.isEmpty {
            MarkdownView(text: loaded.summary)
          } else if let lead = report.summaryLead, !lead.isEmpty {
            Text(lead).textSelection(.enabled)
          }
          if detail == nil { ProgressView().controlSize(.small).accessibilityLabel("Loading the report") }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      ReportFooter(report: report).padding(12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .task(id: report.id) { model.loadReport(report.id) }
  }

  private func facts(_ detail: InboxReportDetail?) -> [String] {
    var parts = [report.repoSlug, report.createdMs.map { ago($0) }].compactMap { $0 }
    if let n = detail?.signalCount { parts.append(n == 1 ? "1 signal" : "\(n) signals") }
    return parts
  }

  /// The line that says who works on a claimed report, or nil for an unclaimed one.
  static func claim(_ detail: InboxReportDetail) -> String? {
    guard let state = detail.workState, state != "unclaimed" else { return nil }
    let who = detail.assignee.map { "Claimed by \($0)" } ?? "Claimed"
    return "\(who) · \(state.replacingOccurrences(of: "_", with: " "))"
  }
}

/// Open in PostHog, and Run in PostHog with its state: Starting…, Open run once the task exists, or sbd's refusal.
private struct ReportFooter: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport

  var body: some View {
    let run = model.reportRuns[report.id]
    VStack(alignment: .trailing, spacing: 6) {
      HStack(spacing: 8) {
        if let url = URL(string: report.posthogURL) {
          Button("Open in PostHog") { NSWorkspace.shared.open(url) }
        }
        Spacer()
        switch run {
        case .started(let started):
          if let url = URL(string: started.taskURL) {
            Button("Open Run") { NSWorkspace.shared.open(url) }
              .buttonStyle(.borderedProminent)
              .help("Open the cloud task that the run started")
          }
        case .starting:
          ProgressView().controlSize(.small)
          Button("Starting…") {}.disabled(true)
        case .failed, nil:
          if model.showsRun(for: report.id) {
            Button("Run in PostHog") { model.runReport(report) }
              .buttonStyle(.borderedProminent)
              .help("Start PostHog's cloud agent on the report. Each run makes a new cloud task")
          }
        }
      }
      if let message = run?.message {
        Text(message)
          .font(.caption)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .announcesRefusal(run?.message)
  }
}

/// The empty list: no report to work on, or none with the filter's tags.
private struct NoReports: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList

  var body: some View {
    let hidden = list.reports.count
    VStack(spacing: 8) {
      Text("No reports to work on.").font(.headline)
      if let polled = list.polledAt { Text("Read \(ago(polled)) ago.").foregroundStyle(.secondary) }
      if model.selfDrivingFlagsOnly, hidden > 0 {
        Text(
          hidden == 1 ? "1 report has none of the filter's tags." : "\(hidden) reports have none of the filter's tags."
        )
        .foregroundStyle(.secondary)
        Button("Show All") { model.selfDrivingFlagsOnly = false }
      }
    }
    .multilineTextAlignment(.center)
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Rows of placeholder text while the first read of the reports runs.
private struct ReportSkeleton: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(0..<6, id: \.self) { _ in
        VStack(alignment: .leading, spacing: 4) {
          Text("P1 A self-driving report's title").fontWeight(.medium)
          Text("owner/name · 2d").font(.caption)
        }
      }
    }
    .redacted(reason: .placeholder)
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, 16)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .accessibilityLabel("Loading reports")
  }
}

/// How to give sbd a PostHog key: where to make it, its scopes, and the command that adds it to the login Keychain.
/// The list's empty state and Settings ▸ Self-driving show it.
struct SelfDrivingKeySetup: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(Self.status(list)).font(.headline)
      if let error = list?.error, error.code != .noKey {
        Text(error.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if let url = URL(string: SelfDriving.keyURL(appURL: list?.appURL ?? SelfDrivingSettings().appURL)) {
        HStack(spacing: 4) {
          Text("1. Make a personal API key in PostHog.")
          Link("Open API Keys", destination: url)
        }
      }
      Text("2. Give it these scopes from “AI & context management tools”: \(SelfDriving.keyScopes).")
      Text("3. Run this command in Terminal and paste the key when it asks. It stores the key in your login Keychain.")
      HStack(spacing: 8) {
        Text(verbatim: SelfDriving.keyCommand)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
        Spacer(minLength: 0)
        Button("Copy Command") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(SelfDriving.keyCommand, forType: .string)
        }
      }
      .padding(8)
      .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
      Text("A new scope can take about 2 minutes to work.").font(.caption).foregroundStyle(.secondary)
      Button("Try Again") { model.refreshSelfDriving(olderThan: 0) }
        .disabled(list?.reading ?? true)
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  /// What the last read says about the key.
  static func status(_ list: SelfDrivingList?) -> String {
    guard let list else { return "sbd hasn't answered yet." }
    switch list.error?.code {
    case .noKey: return "The login Keychain has no PostHog key."
    case .refused: return "PostHog refused the key."
    case .scope: return "The PostHog key is missing a scope."
    case .other: return "The last read of PostHog failed."
    case nil: return list.polledAt == nil ? "sbd hasn't read PostHog yet." : "The key works."
    }
  }
}
