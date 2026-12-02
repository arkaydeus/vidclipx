import Darwin
import Foundation
import Synchronization

/// A command to launch: an absolute executable path plus arguments.
public struct Command: Sendable, Hashable {
    public var executable: URL
    public var arguments: [String]
    /// `nil` inherits the current process environment.
    public var environment: [String: String]?
    public var currentDirectory: URL?

    public init(
        _ executable: URL,
        _ arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
    }
}

/// One line of output from a running process. Lines are split on LF, CR and CRLF,
/// so carriage-return progress updates arrive as separate lines.
public enum ProcessOutput: Sendable, Hashable {
    case stdout(String)
    case stderr(String)
}

public struct ProcessResult: Sendable, Hashable {
    public var stdoutLines: [String]
    public var stderrLines: [String]
    public var stdout: String { stdoutLines.joined(separator: "\n") }
    public var stderr: String { stderrLines.joined(separator: "\n") }
}

public enum ProcessRunnerError: Error, Sendable, Hashable, CustomStringConvertible {
    case launchFailed(executable: String, errno: Int32)
    case waitFailed(pid: Int32, errno: Int32)
    case nonZeroExit(code: Int32, stderrTail: [String])
    case killedBySignal(Int32, stderrTail: [String])
    case timedOut(after: Duration)

    public var description: String {
        switch self {
        case let .launchFailed(executable, errno):
            "Could not launch \(executable): \(String(cString: strerror(errno)))"
        case let .waitFailed(pid, errno):
            "Could not obtain exit status for process \(pid): \(String(cString: strerror(errno)))"
        case let .nonZeroExit(code, tail):
            "Process exited with code \(code)" + (tail.isEmpty ? "" : ":\n" + tail.joined(separator: "\n"))
        case let .killedBySignal(signal, tail):
            "Process was killed by signal \(signal)" + (tail.isEmpty ? "" : ":\n" + tail.joined(separator: "\n"))
        case let .timedOut(duration):
            "Process timed out after \(duration)"
        }
    }
}

/// Launches external tools (yt-dlp, ffmpeg, ...) and streams their output line by line.
///
/// Each child is spawned as the leader of its own process group, so cancelling the
/// consuming task terminates the child *and* anything it spawned (e.g. yt-dlp's ffmpeg).
/// Cancellation sends SIGTERM to the group, then SIGKILL after a grace period.
public enum ProcessRunner {
    public static let defaultGracePeriod: Duration = .seconds(3)

    /// Streams output lines. The stream finishes normally on exit code 0 and throws
    /// `ProcessRunnerError` otherwise. Cancelling the consumer kills the process group.
    ///
    /// `onExit` runs exactly once, after the child has been reaped (or failed to launch),
    /// including after cancellation, when the stream itself has already ended. Use it to
    /// clean up files the process was writing only once it can no longer write them.
    public static func stream(
        _ command: Command,
        gracePeriod: Duration = defaultGracePeriod,
        onExit: (@Sendable () -> Void)? = nil,
        onStderrBytes: (@Sendable (Data) -> Void)? = nil
    ) -> AsyncThrowingStream<ProcessOutput, any Error> {
        stream(command, gracePeriod: gracePeriod, onExit: onExit, onStderrBytes: onStderrBytes, reap: Darwin.waitpid)
    }

    typealias Reap = @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t

