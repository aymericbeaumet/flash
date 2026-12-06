import XCTest

@testable import flash

/// The resident's in-process AppleScript prints exactly what `osascript -e`
/// prints, and keeps its caller's deadline. Every script runs off main, as in
/// the resident; none addresses an app, so none needs Automation.
final class AppleScriptRunnerTests: XCTestCase {
  private func run(_ source: String, timeout: TimeInterval = 20) -> AppleScriptOutput {
    var output: AppleScriptOutput?
    let done = expectation(description: source)
    DispatchQueue.global(qos: .userInitiated).async {
      output = AppleScriptRunner.run(source, timeout: timeout)
      done.fulfill()
    }
    wait(for: [done], timeout: timeout + 30)
    return output ?? AppleScriptOutput(status: -2, stdout: "", stderr: "no output")
  }

  /// `/usr/bin/osascript -e <source>`, for the parity check.
  private func osascript(_ source: String) throws -> AppleScriptOutput {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", source]
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    let err = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return AppleScriptOutput(
      status: process.terminationStatus, stdout: String(decoding: out, as: UTF8.self),
      stderr: String(decoding: err, as: UTF8.self))
  }

  /// Every expectation is what `/usr/bin/osascript -e <source>` printed on
  /// macOS 26, byte for byte (the Rust SDK's `osa.rs` pins the same).
  func testResultsPrintLikeOsascript() {
    let cases: [(String, String)] = [
      ("return \"ok\"", "ok\n"),
      ("return \"a\" & return & \"b\"", "a\rb\n"),
      ("return \"x\" & tab & \"y\" & linefeed", "x\ty\n\n"),
      (
        "set AppleScript's text item delimiters to linefeed\nreturn {\"a\", \"b\"} as text",
        "a\nb\n"
      ),
      ("return {1, \"two\", 3.5}", "1, two, 3.5\n"),
      ("return {a:1, b:\"x\"}", "a:1, b:x\n"),
      ("return {}", "\n"),
      ("return {{1, 2}, {\"a\", {b:3}}}", "1, 2, a, b:3\n"),
      ("return {\"a, b\", \"c\"}", "a, b, c\n"),
      ("return 12345678901", "1.2345678901E+10\n"),
      ("return true", "true\n"),
      ("return 50", "50\n"),
      ("return 3.0", "3.0\n"),
      ("return -1.5E-7", "-1.5E-7\n"),
      ("return \"\"", "\n"),
      ("return missing value", "missing value\n"),
      ("return \"é ü 😀\"", "é ü 😀\n"),
      ("set x to 1", "1\n"),
      ("return", ""),
    ]
    for (source, stdout) in cases {
      XCTAssertEqual(run(source), AppleScriptOutput(status: 0, stdout: stdout, stderr: ""), source)
    }
  }

  /// No `0:0:` range when the error has no source position.
  func testErrorsPrintLikeOsascript() {
    let cases: [(String, String)] = [
      ("error \"boom\" number 42", "6:12: execution error: boom (42)\n"),
      ("error \"x\"", "6:9: execution error: x (-2700)\n"),
      ("error number 42", "0:15: execution error: An error of type 42 has occurred. (42)\n"),
      (
        "foo bar baz",
        "0:7: syntax error: A identifier can’t go after this identifier. (-2740)\n"
      ),
      (
        "return «class utf8» of \"x\"",
        "execution error: Can’t get «class utf8» of \"x\". (-1728)\n"
      ),
      (
        "error \"Notes got an error: Application isn’t running.\" number -600",
        "6:54: execution error: Notes got an error: Application isn’t running. (-600)\n"
      ),
    ]
    for (source, stderr) in cases {
      let output = run(source)
      XCTAssertEqual(output, AppleScriptOutput(status: 1, stdout: "", stderr: stderr), source)
      XCTAssertFalse(output.ok)
    }
  }

  /// The same scripts through `/usr/bin/osascript` on this Mac: every field
  /// matches, results and errors alike.
  func testOutputMatchesOsascriptOnThisMac() throws {
    let sources = [
      "return {1, \"two\", 3.5}",
      "return {a:1, b:\"x\", c:{true, missing value}}",
      "return missing value",
      "return (2 ^ 10) div 3",
      "return id of application \"Finder\"",
      "error \"x\" number 7",
      "return «class utf8» of \"x\"",
      "foo bar baz",
    ]
    for source in sources {
      XCTAssertEqual(run(source), try osascript(source), source)
    }
  }

