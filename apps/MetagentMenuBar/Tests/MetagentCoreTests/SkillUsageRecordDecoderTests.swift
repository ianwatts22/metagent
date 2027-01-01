import Foundation
import XCTest
@testable import MetagentCore

final class SkillUsageRecordDecoderTests: XCTestCase {
    func testClaudeDiscoveryExcludesEvaluationAndToolOutputFiles() {
        func accepts(_ suffix: String) -> Bool {
            SkillUsageRecordDecoder.isClaudeSession("/projects/app/" + suffix, root: "/projects")
        }
        XCTAssertTrue(accepts("session.jsonl"))
        XCTAssertTrue(SkillUsageRecordDecoder.isClaudeSession(
            "/private/var/temp/projects/app/session.jsonl", root: "/var/temp/projects"
        ))
        XCTAssertTrue(accepts("session/subagents/agent-example.jsonl"))
        XCTAssertTrue(accepts("session/subagents/workflows/run/agent-example.jsonl"))
        XCTAssertFalse(accepts("session/evals/run/data.jsonl"))
        XCTAssertFalse(accepts("session/tool-results/session.jsonl"))
        XCTAssertFalse(accepts("session/evals/subagents/session.jsonl"))
    }

    func testClaudeNeedsMatchingSuccessfulResultAndIgnoresMentions() throws {
        let root = try makeTemporaryRoot(prefix: "claude-usage").resolvingSymlinksInPath()
        try writeSkillFixture(at: root.appendingPathComponent(".agents/skills/demo"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".claude"), withDestinationURL: root.appendingPathComponent(".agents")
        )
        var state = UsageSourceState()
        var cache: [String: ParsedSkillIdentity] = [:]
        var events: [ParsedUsageEvent] = []
        func parse(_ role: String, _ blocks: [[String: Any]]) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "sessionId": "example", "timestamp": "2026-12-01T00:00:00Z",
                "type": role, "cwd": root.path, "message": ["content": blocks]
            ])
            SkillUsageRecordDecoder().parseClaudeLine(
                data, sourcePath: "example.jsonl", state: &state, localRoot: root.path,
                identityCache: &cache, events: &events
            )
        }
        let path = ".agents/skills/demo/SKILL.md"
        try parse("assistant", [
            ["type": "text", "text": "cat " + path],
            ["type": "tool_use", "name": "Skill", "id": "direct", "input": ["skill": "demo"]],
            ["type": "tool_use", "name": "Skill", "id": "unknown", "input": ["skill": "../demo"]],
            ["type": "tool_use", "name": "Read", "id": "failed", "input": ["file_path": path]],
            ["type": "tool_use", "name": "Bash", "id": "skipped", "input": ["command": "false && cat " + path + "; true"]],
            ["type": "tool_use", "name": "Bash", "id": "bash", "input": ["command": "cat " + path]]
        ])
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(state.pendingEvents.count, 4)
        try parse("user", [
            ["type": "tool_result", "tool_use_id": "direct"],
            ["type": "tool_result", "tool_use_id": "direct"],
            ["type": "tool_result", "tool_use_id": "unknown"],
            ["type": "tool_result", "tool_use_id": "failed", "is_error": true],
            ["type": "tool_result", "tool_use_id": "skipped", "content": ""],
            ["type": "tool_result", "tool_use_id": "bash", "content": "name: demo"]
        ])
        XCTAssertEqual(events.map(\.callID), ["direct", "bash"])
        XCTAssertEqual(events.map(\.claudeTool), ["Skill", "Bash"])
        let nested = root.appendingPathComponent("nested project")
        try writeSkillFixture(at: nested.appendingPathComponent(".agents/skills/demo"))
        try parse("assistant", [
            ["type": "tool_use", "name": "Bash", "id": "nested", "input": ["command": "cd 'nested project' && cat " + path]]
        ])
        try parse("user", [
            ["type": "tool_result", "tool_use_id": "nested", "content": "name: demo"]
        ])
        XCTAssertEqual(events.last?.cwd, nested.path)
        XCTAssertEqual(events.last?.skill.canonicalPath, nested.appendingPathComponent(".agents/skills/demo").path)
        try parse("assistant", [
            ["type": "tool_use", "name": "Bash", "id": "parent",
             "input": ["command": "cd 'nested project' && cat ../" + path]],
            ["type": "tool_use", "name": "Read", "id": "escape", "input": ["file_path": "../" + path]],
            ["type": "tool_use", "name": "Read", "id": "link", "input": ["file_path": ".claude/../" + path]],
            ["type": "tool_use", "name": "Read", "id": "protected", "input": ["file_path": "Library/CloudStorage/../../" + path]]
        ])
        XCTAssertEqual(Set(state.pendingEvents.keys), ["parent"])
        try parse("user", [["type": "tool_result", "tool_use_id": "parent", "content": "name: demo"]])
        XCTAssertEqual(events.last?.skill.canonicalPath, root.appendingPathComponent(".agents/skills/demo").path)
        try writeSkillFixture(at: root.appendingPathComponent(".agents/skills/other"), name: "demo")
        try parse("assistant", [
            ["type": "tool_use", "name": "Bash", "id": "pair",
             "input": ["command": "cat " + path + " .agents/skills/other/SKILL.md"]]
        ])
        try parse("user", [
            ["type": "tool_result", "tool_use_id": "pair", "content": "name: demo\nname: demo"]
        ])
        let pair = events.filter { $0.callID == "pair" }
        XCTAssertEqual(pair.count, 2)
        XCTAssertEqual(Set(pair.map(\.skill.id)).count, 1)
        XCTAssertEqual(Set(pair.map(\.id)).count, 2)
        XCTAssertEqual(state.coverageStartedAt, "2026-12-01T00:00:00Z")
        XCTAssertTrue(state.pendingEvents.isEmpty)
    }

    func testPendingReadSurvivesDecoderInstancesWithoutAdvancingCursor() throws {
        let root = try makeTemporaryRoot(prefix: "metagent-record-decoder")
        try writeSkillFixture(at: root.appendingPathComponent(".agents/skills/demo"))
        var state = UsageSourceState()
        state.offset = 2_048
        state.fileSize = 8_192
        state.fileIdentity = "source-identity"
        state.prefixFingerprint = "source-fingerprint"
        var cache: [String: ParsedSkillIdentity] = [:]
        var events: [ParsedUsageEvent] = []
        var runs: [ParsedAgentRun] = []
        let source = root.appendingPathComponent("session.jsonl").path

        func decode(_ type: String, _ payload: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": type, "timestamp": "2026-10-01T10:00:00Z", "payload": payload
            ])
            // A refresh continuation uses a fresh decoder with checkpointed state.
            SkillUsageRecordDecoder().parseLine(
                data, lineOffset: state.offset, sourcePath: source, state: &state,
                identityCache: &cache, events: &events, runs: &runs
            )
        }

        try decode("session_meta", ["id": "session", "cwd": root.path, "thread_source": "user"])
        try decode("turn_context", ["turn_id": "turn"])
        try decode("response_item", [
            "type": "function_call", "name": "exec_command", "call_id": "read",
            "arguments": ["cmd": "cat .agents/skills/demo/SKILL.md"]
        ])
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(state.pendingEvents["read"]?.count, 1)

        try decode("response_item", [
            "type": "function_call_output", "call_id": "read",
            "output": "---\nname: demo\ndescription: fixture\n---"
        ])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.sessionID, "session")
        XCTAssertEqual(events.first?.turnID, "turn")
        XCTAssertEqual(events.first?.cwd, root.path)
        XCTAssertEqual(events.first?.skill.name, "demo")
        XCTAssertTrue(state.pendingEvents.isEmpty)
        XCTAssertTrue(runs.isEmpty)
        XCTAssertEqual(state.offset, 2_048)
        XCTAssertEqual(state.fileSize, 8_192)
        XCTAssertEqual(state.fileIdentity, "source-identity")
        XCTAssertEqual(state.prefixFingerprint, "source-fingerprint")
    }

    func testIrrelevantAndMalformedRecordsDoNotMutateSession() {
        var state = UsageSourceState()
        state.sessionID = "existing-session"
        state.offset = 100
        var cache: [String: ParsedSkillIdentity] = [:]
        var events: [ParsedUsageEvent] = []
        var runs: [ParsedAgentRun] = []
        for record in ["not JSON", #"{"type":"event_msg","payload":{"type":"token_count"}}"#, "SKILL.md not JSON"] {
            SkillUsageRecordDecoder().parseLine(
                Data(record.utf8), lineOffset: 100, sourcePath: "/tmp/session.jsonl",
                state: &state, identityCache: &cache, events: &events, runs: &runs
            )
        }
        XCTAssertEqual(state.sessionID, "existing-session")
        XCTAssertEqual(state.offset, 100)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(runs.isEmpty)
        XCTAssertTrue(cache.isEmpty)
    }

    func testSharedOutputConfirmationPreservesUnicodeQuotesAndPartialReadEvidence() throws {
        let names = ["demo", "CAFÉ 東京", "literal.+[x]"]
        func confirmed(_ output: String) throws -> [String] {
            var state = UsageSourceState()
            state.pendingEvents["read"] = names.map { name in
                ParsedUsageEvent(
                    id: name, skill: ParsedSkillIdentity(
                        id: name, name: name, confirmationName: name,
                        canonicalPath: "/fixture/\(name)", scope: "project"
                    ), occurredAt: "2026-10-01T10:00:00Z", sessionID: "fixture",
                    turnID: "turn", cwd: "/fixture", sourcePath: "/fixture/session.jsonl", callID: "read"
                )
            }
            let record = try JSONSerialization.data(withJSONObject: [
                "type": "response_item", "payload": [
                    "type": "function_call_output", "call_id": "read", "output": output
                ]
            ])
            var cache: [String: ParsedSkillIdentity] = [:]
            var events: [ParsedUsageEvent] = []
            var runs: [ParsedAgentRun] = []
            SkillUsageRecordDecoder().parseLine(
                record, lineOffset: 0, sourcePath: "/fixture/session.jsonl", state: &state,
                identityCache: &cache, events: &events, runs: &runs
            )
            XCTAssertTrue(state.pendingEvents.isEmpty)
            return events.map(\.skill.name)
        }
        XCTAssertEqual(try confirmed("9: name: 'café 東京'\n"), ["CAFÉ 東京"])
        XCTAssertEqual(try confirmed("name: wrong\nname: \"literal.+[x]\"\n"), ["literal.+[x]"])
        XCTAssertEqual(try confirmed("name:\n 'demo'\n"), ["demo"])
        XCTAssertEqual(try confirmed("Output:\nScript completed\nWall time: 1s\npartial body"), names)
        XCTAssertEqual(try confirmed("name: wrong"), [])
        XCTAssertEqual(try confirmed("Script failed\npartial body"), [])
    }
}