    static func stream(
        _ command: Command, gracePeriod: Duration = defaultGracePeriod,
        onExit: (@Sendable () -> Void)? = nil,
        onStderrBytes: (@Sendable (Data) -> Void)? = nil, reap: @escaping Reap
    ) -> AsyncThrowingStream<ProcessOutput, any Error> {
        AsyncThrowingStream { continuation in
            let child: SpawnedChild
            do {
                child = try SpawnedChild.spawn(command)
            } catch {
                continuation.finish(throwing: error)
                onExit?()
                return
            }

            let reader = Task {
                let tail = LineTail(limit: 30)
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await line in PipeLines.stream(fileDescriptor: child.stdoutFD) {
                            continuation.yield(.stdout(line))
                        }
                    }
                    group.addTask {
                        for await line in PipeLines.stream(fileDescriptor: child.stderrFD, onBytes: onStderrBytes) {
                            tail.append(line)
                            continuation.yield(.stderr(line))
                        }
                    }
                }
                let status = await child.exitStatus(reap: reap)
                defer { onExit?() }
                switch status {
                case .success(.exited(0)):
                    continuation.finish()
                case let .success(.exited(code)):
                    continuation.finish(throwing: ProcessRunnerError.nonZeroExit(code: code, stderrTail: tail.lines))
                case let .success(.signaled(signal)):
                    continuation.finish(throwing: ProcessRunnerError.killedBySignal(signal, stderrTail: tail.lines))
                case let .failure(error):
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    child.terminate(gracePeriod: gracePeriod)
                    reader.cancel()
                }
            }
        }
    }

    /// Runs to completion and collects all output. Throws `ProcessRunnerError` on a
    /// non-zero exit, and `.timedOut` if `timeout` elapses first (the process is killed).
    public static func run(
        _ command: Command,
        timeout: Duration? = nil,
        gracePeriod: Duration = defaultGracePeriod
    ) async throws -> ProcessResult {
        let collect: @Sendable () async throws -> ProcessResult = {
            try Task.checkCancellation()
            var out: [String] = []
            var err: [String] = []
            for try await line in stream(command, gracePeriod: gracePeriod) {
                switch line {
                case let .stdout(s): out.append(s)
                case let .stderr(s): err.append(s)
                }
            }
            // A cancelled consumer ends the stream early without an error; surface it.
            try Task.checkCancellation()
            return ProcessResult(stdoutLines: out, stderrLines: err)
        }
        guard let timeout else { return try await collect() }

        return try await withThrowingTaskGroup(of: ProcessResult?.self) { group in
            group.addTask { try await collect() }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let result = first else {
                throw ProcessRunnerError.timedOut(after: timeout)
            }
            return result
        }
    }
}

// MARK: - Internals

/// Keeps the last `limit` lines (used for error messages).
private final class LineTail: Sendable {
    private let storage: Mutex<[String]>
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
        self.storage = Mutex([])
    }

    func append(_ line: String) {
        storage.withLock { lines in
            lines.append(line)
            if lines.count > limit { lines.removeFirst(lines.count - limit) }
        }
    }

    var lines: [String] { storage.withLock { $0 } }
}

enum ExitStatus: Sendable, Hashable {
    case exited(Int32)
    case signaled(Int32)

    init(waitStatus status: Int32) {
        // Equivalent of the WIFEXITED / WEXITSTATUS / WTERMSIG macros.
        let low = status & 0x7f
        self = low == 0 ? .exited((status >> 8) & 0xff) : .signaled(low)
    }
}

/// A child spawned with posix_spawn in its own process group.
private final class SpawnedChild: Sendable {
    let pid: pid_t
    /// Read ends of the output pipes. Ownership passes to `PipeLines`, which closes them.
    let stdoutFD: Int32
    let stderrFD: Int32
    private let group = Mutex(GroupState())

    private struct GroupState {
        var cleanup: Task<Void, Never>?
        var reaped = false
    }

    private init(pid: pid_t, stdoutFD: Int32, stderrFD: Int32) {
        self.pid = pid
        self.stdoutFD = stdoutFD
        self.stderrFD = stderrFD
    }