  func testFailureAndResultTextShapeTheCallersAnswers() {
    let ok = AppleScriptOutput(status: 0, stdout: "playing\nSong\n", stderr: "")
    XCTAssertNil(ok.failure)
    XCTAssertEqual(ok.resultText, "playing\nSong")
    let failed = AppleScriptOutput(
      status: 1, stdout: "", stderr: "6:12: execution error: boom (42)\n")
    XCTAssertEqual(failed.failure, "applescript status=1 6:12: execution error: boom (42)")
    XCTAssertNil(failed.resultText)
    XCTAssertEqual(run("return 1 + 1").resultText, "2")
  }

  /// A missed deadline answers at once, and the script stops soon after, so
  /// its thread and slot are free again.
  func testMissedDeadlineTimesOutAndFreesItsSlot() {
    let started = Date()
    let output = run("repeat\nend repeat", timeout: 0.3)
    XCTAssertEqual(output.status, AppleScriptOutput.timeoutStatus)
    XCTAssertEqual(output.stderr, "applescript timed out timeout_ms=300")
    XCTAssertLessThan(Date().timeIntervalSince(started), 5)

    let group = DispatchGroup()
    let lock = NSLock()
    var answers: [Int: String] = [:]
    for index in 0..<AppleScriptRunner.maxScriptThreads {
      DispatchQueue.global().async(group: group) {
        let output = AppleScriptRunner.run("return \(index)", timeout: 20)
        lock.lock()
        answers[index] = output.stdout
        lock.unlock()
      }
    }
    XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
    for index in 0..<AppleScriptRunner.maxScriptThreads {
      XCTAssertEqual(answers[index], "\(index)\n")
    }
  }

  func testLateResultsBufferedBeforeTheWaitStillTimeOut() {
    for output in [
      AppleScriptOutput(status: 0, stdout: "late\n", stderr: ""),
      AppleScriptOutput(
        status: 1, stdout: "", stderr: "0:17: execution error: User canceled. (-128)\n"),
    ] {
      let result = ScriptResult(deadline: .now())
      result.finish(output)
      XCTAssertNil(result.wait())
    }
  }

  func testTimelyResultsKeepTheirSuccessOrScriptErrorWhenWaiterResumesLate() {
    for output in [
      AppleScriptOutput(status: 0, stdout: "ok\n", stderr: ""),
      AppleScriptOutput(
        status: 1, stdout: "", stderr: "0:17: execution error: User canceled. (-128)\n"),
    ] {
      let deadline = DispatchTime.now()
      let completedAt = deadline - .milliseconds(1)
      let result = ScriptResult(deadline: deadline)
      result.finish(output, at: completedAt)
      XCTAssertEqual(result.wait(), output)
    }
  }

  func testRunawayScriptStopsAtItsDeadline() {
    let started = Date()
    let output = AppleScriptRunner.execute(
      "repeat\n  try\n    set x to 1\n  end try\nend repeat",
      control: ScriptControl(timeout: 0.2))
    XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    XCTAssertEqual(output.status, 1)
    XCTAssertTrue(output.stderr.hasSuffix("(-128)\n"), output.stderr)
  }

  func testAbandonedScriptNeverEntersTheCompiler() {
    let control = ScriptControl(timeout: 600)
    control.abandon()
    let started = Date()
    let output = AppleScriptRunner.execute("foo bar baz", control: control)
    XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    XCTAssertEqual(output.status, AppleScriptOutput.timeoutStatus)
  }

  func testExpiredScriptNeverEntersTheCompiler() {
    let output = AppleScriptRunner.execute("foo bar baz", control: ScriptControl(timeout: 0))
    XCTAssertEqual(output.status, AppleScriptOutput.timeoutStatus)
  }

  /// More scripts than threads: each waits for a slot and gets its own
  /// answer.
  func testConcurrentScriptsEachGetTheirOwnResult() {
    let group = DispatchGroup()
    let lock = NSLock()
    var answers: [Int: String] = [:]
    let count = AppleScriptRunner.maxScriptThreads * 2
    for index in 0..<count {
      DispatchQueue.global().async(group: group) {
        let output = AppleScriptRunner.run("return \(index)", timeout: 30)
        lock.lock()
        answers[index] = output.stdout
        lock.unlock()
      }
    }
    XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
    for index in 0..<count {
      XCTAssertEqual(answers[index], "\(index)\n")
    }
  }

