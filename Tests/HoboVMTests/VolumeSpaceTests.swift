import Foundation
import HoboCore
import Testing
@testable import HoboVM

/// Mounts a real (small) disk image, as `WindowsInstallMediaTests` does, so it is here with `runQuietly`.
struct VolumeSpaceTests {
    /// macOS says 0 is free there for a file the user asked for, which would refuse every download
    /// to an external disk and have Aizy show a full one.
    @Test func aDiskThatIsNotTheMacsOwnHasItsPlainFreeSpace() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-volume-test-\(UUID().uuidString)")
        let mount = directory.appending(path: "mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appending(path: "disk.asif")
        try runQuietly("/usr/sbin/diskutil", [
            "image", "create", "blank", "--format", "ASIF", "--fs", "APFS", "--volumeName", "HOBOSPACE", "--size", "200m", image.path,
        ])
        try runQuietly("/usr/sbin/diskutil", ["image", "attach", "--nobrowse", "--mountPoint", mount.path, image.path])
        defer { try? runQuietly("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }

        let free = try #require(VMStore(directory: mount.appending(path: "VMs")).freeBytes())
        #expect(free > 100 << 20)
        #expect(free < 200 << 20)
    }
}
