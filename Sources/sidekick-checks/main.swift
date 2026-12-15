// Plain checks for SidekickCore. No windows, no network, no real claude: the session checks run
// scripts/fake-claude. Prints one line per failure and a summary line last.
import Foundation
import SidekickCore

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var passed = 0

func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition {
        passed += 1
    } else {
        failures += 1
        let extra = detail()
        print("FAIL \(name)\(extra.isEmpty ? "" : ": \(extra)")")
    }
}

/// Spins the main run loop until `done` is true or `timeout` passes.
@MainActor
func wait(_ timeout: TimeInterval = 5, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while !done() && Date() < end {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return done()
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let fake = root.appendingPathComponent("scripts/fake-claude")

// MARK: Stream parser

do {
    var parser = StreamParser()
    let lines = """
    {"type":"system","subtype":"hook_started","session_id":"s"}
    {"type":"system","subtype":"init","cwd":"/x","session_id":"s"}
    {"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"SUB"}},"parent_tool_use_id":"toolu_9"}
    {"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","name":"Read","input":{}}},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"file_path\\": \\"/a/b/Mind.md\\"}"}},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_stop","index":1},"parent_tool_use_id":null}
    {"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"World"}},"parent_tool_use_id":null}
    {"duration_api_ms":3435,"type":"result","subtype":"success","is_error":false,"result":"Hello\\n\\nWorld","session_id":"s"}

    """
    // Feed in awkward chunks to prove partial lines are kept.
    let data = Data(lines.utf8)
    var events: [StreamEvent] = []
    var offset = 0
    while offset < data.count {
        let end = min(offset + 37, data.count)
        events += parser.feed(data[offset..<end])
        offset = end
    }
    let texts = events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
    check(texts == "Hello\n\nWorld", "parser joins text and breaks after a tool", texts.debugDescription)
    check(!texts.contains("SUB"), "parser drops subagent text")
    check(events.contains(.tool(name: "Read", detail: "Mind.md")), "parser reports the tool with its file name", "\(events)")
    check(events.filter { $0 == .ready }.count == 2, "parser reports ready for system lines")
    check(events.last == .done(isError: false, text: "Hello\n\nWorld"), "parser reads the result line", "\(String(describing: events.last))")

    var p2 = StreamParser()
    let interrupted = p2.feed(Data(#"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null}"#.utf8 + [0x0A]))
    check(interrupted == [.done(isError: true, text: nil)], "parser reads an interrupted result")
    check(p2.feed(Data("not json\n{}\n".utf8)).isEmpty, "parser ignores junk lines")
}

check(ModelName.display("claude-sonnet-5-5") == "Sonnet 5.5", "model name for Sonnet 5.5")
check(ModelName.display("claude-haiku-4-5-20251001") == "Haiku 4.5", "model name drops the date")
check(ModelName.display("claude-fable-5-1") == "Fable 5.1", "model name for Fable")
check(ModelName.display("gpt-x") == "gpt-x", "unknown ids pass through")
do {
    var parser = StreamParser()
    let start = parser.feed(Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"model":"claude-opus-5-5","content":[]}},"parent_tool_use_id":null}"#.utf8 + [0x0A]))
    check(start == [.model("claude-opus-5-5")], "parser reports the answering model")
}
check(ToolLabel.label(name: "WebSearch", detail: "swift 6") == "Searching the web: swift 6", "tool label for web search")
check(ToolLabel.label(name: "Bash", detail: "rm -rf x") == "Running a command", "tool label hides commands")
check(ToolLabel.label(name: "mcp__claude_ai_Linear__list_issues", detail: nil) == "Using claude", "tool label for MCP", ToolLabel.label(name: "mcp__claude_ai_Linear__list_issues", detail: nil))

// MARK: Command

do {
    let config = ClaudeConfig(executable: URL(fileURLWithPath: "/bin/claude"), workingDirectory: URL(fileURLWithPath: "/tmp"), model: "sonnet", effort: "low")
    let args = config.arguments
    check(args.first == "-p", "args start with -p")
    check(args.contains("--no-session-persistence"), "args keep nothing on disk")
    check(args.contains("--include-partial-messages"), "args stream partial text")
    check(zip(args, args.dropFirst()).contains { $0 == "--model" && $1 == "sonnet" }, "args pass the model")
    check(zip(args, args.dropFirst()).contains { $0 == "--effort" && $1 == "low" }, "args pass the effort")
    check(!ClaudeConfig(executable: config.executable, workingDirectory: config.workingDirectory, model: "", effort: "").arguments.contains("--model"), "empty model uses the user's default")
    check(zip(args, args.dropFirst()).contains { $0 == "--append-system-prompt" && $1.contains("answer first") }, "args append the quick-answer prompt")
    let message = String(decoding: ClaudeConfig.userMessage("hi \"there\"\nnext"), as: UTF8.self)
    check(message.hasSuffix("\n") && message.filter { $0 == "\n" }.count == 1, "user message is one line")
    let decoded = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
    check(((decoded?["message"] as? [String: Any])?["content"] as? String) == "hi \"there\"\nnext", "user message round trips")
}

// MARK: Locator and environment

do {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sidekick-checks-\(getpid())")
    try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("bin"), withIntermediateDirectories: true)
    let bin = tmp.appendingPathComponent("bin/claude")
    FileManager.default.createFile(atPath: bin.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    check(ClaudeLocator.find(environment: ["PATH": tmp.appendingPathComponent("bin").path], home: tmp.path) == bin, "locator finds claude on PATH")
    check(ClaudeLocator.find(environment: ["PATH": "/nonexistent"], home: tmp.path) == nil || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/claude") || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/claude"), "locator returns nil when there is no claude")
    check(ClaudeLocator.find(environment: ["SIDEKICK_CLAUDE_PATH": bin.path, "PATH": ""], home: "/nowhere") == bin, "locator honors the override")
    try? FileManager.default.removeItem(at: tmp)

    var raw = Data("Last login: junk\nwelcome\n".utf8)
    raw.append(Data("__SIDEKICK_ENV_START__".utf8)); raw.append(0)
    raw.append(Data("PATH=/a:/b".utf8)); raw.append(0)
    raw.append(Data("TOKEN=x=y".utf8)); raw.append(0)
    raw.append(Data("SHLVL=2".utf8)); raw.append(0)
    let env = ShellEnvironment.parse(raw)
    check(env["PATH"] == "/a:/b" && env["TOKEN"] == "x=y" && env["SHLVL"] == nil, "shell env parses after the marker", "\(env)")
    let path = ShellEnvironment.withFallbackPath(["PATH": "/a"], home: "/h")["PATH"] ?? ""
    check(path.hasPrefix("/a:") && path.contains("/h/.local/bin") && path.contains("/opt/homebrew/bin"), "fallback PATH adds tool folders", path)
    let live = ShellEnvironment.load(timeout: 8)
    check(live["HOME"] != nil && (live["PATH"] ?? "").contains("/usr/bin") && ShellEnvironment.lastFallbackReason == nil,
          "login shell env loads", ShellEnvironment.lastFallbackReason ?? "")

    // A shell that never finishes, and one that leaves a job holding the pipe: both must return fast.
    let tmpShell = FileManager.default.temporaryDirectory.appendingPathComponent("sidekick-shell-\(getpid())")
    FileManager.default.createFile(atPath: tmpShell.path, contents: Data("#!/bin/sh\ntrap '' TERM\nsleep 30\n".utf8), attributes: [.posixPermissions: 0o755])
    var t0 = Date()
    let hung = ShellEnvironment.load(base: ["SHELL": tmpShell.path, "PATH": "/usr/bin"], timeout: 0.5)
    check(Date().timeIntervalSince(t0) < 2 && hung["PATH"]?.contains("/opt/homebrew/bin") == true && ShellEnvironment.lastFallbackReason != nil,
          "a hung shell falls back fast", ShellEnvironment.lastFallbackReason ?? "")
    FileManager.default.createFile(atPath: tmpShell.path, contents: Data("#!/bin/sh\n(sleep 30 &)\nprintf '%s\\0' __SIDEKICK_ENV_START__; printf 'FOO=bar\\0'\n".utf8), attributes: [.posixPermissions: 0o755])
    t0 = Date()
    let held = ShellEnvironment.load(base: ["SHELL": tmpShell.path], timeout: 3)
    check(Date().timeIntervalSince(t0) < 1.5 && held["FOO"] == "bar", "a background job holding the pipe does not block", "\(Date().timeIntervalSince(t0))s \(held["FOO"] ?? "nil")")
    try? FileManager.default.removeItem(at: tmpShell)
}

// MARK: Markdown

do {
    let blocks = Markdown.blocks("""
    The answer is **42**.

    Worth knowing:
    - one
    - two
      wrapped
      - nested
    - [x] done
    - [ ] open
    1. first
    2. second

    ```swift
    let x = 1
    ```
    | a | b |
    | --- | --- |
    # Big
    > quoted
    """)
    check(blocks.first == .paragraph("The answer is **42**."), "markdown paragraph", "\(blocks)")
    check(blocks.contains(.list([
        ListItem(level: 0, marker: .bullet, text: "one"),
        ListItem(level: 0, marker: .bullet, text: "two wrapped"),
        ListItem(level: 1, marker: .bullet, text: "nested"),
        ListItem(level: 0, marker: .task(done: true), text: "done"),
        ListItem(level: 0, marker: .task(done: false), text: "open"),
        ListItem(level: 0, marker: .number(1), text: "first"),
        ListItem(level: 0, marker: .number(2), text: "second"),
    ])), "markdown lists: wrapped, nested, tasks, numbered", "\(blocks)")
    check(blocks.contains(.code(language: "swift", text: "let x = 1")), "markdown code block")
    check(blocks.contains(.table([["a", "b"]])), "markdown table drops the rule line", "\(blocks)")
    check(blocks.contains(.heading(level: 1, text: "Big")), "markdown heading")
    check(blocks.last == .quote([.paragraph("quoted")]), "markdown quote", "\(String(describing: blocks.last))")
    check(Markdown.blocks("```\nopen fence") == [.code(language: "", text: "open fence")], "markdown keeps an unclosed fence while streaming")
    check(Markdown.blocks("#hashtag") == [.paragraph("#hashtag")], "markdown needs a space after #")
    check(Markdown.blocks("| x | y |\n|:--|--:|\n| 1 | 2 |") == [.table([["x", "y"], ["1", "2"]])], "markdown table rows")

    // The cases from Jonni's "every markdown format" test.
    check(Markdown.blocks("Setext one\n=====\nSetext two\n-----") == [.heading(level: 1, text: "Setext one"), .heading(level: 2, text: "Setext two")], "setext headings")
    check(Markdown.blocks("text\n\n---") == [.paragraph("text"), .rule], "a rule after a blank line stays a rule")
    check(Markdown.blocks("> outer\n> > inner") == [.quote([.paragraph("outer"), .quote([.paragraph("inner")])])], "nested quotes", "\(Markdown.blocks("> outer\n> > inner"))")
    check(Markdown.blocks("> [!WARNING]\n> Careful.") == [.callout(kind: .warning, blocks: [.paragraph("Careful.")])], "GitHub alert", "\(Markdown.blocks("> [!WARNING]\n> Careful."))")
    check(Markdown.blocks("Intro\n\n    indented code\n    more") == [.paragraph("Intro"), .code(language: "", text: "indented code\nmore")], "indented code block")
    check(Markdown.blocks("Term\n: Meaning") == [.definition(term: "Term", definitions: ["Meaning"])], "definition list")
    check(Markdown.blocks("$$\n\\frac{1}{2}\n$$") == [.math("\\frac{1}{2}")], "math block")
    let details = Markdown.blocks("<details>\n<summary>More</summary>\n\nHidden **text**.\n</details>")
    check(details == [.details(summary: "More", blocks: [.paragraph("Hidden **text**.")])], "details block", "\(details)")
    let refs = Markdown.blocks("See [Docs][docs] and [docs].\n\n[docs]: https://resend.com/docs")
    check(refs == [.paragraph("See [Docs](https://resend.com/docs) and [docs](https://resend.com/docs).")], "reference links resolve, the definition hides", "\(refs)")
    let notes = Markdown.blocks("Claim[^1].\n\n[^1]: Source.")
    check(notes == [.paragraph("Claim\(InlineMark.sup.wrap("1")).") , .footnotes([Footnote(id: "1", text: "Source.")])], "footnotes", "\(notes)")
    check(Markdown.inline("![logo](https://x.y/a.png)") == "[🖼 logo](https://x.y/a.png)", "images become links")
    check(Markdown.inline("<u>u</u> <mark>m</mark> H<sub>2</sub>O x<sup>2</sup> <kbd>⌘</kbd> <b>b</b> <i>i</i>")
          == "\(InlineMark.underline.wrap("u")) \(InlineMark.highlight.wrap("m")) H\(InlineMark.sub.wrap("2"))O x\(InlineMark.sup.wrap("2")) \(InlineMark.key.wrap("⌘")) **b** *i*",
          "inline HTML tags", Markdown.inline("<u>u</u> <b>b</b>"))
    check(Markdown.inline("`<u>keep</u>` <u>x</u>") == "`<u>keep</u>` \(InlineMark.underline.wrap("x"))", "code spans are not rewritten")
    check(Markdown.inline("Math: $e^{i\\pi} + 1 = 0$") == "Math: \(InlineMark.math.wrap("e\(InlineMark.sup.wrap("iπ")) + 1 = 0"))", "inline math", Markdown.inline("Math: $e^{i\\pi} + 1 = 0$"))
    check(Markdown.inline("costs $5 and $10") == "costs $5 and $10", "dollar amounts are not math")
    check(Markdown.inline("Ship it :rocket: :nope:") == "Ship it 🚀 :nope:", "emoji codes")
    check(Markdown.prettyMath("\\sum_{n=1}^{\\infty} \\frac{1}{n^2}") == "∑\(InlineMark.sub.wrap("n=1"))\(InlineMark.sup.wrap("∞")) 1/n\(InlineMark.sup.wrap("2"))", "pretty math block", Markdown.prettyMath("\\sum_{n=1}^{\\infty} \\frac{1}{n^2}"))
    check(Markdown.prettyMath("\\frac{a+b}{2}") == "(a+b)/2", "fractions keep parentheses only when needed")
    check(Markdown.blocks("Text[^1].\n\n---\n\n[^1]: Note.").contains(.rule) == false, "no rule right before footnotes")
    // Streaming parse: every prefix of a real answer parses the same as the whole text would, settled.
    // Each sample streams one character at a time; the settled part must only grow.
    func streamsLikeFullParse(_ sample: String) -> (matches: Bool, settled: [Int]) {
        let streamer = StreamingMarkdown()
        var matches = true
        var settled: [Int] = []
        var cut = sample.startIndex
        while cut < sample.endIndex {
            cut = sample.index(after: cut)
            let prefix = String(sample[..<cut])
            let streamed = streamer.blocks(prefix)
            settled.append(streamer.settledLength)
            // Block boundaries can differ mid-line; compare at line ends, which is what settles.
            if prefix.hasSuffix("\n") && streamed != Markdown.blocks(prefix) { matches = false; print("FAIL streaming prefix: \(prefix.debugDescription)") }
        }
        if streamer.blocks(sample) != Markdown.blocks(sample) { matches = false; print("FAIL streaming whole: \(sample.debugDescription)") }
        return (matches && settled == settled.sorted(), settled)
    }
    let sample = "Answer first.\n\nWorth knowing:\n- one\n- two\n  wrapped\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\n| a | b |\n| - | - |\n| 1 | 2 |\n\n> quote\n\nDone."
    check(streamsLikeFullParse(sample).matches, "streaming parse matches a full parse at every line end")
    let longList = "Intro.\n\n" + (0..<150).map { "- item \($0) of the long list" }.joined(separator: "\n") + "\n"
    let long = streamsLikeFullParse(longList)
    check(long.matches, "streaming a 150 item list matches a full parse at every line end")
    check((long.settled.last ?? 0) > longList.utf8.count - 60, "a long list settles item by item", "settled \(long.settled.last ?? 0) of \(longList.utf8.count)")
    let lists = [
        "- a\n  - b\n    - c\n- d\n  wrapped\n- e\n    - f\n- g\n1. one\n2. two\n   - under\n3. three\n",
        "- a\n- b\nA paragraph right after.\n\n- c\n- d\n\nAnother paragraph.\n",
        "- loose a\n\n- loose b\n\n  more of b\n\n- loose c\n\n\n- after two blanks\n",
        "  - starts indented\n- flush\n  - deeper\n- flush again\n   - three spaces\n",
        "- a\n- b\n```\ncode\n```\n- c\n- d\n# Heading\n- e\n- f\n> quote\n- g\n",
        "- a\n- b\n\n    indented\n- c\n\n---\n\n* star\n* star two\n+ plus\n",
        "- a\n- b\n$$\n- in math\n- more math\n$$\n- c\n- d\n",
        "- a\n<details>\n- inside\n- inside two\n</details>\n- c\n- d\n",
    ]
    for (n, text) in lists.enumerated() {
        check(streamsLikeFullParse(text).matches, "streaming nested and mixed lists \(n + 1) match a full parse")
    }

    // Row 4: numbered lists can start past 999, up to 9 digits.
    check(Markdown.blocks("1284. a\n1285. b") == [.list([ListItem(level: 0, marker: .number(1284), text: "a"), ListItem(level: 0, marker: .number(1285), text: "b")])],
          "a numbered list can start at 1284", "\(Markdown.blocks("1284. a\n1285. b"))")
    check(Markdown.blocks("1234567890. not a list") == [.paragraph("1234567890. not a list")], "a 10 digit number is not a list")

    // Row 6: unclosed markers hide while streaming, and only then.
    func streamed(_ text: String) -> [MarkdownBlock] { StreamingMarkdown().blocks(text, streaming: true) }
    check(streamed("Tokyo is **16 hou") == [.paragraph("Tokyo is 16 hou")], "an unclosed ** hides while streaming", "\(streamed("Tokyo is **16 hou"))")
    check(streamed("Tokyo is **16 hours*") == [.paragraph("Tokyo is 16 hours")], "half of a closing ** hides too", "\(streamed("Tokyo is **16 hours*"))")
    check(streamed("Tokyo is **16 hours**") == [.paragraph("Tokyo is **16 hours**")], "a closed ** stays while streaming")
    check(StreamingMarkdown().blocks("Tokyo is **16 hours**") == Markdown.blocks("Tokyo is **16 hours**") && Markdown.blocks("Tokyo is **16 hou") == [.paragraph("Tokyo is **16 hou")],
          "a finished answer parses unchanged")
    check(streamed("Run `swift bu") == [.paragraph("Run swift bu")], "an unclosed backtick hides while streaming")
    check(streamed("Run `swift build` now") == [.paragraph("Run `swift build` now")], "a closed code span stays")
    check(streamed("Was ~~wrong") == [.paragraph("Was wrong")], "an unclosed ~~ hides while streaming")
    check(streamed("**Done** and ~~old~~ and **new") == [.paragraph("**Done** and ~~old~~ and new")], "only the last unmatched marker goes")
    check(streamed("Use `a ** b` and **bo") == [.paragraph("Use `a ** b` and bo")], "a ** inside a code span is left alone", "\(streamed("Use `a ** b` and **bo"))")
    check(streamed("Text\n\n```\nlet x = a ** b\n") == [.paragraph("Text"), .code(language: "", text: "let x = a ** b\n")], "a ** inside a fence is left alone", "\(streamed("Text\n\n```\nlet x = a ** b\n"))")
    check(streamed("- one **a**\n- two **b") == [.list([ListItem(level: 0, marker: .bullet, text: "one **a**"), ListItem(level: 0, marker: .bullet, text: "two b")])],
          "the last list item hides its unclosed **")
    check(streamed("Say \\*\\* twice") == [.paragraph("Say \\*\\* twice")], "escaped stars stay")

    // Timing without windows: the shape of fake-claude's WORST_BIG (100 paragraphs of 30 words, then a
    // 150 item list), parsed at every 12 character prefix the way it streams. Prints the slowest call per part.
    let paragraphs = (0..<100).map { i in "Paragraph \(i): " + (0..<30).map { "word\(i)-\($0)" }.joined(separator: " ") }
    let worstBig = paragraphs.joined(separator: "\n\n") + "\n\n" + (0..<150).map { "- item \($0) of the long list" }.joined(separator: "\n")
    let listStart = worstBig.utf8.count - (worstBig.components(separatedBy: "\n\n").last ?? "").utf8.count
    let timed = StreamingMarkdown()
    var slowestParagraph = Duration.zero, slowestList = Duration.zero
    var offset = 12
    while true {
        let prefix = String(decoding: worstBig.utf8.prefix(offset), as: UTF8.self)
        let clock = ContinuousClock()
        let took = clock.measure { _ = timed.blocks(prefix, streaming: true) }
        if offset <= listStart { slowestParagraph = max(slowestParagraph, took) } else { slowestList = max(slowestList, took) }
        if offset >= worstBig.utf8.count { break }
        offset = min(offset + 12, worstBig.utf8.count)
    }
    func ms(_ d: Duration) -> String { String(format: "%.2f ms", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
    print("markdown timing: worst-big slowest call \(ms(slowestParagraph)) in the paragraphs, \(ms(slowestList)) in the list")
    check(timed.blocks(worstBig) == Markdown.blocks(worstBig), "streaming parse of worst-big matches a full parse")

    // Odd streamed input must not hang or crash.
    for odd in ["<details>", "<details", "text\n<DETAILS open", "> [!NOTE]", "[^", "$$", "|", "- [", "1.", "   ", "```", "[a]: ", "<summary>x", "* * *", "\\"] {
        _ = Markdown.blocks(odd)
    }
    check(true, "odd partial input parses")
}

// MARK: Spring

do {
    var x = SpringValue(0, spring: .arrive)
    x.target = 100
    var peak = 0.0
    var frames = 0
    while !x.isSettled && frames < 600 { x.step(1.0 / 120); peak = max(peak, x.value); frames += 1 }
    check(x.value == 100, "arrive spring settles on target")
    check(peak > 100.05 && peak < 103, "arrive spring overshoots a hint", "peak \(peak)")
    check(Double(frames) / 120 < 0.8, "arrive spring settles within 0.8 s", "\(Double(frames) / 120)")

    var y = SpringValue(0, spring: .leave)
    y.target = 100
    var over = 0.0
    for _ in 0..<240 { y.step(1.0 / 120); over = max(over, y.value - 100) }
    check(over <= 0.05, "leave spring does not overshoot", "\(over)")

    // The close must not feel more abrupt than the open. The card slides 492 pt (card, edge gap, 40 pt
    // margin) and is gone from the screen after 452 pt, while the open is in motion until it settles.
    func seconds(_ spring: Spring, until done: (SpringValue) -> Bool) -> Double {
        var s = SpringValue(0, spring: spring)
        s.target = 492
        var t = 0.0
        while !done(s) && t < 2 { s.step(1.0 / 240); t += 1.0 / 240 }
        return t
    }
    let opening = seconds(.arrive) { abs($0.value - 492) < 1 && abs($0.velocity) < 20 }
    let closing = seconds(.leave) { $0.value > 452 }
    print("spring timing: open in motion \(String(format: "%.3f", opening)) s, close on screen \(String(format: "%.3f", closing)) s")
    check(closing >= 0.75 * opening && closing <= opening, "close stays on screen nearly as long as the open moves", "open \(opening) close \(closing)")

    // Interrupt: reverse mid-flight. The value must not jump, and velocity carries over.
    var z = SpringValue(0, spring: .arrive)
    z.target = 100
    for _ in 0..<12 { z.step(1.0 / 120) }
    let before = z.value, velocity = z.velocity
    z.target = 0
    z.step(1.0 / 120)
    check(abs(z.value - before) < 5 && velocity > 0, "a reversed spring continues from where it was", "\(before) -> \(z.value)")

    var slow = SpringValue(0, spring: .grow)
    slow.target = 50
    slow.step(0.5)  // a very late frame must not explode
    check(slow.value.isFinite && abs(slow.value) < 200, "spring is stable on a late frame", "\(slow.value)")
}

// MARK: History drag and idle collapse

do {
    check(HistoryDrag.rubberband(0) == 0, "rubber band at rest")
    let small = HistoryDrag.rubberband(20), big = HistoryDrag.rubberband(600)
    check(small > 9 && small < 11.5, "rubber band starts at about half the pull", "\(small)")
    check(big < 300 && big > 100, "rubber band resists far out", "\(big)")
    check(HistoryDrag.rubberband(-50) == -HistoryDrag.rubberband(50), "rubber band is symmetric")
    check(HistoryDrag.outcome(translation: 60, velocity: 0, isOpen: false) == .open, "a long pull opens")
    check(HistoryDrag.outcome(translation: 12, velocity: 0, isOpen: false) == .stay, "a short pull springs back")
    check(HistoryDrag.outcome(translation: 12, velocity: 400, isOpen: false) == .open, "a short flick down opens")
    check(HistoryDrag.outcome(translation: 30, velocity: -900, isOpen: false) == .stay, "a pull flicked back stays shut")
    check(HistoryDrag.outcome(translation: 18, velocity: 95, isOpen: false) == .stay, "a gentle short pull stays shut")
    check(HistoryDrag.outcome(translation: -60, velocity: 0, isOpen: true) == .close, "a push up closes")
    check(HistoryDrag.outcome(translation: 80, velocity: 0, isOpen: true) == .stay, "pulling an open history keeps it open")
    let now = Date()
    check(!IdleCollapse.isDue(lastActivity: nil, now: now), "no activity yet: nothing to collapse")
    check(!IdleCollapse.isDue(lastActivity: now.addingTimeInterval(-179), now: now), "under 3 minutes: history stays")
    check(IdleCollapse.isDue(lastActivity: now.addingTimeInterval(-180), now: now), "3 minutes idle: empty field")
}

// MARK: Daily reset

do {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }
    check(!DailyReset.isDue(sessionStart: at(5, 9), now: at(5, 23), calendar: calendar), "same day: no reset")
    check(!DailyReset.isDue(sessionStart: at(5, 9), now: at(6, 4, 59), calendar: calendar), "before 5 AM next day: no reset")
    check(DailyReset.isDue(sessionStart: at(5, 9), now: at(6, 5), calendar: calendar), "5 AM next day: reset")
    check(DailyReset.isDue(sessionStart: at(6, 4, 59), now: at(6, 5, 1), calendar: calendar), "started 4:59, reset at 5:00")
    check(!DailyReset.isDue(sessionStart: at(6, 5, 1), now: at(6, 23), calendar: calendar), "started 5:01 lasts the day")
    check(DailyReset.isDue(sessionStart: at(1, 12), now: at(5, 12), calendar: calendar), "days later: reset")

    // Session expiry settings.
    check(SessionExpiry.daily.isDue(sessionStart: at(5, 9), lastActivity: at(6, 4), now: at(6, 5), calendar: calendar), "daily: resets at 5 AM even if active at 4")
    check(!SessionExpiry.never.isDue(sessionStart: at(1, 9), lastActivity: at(1, 9), now: at(30, 9), calendar: calendar), "never: no reset after weeks")
    check(!SessionExpiry.idle1h.isDue(sessionStart: at(5, 9), lastActivity: at(5, 12), now: at(5, 12, 59), calendar: calendar), "1 hour idle: 59 minutes keeps it")
    check(SessionExpiry.idle1h.isDue(sessionStart: at(5, 9), lastActivity: at(5, 12), now: at(5, 13), calendar: calendar), "1 hour idle: an hour ends it")
    check(!SessionExpiry.idle4h.isDue(sessionStart: at(5, 9), lastActivity: at(6, 2), now: at(6, 5), calendar: calendar), "4 hours idle: crossing 5 AM alone keeps it")
    check(SessionExpiry.idle15m.isDue(sessionStart: at(5, 9), lastActivity: nil, now: at(5, 9, 15), calendar: calendar), "15 minutes idle: counts from the start with no activity")
    check(SessionExpiry.allCases.map(\.rawValue) == ["daily", "15m", "1h", "4h", "never"], "expiry raw values are stable")
}

