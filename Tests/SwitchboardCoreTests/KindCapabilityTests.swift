import Testing

@testable import SwitchboardCore

/// A behavior that a session's kind decides, with the kinds that had it before each call site read a property of
/// `SessionKind`. The holders are data and not computed from the properties.
enum KindCapability: String, CaseIterable, Sendable {
  case handsWaitsToOperator, mayArmActions, getsChildDigest, tracksContextSize, recordsSpawnedChildren
  case hasConversationFields, addsScriptSchedulesDirectly, receivesOperatorItems, mayRequestMCPServers
  case spansAllProjects, listedBySbLs

  var holders: Set<SessionKind> {
    switch self {
    case .handsWaitsToOperator, .tracksContextSize, .recordsSpawnedChildren, .addsScriptSchedulesDirectly,
      .receivesOperatorItems, .mayRequestMCPServers:
      [.manager]
    case .mayArmActions, .spansAllProjects: [.manager, .operator]
    case .getsChildDigest, .listedBySbLs: [.work, .manager, .chat]
    case .hasConversationFields: [.manager, .chat]
    }
  }

  func answer(_ kind: SessionKind) -> Bool {
    switch self {
    case .handsWaitsToOperator: kind.handsWaitsToOperator
    case .mayArmActions: kind.mayArmActions
    case .getsChildDigest: kind.getsChildDigest
    case .tracksContextSize: kind.tracksContextSize
    case .recordsSpawnedChildren: kind.recordsSpawnedChildren
    case .hasConversationFields: kind.hasConversationFields
    case .addsScriptSchedulesDirectly: kind.addsScriptSchedulesDirectly
    case .receivesOperatorItems: kind.receivesOperatorItems
    case .mayRequestMCPServers: kind.mayRequestMCPServers
    case .spansAllProjects: kind.spansAllProjects
    case .listedBySbLs: kind.listedBySbLs
    }
  }
}

struct CapabilityRow: CustomTestStringConvertible, Sendable {
  var kind: SessionKind
  var capability: KindCapability
  var testDescription: String { "\(kind.rawValue), \(capability.rawValue)" }
}

/// One row for each kind and capability. `everyKind` stops compiling when a kind is added, and the switches above stop
/// compiling when a capability is added.
let kindCapabilityTable = KindCapability.allCases.flatMap { capability in
  everyKind.map { CapabilityRow(kind: $0, capability: capability) }
}

@Suite struct KindCapabilityTests {
  @Test(arguments: kindCapabilityTable)
  func eachKindGivesTheTablesAnswer(_ row: CapabilityRow) {
    #expect(row.capability.answer(row.kind) == row.capability.holders.contains(row.kind))
  }
}
