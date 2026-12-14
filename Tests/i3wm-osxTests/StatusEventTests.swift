import XCTest
@testable import i3wm_osx

final class StatusEventTests: XCTestCase {
    func testStatusFeedWakesChildImmediatelyOnTrigger() {
        let initExp = expectation(description: "initial status block")
        let wokeExp = expectation(description: "woken status block")
        var received: [String] = []

        let command = """
        printf '{"version":1}\\n[\\n[{"full_text":"init"}]\\n'
        while read -r -t 10 ev; do
          printf ',[{"full_text":"woke:%s"}]\\n' "$ev"
        done
        """
        let feed = StatusFeed(command: command, debounceInterval: 0.02, inFlightTimeout: 2.0) { blocks in
            let text = blocks.map(\.text).joined()
            received.append(text)
            if text == "init" {
                initExp.fulfill()
            } else if text == "woke:battery" {
                wokeExp.fulfill()
            }
        }
        defer { feed.stop() }
        feed.start()

        wait(for: [initExp], timeout: 2.0)
        let startedAt = Date()
        feed.triggerRefresh(reason: "battery")
        wait(for: [wokeExp], timeout: 1.5)

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.5)
        XCTAssertEqual(received, ["init", "woke:battery"])
    }

    func testStatusFeedCoalescesBurstAndDeliversLatestEventAfterInFlightEmission() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-feed-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let sentinel = tempDir.appendingPathComponent("started").path

        let initExp = expectation(description: "initial block")
        let firstWokeExp = expectation(description: "first in-flight wakeup")
        let finalWokeExp = expectation(description: "coalesced latest wakeup")
        var received: [String] = []

        let command = """
        printf '[{"full_text":"init"}]\\n'
        while read -r -t 10 ev; do
          printf '%s\\n' "$ev" > '\(sentinel)'
          sleep 0.35
          printf '[{"full_text":"woke:%s"}]\\n' "$ev"
        done
        """
        let feed = StatusFeed(command: command, debounceInterval: 0.05, inFlightTimeout: 2.0) { blocks in
            let text = blocks.map(\.text).joined()
            received.append(text)
            if text == "init" {
                initExp.fulfill()
            } else if text == "woke:volume" {
                firstWokeExp.fulfill()
            } else if text == "woke:wifi" {
                finalWokeExp.fulfill()
            }
        }
        defer { feed.stop() }
        feed.start()

        wait(for: [initExp], timeout: 2.0)
        feed.triggerRefresh(reason: "volume")

        let deadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: sentinel), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel))

        feed.triggerRefresh(reason: "battery")
        feed.triggerRefresh(reason: "wifi")

        wait(for: [firstWokeExp, finalWokeExp], timeout: 3.0)
        XCTAssertEqual(received, ["init", "woke:volume", "woke:wifi"])
    }

    func testStatusFeedIgnoresClosedOrUnreadStdinWithoutKillingChild() {
        let aliveExp = expectation(description: "initial alive block")
        let stillAliveExp = expectation(description: "child remains alive after triggers")
        var longRunningReceived: [String] = []

        let longCommand = """
        printf '[{"full_text":"alive"}]\\n'
        sleep 0.3
        printf '[{"full_text":"still-alive"}]\\n'
        sleep 10
        """
        let longFeed = StatusFeed(command: longCommand, debounceInterval: 0.02, inFlightTimeout: 1.0) { blocks in
            let text = blocks.map(\.text).joined()
            longRunningReceived.append(text)
            if text == "alive" {
                aliveExp.fulfill()
            } else if text == "still-alive" {
                stillAliveExp.fulfill()
            }
        }
        longFeed.start()
        wait(for: [aliveExp], timeout: 2.0)
        longFeed.triggerRefresh(reason: "battery")
        longFeed.triggerRefresh(reason: "volume")
        wait(for: [stillAliveExp], timeout: 2.0)
        longFeed.stop()
        XCTAssertEqual(longRunningReceived, ["alive", "still-alive"])

        let onceExp = expectation(description: "one-shot block")
        var oneShotReceived: [String] = []
        let oneShotFeed = StatusFeed(
            command: "printf '[{\"full_text\":\"once\"}]\\n'",
            debounceInterval: 0.02,
            inFlightTimeout: 1.0
        ) { blocks in
            oneShotReceived.append(blocks.map(\.text).joined())
            onceExp.fulfill()
        }
        defer { oneShotFeed.stop() }
        oneShotFeed.start()
        wait(for: [onceExp], timeout: 2.0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        oneShotFeed.triggerRefresh(reason: "wifi")
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(oneShotReceived, ["once"])
    }

    func testBatterySnapshotFilter() {
        let onBattery = BatterySnapshot(powerSource: "Battery Power", isCharging: false, isCharged: false, capacity: 80)
        let pluggedIn = BatterySnapshot(powerSource: "AC Power", isCharging: true, isCharged: false, capacity: 80)
        let charged = BatterySnapshot(powerSource: "AC Power", isCharging: false, isCharged: true, capacity: 100)
        let lowerCapacity = BatterySnapshot(powerSource: "Battery Power", isCharging: false, isCharged: false, capacity: 79)

        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: nil, current: nil))
        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: nil, current: onBattery))
        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: onBattery, current: nil))
        XCTAssertFalse(StatusEventMonitor.shouldEmitBatteryEvent(previous: onBattery, current: onBattery))
        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: onBattery, current: pluggedIn))
        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: pluggedIn, current: charged))
        XCTAssertTrue(StatusEventMonitor.shouldEmitBatteryEvent(previous: onBattery, current: lowerCapacity))
    }

    func testVolumeSnapshotFilter() {
        let mid = VolumeSnapshot(volume: 20, muted: false)
        let louder = VolumeSnapshot(volume: 35, muted: false)
        let muted = VolumeSnapshot(volume: 20, muted: true)

        XCTAssertTrue(StatusEventMonitor.shouldEmitVolumeEvent(previous: nil, current: nil))
        XCTAssertTrue(StatusEventMonitor.shouldEmitVolumeEvent(previous: nil, current: mid))
        XCTAssertTrue(StatusEventMonitor.shouldEmitVolumeEvent(previous: mid, current: nil))
        XCTAssertFalse(StatusEventMonitor.shouldEmitVolumeEvent(previous: mid, current: mid))
        XCTAssertTrue(StatusEventMonitor.shouldEmitVolumeEvent(previous: mid, current: louder))
        XCTAssertTrue(StatusEventMonitor.shouldEmitVolumeEvent(previous: mid, current: muted))
    }

    func testBatteryAndVolumeCacheFormattingAndWrite() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-cache-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluggedIn = BatterySnapshot(powerSource: "AC Power", isCharging: true, isCharged: false, capacity: 88)
        let missingCap = BatterySnapshot(powerSource: "Battery Power", isCharging: false, isCharged: false, capacity: nil)
        XCTAssertEqual(StatusEventMonitor.formatBatteryCache(pluggedIn), "88\t1\tAC Power\n")
        XCTAssertNil(StatusEventMonitor.formatBatteryCache(missingCap))

        let volume = VolumeSnapshot(volume: 20, muted: false)
        let muted = VolumeSnapshot(volume: 0, muted: true)
        XCTAssertEqual(StatusEventMonitor.formatVolumeCache(volume), "20\tfalse\n")
        XCTAssertEqual(StatusEventMonitor.formatVolumeCache(muted), "0\ttrue\n")

        let batteryPath = tempDir.appendingPathComponent("battery").path
        let volumePath = tempDir.appendingPathComponent("volume").path
        StatusEventMonitor.writeCache(try XCTUnwrap(StatusEventMonitor.formatBatteryCache(pluggedIn)), to: batteryPath)
        StatusEventMonitor.writeCache(StatusEventMonitor.formatVolumeCache(muted), to: volumePath)

        XCTAssertEqual(try String(contentsOfFile: batteryPath, encoding: .utf8), "88\t1\tAC Power\n")
        XCTAssertEqual(try String(contentsOfFile: volumePath, encoding: .utf8), "0\ttrue\n")
    }

    func testStatusFeedTrailingDebounceCollapsesContinuousBurst() {
        let initExp = expectation(description: "initial status block")
        let finalExp = expectation(description: "single trailing wakeup")
        var received: [String] = []

        let command = """
        printf '[{"full_text":"init"}]\\n'
        while read -r -t 10 ev; do
          printf '[{"full_text":"woke:%s"}]\\n' "$ev"
        done
        """
        let feed = StatusFeed(command: command, debounceInterval: 0.15, inFlightTimeout: 2.0) { blocks in
            let text = blocks.map(\.text).joined()
            received.append(text)
            if text == "init" {
                initExp.fulfill()
            } else if text == "woke:v5" {
                finalExp.fulfill()
            }
        }
        defer { feed.stop() }
        feed.start()

        wait(for: [initExp], timeout: 2.0)
        for step in 1...5 {
            feed.triggerRefresh(reason: "v\(step)")
            if step < 5 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
        }

        wait(for: [finalExp], timeout: 1.5)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(received, ["init", "woke:v5"])
    }
}
