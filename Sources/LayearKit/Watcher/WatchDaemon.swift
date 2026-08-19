import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Runs `Pipeline.scan()` on a loop: whenever the Voice Memos directory
/// changes, and at least once per `interval`.
///
/// One daemon per machine — an `flock` on `watch.lock` makes a second `layear
/// watch` refuse to start rather than race the first one through the same
/// state database. Scans never overlap: triggers that arrive during a scan
/// coalesce into a single scan afterwards.
public struct WatchDaemon {
    private let pipeline: Pipeline
    private let recordingsDir: URL
    private let interval: TimeInterval
    private let lockURL: URL

    /// Bursts of filesystem events (Voice Memos writes a recording, its
    /// metadata, then the database) collapse into one trigger this far apart.
    private static let debounceSeconds: TimeInterval = 2

    public init(
        pipeline: Pipeline,
        recordingsDir: URL,
        interval: TimeInterval = 60,
        lockURL: URL = LayearPaths.stateDir.appendingPathComponent("watch.lock")
    ) {
        self.pipeline = pipeline
        self.recordingsDir = recordingsDir
        self.interval = interval
        self.lockURL = lockURL
    }

    // MARK: - Lock

    /// Takes the exclusive watch lock and writes this process's pid into it.
    /// Internal so tests can exercise contention without running the loop.
    @discardableResult
    func acquireLock() throws -> Int32 {
        try? FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            throw LayearError(
                code: .unexpected,
                message: "could not open watch lock at \(lockURL.path) (errno \(errno))",
                hint: "check the state directory is writable"
            )
        }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let holder = Self.pid(inLockFileAt: lockURL)
            close(fd)
            throw LayearError(
                code: .unexpected,
                message: "another layear watch already holds \(lockURL.path) (pid \(holder))",
                hint: "stop the other layear watch first"
            )
        }

        ftruncate(fd, 0)
        let pid = Array("\(getpid())\n".utf8)
        _ = pid.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return fd
    }

    private static func pid(inLockFileAt url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "unknown" }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "unknown" : text
    }

    private func releaseLock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    // MARK: - Run loop

    public func run() async throws {
        let lockFD = try acquireLock()
        defer { releaseLock(lockFD) }

        let queue = DispatchQueue(label: "sh.layear.watch")
        let stopped = Flag()
        let debouncer = Debouncer(queue: queue, delay: Self.debounceSeconds)

        let (triggers, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        var sources: [any DispatchSourceProtocol] = []
        defer {
            debouncer.cancel()
            for source in sources { source.cancel() }
        }

        // Directory writes — a new recording landing, or Voice Memos updating
        // its database.
        let dirFD = open(recordingsDir.path, O_EVTONLY)
        if dirFD >= 0 {
            let fsSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: .write,
                queue: queue
            )
            fsSource.setEventHandler {
                debouncer.schedule { continuation.yield(()) }
            }
            fsSource.setCancelHandler { close(dirFD) }
            fsSource.resume()
            sources.append(fsSource)
        }

        // Floor: scan at least this often even if nothing fires.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { continuation.yield(()) }
        timer.resume()
        sources.append(timer)

        // SIG_IGN first so the default terminate-now disposition never wins the
        // race with the dispatch source being installed.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        defer {
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
        for number in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                stopped.set()
                continuation.finish()
            }
            source.resume()
            sources.append(source)
        }

        // Scan once on startup: whatever arrived while the daemon was down is
        // waiting right now.
        continuation.yield(())

        for await _ in triggers {
            if stopped.isSet { break }
            _ = await pipeline.scan()
        }
    }

    // MARK: - Helpers

    /// One-way stop flag, set from a signal handler and read by the loop.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    /// Collapses a burst of events into one call, `delay` after the last of
    /// them. All state is confined to `queue`, which must be serial.
    private final class Debouncer: @unchecked Sendable {
        private let queue: DispatchQueue
        private let delay: TimeInterval
        private var pending: DispatchWorkItem?

        init(queue: DispatchQueue, delay: TimeInterval) {
            self.queue = queue
            self.delay = delay
        }

        func schedule(_ body: @escaping @Sendable () -> Void) {
            queue.async { [self] in
                pending?.cancel()
                let item = DispatchWorkItem(block: body)
                pending = item
                queue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }

        func cancel() {
            queue.async { [self] in
                pending?.cancel()
                pending = nil
            }
        }
    }
}
