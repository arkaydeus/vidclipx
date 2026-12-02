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
        let clock = ContinuousClock()
        let started = clock.now
        let error = await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(Command(sh, ["-c", "sleep 30"]), timeout: .milliseconds(300))
        }
        #expect(error == .timedOut(after: .milliseconds(300)))
        #expect(clock.now - started < .seconds(5))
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
}