// MARK: Preferences

do {
    let name = "sidekick-checks-prefs"
    func fresh() -> UserDefaults { UserDefaults(suiteName: name)!.removePersistentDomain(forName: name); return UserDefaults(suiteName: name)! }
    var defaults = fresh()
    Preferences.register(defaults)
    check(Preferences.sessionExpiry(defaults) == .daily, "new install: start fresh every day")
    check(defaults.bool(forKey: Preferences.Key.showMenuBarIcon), "new install: icon in the menu bar")
    defaults = fresh()
    defaults.set(false, forKey: Preferences.Key.dailyReset)
    Preferences.register(defaults)
    check(Preferences.sessionExpiry(defaults) == .never, "the old daily reset turned off becomes never")
    defaults = fresh()
    defaults.set(true, forKey: Preferences.Key.dailyReset)
    Preferences.register(defaults)
    check(Preferences.sessionExpiry(defaults) == .daily, "the old daily reset on stays daily")
    defaults.set("bogus", forKey: Preferences.Key.sessionExpiry)
    check(Preferences.sessionExpiry(defaults) == .daily, "an unknown expiry falls back to daily")
    defaults.removePersistentDomain(forName: name)
}

// MARK: Updates (UpdateChecks.swift)

MainActor.assumeIsolated { updateChecks(root: root) }

