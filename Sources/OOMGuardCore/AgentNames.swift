import Foundation

/// Recognises coding agents by the program that runs or, for the many that are scripts, by the
/// script a `node` or `python` runs.
enum AgentNames {
    /// The entry of `names` that a process goes by. `programs` is `programs(in:)` of its arguments.
    static func match(_ names: [String], process: String, programs: [String]) -> String? {
        names.first { $0 == process || programs.contains($0) || $0 == plain(process) }
    }

    /// Everything the program started with `arguments` may be called.
    static func programs(in arguments: [String]) -> [String] {
        guard let first = arguments.first else { return [] }
        let executable = (first as NSString).lastPathComponent
        var programs = [executable, plain(executable)]
        guard isInterpreter(executable) else { return programs }

        let rest = arguments.dropFirst()
        if executable.lowercased().hasPrefix("python"), let option = rest.first(where: { $0 == "-m" || $0 == "-c" || !$0.hasPrefix("-") }),
           option.hasPrefix("-") {
            let value = rest.drop { $0 != option }.dropFirst().first ?? ""
            if let module = option == "-m" ? value : moduleRun(by: value) { programs.append(package(ofModule: module)) }
        } else if let script = rest.first(where: { !$0.hasPrefix("-") }) {
            let parts = script.split(separator: "/").map(String.init)
            // `node .../bin/gemini`, but not `python claude.py`, which is somebody's own script.
            if let file = parts.last, !file.dropFirst().contains(".") { programs.append(plain(file)) }
            // `node .../node_modules/openclaw/dist/index.js`, as services are started.
            if let modules = parts.lastIndex(of: "node_modules"), modules + 1 < parts.count - 1 { programs.append(parts[modules + 1]) }
        }
        return programs
    }

    private static func isInterpreter(_ executable: String) -> Bool {
        ["node", "bun", "deno"].contains(executable) || executable.lowercased().hasPrefix("python")
    }

    /// npm packages ship programs called `.cline` and `opencode.exe`.
    private static func plain(_ name: String) -> String {
        let shown = name.hasPrefix(".") ? String(name.dropFirst()) : name
        return shown.hasSuffix(".exe") ? String(shown.dropLast(4)) : shown
    }

    /// The module in `python -c "...runpy.run_module('hermes_cli.main', ...)"`, Hermes's service.
    private static func moduleRun(by code: String) -> String? {
        guard let call = code.range(of: "run_module(") else { return nil }
        let name = code[call.upperBound...].drop { $0 == "'" || $0 == "\"" }.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
        return name.isEmpty ? nil : String(name)
    }

    /// `hermes_cli.main` belongs to `hermes`.
    private static func package(ofModule module: String) -> String {
        let package = String(module.prefix { $0 != "." })
        return package.hasSuffix("_cli") ? String(package.dropLast(4)) : package
    }
}