  func testEventTimeoutsAreCappedByTheDeadline() {
    XCTAssertEqual(AppleScriptRunner.clampTicks(-1, remaining: 1), 61, "default timeout")
    XCTAssertEqual(AppleScriptRunner.clampTicks(-2, remaining: 1), 61, "no timeout")
    XCTAssertEqual(AppleScriptRunner.clampTicks(7200, remaining: 1), 61)
    XCTAssertEqual(AppleScriptRunner.clampTicks(30, remaining: 1), 30, "a shorter timeout stands")
    XCTAssertEqual(AppleScriptRunner.clampTicks(7200, remaining: 0.01), 1)
  }

  /// Repeated runs of the same source reuse the single persistent OSA worker
  /// thread and its compiled `OSAID` without recompiling or spawning threads.
  func testPersistentWorkerReusesThreadAndCompiledScriptCache() {
    let runtime = OSAScriptRuntime(cacheCapacity: 4)
    defer { runtime.shutdown() }

    let source = "return 40 + 2"
    let first = runtime.run(source, timeout: 20)
    XCTAssertEqual(first, AppleScriptOutput(status: 0, stdout: "42\n", stderr: ""))
    let afterFirst = runtime.stats
    XCTAssertEqual(afterFirst.workerSpawns, 1)
    XCTAssertEqual(afterFirst.compileCount, 1)
    XCTAssertEqual(afterFirst.cacheHitCount, 0)
    XCTAssertTrue(afterFirst.hasActiveWorker)

    for _ in 0..<4 {
      XCTAssertEqual(runtime.run(source, timeout: 20), first)
    }
    let afterRepeats = runtime.stats
    XCTAssertEqual(afterRepeats.workerSpawns, 1, "one persistent worker serves all runs")
    XCTAssertEqual(afterRepeats.activeWorkerID, afterFirst.activeWorkerID)
    XCTAssertEqual(afterRepeats.compileCount, 1, "source compiles once")
    XCTAssertEqual(afterRepeats.cacheHitCount, 4, "subsequent runs hit the compiled cache")
  }

  /// Bounded LRU eviction disposes the least-recently-used compiled `OSAID`
  /// while retaining hot scripts.
  func testCompiledScriptCacheEvictsLeastRecentlyUsedEntries() {
    let runtime = OSAScriptRuntime(cacheCapacity: 2)
    defer { runtime.shutdown() }

    XCTAssertEqual(runtime.run("return \"a\"", timeout: 20).stdout, "a\n")
    XCTAssertEqual(runtime.run("return \"b\"", timeout: 20).stdout, "b\n")
    // Touch "a" so "b" becomes LRU.
    XCTAssertEqual(runtime.run("return \"a\"", timeout: 20).stdout, "a\n")
    // Insert "c" -> evicts "b", keeps "a".
    XCTAssertEqual(runtime.run("return \"c\"", timeout: 20).stdout, "c\n")
    XCTAssertEqual(runtime.stats.compileCount, 3)
    XCTAssertEqual(runtime.stats.cacheHitCount, 1)
    XCTAssertEqual(runtime.stats.cacheEvictionCount, 1)

    // "a" is still cached (hit), while "b" must recompile (miss + eviction).
    XCTAssertEqual(runtime.run("return \"a\"", timeout: 20).stdout, "a\n")
    XCTAssertEqual(runtime.stats.cacheHitCount, 2)
    XCTAssertEqual(runtime.stats.compileCount, 3)

    XCTAssertEqual(runtime.run("return \"b\"", timeout: 20).stdout, "b\n")
    XCTAssertEqual(runtime.stats.compileCount, 4)
    XCTAssertEqual(runtime.stats.cacheEvictionCount, 2)
  }

  /// Reusing one persistent component and compiled `OSAID` must not leak
  /// `AppleScript's text item delimiters` or script-level `property` mutations
  /// between invocations.
  func testPersistentWorkerIsolatesDelimitersAndScriptProperties() {
    let runtime = OSAScriptRuntime(cacheCapacity: 8)
    defer { runtime.shutdown() }

    let mutateDelims =
      "set AppleScript's text item delimiters to linefeed\nreturn {\"a\", \"b\"} as text"
    XCTAssertEqual(runtime.run(mutateDelims, timeout: 20).stdout, "a\nb\n")
    XCTAssertEqual(
      runtime.run("return {\"a\", \"b\"} as text", timeout: 20).stdout, "ab\n",
      "text item delimiters must reset between scripts")

    let stateful = "property n : 0\nset n to n + 1\nreturn n"
    XCTAssertEqual(runtime.run(stateful, timeout: 20).stdout, "1\n")
    XCTAssertEqual(
      runtime.run(stateful, timeout: 20).stdout, "1\n",
      "cached script execution must not retain mutated property values")
    XCTAssertEqual(runtime.stats.cacheHitCount, 1)
  }

