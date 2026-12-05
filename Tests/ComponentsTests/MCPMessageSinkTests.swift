import Foundation
import Testing

@testable import Components

struct MCPMessageSinkTests {
  @Test(arguments: [
    #"{"id":true,"method":"initialize"}"#,
    #"{"id":{},"method":"initialize"}"#,
    #"{"method":"initialize"}"#,
    #"{"id":1,"method":"resources/list"}"#,
    #"{"id":1,"method":["initialize"]}"#,
  ])
  func refusesInvalidOutgoingHeader(_ wire: String) {
    let sink = MCPMessageSink(.init())
    #expect(throws: MCPConnectionIssue.protocolError) { try sink.prepare(Data(wire.utf8)) }
  }

  @Test func initializationMatchesTheOutstandingID() throws {
    let sink = MCPMessageSink(.init())
    try prepareInitialize(sink)
    let reply = Data(
      #"{"jsonrpc":"2.0","id":9,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fixture","version":"1"}}}"#
        .utf8)
    #expect(throws: MCPConnectionIssue.protocolError) { try sink.admit(reply) }
    #expect(sink.failure == .protocolError)
    #expect(!sink.responsesAdmitted)
  }

  @Test func latchesTheFirstReceiveFailure() throws {
    var limits = MCPConnectionLimits()
    limits.receivedBytes = 8
    limits.stderrBytes = 3
    let sink = MCPMessageSink(limits)
    try sink.receiveBytes(8)
    try sink.receiveBytes(3, standardError: true)
    #expect(throws: MCPConnectionIssue.stderrLimit) {
      try sink.receiveBytes(1, standardError: true)
    }
    #expect(throws: MCPConnectionIssue.stderrLimit) { try sink.receiveBytes(1) }
    #expect(sink.closeAdmission() == .stderrLimit)
    let standardOutput = MCPMessageSink(limits)
    try standardOutput.receiveBytes(8)
    #expect(throws: MCPConnectionIssue.receiveLimit) { try standardOutput.receiveBytes(1) }
  }

  @Test func outgoingBytesIncludeFrameDelimiter() throws {
    let wire = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
    var limits = MCPConnectionLimits()
    limits.sentBytes = 2 * (wire.count + 1)
    let sink = MCPMessageSink(limits)
    for _ in 0..<2 { _ = try sink.prepare(wire) }
    #expect(throws: MCPConnectionIssue.sendLimit) { try sink.prepare(wire) }
  }

  @Test func frameAndQueueAdmission() async throws {
    var limits = MCPConnectionLimits()
    limits.frameBytes = 128
    limits.queueBytes = 128
    let oversized = MCPMessageSink(limits)
    #expect(throws: MCPConnectionIssue.messageLimit) {
      try oversized.admit(Data(repeating: 0x78, count: 129))
    }

    let full = MCPMessageSink(limits)
    let message = Data(#"{"jsonrpc":"2.0","method":"notifications/progress"}"#.utf8)
    try full.admit(message)
    #expect(throws: MCPConnectionIssue.queueLimit) { try full.admit(message) }
    var iterator = full.stream.makeAsyncIterator()
    #expect(try await iterator.next() == message)
    await #expect(throws: MCPConnectionIssue.queueLimit) { try await iterator.next() }
  }

  private func prepareInitialize(_ sink: MCPMessageSink) throws {
    _ = try sink.prepare(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8))
  }
}

struct MCPSSEParserTests {
  @Test(arguments: [1, 5, 64])
  func fragmentedFieldsAndCRLF(_ chunkSize: Int) throws {
    let wire = Array(
      "\u{feff}: comment\r\nevent: message\r\nid: 9\r\nretry: 12\r\ndata: one\r\ndata: two\r\n\r\ndata: three\n\n"
        .utf8)
    var parser = MCPSSEParser(limit: 64)
    var events: [MCPSSEParser.Event] = []
    for offset in stride(from: 0, to: wire.count, by: chunkSize) {
      try parser.feed(Data(wire[offset..<min(offset + chunkSize, wire.count)])) {
        events.append($0)
      }
    }
    #expect(events.map(\.name) == ["message", ""])
    #expect(events.map(\.data) == [Data("one\ntwo".utf8), Data("three".utf8)])
    #expect(events.map(\.id) == ["9", "9"])
    #expect(events.map(\.retry) == [0.012, 0.012])
    #expect(parser.lastID == "9")
  }

  @Test(arguments: ["unterminated", "aggregate"])
  func boundsLinesAndAccumulatedEventData(_ mode: String) throws {
    var parser = MCPSSEParser(limit: 12)
    var events = 0
    let emit: (MCPSSEParser.Event) -> Void = { _ in events += 1 }
    if mode == "aggregate" {
      try parser.feed(Data("data: first\n".utf8), emit: emit)
    }
    let overflow = mode == "aggregate" ? "data: second\n" : ":123456789012"
    #expect(throws: MCPConnectionIssue.messageLimit) {
      try parser.feed(Data(overflow.utf8), emit: emit)
    }
    #expect(events == 0)
  }
}
