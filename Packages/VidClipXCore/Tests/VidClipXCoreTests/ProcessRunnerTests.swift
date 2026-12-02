import Darwin
import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

private let sh = URL(filePath: "/bin/sh")


@Suite struct ProcessRunnerTests {
    @Test func streamsStdoutAndStderrLines() async throws {
        let result = try await ProcessRunner.run(Command(sh, ["-c", #"printf 'a\nb\rc\r\n'; echo oops >&2"#]))
        #expect(result.stdoutLines == ["a", "b", "c"])
        #expect(result.stderrLines == ["oops"])
    }

    /// Progress parsing depends on lines arriving while the process is still running.
    @Test func linesArriveBeforeTheProcessExits() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        for try await line in ProcessRunner.stream(Command(sh, ["-c", "echo first; sleep 5; echo second"])) {
            #expect(line == .stdout("first"))
            #expect(clock.now - started < .seconds(2))
            break  // Stops consuming, which kills the process.
        }
        #expect(clock.now - started < .seconds(4))
    }

    @Test func lineSplitterHandlesCRLFAndChunkBoundaries() {
        var splitter = LineSplitter()
        #expect(splitter.feed(Array("10%\r20".utf8)) == ["10%"])
        #expect(splitter.feed(Array("%\r\n".utf8)) == ["20%"])
        #expect(splitter.feed(Array("\n\nlast".utf8)) == ["", ""])
        #expect(splitter.flush() == ["last"])
        #expect(splitter.flush() == [])
    }

    @Test func nonZeroExitThrowsWithStderrTail() async throws {
        let error = await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(Command(sh, ["-c", "echo first >&2; echo last >&2; exit 3"]))
        }
        #expect(error == .nonZeroExit(code: 3, stderrTail: ["first", "last"]))
    }

    @Test func missingExecutableFailsToLaunch() async throws {
        await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(Command(URL(filePath: "/nonexistent/tool")))
        }
    }

    @Test func honoursEnvironmentAndWorkingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
        let canonical = try #require(realpath(directory.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        let result = try await ProcessRunner.run(
            Command(sh, ["-c", "echo $VCX_TEST; pwd -P"], environment: ["VCX_TEST": "hello"], currentDirectory: directory)
        )
        #expect(result.stdoutLines.first == "hello")
        #expect(result.stdoutLines.last == canonical)
    }

    @Test func timeoutKillsProcess() async throws {
        let directory = try TemporaryDirectory()
        let pidFile = directory.url.appending(path: "descendant.pid")
        let clock = ContinuousClock()
        let started = clock.now
        let error = await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(
                Command(sh, ["-c", #"sleep 30 & echo "$!" > "$1"; wait"#, "fixture", pidFile.path]),
                timeout: .seconds(1),
                gracePeriod: .milliseconds(150)
            )
        }
        #expect(error == .timedOut(after: .seconds(1)))
        #expect(clock.now - started < .seconds(5))
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(pid_t(text))
        #expect(try await eventually { kill(pid, 0) == -1 && errno == ESRCH })
    }

    /// Cancelling must kill grandchildren too (e.g. the ffmpeg that yt-dlp spawns).
    @Test func cancellationKillsTheWholeProcessGroup() async throws {
        let grandchild = Mutex<pid_t?>(nil)
        let consumer = Task {
            for try await line in ProcessRunner.stream(Command(sh, ["-c", "sleep 30 & echo $!; wait"])) {
                if case let .stdout(text) = line, let pid = pid_t(text) {
                    grandchild.withLock { $0 = pid }
                }
            }
        }
        var pid: pid_t?
        for _ in 0..<100 where pid == nil {
            try await Task.sleep(for: .milliseconds(20))
            pid = grandchild.withLock { $0 }
        }
        let sleeper = try #require(pid)
        #expect(kill(sleeper, 0) == 0)

        consumer.cancel()
        _ = await consumer.result

        var alive = true
        for _ in 0..<100 where alive {
            try await Task.sleep(for: .milliseconds(50))
            alive = kill(sleeper, 0) == 0
        }
        #expect(!alive, "grandchild \(sleeper) survived cancellation")
    }

    @Test(arguments: [true, false])
    func cancelsTermIgnoringDescendantsWhenLeaderExits(leaderExitsBeforeCancellation: Bool) async throws {
        let script = #"""
        echo "leader $$"
        /bin/sh -c 'trap "" TERM; echo "descendant $$"; exec /bin/sleep 30' &
        """# + (leaderExitsBeforeCancellation ? "\nexit 0" : "\nwait")
        let pids = Mutex<[String: pid_t]>([:])
        let consumer = Task {
            for try await line in ProcessRunner.stream(Command(sh, ["-c", script]), gracePeriod: .milliseconds(200)) {
                guard case let .stdout(text) = line else { continue }
                let fields = text.split(separator: " ")
                if fields.count == 2, let pid = pid_t(fields[1]) {
                    pids.withLock { $0[String(fields[0])] = pid }
                }
            }
        }
        defer { consumer.cancel() }
        try await #require(eventually { pids.withLock { $0.count } == 2 })
        let leader = try #require(pids.withLock { $0["leader"] })
        let descendant = try #require(pids.withLock { $0["descendant"] })
        #expect(kill(descendant, 0) == 0)
        if leaderExitsBeforeCancellation {
            try await #require(eventually {
                let process = try? await ProcessRunner.run(Command(URL(filePath: "/bin/ps"), ["-o", "stat=", "-p", "\(leader)"]))
                return process == nil || process?.stdout.hasPrefix("Z") == true
            })
        }

        consumer.cancel()
        _ = await consumer.result
        #expect(try await eventually { kill(descendant, 0) == -1 && errno == ESRCH })
        #expect(try await eventually { kill(leader, 0) == -1 && errno == ESRCH })
    }

    /// Downloads clean up partial files only after yt-dlp can no longer write them.
    @Test func onExitRunsAfterTheProcessExitsEvenWhenCancelled() async throws {
        let exited = Mutex(0)
        let pidValue = Mutex<pid_t?>(nil)
        let consumer = Task {
            let stream = ProcessRunner.stream(
                Command(sh, ["-c", "echo $$; sleep 30 & wait"]), gracePeriod: .milliseconds(100),
                onExit: { exited.withLock { $0 += 1 } }
            )
            for try await line in stream {
                if case let .stdout(text) = line { pidValue.withLock { $0 = pid_t(text) } }
            }
        }
        try await #require(eventually { pidValue.withLock { $0 } != nil })
        #expect(exited.withLock { $0 } == 0)
        consumer.cancel()
        _ = await consumer.result
        #expect(try await eventually { exited.withLock { $0 } == 1 })
        let pid = try #require(pidValue.withLock { $0 })
        #expect(kill(pid, 0) == -1 && errno == ESRCH)

        let normal = Mutex(0)
        for try await _ in ProcessRunner.stream(Command(sh, ["-c", "exit 0"]), onExit: { normal.withLock { $0 += 1 } }) {}
        #expect(try await eventually { normal.withLock { $0 } == 1 })
        let launchFailure = Mutex(0)
        await #expect(throws: ProcessRunnerError.self) {
            for try await _ in ProcessRunner.stream(Command(URL(filePath: "/nonexistent/tool")), onExit: {
                launchFailure.withLock { $0 += 1 }
            }) {}
        }
        #expect(launchFailure.withLock { $0 } == 1)
    }

    @Test func reportsWaitpidFailureAfterSpawn() async throws {
        let error = await #expect(throws: ProcessRunnerError.self) {
            let stream = ProcessRunner.stream(Command(sh, ["-c", "exit 0"])) { pid, status, options in
                guard Darwin.waitpid(pid, status, options) == pid else { return -1 }
                errno = ECHILD
                return -1
            }
            for try await _ in stream {}
        }
        guard case let .waitFailed(pid, code) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(pid > 0)
        #expect(code == ECHILD)
    }
}
