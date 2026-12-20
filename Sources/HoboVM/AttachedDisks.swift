import Foundation
import Synchronization

/// The disk images a create has attached. An interrupt exits with no chance to unwind, so everything a
/// create attaches goes through here, where `ejectAll` finds it: an image left attached holds on to its
/// deleted blocks, and an ISO its mount, until the next restart.
enum AttachedDisks {
    /// Those attached and not yet ejected.
    private static let disks = Mutex<Set<String>>([])

    /// Attaches `image` with diskutil's `options`. `disk` reads the disk's name from what diskutil prints.
    static func attach(_ image: URL, _ options: [String], disk: (Data) throws -> String) throws -> String {
        let name = try disk(try output("/usr/sbin/diskutil", ["image", "attach"] + options + [image.path]))
        disks.withLock { _ = $0.insert(name) }
        return name
    }

    /// Ejects `disk` unless that's been done already: macOS gives its number to the next disk attached,
    /// so a second eject could take someone else's. The lock is held throughout, so that an interrupt
    /// and the code it interrupts can't both eject it. One that fails with the disk still there stays
    /// listed for `ejectAll`.
    static func eject(_ disk: String, force: Bool = false) {
        disks.withLock { disks in
            guard disks.contains(disk) else { return }
            if force { try? runQuietly("/usr/sbin/diskutil", ["unmountDisk", "force", disk]) }
            let ejected = (try? runQuietly("/usr/sbin/diskutil", ["eject", disk])) != nil
            // diskutil's plist names a disk without its directory.
            let device = disk.hasPrefix("/") ? disk : "/dev/\(disk)"
            if ejected || !FileManager.default.fileExists(atPath: device) { disks.remove(disk) }
        }
    }

    /// Runs `body`, which names `disk` by its number, holding off an interrupt's `ejectAll`. Throws
    /// if that has ejected it already, since the number may be another disk's by now, which partitioning
    /// would erase. `body` can't attach or eject anything: that takes the same lock.
    static func whileAttached(_ disk: String, _ body: () throws -> Void) throws {
        try disks.withLock { disks in
            guard disks.contains(disk) else { throw VMError.cancelled }
            try body()
        }
    }

    /// For an interrupted create. Forced, since what was using the disks may still be running.
    static func ejectAll() {
        for disk in disks.withLock({ $0 }) {
            eject(disk, force: true)
        }
    }
}
