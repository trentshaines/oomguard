import Testing
@testable import OOMGuardCore

/// How each agent looked while running on macOS 15, 2026-12-30.
let seenAgents: [(name: String, process: String, arguments: [String])] = [
    ("claude", "2.1.358", ["claude"]),
    ("codex", "node", ["node", "/opt/homebrew/bin/codex"]),
    ("codex", "codex", ["/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex"]),
    ("opencode", "opencode.exe", ["opencode"]),
    ("gemini", "node", ["node", "/opt/homebrew/bin/gemini"]),
    ("gemini", "node", ["/opt/homebrew/Cellar/node/26.14.0_1/bin/node", "--max-old-space-size=4096", "/opt/homebrew/bin/gemini"]),
    ("antigravity", "antigravity", ["/opt/homebrew/Caskroom/antigravity-cli/1.5.25,4542227695927296/antigravity"]),
    ("copilot", "node", ["node", "/opt/homebrew/bin/copilot"]),
    ("copilot", "copilot", ["/opt/homebrew/lib/node_modules/@github/copilot/node_modules/@github/copilot-darwin-arm64/copilot"]),
    ("cursor-agent", "node", ["/opt/homebrew/bin/cursor-agent", "--use-system-ca", "/opt/homebrew/Caskroom/cursor-cli/2026.12.04-3564be9/dist-package/index.js"]),
    ("amp", "amp", ["amp"]),
    ("goose", "goose", ["goose", "session"]),
    ("aider", "python3.12", ["/Users/a/.local/share/uv/tools/aider-chat/bin/python", "/Users/a/.local/bin/aider"]),
    ("cline", "node", ["node", "/opt/homebrew/bin/cline"]),
    ("cline", ".cline", ["/opt/homebrew/lib/node_modules/cline/bin/.cline"]),
    ("crush", "node", ["node", "/opt/homebrew/bin/crush"]),
    ("crush", "crush", ["/opt/homebrew/lib/node_modules/@charmland/crush/bin/crush"]),
    ("droid", "droid", ["droid"]),
    ("kilo", "node", ["node", "/opt/homebrew/bin/kilo"]),
    ("kilo", ".kilo", ["/opt/homebrew/lib/node_modules/@kilocode/cli/bin/.kilo"]),
    ("kiro-cli", "kiro-cli", ["kiro-cli", "chat"]),
    ("qwen", "node", ["node", "/opt/homebrew/bin/qwen"]),
    ("auggie", "node", ["node", "/opt/homebrew/bin/auggie"]),
    ("openclaw", "node", ["node", "/opt/homebrew/bin/openclaw", "gateway"]),
    ("openclaw", "node", ["/opt/homebrew/opt/node/bin/node", "--max-old-space-size=4096", "/opt/homebrew/lib/node_modules/openclaw/dist/index.js", "gateway", "--port", "18789"]),
    ("hermes", "Python", ["/opt/homebrew/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python", "/opt/homebrew/Cellar/hermes-agent/0.22.4_1/libexec/bin/hermes"]),
    ("hermes", "Python", ["/opt/homebrew/bin/Python", "-I", "-c", "import sys, runpy; runpy.run_module('hermes_cli.main', run_name='__main__', alter_sys=True)", "gateway", "run"]),
]

func recognised(_ process: String, _ arguments: [String]) -> String? {
    AgentNames.match(Config().agentNames, process: process, programs: AgentNames.programs(in: arguments))
}

@Test func recognisesEveryAgentInTheDefaultList() {
    for agent in seenAgents { #expect(recognised(agent.process, agent.arguments) == agent.name, "\(agent.arguments)") }
    #expect(Set(seenAgents.map(\.name)) == Set(Config().agentNames))
}

@Test func otherScriptsAreNotAgents() {
    #expect(recognised("node", ["node", "server.js"]) == nil)
    #expect(recognised("node", ["node", "/w/node_modules/openclaw/node_modules/vitest/dist/cli.js"]) == nil)
    #expect(recognised("node", ["node", "/w/node_modules/.bin/vitest", "gemini"]) == nil)
    #expect(recognised("Python", ["python3", "claude.py"]) == nil)
    #expect(recognised("Python", ["python3", "-m", "pytest", "/w/hermes"]) == nil)
    #expect(recognised("Python", ["python3", "-c", "print('hermes')"]) == nil)
    #expect(recognised("zsh", ["zsh", "-c", "gemini"]) == nil)
    #expect(recognised("node", []) == nil)
}

@Test func theProgramAScriptAgentStartsIsNotItsJob() {
    let processes = [
        proc(10, ppid: 1, pgid: 10, "node"), proc(11, ppid: 10, pgid: 10, ".kilo", gb: 5), proc(12, ppid: 11, pgid: 12, "make", gb: 3),
    ]
    let argv: [Int32: [String]] = [10: ["node", "/opt/homebrew/bin/kilo"], 11: ["/x/.kilo"], 12: ["make"]]
    let jobs = Jobs.startedByAgents(
        processes: processes, ownPgid: 1, rules: Rules(Config()), names: Config().agentNames,
        launch: { Launch(programs: AgentNames.programs(in: argv[$0.pid]!)) }, arguments: { argv[$0]! })
    #expect(jobs.map(\.pgid) == [12])
    #expect(jobs.first?.agent?.name == "kilo")
}