  /// A runaway script cancelled by `activeProc` unwinds inside hard grace,
  /// keeping the persistent worker and its cache intact for subsequent scripts.
  func testActiveProcTimeoutRecoversWithoutReplacingWorker() {
    let runtime = OSAScriptRuntime(cacheCapacity: 4, hardGrace: 2.0)
    defer { runtime.shutdown() }

    XCTAssertEqual(runtime.run("return \"warm\"", timeout: 20).stdout, "warm\n")
    let workerBefore = runtime.stats.activeWorkerID

    let timedOut = runtime.run("repeat\nend repeat", timeout: 0.15)
    XCTAssertEqual(timedOut.status, AppleScriptOutput.timeoutStatus)

    XCTAssertEqual(runtime.run("return \"warm\"", timeout: 20).stdout, "warm\n")
    let after = runtime.stats
    XCTAssertEqual(after.workerSpawns, 1, "activeProc cancellation reuses the same worker")
    XCTAssertEqual(after.activeWorkerID, workerBefore)
    XCTAssertEqual(after.detachCount, 0)
    XCTAssertEqual(after.cacheHitCount, 1, "compiled cache survived the timeout")
  }

  /// A script wedged outside `activeProc` past hard grace detaches its worker
  /// and starts a clean replacement so later scripts proceed without corruption,
  /// and the detached worker cleans up once it finally unblocks.
  func testWedgedScriptPastHardGraceDetachesAndReplacesWorker() {
    let enteredHang = DispatchSemaphore(value: 0)
    let releaseHang = DispatchSemaphore(value: 0)
    let runtime = OSAScriptRuntime(
      cacheCapacity: 4,
      hardGrace: 0.05,
      maxDetachedWorkers: 2
    ) { source, _, workerID in
      if source == "hang" {
        enteredHang.signal()
        releaseHang.wait()
        return AppleScriptOutput(status: 0, stdout: "late\n", stderr: "")
      }
      return AppleScriptOutput(status: 0, stdout: "\(source):\(workerID)\n", stderr: "")
    }
    defer {
      releaseHang.signal()
      runtime.shutdown()
    }

    // Run 1: worker #1 handles a normal job.
    XCTAssertEqual(runtime.run("first", timeout: 5).stdout, "first:1\n")
    XCTAssertEqual(runtime.stats.workerSpawns, 1)

    // Run 2: worker #1 hangs past both caller timeout and hard grace.
    let hung = runtime.run("hang", timeout: 0.05)
    XCTAssertEqual(hung.status, AppleScriptOutput.timeoutStatus)
    XCTAssertEqual(enteredHang.wait(timeout: .now() + 5), .success)

    // Run 3: waits past hard grace (50 ms), detaches worker #1, spawns worker #2,
    // and completes immediately on worker #2.
    let recovered = runtime.run("second", timeout: 5)
    XCTAssertEqual(recovered.stdout, "second:2\n")
    XCTAssertEqual(runtime.stats.workerSpawns, 2)
    XCTAssertEqual(runtime.stats.detachCount, 1)
    XCTAssertEqual(runtime.stats.liveDetachedWorkers, 1)

    // Release the wedged worker and verify it exits cleanly without corrupting worker #2.
    releaseHang.signal()
    let deadline = Date().addingTimeInterval(5)
    while runtime.stats.liveDetachedWorkers > 0, Date() < deadline { usleep(5_000) }
    XCTAssertEqual(runtime.stats.liveDetachedWorkers, 0)
    XCTAssertEqual(runtime.run("third", timeout: 5).stdout, "third:2\n")
    XCTAssertEqual(runtime.stats.workerSpawns, 2)
  }

  func testShutdownStopsPersistentWorkerCleanly() {
    let runtime = OSAScriptRuntime(cacheCapacity: 4)
    XCTAssertEqual(runtime.run("return 7", timeout: 20).stdout, "7\n")
    XCTAssertTrue(runtime.stats.hasActiveWorker)
    runtime.shutdown()
    XCTAssertFalse(runtime.stats.hasActiveWorker)
    let after = runtime.run("return 8", timeout: 5)
    XCTAssertFalse(after.ok)
  }
}
