import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct AuditCommandTests {
  @Test func auditListsAQuestionThatAWaitHides() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "ask which one")
    try sbd.waitFor(s.id, "the question") { $0.state == .needsYou }
    #expect(try sbd.sb("audit") == "No findings in 1 session.\n")
    #expect(JSON.parse(try sbd.sb("audit", "--json"))?.array?.isEmpty == true)

    try sbd.sb("wait", s.id, "the deploy")
    try sbd.waitFor(s.id, "the wait") { $0.state == .waiting }
    let line = try sbd.sb("audit")
    #expect(line.hasPrefix("\(s.name) (\(s.id)): unanswered-question: asks "))
    let rows = try #require(JSON.parse(try sbd.sb("audit", "--json"))?.array)
    #expect(rows.count == 1)
    #expect(rows.first?["id"]?.string == s.id)
    #expect(rows.first?["findings"]?.array?.first?["check"]?.string == "unanswered-question")
  }
}
