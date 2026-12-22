import XCTest
@testable import StorageBar

final class DiskSamplerTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000

    func testSlowPurgeableReadDoesNotBlockTheCaller() {
        let release = DispatchSemaphore(value: 0)
        let sampler = makeSampler(free: { 20 * self.gb }, purgeable: { release.wait(); return 70 * self.gb })
        let updated = expectation(description: "update")
        sampler.onUpdate = { updated.fulfill() }

        // Would deadlock here if the read ran on the calling thread.
        guard case .pending = sampler.sample() else {
            return XCTFail("Free space alone must not be reported as available")
        }
        release.signal()
        wait(for: [updated], timeout: 5)

        XCTAssertEqual(disk(sampler)?.available, 90 * gb)
        XCTAssertEqual(disk(sampler)?.free, 20 * gb)
    }

    func testFreeSpaceIsLiveBetweenPurgeableReads() {
        var free = 300 * gb
        var reads = 0
        let sampler = makeSampler(free: { free }, purgeable: { reads += 1; return 100 * self.gb })
        waitForUpdate(sampler)

        free = 250 * gb
        XCTAssertEqual(disk(sampler)?.available, 350 * gb)
        XCTAssertEqual(reads, 1)
    }

    func testFailedReadKeepsLastPurgeableValue() {
        var result: Int64? = 100 * gb
        let sampler = makeSampler(free: { 300 * self.gb }, purgeable: { result })
        waitForUpdate(sampler)
        result = nil
        waitForUpdate(sampler)
        XCTAssertEqual(disk(sampler)?.available, 400 * gb)
    }

    func testUnreadableVolumeIsUnavailable() {
        let sampler = DiskSampler(readVolume: { nil }, readPurgeable: { 0 })
        guard case .unavailable = sampler.sample() else { return XCTFail("Expected unavailable") }
    }

    func testPurgeableReadSchedule() {
        let now = Date()
        func needsRead(after seconds: TimeInterval, moved: Int64) -> Bool {
            DiskSampler.needsPurgeableRead(
                last: (now.addingTimeInterval(-seconds), 100 * gb), free: 100 * gb + moved, now: now
            )
        }
        XCTAssertTrue(DiskSampler.needsPurgeableRead(last: nil, free: 0, now: now))
        XCTAssertFalse(needsRead(after: 59, moved: 0))
        XCTAssertTrue(needsRead(after: 60, moved: 0))
        XCTAssertFalse(needsRead(after: 9, moved: -gb))
        XCTAssertTrue(needsRead(after: 10, moved: -gb))
        XCTAssertTrue(needsRead(after: 10, moved: gb))
    }

    private func makeSampler(free: @escaping () -> Int64, purgeable: @escaping () -> Int64?) -> DiskSampler {
        DiskSampler(
            readVolume: { DiskSampler.Volume(name: "Test", total: 1000 * self.gb, free: free()) },
            readPurgeable: purgeable
        )
    }

    private func waitForUpdate(_ sampler: DiskSampler) {
        let updated = expectation(description: "update")
        sampler.onUpdate = { updated.fulfill() }
        _ = sampler.sample(forcePurgeableRead: true)
        wait(for: [updated], timeout: 5)
        sampler.onUpdate = nil
    }

    private func disk(_ sampler: DiskSampler) -> DiskInfo? {
        guard case .ready(let disk) = sampler.sample() else { return nil }
        return disk
    }
}
