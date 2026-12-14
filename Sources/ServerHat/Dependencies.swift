import Foundation

/// What "Install dependencies" will run for a Python server that stopped on a missing module.
struct InstallPlan: Equatable {
    /// Commands to run in the server's folder, in order: the program, then its arguments.
    var steps: [[String]]
    /// The server's command afterwards, or nil if it already runs from a virtual environment.
    var newCommand: String?
    /// The lines of requirements.txt, shown to the user before anything is installed.
    var requirements: [String]
}

/// Installs only what the project's own requirements.txt lists. A package name is never
/// guessed from an error message: the name of a module often isn't the name of its package,
/// and a wrong guess can install something harmful.
enum Dependencies {
    static let venvPython = ".venv/bin/python"

    /// Whether the latest run printed a missing-module error.
    static func isMissingModule(_ lines: [String]) -> Bool {
        for line in lines.reversed() {
            if line.contains("ModuleNotFoundError: No module named") { return true }
            if line.hasPrefix("=== "), line.contains(" Starting in ") { break }
        }
        return false
    }

    static func isPython(_ command: String) -> Bool {
        (command as NSString).lastPathComponent.range(of: #"^python(3(\.\d+)?)?$"#, options: .regularExpression) != nil
    }

    /// Nil when ServerHat can't safely help: not a Python command, or no requirements.txt.
    static func plan(for server: ServerConfig) -> InstallPlan? {
        let fm = FileManager.default
        let folder = server.workingDirectory
        guard isPython(server.command),
              let text = try? String(contentsOf: folder.appendingPathComponent("requirements.txt"), encoding: .utf8)
        else { return nil }
        let requirements = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !requirements.isEmpty else { return nil }

        func install(_ python: String) -> [String] { [python, "-m", "pip", "install", "-r", "requirements.txt"] }

        if server.command.contains("/") {
            let expanded = (server.command as NSString).expandingTildeInPath
            let python = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : folder.appendingPathComponent(expanded)
            let environment = python.deletingLastPathComponent().deletingLastPathComponent()
            if fm.fileExists(atPath: environment.appendingPathComponent("pyvenv.cfg").path) {
                return InstallPlan(steps: [install(server.command)], newCommand: nil, requirements: requirements)
            }
        }
        var steps: [[String]] = []
        if !fm.isExecutableFile(atPath: folder.appendingPathComponent(venvPython).path) {
            steps.append([server.command, "-m", "venv", ".venv"])
        }
        steps.append(install(venvPython))
        return InstallPlan(steps: steps, newCommand: venvPython, requirements: requirements)
    }
}