// MARK: Conversation against the fake claude

@MainActor
func conversationChecks() {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sidekick-conv-\(getpid())")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let log = tmp.appendingPathComponent("fake.log")
    var env = ProcessInfo.processInfo.environment
    env["FAKE_CLAUDE_LOG"] = log.path
    env["FAKE_CLAUDE_DELAY"] = "0.5"
    env["CLAUDECODE"] = "1"
    env["ANTHROPIC_API_KEY"] = "sk-should-never-reach-claude"
    env["ANTHROPIC_AUTH_TOKEN"] = "should-never-reach-claude"
    let config = ClaudeConfig(executable: fake, workingDirectory: tmp, model: "haiku", effort: "low", environment: env)
    var current: Result<ClaudeConfig, Conversation.SetupError> = .success(config)
    let conversation = Conversation(makeConfig: { current })
    var ended = 0
    conversation.onTurnEnded = { ended += 1 }

    conversation.prewarm()
    let sparePID = conversation.spareProcessID
    check(sparePID != nil, "prewarm starts a spare process")
    conversation.prewarm()
    check(conversation.spareProcessID == sparePID, "prewarm keeps a fresh spare")

    conversation.ask("  hello  ")
    check(conversation.sessionProcessID == sparePID, "the first question uses the spare process")
    check(conversation.isRunning, "a turn runs")
    check(wait { !conversation.isRunning }, "the echo turn ends")
    check(conversation.turns.last?.answer == "Echo: hello (turn 1)", "echo answer", conversation.turns.last?.answer ?? "nil")
    check(conversation.lastModel == "claude-fake-9-9", "the conversation knows the answering model", conversation.lastModel ?? "nil")
    check(conversation.turns.last?.status == .done, "echo turn is done")
    check(!(conversation.turns.last?.answer.contains("SUBAGENT") ?? true), "subagent text stays out")

    conversation.ask("again")
    check(wait { !conversation.isRunning }, "the follow-up ends")
    check(conversation.turns.last?.answer == "Echo: again (turn 2)", "the follow-up reuses the session", conversation.turns.last?.answer ?? "nil")

    conversation.ask("use a tool")
    var sawActivity = false
    _ = wait { sawActivity = sawActivity || conversation.turns.last?.activity?.hasPrefix("Searching the web: swift release date") == true; return !conversation.isRunning }
    check(sawActivity, "a tool call shows as activity")
    check(conversation.turns.last?.answer == "Swift 6.4 shipped in 2026.", "tool answer", conversation.turns.last?.answer ?? "nil")
    check(conversation.turns.last?.activity == nil, "activity clears at the end")

    conversation.ask("slow please")
    _ = wait(3) { (conversation.turns.last?.answer.count ?? 0) > 20 }
    conversation.stop()
    check(wait(3) { !conversation.isRunning }, "stop ends the turn")
    check(conversation.turns.last?.status == .stopped, "stopped status", "\(String(describing: conversation.turns.last?.status))")
    let partial = conversation.turns.last?.answer ?? ""
    check(!partial.isEmpty && !partial.contains("word39"), "stop keeps the partial answer", partial)

    conversation.ask("after stop")
    check(wait { !conversation.isRunning }, "a question after stop works")
    check(conversation.turns.last?.answer == "Echo: after stop (turn 5)", "the session survives a stop", conversation.turns.last?.answer ?? "nil")

    conversation.ask("fail")
    check(wait { !conversation.isRunning }, "a failed turn ends")
    check(conversation.turns.last?.status == .failed("Not logged in. Run claude in Terminal and log in."), "a failed turn shows the reason", "\(String(describing: conversation.turns.last?.status))")

    conversation.ask("crash now")
    check(wait { !conversation.isRunning }, "a crash ends the turn")
    if case .failed(let why) = conversation.turns.last?.status {
        check(why.contains("crashed on purpose"), "a crash shows stderr", why)
    } else {
        check(false, "a crash is a failure", "\(String(describing: conversation.turns.last?.status))")
    }
    conversation.ask("back")
    check(wait { !conversation.isRunning }, "a question after a crash starts a new session")
    check(conversation.turns.last?.answer == "Echo: back (turn 1)", "the new session starts at turn 1", conversation.turns.last?.answer ?? "nil")
    check(ended == 8, "every turn reported its end once", "\(ended)")

    check(conversation.startedAt != nil, "the session knows when it started")
    check(!conversation.resetIfDue(now: Date()), "no daily reset within the day")
    let oldSession = conversation.sessionProcessID
    check(conversation.lastActivityAt != nil, "the session knows when it was last used")
    check(!conversation.resetIfDue(.never, now: Date().addingTimeInterval(30 * 86400)), "never: no reset")
    check(!conversation.resetIfDue(.idle15m, now: Date().addingTimeInterval(14 * 60)), "15 minutes idle: not yet")
    check(conversation.resetIfDue(now: Date().addingTimeInterval(2 * 86400)), "the daily reset clears an old session")
    check(conversation.turns.isEmpty && conversation.startedAt == nil, "the daily reset empties the session")
    conversation.reset()
    check(conversation.turns.isEmpty && conversation.sessionProcessID == nil, "reset clears the conversation")
    check(conversation.spareProcessID != nil && conversation.spareProcessID != oldSession, "reset starts a new spare")
    if let oldSession { check(wait(4) { kill(oldSession, 0) != 0 }, "reset ends the old process") }

    // Settings change: the spare is out of date and gets replaced.
    var changed = config
    changed.model = "sonnet"
    current = .success(changed)
    let before = conversation.spareProcessID
    conversation.prewarm()
    check(conversation.spareProcessID != before, "a settings change replaces the spare")

    current = .failure(.init("no claude here"))
    conversation.reset()
    conversation.ask("anything")
    check(conversation.setupProblem == "no claude here" && conversation.turns.last?.status == .failed("no claude here"), "a setup problem shows instead of an answer")

    // Review fixes. A stop claude ignores: the session is replaced, and its late text never leaks.
    current = .success(config)
    conversation.reset()
    conversation.stopGrace = 0.4
    conversation.ask("stubborn")
    _ = wait(2) { (conversation.turns.last?.answer.count ?? 0) > 5 }
    let stubbornPID = conversation.sessionProcessID
    conversation.stop()
    check(wait(2) { !conversation.isRunning }, "a stop claude ignores still ends the turn")
    conversation.ask("after that")
    check(wait(5) { !conversation.isRunning }, "the next question after an ignored stop ends")
    let next = conversation.turns.last
    check(next?.answer == "Echo: after that (turn 1)", "no late text leaks into the next answer", next?.answer ?? "nil")
    check(next?.notice?.contains("New session") == true, "the panel says a new session started", next?.notice ?? "nil")
    if let stubbornPID { check(wait(4) { kill(stubbornPID, 0) != 0 }, "the stuck session is ended") }
    conversation.stopGrace = 2

    // Steering: a follow-up while an answer runs cuts it short and goes to the same session.
    conversation.reset()
    conversation.ask("slow steer one")
    _ = wait(3) { (conversation.turns.last?.answer.count ?? 0) > 20 }
    let steerPID = conversation.sessionProcessID
    conversation.ask("go shorter")
    check(conversation.turns.count == 2 && conversation.turns[0].status == .redirected, "a steer marks the running answer redirected")
    check(conversation.isRunning && conversation.isSteering && conversation.turns.last?.question == "go shorter", "the steer shows as a new running turn")
    let cut = conversation.turns[0].answer
    check(!cut.isEmpty && !cut.contains("word39"), "the redirected answer keeps what arrived", cut)
    check(wait(5) { !conversation.isRunning }, "the steered turn ends")
    check(conversation.turns.last?.answer == "Echo: go shorter (turn 2)", "the steer goes to the same session", conversation.turns.last?.answer ?? "nil")
    check(conversation.sessionProcessID == steerPID && conversation.turns.last?.notice == nil, "a steer keeps the session")
    check(conversation.turns[0].answer == cut, "no late text lands on the redirected answer")

    // Two steers before claude confirms: the newest one is answered.
    conversation.ask("slow steer two")
    _ = wait(3) { (conversation.turns.last?.answer.count ?? 0) > 20 }
    conversation.ask("first note")
    conversation.ask("second note")
    check(wait(5) { !conversation.isRunning }, "a double steer ends")
    check(conversation.turns.suffix(2).first?.status == .redirected && conversation.turns.last?.answer == "Echo: second note (turn 4)",
          "the newest steer is the one answered", conversation.turns.last?.answer ?? "nil")

    // Stop while a steer waits: nothing more is sent.
    conversation.ask("slow steer three")
    _ = wait(3) { (conversation.turns.last?.answer.count ?? 0) > 20 }
    conversation.ask("never mind")
    conversation.stop()
    check(wait(3) { !conversation.isRunning }, "stop during a steer ends the turn")
    check(conversation.turns.last?.status == .stopped && conversation.turns.last?.answer.isEmpty == true, "stop during a steer sends nothing")
    conversation.ask("after the stopped steer")
    check(wait(5) { !conversation.isRunning }, "a question after a stopped steer ends")
    check(conversation.turns.last?.answer == "Echo: after the stopped steer (turn 6)", "the session is fine after a stopped steer", conversation.turns.last?.answer ?? "nil")

    // A steer claude ignores: a new session answers it, and says so.
    conversation.stopGrace = 0.4
    conversation.ask("stubborn steer")
    _ = wait(2) { (conversation.turns.last?.answer.count ?? 0) > 5 }
    let stuckPID = conversation.sessionProcessID
    conversation.ask("over here")
    let stuckCut = conversation.turns.suffix(2).first?.answer ?? ""
    check(wait(5) { !conversation.isRunning }, "a steer claude ignores still gets answered")
    check(conversation.turns.last?.answer == "Echo: over here (turn 1)", "an ignored steer goes to a new session", conversation.turns.last?.answer ?? "nil")
    check(conversation.turns.last?.notice?.contains("New session") == true, "the panel says the steer started a new session")
    check(conversation.turns.suffix(2).first?.answer == stuckCut, "no late text from the stuck session lands anywhere")
    if let stuckPID { check(wait(4) { kill(stuckPID, 0) != 0 }, "the stuck session is ended after a steer") }
    conversation.stopGrace = 2

    // A live session means no spare: one claude at a time.
    check(conversation.spareProcessID == nil, "no spare runs beside a live session")
    conversation.prewarm()
    check(conversation.spareProcessID == nil, "prewarm does not start a spare beside a live session")

    // A settings change starts a new session at the next question, and says so.
    var sonnet = config
    sonnet.model = "sonnet"
    current = .success(sonnet)
    let beforeChange = conversation.sessionProcessID
    conversation.ask("model changed")
    check(wait(5) { !conversation.isRunning }, "the turn after a settings change ends")
    check(conversation.sessionProcessID != beforeChange, "a settings change starts a new session")
    check(conversation.turns.last?.notice?.hasPrefix("Settings changed") == true, "the panel says settings changed", conversation.turns.last?.notice ?? "nil")
    // An environment-only change (the login shell loading late) keeps the session.
    var envOnly = sonnet
    envOnly.environment["SOMETHING_NEW"] = "1"
    current = .success(envOnly)
    let same = conversation.sessionProcessID
    conversation.ask("env changed")
    check(wait(5) { !conversation.isRunning }, "the turn after an env change ends")
    check(conversation.sessionProcessID == same && conversation.turns.last?.notice == nil, "an env-only change keeps the session")

    // Keep warm off stops the spare at once.
    conversation.reset()
    check(conversation.spareProcessID != nil, "reset starts a spare")
    let warmPID = conversation.spareProcessID
    conversation.setKeepWarm(false)
    check(conversation.spareProcessID == nil, "keep warm off drops the spare")
    if let warmPID { check(wait(4) { kill(warmPID, 0) != 0 }, "keep warm off ends the spare process") }
    conversation.setKeepWarm(true)

    let spare = conversation.spareProcessID
    conversation.shutdown()
    if let spare { check(wait(4) { kill(spare, 0) != 0 }, "shutdown ends the spare") }

    let logText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    check(logText.contains("--no-session-persistence") && logText.contains("\"haiku\""), "claude got the right arguments")
    let realTmp = tmp.path.hasPrefix("/var/") ? "/private" + tmp.path : tmp.path
    check(logText.contains("cwd \(realTmp)") || logText.contains("cwd \(tmp.path)"), "claude runs in the chosen folder", String(logText.prefix(300)))
    check(logText.contains("interrupt"), "stop sent an interrupt")
    check(!logText.contains("env ANTHROPIC") && !logText.contains("env CLAUDECODE") && logText.contains("env \n"),
          "claude gets no API key and no nested-session marker, so it uses the CLI login")
}

