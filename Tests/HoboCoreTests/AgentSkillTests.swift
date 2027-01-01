import Foundation
import Testing
@testable import HoboCore

struct AgentSkillTests {
    private let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "AgentSkillTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private var skills: AgentSkills { .global(home: root) }
    /// Claude Code's copy, which stands for either in what one place does by itself.
    private var skill: AgentSkill { AgentSkill(place: .claude, under: root) }
    private var shared: AgentSkill { AgentSkill(place: .agents, under: root) }

    private func exists(_ skill: AgentSkill) -> Bool { FileManager.default.fileExists(atPath: skill.directory.path) }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: skill.directory, withIntermediateDirectories: true)
        try text.write(to: skill.file, atomically: true, encoding: .utf8)
    }

    private func read() throws -> String { try String(contentsOf: skill.file, encoding: .utf8) }

    @Test func globalSkillsLiveWhereEachAgentReads() {
        #expect(skills.skills.map(\.file.path) == [".claude", ".agents"].map { root.appending(path: "\($0)/skills/hobo/SKILL.md").path })
        #expect(skills.skills.map(\.place.readers) == ["Claude Code", "Codex and Antigravity"])
    }

    @Test func installWritesEveryCopyAndUninstallRemovesThem() throws {
        try skills.install(force: false)
        for skill in skills.skills { #expect(try String(contentsOf: skill.file, encoding: .utf8) == AgentSkill.contents()) }
        #expect(try skills.uninstall(force: false) == skills.skills)
        #expect(!exists(skill) && !exists(shared))
        #expect(try skills.uninstall(force: false).isEmpty)
    }

    /// What an earlier hobo left: its skill for Claude Code, and nothing for the others.
    @Test func installUpgradesAnEarlierHobosCopyAndAddsTheOther() throws {
        try write(AgentSkill.contents(version: "0.13.1"))
        try skills.install(force: false)
        #expect(try read() == AgentSkill.contents())
        #expect(try String(contentsOf: shared.file, encoding: .utf8) == AgentSkill.contents())
        // And uninstall reports only what was there.
        try FileManager.default.removeItem(at: skill.directory)
        #expect(try skills.uninstall(force: false) == [shared])
    }

    @Test func anotherSkillInEitherPlaceStopsInstallBeforeAnythingIsWritten() throws {
        try FileManager.default.createDirectory(at: shared.directory, withIntermediateDirectories: true)
        try "---\nname: hobo\n---\nmine\n".write(to: shared.file, atomically: true, encoding: .utf8)
        #expect(throws: AgentSkillError.notWrittenByHobo(shared.directory.path, forceTo: "replace")) {
            try skills.install(force: false)
        }
        #expect(!exists(skill))
        try skills.install(force: true)
        #expect(try String(contentsOf: shared.file, encoding: .utf8) == AgentSkill.contents())
        #expect(try read() == AgentSkill.contents())
    }

    @Test func anotherSkillInEitherPlaceStopsUninstallBeforeAnythingIsRemoved() throws {
        try skill.install(force: false)
        try FileManager.default.createDirectory(at: shared.directory, withIntermediateDirectories: true)
        #expect(throws: AgentSkillError.notWrittenByHobo(shared.directory.path, forceTo: "remove")) {
            try skills.uninstall(force: false)
        }
        #expect(exists(skill) && exists(shared))
        #expect(try skills.uninstall(force: true) == skills.skills)
        #expect(!exists(skill) && !exists(shared))
    }

    /// hobo makes no links, so one that leads nowhere is someone else's, and forcing removes the link.
    @Test func aLinkThatLeadsNowhereIsNotHobos() throws {
        try FileManager.default.createDirectory(at: skill.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: skill.directory.path, withDestinationPath: root.appending(path: "gone").path)
        #expect(throws: AgentSkillError.notWrittenByHobo(skill.directory.path, forceTo: "replace")) {
            try skill.install(force: false)
        }
        try skill.install(force: true)
        #expect(try read() == AgentSkill.contents())
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "gone").path))
    }

    /// Removing a linked skill removes the link, never what it leads to.
    @Test func uninstallOfALinkedSkillLeavesWhatItLeadsTo() throws {
        let target = root.appending(path: "elsewhere/hobo")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try AgentSkill.contents().write(to: target.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: skill.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: skill.directory.path, withDestinationPath: target.path)
        #expect(try skill.uninstall(force: false))
        #expect((try? FileManager.default.attributesOfItem(atPath: skill.directory.path)) == nil)
        #expect(FileManager.default.fileExists(atPath: target.appending(path: "SKILL.md").path))
    }

    /// Removing Claude Code's copy first leaves the other's link leading nowhere, which is still removed.
    @Test func uninstallRemovesACopyThatLinksToTheOther() throws {
        try skill.install(force: false)
        try FileManager.default.createDirectory(at: shared.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: shared.directory.path, withDestinationPath: skill.directory.path)
        #expect(try skills.uninstall(force: false) == skills.skills)
        #expect((try? FileManager.default.attributesOfItem(atPath: shared.directory.path)) == nil)
        #expect(!exists(skill))
    }

    @Test func contentsAreFrontmatterThenTheGuidance() {
        let text = AgentSkill.contents(version: "1.2.3")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.prefix(5) == ["---", "name: hobo", "description: \"\(AgentGuidance.skillDescription)\"",
                                    "hobo-version: 1.2.3", "---"])
        #expect(text.hasSuffix(AgentGuidance.skillBody + "\n"))
        #expect(AgentSkill.hasHoboMarker(text))
    }

    @Test func markerCountsOnlyInTheFrontmatter() {
        #expect(!AgentSkill.hasHoboMarker("---\nname: hobo\n---\nhobo-version: 1\n"))
        #expect(!AgentSkill.hasHoboMarker("hobo-version: 1\n"))
        #expect(!AgentSkill.hasHoboMarker(""))
    }

    @Test func installWritesAndRefreshesHobosCopy() throws {
        try skill.install(force: false)
        #expect(try read() == AgentSkill.contents())
        try write(AgentSkill.contents(version: "0.0.0"))
        try skill.install(force: false)
        #expect(try read() == AgentSkill.contents())
    }

    @Test func installRefusesAnotherSkillWithoutForce() throws {
        try write("---\nname: hobo\n---\nmine\n")
        #expect(throws: AgentSkillError.notWrittenByHobo(skill.directory.path, forceTo: "replace")) {
            try skill.install(force: false)
        }
        #expect(try read() == "---\nname: hobo\n---\nmine\n")
        try skill.install(force: true)
        #expect(try read() == AgentSkill.contents())
    }

    @Test func forcedInstallReplacesAFileInTheWay() throws {
        try FileManager.default.createDirectory(at: skill.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "not a directory".write(to: skill.directory, atomically: true, encoding: .utf8)
        #expect(throws: AgentSkillError.notWrittenByHobo(skill.directory.path, forceTo: "replace")) {
            try skill.install(force: false)
        }
        try skill.install(force: true)
        #expect(try read() == AgentSkill.contents())
    }

    @Test func uninstallRemovesHobosDirectory() throws {
        try skill.install(force: false)
        #expect(try skill.uninstall(force: false))
        #expect(!FileManager.default.fileExists(atPath: skill.directory.path))
        #expect(try !skill.uninstall(force: false))
    }

    @Test func uninstallRefusesAnotherSkillWithoutForce() throws {
        // A directory without SKILL.md isn't hobo's either.
        try FileManager.default.createDirectory(at: skill.directory, withIntermediateDirectories: true)
        #expect(throws: AgentSkillError.notWrittenByHobo(skill.directory.path, forceTo: "remove")) {
            try skill.uninstall(force: false)
        }
        #expect(FileManager.default.fileExists(atPath: skill.directory.path))
        #expect(try skill.uninstall(force: true))
        #expect(!FileManager.default.fileExists(atPath: skill.directory.path))
    }

    @Test func projectSkillLivesAtTheGitRoot() throws {
        let repo = root.appending(path: "repo")
        let nested = repo.appending(path: "a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        // A worktree's .git is a file.
        try "gitdir: elsewhere\n".write(to: repo.appending(path: ".git"), atomically: true, encoding: .utf8)
        let skills = try AgentSkills.project(containing: nested)
        #expect(skills.skills.map(\.directory.path) == [".claude", ".agents"].map { repo.appending(path: "\($0)/skills/hobo").standardizedFileURL.path })
    }

    @Test func projectNeedsAGitRepository() {
        let outside = URL(filePath: "/")
        #expect(throws: AgentSkillError.notInGitRepository(outside.path)) { try AgentSkills.project(containing: outside) }
    }
}
