import Foundation

/// The JSON-RPC messages that an MCP client sends during the handshake and a tool call, and the text of a tool
/// result. sbd's clients of PostHog's MCP endpoint and of `docket mcp` use them.
public enum MCPClient {
  /// The params of `initialize`: the protocol version that `MCPToolServer` speaks, and sbd as the client.
  public static let initializeParams: JSON = [
    "protocolVersion": .string(MCPToolServer.protocolVersion), "capabilities": [:],
    "clientInfo": ["name": "sbd", "version": "1"],
  ]

  /// The notification that a client sends after the answer to `initialize`.
  public static let initialized: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized"]

  public static func request(id: Int, method: String, params: JSON) -> JSON {
    ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params]
  }

  /// The params of a `tools/call` of `name`.
  public static func toolCall(name: String, arguments: JSON) -> JSON {
    ["name": .string(name), "arguments": arguments]
  }

  /// The text blocks of a tool result, joined by newlines.
  public static func text(of result: JSON) -> String {
    (result["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
  }
}
