import Foundation

/// Startup-disk readings that never block the caller on the slow part.
///
/// Free space comes from a cheap file-system query on every sample. The
/// purgeable amount goes through CacheDelete, which can take hundreds of
/// milliseconds, so it is read on a background queue and carried forward
/// between reads. Use from the main thread only.
final class DiskSampler {
    struct Volume {
        let name: String
        let total: Int64
        let free: Int64
    }

    enum Sample {
        /// The first purgeable read hasn't finished. Free space alone would
        /// understate what is available and could trigger a false warning.
        case pending
        case unavailable
        case ready(DiskInfo)
    }

    /// Minimum time between purgeable reads while free space is moving.
    static let activeInterval: TimeInterval = 10
    /// Time between purgeable reads while free space is steady.
    static let idleInterval: TimeInterval = 60
    /// Change in free space that counts as moving.
    static let significantChange: Int64 = 500_000_000

    /// Called on the main queue when a background read finishes.
    var onUpdate: (() -> Void)?

    private let readVolume: () -> Volume?
    private let readPurgeable: () -> Int64?
    private let now: () -> Date
    private var purgeable: Int64?
    private var lastRead: (at: Date, free: Int64)?
    private var isReading = false

    init(
        readVolume: @escaping () -> Volume? = SystemStats.startupVolume,
        readPurgeable: @escaping () -> Int64? = SystemStats.purgeableSpace,
        now: @escaping () -> Date = Date.init
    ) {
        self.readVolume = readVolume
        self.readPurgeable = readPurgeable
        self.now = now
    }

    func sample(forcePurgeableRead: Bool = false) -> Sample {
        guard let volume = readVolume() else { return .unavailable }
        if forcePurgeableRead || Self.needsPurgeableRead(last: lastRead, free: volume.free, now: now()) {
            startPurgeableRead(free: volume.free, urgent: forcePurgeableRead)
        }
        guard let purgeable else { return .pending }
        return .ready(DiskInfo(
            volumeName: volume.name,
            total: volume.total,
            available: volume.free + purgeable,
            free: volume.free
        ))
    }

    static func needsPurgeableRead(last: (at: Date, free: Int64)?, free: Int64, now: Date) -> Bool {
        guard let last else { return true }
        let isMoving = abs(free - last.free) >= significantChange
        return now.timeIntervalSince(last.at) >= (isMoving ? activeInterval : idleInterval)
    }

    private func startPurgeableRead(free: Int64, urgent: Bool) {
        guard !isReading else { return }
        isReading = true
        let readPurgeable = readPurgeable
        DispatchQueue.global(qos: urgent ? .userInitiated : .utility).async { [weak self] in
            let result = readPurgeable()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isReading = false
                self.lastRead = (self.now(), free)
                self.purgeable = result ?? self.purgeable ?? 0
                self.onUpdate?()
            }
        }
    }
}
