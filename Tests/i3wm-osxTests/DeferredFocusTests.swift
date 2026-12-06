import AppKit
import ApplicationServices
import XCTest
@testable import i3wm_osx

final class DeferredFocusTests: XCTestCase {
    func testNewSiblingCancelsSwitchAndReparksOldHiddenWindow() throws {
        let (manager, window, scheduler) = try fixture()
        var parks = 0
        var switches = 0
        manager.writeWindowPosition = { _, position in
            XCTAssertEqual(position, CGPoint(x: -30000, y: -30000))
            parks += 1
            return true
        }
        manager.focusWorkspaceSwitcher = { _ in switches += 1 }
        manager.handleExternalFocus(windowID: window.id)
        XCTAssertTrue(window.hiddenByUs)
        let current = manager.currentWorkspace()
        let entry = DiscoveredWindow(pid: window.pid, element: AXUIElementCreateApplication(window.pid), id: 990002,
                                     title: "", subrole: kAXStandardWindowSubrole, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        _ = manager.adopt(entry, into: current)
        defer { stopObserving(manager) }
        scheduler.advance(to: 0.31)
        XCTAssertTrue(window.hiddenByUs)
        XCTAssertEqual(parks, 1)
        XCTAssertEqual(switches, 0)
        XCTAssertTrue(manager.currentWorkspace() === current)
    }

    func testChangedOrMissingSystemFocusCancelsAndReparks() throws {
        for focus in [SystemFocusSnapshot(pid: 44, windowID: 123), nil] {
            let (manager, window, scheduler) = try fixture()
            var parks = 0
            manager.writeWindowPosition = { _, _ in parks += 1; return true }
            manager.focusWorkspaceSwitcher = { _ in XCTFail("Stale focus must not switch") }
            manager.handleExternalFocus(windowID: window.id)
            manager.systemFocusProvider = { focus }
            scheduler.advance(to: 0.31)
            XCTAssertEqual(parks, 1)
            XCTAssertTrue(window.hiddenByUs)
        }
    }

    func testGenuineActivationCommitsWithHiddenOwnershipIntact() throws {
        let (manager, window, scheduler) = try fixture()
        manager.readWindowPosition = { _ in CGPoint(x: -30000, y: -30000) }
        var switches = 0
        manager.focusWorkspaceSwitcher = { name in
            XCTAssertEqual(name, "2")
            XCTAssertTrue(window.hiddenByUs)
            XCTAssertEqual(manager.outputs[0].activeWorkspace?.name, "1")
            switches += 1
        }
        manager.handleExternalFocus(windowID: window.id, source: .applicationActivation)
        XCTAssertTrue(window.hiddenByUs)
        scheduler.advance(to: 0.31)
        XCTAssertEqual(switches, 1)
    }

    func testCanceledTransitionDoesNotReparkWorkspaceThatBecameVisible() throws {
        let (manager, window, scheduler) = try fixture()
        manager.writeWindowPosition = { _, _ in XCTFail("Visible workspace must not be parked"); return true }
        manager.handleExternalFocus(windowID: window.id)
        let target = manager.workspaceContaining(manager.containerByWindowID[window.id]!)!
        manager.outputs[0].activeWorkspace = target
        manager.systemFocusProvider = { nil }
        scheduler.advance(to: 0.31)
    }

    func testGenuineRevealRemainsEligibleAfterMovedNotificationReparksIt() throws {
        for source in [ExternalFocusSource.focusedWindowNotification, .applicationShown] {
            let (manager, window, scheduler) = try fixture()
            var position = CGPoint(x: 50, y: 50)
            manager.readWindowPosition = { _ in position }
            manager.writeWindowPosition = { _, point in position = point; return true }
            var switches = 0
            manager.focusWorkspaceSwitcher = { name in
                XCTAssertEqual(name, "2")
                XCTAssertTrue(window.hiddenByUs)
                switches += 1
            }
            manager.handleExternalFocus(windowID: window.id, source: source)
            manager.reassertHideIfDrifted(id: window.id)
            XCTAssertEqual(position, CGPoint(x: -30000, y: -30000))
            scheduler.advance(to: 0.31)
            XCTAssertEqual(switches, 1)
        }
    }

    func testCanceledRevealReparksAllInactiveSiblingsButNotOtherOutput() throws {
        let (manager, window, scheduler) = try fixture()
        let hidden = manager.workspaceContaining(manager.containerByWindowID[window.id]!)!
        let sibling = addWindow(id: 990002, pid: window.pid, to: hidden, manager: manager)
        let otherOutput = Output(screen: manager.outputs[0].screen, id: 2)
        let visible = manager.ledger.ensure(name: "3")
        visible.output = otherOutput
        otherOutput.activeWorkspace = visible
        manager.outputs.append(otherOutput)
        let visibleSibling = addWindow(id: 990003, pid: window.pid, to: visible, manager: manager)
        var parked: [ObjectIdentifier] = []
        manager.writeWindowPosition = { element, _ in parked.append(ObjectIdentifier(element)); return true }
        manager.handleExternalFocus(windowID: window.id)
        manager.systemFocusProvider = { nil }
        scheduler.advance(to: 0.31)
        XCTAssertEqual(Set(parked), Set([ObjectIdentifier(window.element), ObjectIdentifier(sibling.element)]))
        XCTAssertFalse(parked.contains(ObjectIdentifier(visibleSibling.element)))
        XCTAssertTrue(window.hiddenByUs)
        XCTAssertTrue(sibling.hiddenByUs)
    }

    func testReleasedFocusStillCleansUpHiddenSibling() throws {
        let (manager, window, scheduler) = try fixture()
        let hidden = manager.workspaceContaining(manager.containerByWindowID[window.id]!)!
        let sibling = addWindow(id: 990002, pid: window.pid, to: hidden, manager: manager)
        var parked: [ObjectIdentifier] = []
        manager.writeWindowPosition = { element, _ in parked.append(ObjectIdentifier(element)); return true }
        manager.handleExternalFocus(windowID: window.id)
        manager.release(id: window.id)
        scheduler.advance(to: 0.31)
        XCTAssertEqual(parked, [ObjectIdentifier(sibling.element)])
    }

    private func addWindow(id: CGWindowID, pid: pid_t, to workspace: Workspace, manager: WindowManager) -> ManagedWindow {
        let window = ManagedWindow(element: AXUIElementCreateApplication(pid), pid: pid, id: id,
                                   appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
        window.hiddenByUs = true
        let container = Container(kind: .window(window))
        workspace.tree.add(container)
        manager.windowsByID[id] = window
        manager.containerByWindowID[id] = container
        return window
    }

    private func fixture() throws -> (WindowManager, ManagedWindow, TestScheduler) {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let manager = WindowManager()
        let scheduler = TestScheduler()
        manager.scheduleAfter = scheduler.schedule
        let output = Output(screen: screen, id: 1)
        let visible = manager.ledger.ensure(name: "1")
        let hidden = manager.ledger.ensure(name: "2")
        visible.output = output
        hidden.output = output
        output.activeWorkspace = visible
        manager.outputs = [output]
        manager.ledger.setCurrent(visible)
        let window = ManagedWindow(element: AXUIElementCreateApplication(getpid()), pid: getpid(), id: 990001,
                                   appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
        window.hiddenByUs = true
        let container = Container(kind: .window(window))
        hidden.tree.add(container)
        manager.windowsByID[window.id] = window
        manager.containerByWindowID[window.id] = container
        manager.readWindowPosition = { _ in CGPoint(x: 50, y: 50) }
        manager.systemFocusProvider = { SystemFocusSnapshot(pid: window.pid, windowID: window.id) }
        manager.writeWindowPosition = { _, _ in true }
        return (manager, window, scheduler)
    }

    private func stopObserving(_ manager: WindowManager) {
        for observer in manager.observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        manager.observers.removeAll()
    }
}
