import XCTest
@testable import StorageBar

final class FormattingTests: XCTestCase {
    func testFormatBytesShort() {
        XCTAssertEqual(SystemStats.formatBytesShort(246_000_000_000), "246 GB")
        XCTAssertEqual(SystemStats.formatBytesShort(85_300_000_000), "85.3 GB")
        XCTAssertEqual(SystemStats.formatBytesShort(1_500_000_000_000), "1.50 TB")
        XCTAssertEqual(SystemStats.formatBytesShort(500_000_000), "500 MB")
    }

    func testFormatMinutes() {
        XCTAssertEqual(SystemStats.formatMinutes(45), "45m")
        XCTAssertEqual(SystemStats.formatMinutes(60), "1h 0m")
        XCTAssertEqual(SystemStats.formatMinutes(65), "1h 5m")
        XCTAssertEqual(SystemStats.formatMinutes(150), "2h 30m")
    }
}

final class DiskInfoTests: XCTestCase {
    func testDerivedValues() {
        let disk = DiskInfo(volumeName: "Test", total: 1000, available: 400, free: 300)
        XCTAssertEqual(disk.used, 600)
        XCTAssertEqual(disk.purgeable, 100)
        XCTAssertEqual(disk.usedFraction, 0.6, accuracy: 0.0001)
    }

    func testValuesNeverNegative() {
        // available can momentarily exceed total in odd snapshots; derived values must clamp.
        let disk = DiskInfo(volumeName: "Test", total: 100, available: 150, free: 200)
        XCTAssertEqual(disk.used, 0)
        XCTAssertEqual(disk.purgeable, 0)
    }

    func testZeroTotalDoesNotDivideByZero() {
        let disk = DiskInfo(volumeName: "Test", total: 0, available: 0, free: 0)
        XCTAssertEqual(disk.usedFraction, 0)
    }
}

final class VolumeInfoTests: XCTestCase {
    func testEquatableComparesAllFields() {
        let url = URL(fileURLWithPath: "/Volumes/Test")
        let volume = VolumeInfo(url: url, name: "Test", total: 1000, available: 400)
        let matchingVolume = VolumeInfo(url: url, name: "Test", total: 1000, available: 400)
        let differentAvailable = VolumeInfo(url: url, name: "Test", total: 1000, available: 399)

        XCTAssertEqual(volume, matchingVolume)
        XCTAssertNotEqual(volume, differentAvailable)
    }
}

final class SystemStatsLiveTests: XCTestCase {
    func testDiskReturnsPlausibleValues() throws {
        let volume = try XCTUnwrap(SystemStats.startupVolume())
        XCTAssertGreaterThan(volume.total, 0)
        XCTAssertGreaterThan(volume.free, 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(SystemStats.purgeableSpace()), 0)
    }

    func testMemoryReturnsPlausibleValues() throws {
        let memory = try XCTUnwrap(SystemStats.memory())
        XCTAssertGreaterThan(memory.used, 0)
        XCTAssertLessThan(memory.used, memory.total)
    }

    func testCPUUsageAfterTwoSamples() {
        _ = SystemStats.cpuUsage()
        Thread.sleep(forTimeInterval: 0.1)
        let usage = SystemStats.cpuUsage()
        XCTAssertNotNil(usage)
        if let usage {
            XCTAssertGreaterThanOrEqual(usage, 0)
            XCTAssertLessThanOrEqual(usage, 100)
        }
    }

    func testUptimeFormat() {
        let uptime = SystemStats.uptime()
        let pattern = #"^(\d+d )?(\d+h )?\d+m$"#
        XCTAssertNotNil(
            uptime.range(of: pattern, options: .regularExpression),
            "unexpected uptime format: \(uptime)"
        )
    }

    func testDirectorySizeOfUnreadableDirectoryIsNil() {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        XCTAssertNil(SystemStats.directorySize(missing))
    }

    func testDirectorySizeCountsFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("storagebar-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 0, count: 10_000).write(to: dir.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 20_000).write(to: dir.appendingPathComponent("b.bin"))

        let size = try XCTUnwrap(SystemStats.directorySize(dir))
        // Allocated size is at least the logical bytes written.
        XCTAssertGreaterThanOrEqual(size, 30_000)
    }

    func testDirectorySizeMatchesFileSystemBlocks() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("storagebar-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let root = dir.appendingPathComponent("root")
        let outside = dir.appendingPathComponent("outside")
        let nested = root.appendingPathComponent("a/ünïcødé 📁/c")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        // More entries than one getattrlistbulk buffer holds.
        var files = (0..<3_000).map { root.appendingPathComponent("file-\($0)-\(String(repeating: "x", count: 60))") }
        files.append(nested.appendingPathComponent("deep.bin"))
        files.append(root.appendingPathComponent(".hidden"))
        for file in files { try Data(repeating: 7, count: 5_000).write(to: file) }
        try Data(count: 0).write(to: root.appendingPathComponent("empty"))

        // Links inside the tree must not be followed.
        try Data(repeating: 7, count: 1_000_000).write(to: outside.appendingPathComponent("big.bin"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("dir-link"), withDestinationURL: outside)
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("file-link"),
            withDestinationURL: outside.appendingPathComponent("big.bin")
        )

        let expected = try files.reduce(Int64(0)) { sum, file in
            var info = stat()
            guard lstat(file.path, &info) == 0 else { throw POSIXError(.EIO) }
            return sum + Int64(info.st_blocks) * 512
        }
        XCTAssertEqual(SystemStats.directorySize(root), expected)

        let link = dir.appendingPathComponent("root-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertEqual(SystemStats.directorySize(link), expected, "A symlinked root is followed")
    }
}

final class UpdateCheckerTests: XCTestCase {
    func testVersionComparison() {
        XCTAssertTrue(UpdateChecker.isVersion("1.2.0", newerThan: "1.1.0"))
        XCTAssertTrue(UpdateChecker.isVersion("v1.2.0", newerThan: "1.1.0"))
        XCTAssertTrue(UpdateChecker.isVersion("1.10.0", newerThan: "1.9.0"))
        XCTAssertTrue(UpdateChecker.isVersion("2.0", newerThan: "1.9.9"))
        XCTAssertTrue(UpdateChecker.isVersion("10.0.0", newerThan: "9.9.9"))
        XCTAssertTrue(UpdateChecker.isVersion("1.2.0", newerThan: "1.2"))
        XCTAssertFalse(UpdateChecker.isVersion("1.1.0", newerThan: "1.1.0"))
        XCTAssertFalse(UpdateChecker.isVersion("1.0.9", newerThan: "1.1.0"))
        XCTAssertFalse(UpdateChecker.isVersion("v1.1.0", newerThan: "v1.2.0"))
    }
}