MainActor.assumeIsolated { conversationChecks() }

/// `sidekick-checks --live`: one real question through the user's own claude, in the default folder.
/// Costs a few cents, needs a login, opens no windows.
@MainActor
func liveCheck() {
    let defaults = UserDefaults(suiteName: "sidekick-checks-live")!
    Preferences.register(defaults)
    let env = ShellEnvironment.load()
    let conversation = Conversation(makeConfig: { Preferences.config(defaults: defaults, environment: env) })
    let start = Date()
    conversation.prewarm()
    _ = wait(3) { false }
    let asked = Date()
    conversation.ask("Reply with exactly the word pong and nothing else.")
    var firstText: TimeInterval?
    _ = wait(90) {
        if firstText == nil, conversation.turns.last?.answer.isEmpty == false { firstText = Date().timeIntervalSince(asked) }
        return !conversation.isRunning
    }
    let answer = conversation.turns.last?.answer ?? ""
    check(conversation.turns.last?.status == .done, "live: the turn ends", "\(String(describing: conversation.turns.last?.status))")
    check(answer.lowercased().contains("pong"), "live: real claude answers", answer)
    conversation.ask("What word did you just reply with? One word.")
    _ = wait(90) { !conversation.isRunning }
    check(conversation.turns.last?.answer.lowercased().contains("pong") == true, "live: the follow-up remembers", conversation.turns.last?.answer ?? "")
    print(String(format: "live: first text %.1fs after asking (warm), total %.1fs", firstText ?? -1, Date().timeIntervalSince(start)))
    conversation.shutdown()
    defaults.removePersistentDomain(forName: "sidekick-checks-live")
}

if CommandLine.arguments.contains("--live") { MainActor.assumeIsolated { liveCheck() } }

if failures == 0 {
    print("CHECKS PASS: \(passed) checks")
    exit(0)
} else {
    print("CHECKS FAIL: \(failures) of \(passed + failures) failed")
    exit(1)
}
