import Foundation

/// The skill `hobo skill install` writes for coding agents, in one of the places they read skills
/// from: `AgentGuidance` as `<skills>/hobo/SKILL.md`. A `hobo-version` frontmatter line marks the
/// file as hobo's, so hobo overwrites or removes only its own copy and refuses (without `force`)
/// to touch a skill someone else put there.
public struct AgentSkill: Sendable, Equatable {
    /// A folder of skills under a home directory or a repository's root, and who reads it.
    public enum Place: String, Sendable, CaseIterable {
        /// `.claude/skills`, which Claude Code reads.
        case claude = ".claude/skills"
        /// `.agents/skills`, which Codex and Antigravity both read. Claude Code doesn't.
        case agents = ".agents/skills"

        /// The agents that read it, for a message.
        public var readers: String {
            switch self {
            case .claude: "Claude Code"
            case .agents: "Codex and Antigravity"
            }
        }
    }

    public var place: Place
    /// The skill's directory, `<skills>/hobo`.
    public var directory: URL

    public init(place: Place, under root: URL) {
        self.place = place
        directory = root.appending(path: "\(place.rawValue)/\(AgentGuidance.skillName)", directoryHint: .isDirectory)
    }

    public static func homeDirectory() -> URL {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            return URL(filePath: home, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// The nearest directory at or above `directory` holding `.git` (a directory, or a worktree's file).
    static func gitRoot(containing directory: URL) -> URL? {
        var current = directory.standardizedFileURL
        while true {
            if FileManager.default.fileExists(atPath: current.appending(path: ".git").path) { return current }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    public var file: URL { directory.appending(path: "SKILL.md") }

    /// SKILL.md: frontmatter, then the guidance. The description is double-quoted (YAML's
    /// JSON-compatible form) because it contains `: `.
    public static func contents(version: String = Hobo.version) -> String {
        """
        ---
        name: \(AgentGuidance.skillName)
        description: \(yamlQuoted(AgentGuidance.skillDescription))
        \(markerKey): \(version)
        ---

        \(AgentGuidance.skillBody)

        """
    }

    static let markerKey = "hobo-version"

    private static func yamlQuoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Whether SKILL.md's frontmatter carries the `hobo-version` line.
    static func hasHoboMarker(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---" else { return false }
        for line in lines.dropFirst() {
            if line == "---" { return false }
            if line.hasPrefix(markerKey + ":") { return true }
        }
        return false
    }

    /// What is at `directory` now.
    enum State: Equatable { case absent, writtenByHobo, foreign }

    /// A link that leads nowhere is someone else's too: hobo makes no links.
    func state() -> State {
        guard (try? FileManager.default.attributesOfItem(atPath: directory.path)) != nil else { return .absent }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return .foreign }
        return Self.hasHoboMarker(text) ? .writtenByHobo : .foreign
    }

    /// Throws if a skill that isn't hobo's is here and `force` is off. `action` is what `--force`
    /// would do to it.
    func checkIsHobos(force: Bool, forceTo action: String) throws {
        if state() == .foreign, !force { throw AgentSkillError.notWrittenByHobo(directory.path, forceTo: action) }
    }

    /// Writes SKILL.md, replacing hobo's own copy. Another skill in the way needs `force`, which
    /// removes it first (it may not even be a directory; of a link, only the link goes).
    func install(force: Bool) throws {
        try checkIsHobos(force: force, forceTo: "replace")
        if state() == .foreign { try FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.contents().write(to: file, atomically: true, encoding: .utf8)
    }

    /// Removes the skill's directory and reports whether there was one. A directory that isn't
    /// hobo's needs `force`.
    @discardableResult
    func uninstall(force: Bool) throws -> Bool {
        try checkIsHobos(force: force, forceTo: "remove")
        guard state() != .absent else { return false }
        try FileManager.default.removeItem(at: directory)
        return true
    }
}

/// hobo's skill in every place an agent reads one from, under a home directory or a repository:
/// a copy in each, since Claude Code reads one folder, and Codex and Antigravity another.
public struct AgentSkills: Sendable {
    public var skills: [AgentSkill]

    public init(under root: URL) {
        skills = AgentSkill.Place.allCases.map { AgentSkill(place: $0, under: root) }
    }

    /// Under `~`, for every project. `~` is `$HOME`, as the agents resolve it.
    public static func global(home: URL = AgentSkill.homeDirectory()) -> AgentSkills {
        AgentSkills(under: home)
    }

    /// Under the root of the git repository containing `directory`.
    public static func project(containing directory: URL) throws -> AgentSkills {
        guard let root = AgentSkill.gitRoot(containing: directory) else { throw AgentSkillError.notInGitRepository(directory.path) }
        return AgentSkills(under: root)
    }

    /// Writes every copy. A skill that isn't hobo's in any of the places stops it before anything
    /// is written, unless `force` replaces it.
    public func install(force: Bool) throws {
        for skill in skills { try skill.checkIsHobos(force: force, forceTo: "replace") }
        for skill in skills { try skill.install(force: force) }
    }

    /// Removes every copy and returns those that were there. A skill that isn't hobo's in any of
    /// the places stops it before anything is removed, unless `force` removes it too.
    public func uninstall(force: Bool) throws -> [AgentSkill] {
        for skill in skills { try skill.checkIsHobos(force: force, forceTo: "remove") }
        // All are checked, so force: a copy that is a link to one removed before it leads nowhere now.
        return try skills.filter { try $0.uninstall(force: true) }
    }
}

public enum AgentSkillError: Error, CustomStringConvertible, Equatable {
    case notInGitRepository(String)
    /// The path, and what `--force` would do to it.
    case notWrittenByHobo(String, forceTo: String)

    public var description: String {
        switch self {
        case .notInGitRepository(let path):
            "\(path) isn't in a git repository, so there's no project to install the skill into"
        case .notWrittenByHobo(let path, let action):
            "\(path) wasn't written by hobo (it has no SKILL.md with a \(AgentSkill.markerKey) line); pass --force to \(action) it"
        }
    }
}