    static func spawn(_ command: Command) throws -> SpawnedChild {
        var outFDs: [Int32] = [0, 0]
        var errFDs: [Int32] = [0, 0]
        guard pipe(&outFDs) == 0 else { throw ProcessRunnerError.launchFailed(executable: command.executable.path, errno: errno) }
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            throw ProcessRunnerError.launchFailed(executable: command.executable.path, errno: errno)
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outFDs[1], 1)
        posix_spawn_file_actions_adddup2(&fileActions, errFDs[1], 2)
        if let cwd = command.currentDirectory {
            let result = posix_spawn_file_actions_addchdir_np(&fileActions, cwd.path)
            guard result == 0 else {
                close(outFDs[0]); close(outFDs[1])
                close(errFDs[0]); close(errFDs[1])
                throw ProcessRunnerError.launchFailed(executable: command.executable.path, errno: result)
            }
        }

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New process group (pgid == pid); only fds 0-2 are inherited; default signal state.
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        )
        posix_spawnattr_setpgroup(&attributes, 0)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        let path = command.executable.path
        let argv = CStringArray([path] + command.arguments)
        let environment = command.environment ?? ProcessInfo.processInfo.environment
        let envp = CStringArray(environment.map { "\($0.key)=\($0.value)" })

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &fileActions, &attributes, argv.pointer, envp.pointer)
        close(outFDs[1])
        close(errFDs[1])
        guard rc == 0 else {
            close(outFDs[0]); close(errFDs[0])
            throw ProcessRunnerError.launchFailed(executable: path, errno: rc)
        }

        return SpawnedChild(pid: pid, stdoutFD: outFDs[0], stderrFD: errFDs[0])
    }

    func exitStatus(reap: @escaping ProcessRunner.Reap) async -> Result<ExitStatus, ProcessRunnerError> {
        let waitError: Int32? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [pid] in
                // Keep the leader's PID reserved until a concurrent group cleanup finishes.
                var info = siginfo_t()
                var result: Int32
                repeat { result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) }
                while result == -1 && errno == EINTR
                continuation.resume(returning: result == -1 ? errno : nil)
            }
        }
        let decision = group.withLock { state -> Result<ExitStatus, ProcessRunnerError>? in
            if let waitError {
                state.reaped = true
                return .failure(.waitFailed(pid: pid, errno: waitError))
            }
            guard state.cleanup == nil else { return nil }
            state.reaped = true
            return reapLeader(reap)
        }
        if let decision { return decision }
        await group.withLock { $0.cleanup }?.value
        return group.withLock { state in
            state.reaped = true
            return reapLeader(reap)
        }
    }

    private func reapLeader(_ reap: ProcessRunner.Reap) -> Result<ExitStatus, ProcessRunnerError> {
        var status: Int32 = 0
        var result: pid_t
        repeat { result = reap(pid, &status, 0) } while result == -1 && errno == EINTR
        guard result == pid else { return .failure(.waitFailed(pid: pid, errno: errno)) }
        return .success(ExitStatus(waitStatus: status))
    }

    /// SIGTERM and SIGKILL target the group even if its leader already exited.
    func terminate(gracePeriod: Duration) {
        group.withLock { state in
            guard !state.reaped, state.cleanup == nil, kill(-pid, SIGTERM) == 0 else { return }
            state.cleanup = Task.detached { [pid] in
                try? await Task.sleep(for: gracePeriod)
                kill(-pid, SIGKILL)
            }
        }
    }
}

/// Reads a pipe with a GCD read source and yields complete lines as soon as they
/// arrive (split on LF, CR and CRLF). Closes the descriptor when done or cancelled.
enum PipeLines {
    static func stream(fileDescriptor fd: Int32, onBytes: (@Sendable (Data) -> Void)? = nil) -> AsyncStream<String> {
        AsyncStream { continuation in
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let queue = DispatchQueue(label: "VidClipX.PipeLines")
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            // Only touched on `queue`.
            nonisolated(unsafe) var splitter = LineSplitter()
            nonisolated(unsafe) var buffer = [UInt8](repeating: 0, count: 64 * 1024)

            source.setEventHandler {
                while true {
                    let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if count > 0 {
                        if let onBytes { onBytes(Data(buffer[0..<count])) }
                        splitter.feed(buffer[0..<count]).forEach { continuation.yield($0) }
                    } else if count == -1, errno == EINTR {
                        continue
                    } else if count == -1, errno == EAGAIN {
                        return  // Drained; wait for the next event.
                    } else {
                        // EOF or a read error.
                        splitter.flush().forEach { continuation.yield($0) }
                        source.cancel()
                        return
                    }
                }
            }
            source.setCancelHandler {
                close(fd)
                continuation.finish()
            }
            continuation.onTermination = { _ in source.cancel() }
            source.resume()
        }
    }
}

struct LineSplitter {
    private var pending: [UInt8] = []
    private var lastWasCR = false

    mutating func feed(_ bytes: some Sequence<UInt8>) -> [String] {
        var lines: [String] = []
        for byte in bytes {
            switch byte {
            case 0x0A where lastWasCR:  // LF completing a CRLF: line already emitted.
                lastWasCR = false
            case 0x0A, 0x0D:
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
                lastWasCR = byte == 0x0D
            default:
                pending.append(byte)
                lastWasCR = false
            }
        }
        return lines
    }

    mutating func flush() -> [String] {
        defer { pending.removeAll() }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}

/// A NULL-terminated C string array that owns its strings.
private final class CStringArray {
    let pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let count: Int

    init(_ strings: [String]) {
        count = strings.count
        pointer = .allocate(capacity: count + 1)
        for (index, string) in strings.enumerated() {
            pointer[index] = strdup(string)
        }
        pointer[count] = nil
    }

    deinit {
        for index in 0..<count { free(pointer[index]) }
        pointer.deallocate()
    }
}
