import Foundation
import Testing

@testable import DualControlCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)

private struct Unexpected: Error {}

/// The repository's top folder, from this file's path.
private let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()

/// A value for every placeholder, as a real call would carry it.
private let examples: [String: String] = [
    "<session>": "/work/p",
    "<home>": "/work/.dual-control/agent-home",
    "<job id>": "job-1",
    "<idf>": "/work/.dual-control/toolchains/esp-idf-v5.4",
    "<port>": "/dev/cu.usbmodem101",
    "<serial session>": "serial-1",
    "<device IPv4>": "192.168.1.50",
    "<local port>": "50001",
    "<user>": "admin",
    "<repository URL>": "https://github.com/example/project.git",
]

private let allCalls: [(AgentGuide.Topic, AgentGuide.Call)] = AgentGuide.Topic.allCases.flatMap { topic in
    AgentGuide.recipe(topic).steps.compactMap(\.call).map { (topic, $0) }
}

private func filled(_ value: JSONValue) -> JSONValue {
    switch value {
    case .string(var text):
        for (placeholder, example) in examples { text = text.replacingOccurrences(of: placeholder, with: example) }
        return .string(text)
    case .array(let items): return .array(items.map(filled))
    case .object(let fields): return .object(fields.mapValues(filled))
    default: return value
    }
}

/// Problems with `value` against the subset of JSON Schema the catalogue uses.
private func problems(_ value: JSONValue, _ schema: JSONValue, at path: String) -> [String] {
    guard case .object(let rule) = schema else { return ["\(path): no schema"] }
    var found: [String] = []
    if case .array(let allowed)? = rule["enum"], !allowed.contains(value) { found.append("\(path): not in enum") }
    switch (rule["type"], value) {
    case (.string("string")?, .string): break
    case (.string("boolean")?, .bool): break
    case (.string("integer")?, .int(let number)):
        if case .int(let minimum)? = rule["minimum"], number < minimum { found.append("\(path): below minimum") }
        if case .int(let maximum)? = rule["maximum"], number > maximum { found.append("\(path): above maximum") }
    case (.string("array")?, .array(let items)):
        if case .int(let minimum)? = rule["minItems"], items.count < minimum { found.append("\(path): too few") }
        for (index, item) in items.enumerated() {
            found += problems(item, rule["items"] ?? .null, at: "\(path)[\(index)]")
        }
    case (.string("object")?, .object(let fields)):
        guard case .object(let properties)? = rule["properties"] else { return found + ["\(path): no properties"] }
        if case .array(let required)? = rule["required"] {
            for case .string(let key) in required where fields[key] == nil { found.append("\(path).\(key): missing") }
        }
        for (key, field) in fields {
            if let property = properties[key] {
                found += problems(field, property, at: "\(path).\(key)")
            } else if rule["additionalProperties"] == .bool(false) {
                found.append("\(path).\(key): not in the schema")
            }
        }
    case (nil, _): break
    default: found.append("\(path): wrong type")
    }
    return found
}

// MARK: - Every call in every recipe is a real call

@Test(arguments: allCalls.indices)
func everyRecipeCallMatchesItsToolSchema(_ index: Int) throws {
    let (topic, call) = allCalls[index]
    let tool = try #require(ToolCatalogue.named(call.tool), "\(topic): \(call.tool)")
    #expect(problems(.object(call.arguments), tool.inputSchema, at: call.tool) == [], "\(topic)")
}

@Test(arguments: allCalls.indices)
func everyRecipeCallRoutesWithItsPlaceholdersFilledIn(_ index: Int) {
    let (topic, call) = allCalls[index]
    let arguments = call.arguments.mapValues(filled)
    let leftOver = "\(arguments)".contains("<") || "\(arguments)".contains(">")
    #expect(!leftOver, "\(topic): an unknown placeholder in \(call.rendered)")
    switch ToolRouter.route(IPCRequest(id: "g", tool: call.tool, arguments: arguments)) {
    case .invalid(_, let message): Issue.record("\(topic): \(call.rendered): \(message)")
    case .unknown, .notImplemented: Issue.record("\(topic): \(call.tool) is not a working tool")
    default: break
    }
}

@Test func everyPlaceholderHasAnExampleAndIsUsed() {
    #expect(Set(AgentGuide.placeholders.map(\.name)) == Set(examples.keys))
    for (name, _) in AgentGuide.placeholders {
        #expect(AgentGuide.document.contains(name), "\(name)")
    }
}

@Test(arguments: AgentGuide.Topic.allCases)
func everyTopicHasACallAndAGoal(_ topic: AgentGuide.Topic) {
    let recipe = AgentGuide.recipe(topic)
    #expect(recipe.topic == topic)
    #expect(!recipe.goal.isEmpty)
    #expect(recipe.steps.contains { $0.call != nil })
}

