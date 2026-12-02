import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// One case of a parameterized test, described by the name of the test it stands for.
struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let value: Value

  init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

/// Waits long enough for main-actor work that a finished call queued, or for a request that should not come. A
/// result that should be dropped shows no change to wait for, so these tests wait a fixed time.
@MainActor func pause() async { try? await Task.sleep(nanoseconds: 200_000_000) }

@MainActor
func inboxModel(focus: String) -> BoardModel {
  let model = appliedModel([needsItem("a"), needsItem("b"), needsItem("c")])
  model.send = { _, _ in .null }
  model.show(.inbox)
  model.inboxFocus = focus
  return model
}

/// A PostHog session, a haacked one, and another PostHog one, under All Orgs.
@MainActor
func twoOrgs() -> BoardModel {
  let model = orgFilterModel(OrgFilter())
  model.apply(
    .success([
      orgSession("ph1", "PostHog/posthog"), orgSession("hk", "haacked/switchboard"),
      orgSession("ph2", "PostHog/posthog-js"),
    ]), followups: nil)
  return model
}

/// The sidebar as "state: id, >child" lines.
@MainActor
func shown(_ model: BoardModel) -> [String] {
  model.sidebarGroups.map { group in
    "\(group.state): " + group.rows.map { String(repeating: ">", count: $0.depth) + $0.id }.joined(separator: ",")
  }
}

func ofKind(_ kind: SessionKind, live: Bool = true) -> SessionSummary {
  var s = needsItem("s1")
  s.kind = kind
  s.live = live
  return s
}

func named(_ s: SessionSummary, _ name: String) -> SessionSummary {
  var s = s
  s.name = name
  return s
}

func group(_ id: String, _ sessions: [String]) -> GroupSummary {
  GroupSummary(SessionGroup(id: id, name: id, created: 0), sessions: sessions)
}

/// The segment whose text reads `text`, from `segments`.
func segment(
  reading text: String, _ segments: [InlineText.Segment], sourceLocation: SourceLocation = #_sourceLocation
) throws -> InlineText.Segment {
  try #require(
    segments.first { String($0.text.characters) == text }, "segments: \(segments.map(\.text))",
    sourceLocation: sourceLocation)
}

func referents(_ segments: [InlineText.Segment]) -> [Referent] { segments.compactMap(\.reference?.referent) }

func caption(_ schedule: Schedule, _ session: SessionSummary = freeSession) -> ScheduleCaption {
  ScheduleCaption(schedule, session: session, now: scheduleNow)
}

@MainActor
func theme(_ mode: Mode) -> TerminalTheme { TerminalTheme(appearance: mode.appearance) }
