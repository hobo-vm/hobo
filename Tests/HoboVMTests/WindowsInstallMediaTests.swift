import Foundation
import Testing
@testable import HoboVM

/// Attaching real (tiny) disk images, which needs no entitlement, so it runs without HOBO_INTEGRATION.
/// One at a time, since `AttachedDisks.ejectAll` lets go of everything this process attached.
@Suite(.serialized) struct WindowsInstallMediaTests {
    /// An image holding `files`, by path, with one volume.
    private func withImage(files: [String: Data] = [:], _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-media-test-\(UUID().uuidString)")
        let contents = directory.appending(path: "contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (path, data) in files { try write(data, to: contents.appending(path: path)) }
        let image = directory.appending(path: "test.iso")
        // An ISO, which is written without attaching it. `hdiutil create` attaches its image to format it,
        // and now and then macOS refuses it the new disk ("Operation not permitted").
        try runQuietly("/usr/bin/hdiutil", [
            "makehybrid", "-iso", "-joliet", "-default-volume-name", "HOBO\(UUID().uuidString.prefix(6))",
            "-o", image.path, contents.path,
        ])
        try body(image)
    }

    private func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    /// What `checkResult` of `files` says went wrong, or nil if it says nothing did.
    private func failure(ofMediaHolding files: [String: Data]) throws -> String? {
        var failure: String?
        try withImage(files: files) { image in
            do {
                try WindowsInstallMedia.checkResult(of: image)
            } catch let error as VMError {
                failure = error.description
            }
        }
        return failure
    }

    /// A second attach of an image gets the same disk, so without taking turns its eject pulls the
    /// volume from under the first: one create from an ISO another create is still copying.
    @Test func anAttachedImageOutlastsAnotherUseOfIt() throws {
        try withImage { image in
            let other = DispatchGroup()
            try WindowsInstallMedia.withAttached(image) { volumes in
                let volume = try #require(volumes.first)
                other.enter()
                DispatchQueue.global().async {
                    try? WindowsInstallMedia.withAttached(image) { _ in }
                    other.leave()
                }
                Thread.sleep(forTimeInterval: 2)
                #expect(FileManager.default.fileExists(atPath: volume.path))
            }
            other.wait()
        }
    }

    @Test func anInterruptedCreateLetsGoOfWhatItAttached() throws {
        try withImage { image in
            try WindowsInstallMedia.withAttached(image) { volumes in
                let volume = try #require(volumes.first)
                AttachedDisks.ejectAll()
                #expect(!FileManager.default.fileExists(atPath: volume.path))
            }
        }
    }

    /// A macOS create mounts the guest's own disk, which an interrupt then deletes: still attached, it
    /// would hold on to its blocks (#133).
    @Test func anInterruptedCreateLetsGoOfTheGuestsDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-media-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appending(path: "disk.asif")
        try runQuietly("/usr/sbin/diskutil", [
            "image", "create", "blank", "--format", "ASIF", "--fs", "APFS", "--volumeName", "HOBODATA", "--size", "200m", image.path,
        ])
        let disk = try WindowsInstallMedia.attachUnmounted(image)
        do {
            defer { AttachedDisks.eject(disk) }
            let listing = String(decoding: try output("/usr/sbin/diskutil", ["image", "attach", "--noMount", image.path]), as: UTF8.self)
            let volume = try #require(listing.split(whereSeparator: \.isNewline).last?.split(whereSeparator: \.isWhitespace).first)
            try runQuietly("/usr/sbin/diskutil", ["apfs", "changeVolumeRole", String(volume), "D"])
        }

        // By the image's path, since the disk's number may be another's once it's ejected.
        func isAttached() throws -> Bool {
            String(decoding: try output("/usr/bin/hdiutil", ["info"]), as: UTF8.self).contains(directory.lastPathComponent)
        }
        try GuestDataVolume.withMounted(image) { volume in
            let file = volume.appending(path: "file")
            try Data("x".utf8).write(to: file)
            #expect(try isAttached())
            AttachedDisks.ejectAll()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try !isAttached())
        }
    }

    /// macOS gives an ejected disk's number to the next one attached, so ejecting it again as the
    /// interrupted create unwinds would take that one: another test's image, say (#133).
    @Test func anInterruptedCreateLeavesTheNextDiskAttachedAlone() throws {
        try withImage { image in
            try withImage { next in
                var attached: String?
                // By its volume, whose name only this test's image has: a failing run has ejected the
                // disk already, and its number may be another's.
                defer { if let attached { try? runQuietly("/usr/sbin/diskutil", ["eject", attached]) } }
                try WindowsInstallMedia.withAttached(image) { _ in
                    AttachedDisks.ejectAll()
                    let lines = String(decoding: try output("/usr/sbin/diskutil", [
                        "image", "attach", "--readOnly", "--nobrowse", next.path,
                    ]), as: UTF8.self).split(whereSeparator: \.isNewline)
                    attached = lines.compactMap { $0.split(separator: "\t").last?.trimmingCharacters(in: .whitespaces) }
                        .first { $0.hasPrefix("/Volumes/HOBO") }
                }
                let volume = try #require(attached)
                #expect(FileManager.default.fileExists(atPath: volume))
            }
        }
    }

    /// Partitioning goes by the disk's number too, and would erase whatever has it by then (#133).
    @Test func anInterruptedCreateDoesNothingMoreToADiskItHasEjected() throws {
        try withImage { image in
            let disk = try WindowsInstallMedia.attachUnmounted(image)
            AttachedDisks.ejectAll()
            var touched = false
            #expect {
                try AttachedDisks.whileAttached(disk) { touched = true }
            } throws: { error in
                if case VMError.cancelled = error { true } else { false }
            }
            #expect(!touched)
        }
    }

    // MARK: Telling an installer from anything else

    @Test(arguments: [
        (["sources/install.wim", "efi/boot/bootaa64.efi"], true),
        (["sources/install.esd", "efi/boot/bootaa64.efi"], true),
        (["efi/boot/bootaa64.efi"], false),
        // An x64 installer has its own boot file, and no Arm one.
        (["sources/install.wim", "efi/boot/bootx64.efi"], false),
    ])
    func anInstallerHasAnImageAndAnArmBootFile(_ files: [String], _ expected: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hobo-iso-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for file in files { try write(Data(), to: root.appending(path: file)) }
        #expect(WindowsInstallMedia.isInstaller(root: root) == expected)
    }

    @Test func validateAcceptsAnInstallerImage() throws {
        try withImage(files: ["sources/install.wim": Data(), "efi/boot/bootaa64.efi": Data()]) { image in
            try WindowsInstallMedia.validate(image)
        }
    }

    @Test func validateRefusesAnyOtherImage() throws {
        try withImage { image in
            #expect {
                try WindowsInstallMedia.validate(image)
            } throws: { error in
                (error as? VMError)?.description.contains("isn't a Windows on Arm installer") == true
            }
        }
    }

    // MARK: What install.cmd reported

    @Test func aResultOfOKIsSuccessWhateverItsLineEnding() throws {
        #expect(try failure(ofMediaHolding: ["hobo/result": Data("OK\r\n".utf8)]) == nil)
    }

    @Test func anyOtherResultFailsWithTheEndOfTheLog() throws {
        let log = (1...50).map { "line \($0)" }.joined(separator: "\r\n")
        let message = try #require(try failure(ofMediaHolding: ["hobo/result": Data("FAILED\r\n".utf8), "hobo/install.log": Data(log.utf8)]))
        #expect(message == "installing Windows failed: " + (11...50).map { "line \($0)" }.joined(separator: "\n"))
    }

    /// Windows writes it in a code page, which isn't always valid UTF-8.
    @Test func aLogInTheGuestsCodePageStillReads() throws {
        let message = try failure(ofMediaHolding: ["hobo/install.log": Data([0x63, 0x61, 0x66, 0xE9])])
        #expect(message == "installing Windows failed: café")
    }

    @Test func noResultAndNoLogSaysSo() throws {
        let message = try failure(ofMediaHolding: ["hobo/other": Data()])
        #expect(message == "installing Windows failed: no log was written")
    }

    @Test func mediaInstallCmdNeverReachedSaysSo() throws {
        let message = try failure(ofMediaHolding: [:])
        #expect(message == "installing Windows failed: its media has no results")
    }

    // MARK: What goes on the media

    @Test(arguments: [("a\nb", "a\r\nb"), ("a\r\nb\n", "a\r\nb\r\n"), ("", ""), ("a", "a")])
    func scriptsGetCRLFWithoutDoublingWhatTheyHave(_ text: String, _ expected: String) {
        #expect(WindowsInstallMedia.crlf(text) == expected)
    }

    @Test func theAnswerFileIsWellFormedWithThisVMsValues() throws {
        let answerFile = try WindowsInstallMedia.answerFile(computerName: "dev-box")
        #expect(XMLParser(data: Data(answerFile.utf8)).parse())
        #expect(answerFile.contains("<ComputerName>dev-box</ComputerName>"))
        // A zone every Windows knows, since Setup may not know the host's: setup.ps1 sets that one. With
        // none here, Windows goes back to Pacific time after setup.ps1 (#107).
        #expect(answerFile.contains("<TimeZone>UTC</TimeZone>"))
        #expect(!answerFile.contains("@@"))
    }

    @Test(arguments: [
        ("America/Los_Angeles", "Pacific Standard Time"),
        ("Asia/Tokyo", "Tokyo Standard Time"),
        ("Antarctica/Troll", nil),
    ] as [(String, String?)])
    func aTimeZoneGetsItsWindowsName(_ identifier: String, _ expected: String?) {
        #expect(WindowsInstallMedia.windowsName(ofTimeZone: identifier) == expected)
    }

    /// The moments of a time zone file's lines, by their offset.
    private func offsets(in file: String) -> [Int: [Date]] {
        let lines = file.split(separator: "\n").dropFirst()
        return Dictionary(grouping: lines.map { $0.split(separator: " ").map { Int($0)! } }, by: { $0[1] })
            .mapValues { $0.map { Date(timeIntervalSince1970: TimeInterval($0[0])) } }
    }

    @Test func theTimeZoneFileNamesTheZoneAndGivesItsOffsetsEitherSideOfEachChange() throws {
        // 2027-01-01, a year in which Los Angeles's clocks change on 14 March and 7 November.
        let now = Date(timeIntervalSince1970: 1_798_761_600)
        let file = WindowsInstallMedia.timeZoneFile(for: TimeZone(identifier: "America/Los_Angeles")!, from: now)
        #expect(file.hasPrefix("Pacific Standard Time\n"))
        #expect(file.hasSuffix("\n"))
        let offsets = offsets(in: file)
        #expect(Set(offsets.keys) == [-8 * 3600, -7 * 3600])
        let summer = try #require(offsets[-7 * 3600])
        // 10:00 UTC on 14 March and 09:00 UTC on 7 November, and the second before the second change.
        #expect(summer.min() == Date(timeIntervalSince1970: 1_805_018_400))
        #expect(summer.max() == Date(timeIntervalSince1970: 1_825_577_999))
        // The start of every month over the year, and both sides of both changes.
        #expect(offsets.values.map(\.count).reduce(0, +) == 13 + 4)
    }

    @Test func aZoneWithNoWindowsNameGoesByItsOwnSoTheGuestMatchesItsOffsets() {
        // Not UTC, which a guest would take as is, though Troll's clocks are two hours ahead in summer.
        let file = WindowsInstallMedia.timeZoneFile(for: TimeZone(identifier: "Antarctica/Troll")!)
        #expect(file.hasPrefix("Antarctica/Troll\n"))
    }

    @Test func aZoneWhoseClocksDontChangeHasOneOffset() {
        let file = WindowsInstallMedia.timeZoneFile(for: TimeZone(identifier: "Asia/Tokyo")!)
        #expect(Set(offsets(in: file).keys) == [9 * 3600])
    }
}