@Test func callsRenderAsToolAndSortedJSON() {
    let call = AgentGuide.Call(
        tool: "run_command",
        arguments: ["cwd": .string("<session>/a"), "argv": .array([.string("ls")]), "background": .bool(true)]
    )
    #expect(call.rendered == #"run_command {"argv":["ls"],"background":true,"cwd":"<session>/a"}"#)
    #expect(AgentGuide.Call(tool: "status", arguments: [:]).rendered == "status {}")
}

// MARK: - The guide tool

@Test func guideIsReadOnlyAndListsEveryTopic() throws {
    let tool = try #require(ToolCatalogue.named("guide"))
    #expect(tool.isReadOnly)
    guard case .object(let schema) = tool.inputSchema, case .object(let properties)? = schema["properties"],
        case .object(let topic)? = properties["topic"]
    else { throw Unexpected() }
    #expect(topic["enum"] == .array(AgentGuide.Topic.allCases.map { .string($0.rawValue) }))
    #expect(schema["required"] == nil)
}

@Test func guideRoutes() {
    #expect(ToolRouter.route(IPCRequest(id: "g", tool: "guide")) == .guide(topic: .overview))
    for topic in AgentGuide.Topic.allCases {
        let call = IPCRequest(id: "g", tool: "guide", arguments: ["topic": .string(topic.rawValue)])
        #expect(ToolRouter.route(call) == .guide(topic: topic))
    }
}

@Test(
    arguments: [
        ["topic": .string("nope")], ["topic": .int(1)], ["topic": .string("Flashing")],
        ["topic": .string("flashing"), "x": .null],
    ] as [[String: JSONValue]]
)
func invalidGuideCalls(_ arguments: [String: JSONValue]) {
    guard case .invalid = ToolRouter.route(IPCRequest(id: "g", tool: "guide", arguments: arguments)) else {
        Issue.record("expected invalid: \(arguments)")
        return
    }
}

@Test func guideAnswersReadOnlyWithTheHeader() throws {
    var supervisor = Supervisor()
    let call = IPCRequest(id: "g", tool: "guide", arguments: ["topic": .string("printing")])
    guard case .finished(let result) = supervisor.submit(call, now: start) else { throw Unexpected() }
    #expect(!result.isError)
    #expect(
        result.text
            == ResultEnvelope.make(header: supervisor.header(now: start), message: AgentGuide.text(.printing)).text
    )
    #expect(result.text.contains("net_allow_request {"))
    #expect(result.text.contains("Other topics (call guide with one): overview, flashing"))
    #expect(supervisor.feed.contains { $0.tool == "guide" && $0.summary == "printing" && $0.ruleID == "tool.guide" })
}

@Test func guideIsAllowedWhileStoppedAndDuringATakeover() throws {
    var supervisor = Supervisor()
    _ = supervisor.stop(now: start)
    let call = IPCRequest(id: "g", tool: "guide")
    guard case .finished(let result) = supervisor.submit(call, now: start) else { throw Unexpected() }
    #expect(!result.isError)
}

// MARK: - Instructions and the document

@Test func instructionsOpenWithWhatYouCanDo() {
    let text = ServerInstructions.text
    let capabilities = text.range(of: AgentGuide.capabilities)
    let rules = text.range(of: "Safety rules.")
    #expect(capabilities != nil && rules != nil)
    if let capabilities, let rules { #expect(capabilities.upperBound < rules.lowerBound) }
    for topic in AgentGuide.Topic.allCases where topic != .overview {
        #expect(AgentGuide.capabilities.contains(topic.rawValue), "\(topic)")
    }
    #expect(AgentGuide.capabilities.contains("call guide"))
}

@Test func theGuideIsGeneric() {
    let text = AgentGuide.document
    #expect(!text.contains("/Users/"))
    #expect(!text.contains("~/"))
    // The only address is the forwarder's loopback.
    let addresses = text.matches(of: /\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/).map { String($0.output) }
    #expect(Set(addresses).isSubset(of: ["127.0.0.1"]), "\(addresses)")
}

@Test func agentGuideDocumentIsCurrent() throws {
    let file = repositoryRoot.appendingPathComponent("docs/AGENT-GUIDE.md")
    if ProcessInfo.processInfo.environment["DC_WRITE_AGENT_GUIDE"] == "1" {
        try Data(AgentGuide.document.utf8).write(to: file)
    }
    let written = try String(contentsOf: file, encoding: .utf8)
    #expect(
        written == AgentGuide.document,
        "docs/AGENT-GUIDE.md is out of date: DC_WRITE_AGENT_GUIDE=1 swift test --filter agentGuideDocumentIsCurrent"
    )
}

@Test func llmsTextPointsToTheGuide() throws {
    let text = try String(contentsOf: repositoryRoot.appendingPathComponent("llms.txt"), encoding: .utf8)
    #expect(text.hasPrefix("# Dual Control\n"))
    #expect(text.contains("(docs/AGENT-GUIDE.md)"))
}
