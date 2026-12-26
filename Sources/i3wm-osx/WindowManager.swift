import AppKit
import ApplicationServices
import Foundation
import CoreGraphics

final class WindowManager {
    var outputs: [Output] = []
    let ledger = WorkspaceLedger()
    var windowsByID: [CGWindowID: ManagedWindow] = [:]
    var containerByWindowID: [CGWindowID: Container] = [:]
    var floatingWindows: Set<CGWindowID> = []
    var fullscreenWindow: CGWindowID?
    var focused: Container?
    var pendingSplit: Orientation = .none
    var mode: String = "default"
    var barInset: CGFloat = 28

    var config: I3Config = I3Config()
    weak var bar: BarController?
    var observers: [pid_t: AXObserver] = [:]
    /// Counter — not a set — because rapid workspace switches can trigger
    /// `setAppHidden(true)` for the same pid multiple times before the AX
    /// notifications drain. A set would coalesce the inserts and we'd
    /// "leak" notifications back into the user-⌘H detection path, which
    /// would relocate the window to a fresh workspace mid-switch and cause
    /// focus-follow to chase its tail.
    var pendingOurHides: [pid_t: Int] = [:]

    /// What we last asked AX to focus, and when. Apps with multi-window UIs
    /// (Brave is the canonical offender) re-activate their *own*
    /// last-known-focused window during `NSRunningApplication.activate`,
    /// firing a focused-window-changed for a sibling we didn't ask for. If
    /// that sibling lives on another workspace, focus-follow chases it,
    /// teleporting the user away from the window they just selected.
    private var intentFocusID: CGWindowID?
    private var adoptionCountByPID: [pid_t: Int] = [:]
    private static let newWindowGracePeriod: TimeInterval = 0.3
    private var intentFocusAt: TimeInterval = 0
    private static let intentFocusGracePeriod: TimeInterval = 0.4

    var scheduleAfter: GeometrySettler.Schedule = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    }
    var geometryNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var readWindowFrame: (AXUIElement) -> CGRect? = AX.frame
    var readWindowPosition: (AXUIElement) -> CGPoint? = AX.position
    var readWindowSubrole: (AXUIElement) -> String? = AX.subrole
    var readWindowTitle: (AXUIElement) -> String? = AX.title
    var readWindowLayer: (CGWindowID) -> Int? = { id in
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let entry = list.first else { return nil }
        return (entry[kCGWindowLayer as String] as? NSNumber)?.intValue
    }
    var onscreenWindowList: () -> [[String: Any]] = {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }
    var writeWindowPosition: (AXUIElement, CGPoint) -> Bool = AX.setPosition
    var systemFocusProvider: (() -> SystemFocusSnapshot?)?
    var focusWorkspaceSwitcher: ((String) -> Void)?
    var bundleIDForPID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    var setAppHidden: (pid_t, Bool) -> Void = { AX.setAppHidden($0, $1) }
    var focusedWindowForAdoption: (SystemFocusSnapshot) -> DiscoveredWindow? = { focus in
        let app = AXUIElementCreateApplication(focus.pid)
        guard let element: AXUIElement = AX.attribute(app, kAXFocusedWindowAttribute),
              AX.windowID(element) == focus.windowID, WindowDiscovery.isManageable(element) else { return nil }
        return DiscoveredWindow(pid: focus.pid, element: element, id: focus.windowID)
    }
    private var geometrySettlers: [CGWindowID: GeometrySettler] = [:]
    private var refusedGeometry: [CGWindowID: (episode: Int, target: CGRect, actual: CGRect)] = [:]
    private static let snapBackTolerance: CGFloat = 4
    private let recoveryQueue = DispatchQueue(label: "i3wm-osx.recovery", qos: .utility)
    private var recoveryInFlight = false

    var modeStack: [String] = []

    func bind(config: I3Config, bar: BarController) {
        self.config = config
        self.bar = bar
        // The reserved strip must match the bar's actual rendered height, which
        // grows with the configured font — a fixed inset leaves tall bars
        // overlapping tiles (windows slide under the bar).
        self.barInset = BarWindow.height(for: config)
    }

    func bootstrap(deferLayout: Bool = false) {
        if systemFocusProvider == nil {
            systemFocusProvider = { [weak self] in self?.currentSystemFocus() }
        }
        rebuildOutputs()
        if Container.nextID < 100 { Container.nextID = 100 }
        let names = (1...10).map(String.init)
        for n in names { _ = ledger.ensure(name: n) }
        if let primary = outputs.first {
            for ws in ledger.workspaces where ws.output == nil {
                ws.output = primary
                if !primary.workspaces.contains(where: { $0 === ws }) {
                    primary.workspaces.append(ws)
                }
            }
            if primary.activeWorkspace == nil { primary.activeWorkspace = ledger.workspaces.first }
            if ledger.current == nil, let first = ledger.workspaces.first { ledger.setCurrent(first) }
        }
        for screen in NSScreen.screens {
            if let out = outputs.first(where: { $0.screen === screen }), out.activeWorkspace == nil {
                if let ws = ledger.workspaces.first(where: { $0.output === out }) {
                    out.activeWorkspace = ws
                }
            }
        }
        scanExistingWindows()
        if !deferLayout {
            applyAllLayouts()
            bar?.refresh()
        }
        Logger.info("scanned: \(windowsByID.count) windows across \(outputs.count) output(s)")
    }

    func rebuildOutputs() {
        var newOutputs: [Output] = []
        var nextID = 1
        for screen in NSScreen.screens {
            if let existing = outputs.first(where: { $0.screen === screen }) {
                newOutputs.append(existing)
            } else {
                newOutputs.append(Output(screen: screen, id: nextID))
            }
            nextID += 1
        }
        outputs = newOutputs
    }

    func scanExistingWindows() {
        for entry in WindowDiscovery.enumerateAll() {
            adopt(entry, into: currentWorkspace())
        }
    }

    func recoverOrphanWindows() {
        guard !recoveryInFlight else { return }
        let candidates = WindowDiscovery.recoveryCandidates(
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [],
            excluding: Set(windowsByID.keys)
        )
        recoverOrphanWindows(candidates: candidates)
    }

    func recoverOrphanWindows(
        candidates: [WindowCandidate],
        discover: @escaping ([WindowCandidate]) -> [DiscoveredWindow] = { WindowDiscovery.enumerateAll(candidates: $0) }
    ) {
        guard !recoveryInFlight, !candidates.isEmpty, let fallback = ledger.current ?? ledger.workspaces.first else { return }
        let visible = outputs.compactMap { out in out.activeWorkspace.map { ($0, out.frame) } }
        // Discovery can finish after a workspace switch; keep the original owner.
        let targets = candidates.reduce(into: [CGWindowID: Workspace]()) { targets, candidate in
            targets[candidate.id] = orphanWorkspace(frame: candidate.frame, visible: visible, fallback: fallback)
        }
        recoveryInFlight = true
        recoveryQueue.async { [weak self] in
            let entries = discover(candidates)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.recoveryInFlight = false
                var recovered: [(DiscoveredWindow, Workspace)] = []
                for entry in entries where self.windowsByID[entry.id] == nil {
                    guard NSRunningApplication(processIdentifier: entry.pid)?.isHidden != true else { continue }
                    AXUIElementSetMessagingTimeout(entry.element, 0.05)
                    guard AX.windowID(entry.element) == entry.id, !AX.isMinimized(entry.element),
                          let target = targets[entry.id] else { continue }
                    recovered.append((entry, target))
                }
                self.absorbOrphanWindows(recovered)
            }
        }
    }

    func absorbOrphanWindows(_ entries: [(DiscoveredWindow, Workspace)]) {
        var adopted: [(ManagedWindow, Workspace)] = []
        for (entry, target) in entries where windowsByID[entry.id] == nil {
            if let window = adopt(entry, into: target, recovering: true) {
                adopted.append((window, target))
            }
        }
        // Register visible siblings before deciding whether the entire app can hide.
        for (window, target) in adopted where !outputs.contains(where: { $0.activeWorkspace === target }) {
            if window.isSticky {
                if let active = target.output?.activeWorkspace ?? outputs.first?.activeWorkspace {
                    migrateStickyWindows(from: target, to: active)
                }
            } else {
                hideWindow(window)
            }
        }
        if !adopted.isEmpty {
            applyAllLayouts()
            bar?.refresh()
        }
    }

    @discardableResult
    func adopt(element: AXUIElement, pid: pid_t, id: CGWindowID) -> ManagedWindow? {
        if let existing = windowsByID[id] { return existing }
        return adopt(DiscoveredWindow(pid: pid, element: element, id: id), into: currentWorkspace())
    }

    @discardableResult
    func adopt(_ entry: DiscoveredWindow, into ws: Workspace, recovering: Bool = false) -> ManagedWindow? {
        let (pid, element, id) = (entry.pid, entry.element, entry.id)
        guard id != 0 else { return nil }
        if let existing = windowsByID[id] { return existing }
        let runningApp = NSRunningApplication(processIdentifier: pid)
        let appName = runningApp?.localizedName ?? ""
        let bundleID = bundleIDForPID(pid)
        let title = entry.title
        let subrole = entry.subrole ?? "?"
        let size = entry.frame?.size ?? .zero
        Logger.info("adopt: [\(appName)] \(title.isEmpty ? "<untitled>" : title) (id=\(id), subrole=\(subrole), size=\(Int(size.width))×\(Int(size.height)))")
        let mw = ManagedWindow(element: element, pid: pid, id: id, appName: appName, title: title, bundleID: bundleID)
        if let frame = entry.frame { mw.lastKnownFrame = frame }
        windowsByID[id] = mw
        adoptionCountByPID[pid, default: 0] += 1
        let layer = readWindowLayer(id)
        if shouldFloat(window: mw, subrole: entry.subrole, layer: layer) {
            let overlay = Self.isAlwaysOnTopOverlay(title: mw.title, layer: layer)
            let sticky = shouldStick(window: mw, layer: layer)
            mw.isFloating = true
            mw.isSticky = sticky
            mw.automaticallyFloatedDialog = !sticky && !overlay
                && mw.hasGeometryQuirk && entry.subrole == kAXDialogSubrole
                && explicitFloatingState(window: mw, isDialog: true) == nil
            if mw.lastKnownFrame.width > 1, mw.lastKnownFrame.height > 1 {
                mw.savedFloatingFrame = mw.lastKnownFrame
            }
            floatingWindows.insert(id)
        }
        // Always attach a container — even floating windows belong to a
        // workspace's tree. The layout engine ignores floating leaves when
        // tiling but the tree association is what guarantees the "every
        // window lives on exactly one workspace" invariant.
        let leaf = Container(kind: .window(mw))
        if recovering {
            let focusOrder = ws.tree.focusOrder
            ws.tree.add(leaf)
            ws.tree.focusOrder = [leaf.id] + focusOrder
            Logger.info("recovered orphan: id=\(id) workspace=\(ws.name)")
        } else if mw.isSticky {
            let focusOrder = ws.tree.focusOrder
            ws.tree.add(leaf)
            ws.tree.focusOrder = [leaf.id] + focusOrder
        } else {
            attach(leaf, into: ws.tree)
            focused = leaf
            ws.tree.bumpFocus(leaf)
        }
        containerByWindowID[id] = leaf
        observe(pid: pid, element: element, recovering: recovering)
        scheduleAutomaticFloatingChecks(mw)
        return mw
    }

    private func applyFrame(_ window: ManagedWindow, frame: CGRect) {
        let settler: GeometrySettler
        if let existing = geometrySettlers[window.id] {
            settler = existing
        } else {
            settler = GeometrySettler(now: geometryNow, schedule: scheduleAfter) { [weak self, weak window] in
                guard let self, let window, self.windowsByID[window.id] === window else { return false }
                return self.reconcileGeometry(id: window.id)
            }
            geometrySettlers[window.id] = settler
        }
        settler.applied(needsSettle: window.hasGeometryQuirk && !window.isFloating)
        window.apply(frame: frame)
    }

    func release(id: CGWindowID) {
        guard let mw = windowsByID.removeValue(forKey: id) else { return }
        Logger.info("release: [\(mw.appName)] \(mw.title.isEmpty ? "<untitled>" : mw.title) (id=\(id))")
        geometrySettlers.removeValue(forKey: id)?.cancel()
        refusedGeometry.removeValue(forKey: id)
        floatingWindows.remove(id)
        if fullscreenWindow == id { fullscreenWindow = nil }
        if let c = containerByWindowID.removeValue(forKey: id) {
            removeContainer(c)
            if focused === c { focused = nil }
        }
    }

    func explicitFloatingState(window: ManagedWindow, isDialog: Bool) -> Bool? {
        for rule in config.forWindow where matches(window: window, criteria: rule.criteria) {
            let cmd = rule.command.lowercased()
            if isDialog && cmd.contains("floating disable") { return false }
            if cmd.contains("floating enable") || cmd.contains("floating toggle") { return true }
        }
        return nil
    }

    func explicitStickyState(window: ManagedWindow) -> Bool? {
        for rule in config.forWindow where matches(window: window, criteria: rule.criteria) {
            let cmd = rule.command.lowercased()
            if cmd.contains("sticky disable") { return false }
            if cmd.contains("sticky enable") || cmd.contains("sticky toggle") { return true }
        }
        return nil
    }

    static func isPictureInPicture(title: String) -> Bool {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "picture-in-picture" || normalized == "picture in picture"
    }

    static func isFloatingWindowLayer(_ layer: Int?) -> Bool {
        guard let layer else { return false }
        return layer >= Int(CGWindowLevelForKey(.floatingWindow))
            && layer < Int(CGWindowLevelForKey(.dockWindow))
    }

    static func isAlwaysOnTopOverlay(title: String, layer: Int?) -> Bool {
        isPictureInPicture(title: title) || isFloatingWindowLayer(layer)
    }

    static func hasUnmanagedFloatingOverlay(
        pid: pid_t,
        excluding knownIDs: Set<CGWindowID>,
        in windows: [[String: Any]]
    ) -> Bool {
        let minLayer = Int(CGWindowLevelForKey(.floatingWindow))
        let maxLayer = Int(CGWindowLevelForKey(.statusWindow))
        for window in windows {
            guard let ownerPID = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  !knownIDs.contains(id),
                  let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer >= minLayer && layer <= maxLayer,
                  let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
                  alpha > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width > 40 && frame.height > 40 else { continue }
            return true
        }
        return false
    }

    private func shouldStick(window: ManagedWindow, layer: Int?) -> Bool {
        explicitStickyState(window: window) ?? Self.isAlwaysOnTopOverlay(title: window.title, layer: layer)
    }

    private func applyAutomaticFloatingRule(_ window: ManagedWindow, enabled: Bool) -> Bool {
        window.automaticallyFloatedDialog = false
        guard window.isFloating != enabled else { return false }
        window.isFloating = enabled
        if enabled {
            window.savedFloatingFrame = window.savedFloatingFrame ?? window.lastKnownFrame
            floatingWindows.insert(window.id)
        } else {
            finishAutomaticTiling(window)
        }
        return true
    }

    private func finishAutomaticTiling(_ window: ManagedWindow) {
        window.isFloating = false
        window.savedFloatingFrame = nil
        floatingWindows.remove(window.id)
        guard let container = containerByWindowID[window.id], let parent = container.parent else { return }
        let tiledSiblings = parent.children.filter { $0 !== container && !($0.window?.isFloating ?? false) }
        container.fraction = tiledSiblings.isEmpty
            ? 1 : tiledSiblings.reduce(0) { $0 + $1.fraction } / CGFloat(tiledSiblings.count)
        parent.fixFractions()
    }

    func scheduleAutomaticFloatingChecks(_ window: ManagedWindow) {
        guard window.automaticallyFloatedDialog else { return }
        for delay in [0.5, 1.0, 2.0] {
            scheduleAfter(delay) { [weak self, weak window] in
                guard let self, let window, self.windowsByID[window.id] === window else { return }
                if self.reconcileAutomaticFloating(window) { self.applyAllLayouts() }
            }
        }
    }

    @discardableResult
    func reconcileAutomaticFloating(_ window: ManagedWindow) -> Bool {
        guard window.automaticallyFloatedDialog, window.isFloating else { return false }
        if let enabled = explicitFloatingState(window: window, isDialog: true) {
            return applyAutomaticFloatingRule(window, enabled: enabled)
        }
        guard !window.hiddenByUs,
              let container = containerByWindowID[window.id], let workspace = workspaceContaining(container),
              outputs.contains(where: { $0.activeWorkspace === workspace }),
              readWindowSubrole(window.element) == kAXStandardWindowSubrole else { return false }
        window.automaticallyFloatedDialog = false
        finishAutomaticTiling(window)
        return true
    }

    private func shouldFloat(window: ManagedWindow, subrole: String?, layer: Int?) -> Bool {
        let overlay = Self.isAlwaysOnTopOverlay(title: window.title, layer: layer)
        let isDialog = subrole == kAXDialogSubrole
        if let explicit = explicitFloatingState(window: window, isDialog: isDialog || overlay) {
            return explicit
        }
        return overlay || isDialog || (explicitStickyState(window: window) == true)
    }

    func matches(window: ManagedWindow, criteria: [String: String]) -> Bool {
        for (k, v) in criteria {
            switch k {
            case "title":
                if !regexMatch(v, in: window.title) { return false }
            case "class", "instance":
                if !regexMatch(v, in: window.appName) { return false }
            case "app_id":
                if !regexMatch(v, in: window.appName) { return false }
            default: continue
            }
        }
        return true
    }

    private func regexMatch(_ pattern: String, in text: String) -> Bool {
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let r = NSRange(text.startIndex..<text.endIndex, in: text)
            return re.firstMatch(in: text, options: [], range: r) != nil
        }
        return text.localizedCaseInsensitiveContains(pattern)
    }

    func attach(_ leaf: Container, into workspace: Container) {
        if let f = focused, f !== workspace, isInWorkspace(f, ws: workspace) {
            insertNearFocus(leaf, near: f)
        } else if let last = workspace.children.last {
            if pendingSplit != .none {
                wrapAndInsert(leaf, near: last, orientation: pendingSplit)
                pendingSplit = .none
            } else {
                workspace.add(leaf)
            }
        } else {
            workspace.add(leaf)
            pendingSplit = .none
        }
    }

    private func isInWorkspace(_ c: Container, ws: Container) -> Bool {
        var cur: Container? = c
        while let x = cur {
            if x === ws { return true }
            cur = x.parent
        }
        return false
    }

    private func insertNearFocus(_ leaf: Container, near focus: Container) {
        if pendingSplit != .none {
            wrapAndInsert(leaf, near: focus, orientation: pendingSplit)
            pendingSplit = .none
            return
        }
        if let parent = focus.parent {
            let idx = (parent.indexOf(focus) ?? -1) + 1
            parent.add(leaf, at: idx)
        }
    }

    @discardableResult
    private func wrapInContainer(_ target: Container, layout: Layout) -> Container? {
        guard let parent = target.parent else { return nil }
        let savedFractions = parent.children.map { ($0, $0.fraction) }
        let wrapper = Container(kind: .split)
        wrapper.layout = layout
        let idx = parent.indexOf(target) ?? 0
        let targetFraction = target.fraction
        parent.remove(target)
        for (sibling, frac) in savedFractions where sibling !== target {
            sibling.fraction = frac
        }
        wrapper.fraction = targetFraction
        parent.add(wrapper, at: idx)
        wrapper.add(target)
        return wrapper
    }

    private func wrapAndInsert(_ leaf: Container, near focus: Container, orientation: Orientation) {
        guard let parent = focus.parent else { return }
        let matchesSplit = (parent.layout == .splitH && orientation == .horizontal)
            || (parent.layout == .splitV && orientation == .vertical)
        if matchesSplit {
            let idx = (parent.indexOf(focus) ?? -1) + 1
            parent.add(leaf, at: idx)
            return
        }
        let layout: Layout = orientation == .horizontal ? .splitH : .splitV
        if let split = wrapInContainer(focus, layout: layout) {
            split.add(leaf)
        }
    }

    private func removeContainer(_ c: Container) {
        guard let parent = c.parent else { return }
        parent.remove(c)
        collapseIfRedundant(parent)
    }

    private func collapseIfRedundant(_ c: Container) {
        guard case .split = c.kind else { return }

        // Empty split — orphan, just delete it.
        if c.children.isEmpty {
            if let parent = c.parent {
                parent.remove(c)
                collapseIfRedundant(parent)
            }
            return
        }

        // Single-child split — promote the child, inheriting parent's
        // fraction so its slot in the grandparent stays the same size.
        if c.children.count == 1, let parent = c.parent {
            let only = c.children[0]
            let idx = parent.indexOf(c) ?? 0
            only.fraction = c.fraction
            parent.remove(c)
            parent.add(only, at: idx)
            collapseIfRedundant(parent)
            return
        }

        // Same-orientation nested splits flatten:
        //   splitH(a, splitH(b, c), d)  →  splitH(a, b, c, d)
        // Each grandchild absorbs its parent's slot fraction proportionally.
        var i = 0
        while i < c.children.count {
            let child = c.children[i]
            if case .split = child.kind, child.layout == c.layout {
                let inheritedSlot = child.fraction
                let childTotal = child.children.reduce(0.0) { $0 + max($1.fraction, 0) }
                let normTotal = childTotal > 0.0001 ? childTotal : CGFloat(child.children.count)
                let promotedChildren = child.children
                c.remove(child)
                for (j, gc) in promotedChildren.enumerated() {
                    let weight = childTotal > 0.0001 ? gc.fraction : 1.0
                    gc.fraction = inheritedSlot * (weight / normTotal)
                    c.add(gc, at: i + j)
                }
                continue
            }
            i += 1
        }
    }

    /// True only when the fullscreen window is on a workspace that is actually
    /// visible right now. A fullscreen window parked on a hidden workspace must
    /// not blank the bar on the workspace the user is looking at.
    private var fullscreenWindowVisible: Bool {
        guard let fsID = fullscreenWindow,
              let c = containerByWindowID[fsID],
              let ws = workspaceContaining(c) else { return false }
        return outputs.contains { $0.activeWorkspace === ws }
    }

    func applyAllLayouts() {
        for window in windowsByID.values where window.automaticallyFloatedDialog {
            reconcileAutomaticFloating(window)
        }
        bar?.setHidden(fullscreenWindowVisible)
        let ctx = LayoutContext(
            innerGap: config.innerGap,
            outerGap: config.outerGap,
            smartGaps: config.smartGaps,
            barInset: barInset,
            barAtBottom: config.bar.position == "bottom"
        )
        for out in outputs {
            guard let ws = out.activeWorkspace else { continue }
            if let fsID = fullscreenWindow, let mw = windowsByID[fsID] {
                applyFrame(mw, frame: out.visibleFrame)
                continue
            }
            LayoutEngine.compute(workspace: ws.tree, in: out.visibleFrame, ctx: ctx)
            applyTreeFrames(ws.tree)
        }
        for id in floatingWindows {
            guard let mw = windowsByID[id], !mw.hiddenByUs,
                  let container = containerByWindowID[id], let workspace = workspaceContaining(container),
                  outputs.contains(where: { $0.activeWorkspace === workspace }) else { continue }
            if let saved = mw.savedFloatingFrame {
                applyFrame(mw, frame: saved)
            }
        }
    }

    private func applyTreeFrames(_ c: Container) {
        if let w = c.window {
            if w.isFloating {
                if let f = w.savedFloatingFrame { applyFrame(w, frame: f) }
            } else if fullscreenWindow != w.id {
                applyFrame(w, frame: c.rect)
            }
            // Un-hide AFTER positioning so the window doesn't briefly flash
            // at its prior offscreen rect. hiddenByUs may mean alpha=0 OR
            // AX.setAppHidden — only showWindow reverses both.
            if w.hiddenByUs { showWindow(w) }
            return
        }
        let orderedChildren = c.layout == .stacking ? c.childrenInFocusOrder : c.children
        for child in orderedChildren {
            applyTreeFrames(child)
        }
    }

    func currentWorkspace() -> Workspace { ledger.current ?? ledger.workspaces.first! }

    private func findContainer(id: Int, in container: Container) -> Container? {
        if container.id == id { return container }
        for child in container.children {
            if let hit = findContainer(id: id, in: child) { return hit }
        }
        return nil
    }

    func focusContainer(id: Int) {
        let visibleWorkspaces: [Workspace]
        if outputs.isEmpty {
            visibleWorkspaces = ledger.current.map { [$0] } ?? ledger.workspaces
        } else {
            visibleWorkspaces = outputs.compactMap(\.activeWorkspace)
        }
        for ws in visibleWorkspaces {
            guard let target = findContainer(id: id, in: ws.tree) else { continue }
            if ledger.current !== ws {
                pendingSplit = .none
                ledger.setCurrent(ws)
            }
            let leaf = target.deepestFocusedLeaf()
            if let branch = stackedBranch(containing: leaf) {
                raiseStackedSubtree(branch, excluding: leaf)
            }
            if !focusContainer(leaf) { applyAllLayouts() }
            return
        }
    }

    @discardableResult
    func focusContainer(_ c: Container) -> Bool {
        let selectionChanged = changesStackedSelection(c)
        focused = c
        c.parent?.bumpFocus(c)
        if selectionChanged { applyAllLayouts() }
        if let win = c.window {
            intentFocus(win)
            if config.mouseFollowsFocus { warpMouseToFocus(c) }
        }
        bar?.refresh()
        return selectionChanged
    }

    /// Records the focus intent so `handleExternalFocus` can recognize and
    /// ignore the sibling-window AX events that `app.activate` triggers.
    private func intentFocus(_ window: ManagedWindow) {
        intentFocusID = window.id
        intentFocusAt = Date().timeIntervalSince1970
        window.focus()
    }

    private func warpMouseToFocus(_ c: Container) {
        let r: CGRect
        if c.rect.width > 1 && c.rect.height > 1 {
            r = c.rect
        } else if let win = c.window, win.lastKnownFrame.width > 1 {
            r = win.lastKnownFrame
        } else { return }
        let center = CGPoint(x: r.midX, y: r.midY)
        CGWarpMouseCursorPosition(center)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func workspaceContaining(_ c: Container) -> Workspace? {
        var cur: Container? = c
        while let x = cur {
            for ws in ledger.workspaces where ws.tree === x { return ws }
            cur = x.parent
        }
        return nil
    }

    /// Called when an external focus event happens (app activation, AX
    /// focused-window-changed). If the now-focused window belongs to a hidden
    /// workspace, jump to it. A window on another display is already visible,
    /// so focusing it must not replace either display's active workspace.
    func handleExternalFocus(
        windowID id: CGWindowID,
        source: ExternalFocusSource = .focusedWindowNotification,
        deferred: Bool = false,
        validatedReveal: Bool = false
    ) {
        guard let win = windowsByID[id], let c = containerByWindowID[id] else { return }
        guard let target = workspaceContaining(c), let targetOutput = target.output else { return }
        let now = Date().timeIntervalSince1970
        let decision = FocusTransitionPolicy.decideExternalFocus(
            event: SystemFocusSnapshot(pid: win.pid, windowID: win.id),
            system: systemFocusProvider?(),
            targetWorkspaceName: target.name,
            targetOutputID: targetOutput.id,
            activeWorkspaceByOutputID: Dictionary(
                uniqueKeysWithValues: outputs.compactMap { out in
                    out.activeWorkspace.map { (out.id, $0.name) }
                }
            ),
            source: source,
            targetIsHiddenOffscreen: !validatedReveal && win.hiddenByUs && isOffscreenHidden(win)
        )
        switch decision {
        case .ignore:
            return
        case .focusVisibleWorkspace:
            if ledger.current !== target { pendingSplit = .none }
            ledger.setCurrent(target)
            let selectionChanged = changesStackedSelection(c)
            focused = c
            c.parent?.bumpFocus(c)
            if selectionChanged { applyAllLayouts() }
            bar?.refresh()
            return
        case .switchWorkspace:
            // App activation can briefly focus a sibling window before the
            // window we explicitly requested. Do not follow that sibling to a
            // hidden workspace.
            if let intent = intentFocusID, intent != id,
               now - intentFocusAt < Self.intentFocusGracePeriod {
                return
            }
            // Opening a new window of an app that already has windows elsewhere
            // first focuses its old window. Wait briefly for the new window so
            // it opens here instead of dragging us to the old one's workspace.
            if !deferred {
                let pid = win.pid
                let count = adoptionCountByPID[pid, default: 0]
                scheduleAfter(Self.newWindowGracePeriod) { [weak self, weak win] in
                    guard let self else { return }
                    defer { self.reassertHiddenWindows(pid: pid) }
                    guard let win, self.windowsByID[id] === win,
                          self.adoptionCountByPID[pid, default: 0] == count else { return }
                    self.handleExternalFocus(windowID: id, source: source, deferred: true, validatedReveal: true)
                }
                return
            }
            Logger.info("focus-follow: \(describe(c)) is on ws \(target.name) — switching")
            if let focusWorkspaceSwitcher { focusWorkspaceSwitcher(target.name) }
            else { switchWorkspace(name: target.name) }
        }
    }

    private func changesStackedSelection(_ container: Container) -> Bool {
        var child = container
        while let parent = child.parent {
            if parent.layout == .stacking, parent.lastFocusedChild !== child {
                return true
            }
            child = parent
        }
        return false
    }

    private func reassertHiddenWindows(pid: pid_t) {
        for window in windowsByID.values where window.pid == pid && window.hiddenByUs {
            reassertHideIfDrifted(id: window.id)
        }
    }

    private func currentSystemFocus() -> SystemFocusSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let appElem = AXUIElementCreateApplication(pid)
        guard let focusedWindow: AXUIElement = AX.attribute(appElem, kAXFocusedWindowAttribute),
              let focusedID = AX.windowID(focusedWindow) else { return nil }
        return SystemFocusSnapshot(pid: pid, windowID: focusedID)
    }

    func handleAppActivated(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        let appElem = AXUIElementCreateApplication(pid)
        guard let win: AXUIElement = AX.attribute(appElem, kAXFocusedWindowAttribute),
              let id = AX.windowID(win), id != 0 else { return }
        handleExternalFocus(windowID: id, source: .applicationActivation)
    }

    func handleAppLaunched(_ app: NSRunningApplication) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            let appElem = AXUIElementCreateApplication(app.processIdentifier)
            guard let windows: [AXUIElement] = AX.attribute(appElem, kAXWindowsAttribute) else { return }
            for w in windows {
                guard WindowDiscovery.isManageable(w), let id = AX.windowID(w) else { continue }
                self.adopt(element: w, pid: app.processIdentifier, id: id)
            }
            self.applyAllLayouts()
            self.bar?.refresh()
        }
    }

    func handleAppTerminated(_ app: NSRunningApplication) {
        forgetApplication(pid: app.processIdentifier)
        applyAllLayouts()
        bar?.refresh()
    }

    @discardableResult
    func pruneTerminatedApplications(isTerminated: (pid_t) -> Bool = { pid in
        // Hidden windows can lose AX geometry; only ESRCH proves owner death.
        pid > 0 && kill(pid, 0) == -1 && errno == ESRCH
    }) -> Bool {
        let trackedPIDs = Set(windowsByID.values.map(\.pid)).union(observers.keys).union(pendingOurHides.keys)
        let deadPIDs = trackedPIDs.filter(isTerminated)
        guard !deadPIDs.isEmpty else { return false }
        for pid in deadPIDs {
            Logger.info("removing terminated app: pid=\(pid)")
            forgetApplication(pid: pid)
        }
        applyAllLayouts()
        bar?.refresh()
        return true
    }

    private func forgetApplication(pid: pid_t) {
        let dead = windowsByID.values.filter { $0.pid == pid }.map { $0.id }
        for id in dead { release(id: id) }
        if let obs = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        pendingOurHides.removeValue(forKey: pid)
    }

    func handleSpaceChanged() {
        scanExistingWindows()
        applyAllLayouts()
    }

    func handleScreensChanged() {
        rebuildOutputs()
        for out in outputs where out.activeWorkspace == nil {
            if let ws = ledger.workspaces.first(where: { $0.output === out }) {
                out.activeWorkspace = ws
            }
        }
        applyAllLayouts()
    }

    private func observe(pid: pid_t, element: AXUIElement, recovering: Bool = false) {
        if recovering { AXUIElementSetMessagingTimeout(element, 0.05) }
        defer {
            if recovering { AXUIElementSetMessagingTimeout(element, 0) }
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if let obs = observers[pid] {
            AXObserverAddNotification(obs, element, kAXUIElementDestroyedNotification as CFString, refcon)
            AXObserverAddNotification(obs, element, kAXMovedNotification as CFString, refcon)
            AXObserverAddNotification(obs, element, kAXResizedNotification as CFString, refcon)
            AXObserverAddNotification(obs, element, kAXTitleChangedNotification as CFString, refcon)
            return
        }
        var observerOut: AXObserver?
        let cb: AXObserverCallback = { _, elem, notif, refcon in
            guard let refcon = refcon else { return }
            let mgr = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
            let n = notif as String
            DispatchQueue.main.async {
                if n == kAXUIElementDestroyedNotification as String {
                    // _AXUIElementGetWindow fails on a dead element; fall back to identity lookup.
                    let id = AX.windowID(elem).flatMap { $0 == 0 ? nil : $0 }
                        ?? mgr.windowsByID.first(where: { CFEqual($0.value.element, elem) })?.key
                    if let id = id {
                        mgr.release(id: id); mgr.applyAllLayouts(); mgr.bar?.refresh()
                    }
                } else if n == kAXFocusedWindowChangedNotification as String {
                    if let id = AX.windowID(elem) {
                        mgr.handleExternalFocus(windowID: id, source: .focusedWindowNotification)
                    }
                } else if n == kAXApplicationHiddenNotification as String {
                    var p: pid_t = 0
                    AXUIElementGetPid(elem, &p)
                    if p > 0 { mgr.handleAppHidden(pid: p) }
                } else if n == kAXApplicationShownNotification as String {
                    var p: pid_t = 0
                    AXUIElementGetPid(elem, &p)
                    if p > 0 { mgr.handleAppShown(pid: p) }
                } else if n == kAXWindowCreatedNotification as String {
                    var p: pid_t = 0
                    AXUIElementGetPid(elem, &p)
                    if WindowDiscovery.isManageable(elem), let id = AX.windowID(elem), p > 0 {
                        mgr.adopt(element: elem, pid: p, id: id)
                        mgr.applyAllLayouts()
                        mgr.bar?.refresh()
                    }
                } else if n == kAXTitleChangedNotification as String {
                    let id = AX.windowID(elem).flatMap { $0 == 0 ? nil : $0 }
                        ?? mgr.windowsByID.first(where: { CFEqual($0.value.element, elem) })?.key
                    if let id {
                        mgr.handleTitleChanged(id: id)
                    }
                } else if n == kAXMovedNotification as String || n == kAXResizedNotification as String {
                    if let id = AX.windowID(elem) {
                        mgr.reassertHideIfDrifted(id: id)
                        mgr.snapBackIfDrifted(id: id)
                        mgr.updateFloatingFrameIfNeeded(id: id)
                    }
                }
            }
        }
        let result = AXObserverCreate(pid, cb, &observerOut)
        guard result == .success, let obs = observerOut else { return }
        AXObserverAddNotification(obs, element, kAXUIElementDestroyedNotification as CFString, refcon)
        AXObserverAddNotification(obs, element, kAXMovedNotification as CFString, refcon)
        AXObserverAddNotification(obs, element, kAXResizedNotification as CFString, refcon)
        AXObserverAddNotification(obs, element, kAXTitleChangedNotification as CFString, refcon)
        let appElem = AXUIElementCreateApplication(pid)
        if recovering { AXUIElementSetMessagingTimeout(appElem, 0.05) }
        AXObserverAddNotification(obs, appElem, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXFocusedWindowChangedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXApplicationHiddenNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXApplicationShownNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
    }

    private func describe(_ c: Container?) -> String {
        guard let c = c, let w = c.window else { return "<no window>" }
        let title = w.title.isEmpty ? "<untitled>" : w.title
        return "[\(w.appName)] \(title)"
    }

    private func appHasOtherVisibleWindow(_ mw: ManagedWindow) -> Bool {
        let visibleWsIDs = visibleWorkspaceIDs()
        for other in windowsByID.values where other.pid == mw.pid && other.id != mw.id {
            if other.isSticky && !other.hiddenByUs { return true }
            guard let c = containerByWindowID[other.id], let ws = workspaceContaining(c) else { continue }
            if visibleWsIDs.contains(ObjectIdentifier(ws)) { return true }
        }
        return Self.hasUnmanagedFloatingOverlay(
            pid: mw.pid,
            excluding: Set(windowsByID.keys),
            in: onscreenWindowList()
        )
    }

    /// Coordinates we park hidden windows at, far enough from any plausible
    /// monitor arrangement that anything closer counts as on-screen drift.
    private static let hiddenPosition = CGPoint(x: -30000, y: -30000)
    private static let onscreenThreshold: CGFloat = -29000

    private func isOffscreenHidden(_ mw: ManagedWindow) -> Bool {
        guard let pos = readWindowPosition(mw.element) else { return false }
        return pos.x < Self.onscreenThreshold && pos.y < Self.onscreenThreshold
    }

    private func visibleWorkspaceIDs() -> Set<ObjectIdentifier> {
        Set(outputs.compactMap { $0.activeWorkspace.map { ObjectIdentifier($0) } })
    }

    /// Per-window soft hide: alpha=0 + park offscreen. Used when the app has
    /// other windows on visible workspaces, so we can't `setAppHidden` it.
    private func parkOffscreen(_ mw: ManagedWindow) {
        CGS.setAlpha(mw.id, 0)
        _ = writeWindowPosition(mw.element, Self.hiddenPosition)
    }

    /// Brave Private tabs / Bitwarden popups / similar Chromium-internal
    /// windows are adopted as well-formed `AXStandardWindow`s, then silently
    /// mutate to 0×0 with no subrole. AX doesn't reliably fire move/resize
    /// for these mutations, so we sweep on every workspace switch — low
    /// frequency, user-initiated, catches anything that drifted into
    /// unmanageable since the last switch.
    private func sweepPhantoms() {
        // Skip windows we hid ourselves: a hidden window (app-hidden via ⌘H, or
        // parked offscreen) legitimately reports 0×0 / no subrole and would fail
        // isManageable — releasing it here permanently drops a live window we
        // own. Gecko/Zen collapses hard when app-hidden, so moving it to another
        // workspace then switching used to sweep it out of management entirely.
        // A real phantom mutates while VISIBLE; truly-closed windows are caught
        // by the destroyed-notification instead.
        // This runs at the TOP of switchWorkspace, before the switch hides/settles
        // windows. Gecko collapses its frame for a split second mid-switch, so a
        // VISIBLE Zen window can momentarily fail isManageable here and get released
        // — then never re-adopted (nothing re-scans a released window), leaving it
        // orphaned and floating. So don't release on the transient: re-verify after
        // things settle and only release if it's STILL unmanageable, still ours, and
        // not simply hidden-by-us by now. A genuinely closed/phantom window stays
        // unmanageable; a live one recovers or becomes hiddenByUs.
        for w in Array(windowsByID.values) where !w.hiddenByUs && !WindowDiscovery.isManageable(w.element) {
            let id = w.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self,
                      let w = self.windowsByID[id], !w.hiddenByUs,
                      !WindowDiscovery.isManageable(w.element) else { return }
                let alive = AX.windowID(w.element) != nil
                let sz = AX.size(w.element).map { "\(Int($0.width))×\(Int($0.height))" } ?? "nil"
                Logger.info("sweep phantom (confirmed): [\(w.appName)] \(w.title.isEmpty ? "<untitled>" : w.title) (id=\(id)) — size=\(sz) alive=\(alive)")
                self.release(id: id)
            }
        }
    }

    /// Apps that draw multi-window UIs (Slack, Brave, JetBrains) re-layout
    /// their windows on focus changes, animations, or just whenever they
    /// please — sometimes resetting our parking spot back on-screen. AX
    /// fires moved/resized for that, which gives us a chance to push the
    /// window back offscreen before it bleeds through behind the current
    /// workspace.
    func reassertHideIfDrifted(id: CGWindowID) {
        guard let mw = windowsByID[id], mw.hiddenByUs, !mw.isSticky else { return }
        guard let c = containerByWindowID[id], let ws = workspaceContaining(c) else { return }
        if visibleWorkspaceIDs().contains(ObjectIdentifier(ws)) { return }
        if isOffscreenHidden(mw) { return }
        parkOffscreen(mw)
    }

    func snapBackIfDrifted(id: CGWindowID) {
        geometrySettlers[id]?.geometryChanged()
    }

    func handleTitleChanged(id: CGWindowID) {
        guard let mw = windowsByID[id] else { return }
        if let updatedTitle = readWindowTitle(mw.element) {
            mw.title = updatedTitle
        }
        if !mw.isSticky && Self.isPictureInPicture(title: mw.title),
           explicitFloatingState(window: mw, isDialog: true) != false,
           explicitStickyState(window: mw) != false {
            mw.automaticallyFloatedDialog = false
            mw.isFloating = true
            mw.isSticky = true
            floatingWindows.insert(id)
            if let frame = readWindowFrame(mw.element), frame.width > 1, frame.height > 1 {
                mw.savedFloatingFrame = frame
                mw.lastKnownFrame = frame
            } else if mw.savedFloatingFrame == nil, mw.lastKnownFrame.width > 1, mw.lastKnownFrame.height > 1 {
                mw.savedFloatingFrame = mw.lastKnownFrame
            }
            applyAllLayouts()
            bar?.refresh()
        }
    }

    func updateFloatingFrameIfNeeded(id: CGWindowID) {
        guard let mw = windowsByID[id], mw.isFloating, !mw.hiddenByUs else { return }
        guard let frame = readWindowFrame(mw.element),
              frame.width > 50, frame.height > 50,
              frame.origin.x >= Self.onscreenThreshold || frame.origin.y >= Self.onscreenThreshold else { return }
        mw.savedFloatingFrame = frame
        mw.lastKnownFrame = frame
    }

    private func reconcileGeometry(id: CGWindowID) -> Bool {
        guard let window = windowsByID[id], !window.isFloating, !window.hiddenByUs,
              let container = containerByWindowID[id], let workspace = workspaceContaining(container),
              visibleWorkspaceIDs().contains(ObjectIdentifier(workspace)) else { return false }
        let target = window.lastKnownFrame
        guard target.width > 1, target.height > 1,
              let actual = readWindowFrame(window.element) else { return false }
        guard drifted(actual, from: target) else { return false }
        let episode = geometrySettlers[id]?.episode ?? 0
        if let refused = refusedGeometry[id], refused.episode == episode, refused.target == target,
           !drifted(actual, from: refused.actual) {
            return false
        }
        refusedGeometry[id] = (episode, target, actual)
        window.apply(frame: target)
        return true
    }

    private func drifted(_ a: CGRect, from b: CGRect) -> Bool {
        let t = Self.snapBackTolerance
        return abs(a.origin.x - b.origin.x) > t || abs(a.origin.y - b.origin.y) > t
            || abs(a.width - b.width) > t || abs(a.height - b.height) > t
    }

    private func hideWindow(_ mw: ManagedWindow) {
        if appHasOtherVisibleWindow(mw) {
            parkOffscreen(mw)
        } else {
            // App-level hide — equivalent to ⌘H. Truly instant, no animation.
            // Mark this as our own hide so the AX observer doesn't treat the
            // ensuing kAXApplicationHiddenNotification as a user ⌘H press.
            pendingOurHides[mw.pid, default: 0] += 1
            setAppHidden(mw.pid, true)
        }
        mw.hiddenByUs = true
    }

    private func showWindow(_ mw: ManagedWindow) {
        // Either path — unhide the app and restore alpha. Both are no-ops if
        // they were already in the right state.
        setAppHidden(mw.pid, false)
        CGS.setAlpha(mw.id, 1)
        mw.hiddenByUs = false
        scheduleAutomaticFloatingChecks(mw)

        // Unhiding the whole app also reveals sibling windows of this app on
        // inactive workspaces. Re-hide those via the per-window mechanism.
        let visibleWsIDs = visibleWorkspaceIDs()
        for other in windowsByID.values where other.pid == mw.pid && other.id != mw.id && other.hiddenByUs && !other.isSticky {
            guard let c = containerByWindowID[other.id], let ws = workspaceContaining(c) else { continue }
            if !visibleWsIDs.contains(ObjectIdentifier(ws)) {
                parkOffscreen(other)
            }
        }
    }

    func nextUnusedWorkspace() -> Workspace {
        if let empty = ledger.workspaces.first(where: { $0.tree.collectWindows().isEmpty }) {
            return empty
        }
        let ws = ledger.ensure(name: ledger.nextNumberedName())
        if ws.output == nil { ws.output = outputs.first }
        return ws
    }

    /// Called when AX reports an application became hidden. If this hide came
    /// from us (workspace switch) we ignore it; otherwise the user pressed ⌘H,
    /// so we relocate any of that app's windows that were on a visible
    /// workspace to an empty workspace, preserving the invariant that every
    /// window lives in exactly one workspace's tree.
    func handleAppHidden(pid: pid_t) {
        if let count = pendingOurHides[pid], count > 0 {
            if count == 1 { pendingOurHides.removeValue(forKey: pid) }
            else { pendingOurHides[pid] = count - 1 }
            return
        }
        let visibleWsIDs = visibleWorkspaceIDs()
        let appWindowsOnVisibleWs: [(ManagedWindow, Container)] = windowsByID.values.compactMap { w in
            guard w.pid == pid else { return nil }
            guard let c = containerByWindowID[w.id], let ws = workspaceContaining(c) else { return nil }
            guard visibleWsIDs.contains(ObjectIdentifier(ws)) else { return nil }
            return (w, c)
        }
        if appWindowsOnVisibleWs.isEmpty { return }
        let target = nextUnusedWorkspace()
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid=\(pid)"
        Logger.info("user ⌘H: moving \(appWindowsOnVisibleWs.count) [\(appName)] window(s) to ws \(target.name)")
        for (w, c) in appWindowsOnVisibleWs {
            let prevParent = c.parent
            c.parent?.remove(c)
            target.tree.add(c)
            if let p = prevParent { collapseIfRedundant(p) }
            w.hiddenByUs = true
        }
        applyAllLayouts()
        bar?.refresh()
    }

    /// Called when AX reports an application became shown — typically the
    /// user did `open -a <app>` against an already-running app, clicked its
    /// dock icon, or ⌘-tabbed to it. Follow focus to the workspace the
    /// app's focused window actually belongs to, so the just-revealed
    /// window appears where it tracks rather than stranded on whichever
    /// workspace the user happened to be looking at.
    func handleAppShown(pid: pid_t) {
        let appElem = AXUIElementCreateApplication(pid)
        guard let win: AXUIElement = AX.attribute(appElem, kAXFocusedWindowAttribute),
              let id = AX.windowID(win), id != 0 else { return }
        handleExternalFocus(windowID: id, source: .applicationShown)
    }

    func syncFocusFromSystem() {
        if resolveSystemFocus() { applyAllLayouts() }
    }

    /// Returns true when the resolved focus needs a layout that has not been applied yet.
    private func resolveSystemFocus() -> Bool {
        guard let system = systemFocusProvider?() else { return false }
        let id = system.windowID
        if let c = containerByWindowID[id], c.window?.pid == system.pid {
            // Apps lag updating `kAXFocusedWindowAttribute` after our hide —
            // Brave keeps reporting its now-offscreen previously-focused
            // window. Trusting that would point `focused` at a container
            // the user can't see, so subsequent move/kill act on the wrong
            // window.
            if let ws = workspaceContaining(c) {
                guard visibleWorkspaceIDs().contains(ObjectIdentifier(ws)) else { return false }
                if ledger.current !== ws {
                    pendingSplit = .none
                    ledger.setCurrent(ws)
                }
            }
            let selectionChanged = changesStackedSelection(c)
            if focused !== c || selectionChanged {
                Logger.debug("sync focus: \(describe(focused)) → \(describe(c))")
                focused = c
                c.parent?.bumpFocus(c)
            }
            return selectionChanged
        }
        // System has focus on a window we haven't adopted — try to pick it up.
        if let entry = focusedWindowForAdoption(system), entry.id == id, entry.pid == system.pid {
            adopt(entry, into: currentWorkspace())
            if let c = containerByWindowID[id] {
                focused = c
                c.parent?.bumpFocus(c)
                Logger.info("sync focus: adopted previously-unknown \(describe(c))")
                return true
            }
        }
        return false
    }

    private func stackedBranch(containing container: Container) -> Container? {
        var result: Container?
        var cur = container
        while let parent = cur.parent {
            if parent.layout == .stacking {
                result = cur
            }
            cur = parent
        }
        return result
    }

    private func raiseStackedSubtree(_ subtree: Container, excluding leaf: Container) {
        let excludedID = leaf.window?.id
        for w in subtree.activeVisibleWindows() where !w.isFloating && w.id != excludedID {
            NSRunningApplication(processIdentifier: w.pid)?.activate(options: [])
            AX.raise(w.element)
        }
    }

    func directionalFocus(_ d: Direction) {
        syncFocusFromSystem()
        guard let cur = focused else { Logger.info("focus \(d): no current window"); return }
        guard let target = neighbor(of: cur, direction: d) else {
            Logger.info("focus \(d): no neighbor — staying on \(describe(cur))")
            return
        }
        let leaf = target.deepestFocusedLeaf()
        Logger.info("focus \(d): \(describe(cur)) → \(describe(leaf))")
        if let branch = stackedBranch(containing: leaf) {
            raiseStackedSubtree(branch, excluding: leaf)
        }
        if !focusContainer(leaf) { applyAllLayouts() }
    }

    func neighbor(of c: Container, direction d: Direction) -> Container? {
        let skipFloating = !c.isFloatingWindow
        var wrapCandidate: (siblings: [Container], index: Int)?
        var cur = c
        while let parent = cur.parent {
            let parentOrient = Orientation.from(parent.layout)
            if parentOrient == d.orientation {
                let siblings = skipFloating ? parent.tileableChildren : parent.children
                if let idx = siblings.firstIndex(where: { $0 === cur }) {
                    let target = idx + (d.positive ? 1 : -1)
                    if target >= 0 && target < siblings.count {
                        return siblings[target]
                    }
                    if wrapCandidate == nil, parent.layout == .stacking, siblings.count > 1 {
                        wrapCandidate = (siblings, idx)
                    }
                }
            }
            cur = parent
        }
        if let (siblings, idx) = wrapCandidate {
            let wrapped = (idx + (d.positive ? 1 : -1) + siblings.count) % siblings.count
            return siblings[wrapped]
        }
        return nil
    }

    private func insertIntoContainer(_ cur: Container, container target: Container, direction d: Direction) {
        let insertIdx: Int
        if Orientation.from(target.layout) == d.orientation {
            insertIdx = d.positive ? 0 : target.children.count
        } else if let active = target.lastFocusedChild, let activeIdx = target.indexOf(active) {
            insertIdx = activeIdx + 1
        } else {
            insertIdx = target.children.count
        }
        let sourceParent = cur.parent
        sourceParent?.remove(cur)
        cur.fraction = 0
        target.add(cur, at: insertIdx)
        target.bumpFocus(cur)
        if let sp = sourceParent { collapseIfRedundant(sp) }
        applyAllLayouts()
        let leaf = cur.deepestFocusedLeaf()
        if let branch = stackedBranch(containing: leaf) {
            raiseStackedSubtree(branch, excluding: leaf)
        }
        if target.layout == .stacking, let win = leaf.window {
            intentFocus(win)
        }
        bar?.refresh()
    }

    func directionalMove(_ d: Direction) {
        syncFocusFromSystem()
        guard let cur = focused else { Logger.info("move \(d): no current window"); return }
        guard let parent = cur.parent else { return }
        Logger.info("move \(d): \(describe(cur))")
        let parentOrient = Orientation.from(parent.layout)
        if parentOrient == d.orientation {
            let siblings = cur.isFloatingWindow ? parent.children : parent.tileableChildren
            if let idx = siblings.firstIndex(where: { $0 === cur }) {
                let targetIdx = idx + (d.positive ? 1 : -1)
                if targetIdx >= 0 && targetIdx < siblings.count {
                    let sibling = siblings[targetIdx]
                    if !sibling.isWindow {
                        insertIntoContainer(cur, container: sibling, direction: d)
                        return
                    }
                    if let curIdx = parent.indexOf(cur), let sibIdx = parent.indexOf(sibling) {
                        // Swap fractions in lockstep with positions so visual sizes
                        // stay attached to the windows, not the slots.
                        let f = parent.children[curIdx].fraction
                        parent.children[curIdx].fraction = parent.children[sibIdx].fraction
                        parent.children[sibIdx].fraction = f
                        parent.children.swapAt(curIdx, sibIdx)
                        applyAllLayouts()
                        bar?.refresh()
                    }
                    return
                }
            }
        }
        var ancestor: Container? = cur.parent
        while let a = ancestor {
            if let aParent = a.parent {
                let aOrient = Orientation.from(aParent.layout)
                if aOrient == d.orientation, let idx = aParent.indexOf(a) {
                    let target = idx + (d.positive ? 1 : 0)
                    let sourceParent = cur.parent
                    cur.parent?.remove(cur)
                    cur.fraction = 0
                    aParent.add(cur, at: target)
                    if aParent.layout == .stacking {
                        aParent.bumpFocus(cur)
                    }
                    if let sp = sourceParent { collapseIfRedundant(sp) }
                    applyAllLayouts()
                    bar?.refresh()
                    return
                }
            }
            ancestor = a.parent
        }
        // No matching-orientation ancestor. Mirror i3's `ws_force_orientation`:
        // flip the entire workspace's orientation so the move can land. The
        // moved window ends up next to the rest of the workspace's content,
        // on the side dictated by direction d.
        //
        // Example: splitH[A, B, C, D], focused B, move down →
        //   workspace.layout flips to splitV
        //   workspace.children = [splitH[A, C, D], B]   (B drops below row)
        guard let ws = workspaceContaining(cur)?.tree else { return }
        if Orientation.from(ws.layout) == d.orientation {
            return
        }
        guard ws.tileableChildren.count > 1 else { return }
        let savedFocusOrder = ws.focusOrder
        let inner = Container(kind: .split)
        inner.layout = ws.layout
        let kids = ws.children
        for c in kids { ws.remove(c) }
        ws.layout = d.orientation == .horizontal ? .splitH : .splitV
        ws.add(inner)
        for c in kids { inner.add(c) }
        let childIDs = Set(inner.children.map(\.id))
        inner.focusOrder = savedFocusOrder.filter { childIDs.contains($0) }
        for child in inner.children where !inner.focusOrder.contains(child.id) {
            inner.focusOrder.append(child.id)
        }
        let sourceParent = cur.parent
        cur.parent?.remove(cur)
        ws.add(cur, at: d.positive ? 1 : 0)
        if let sp = sourceParent, sp !== inner { collapseIfRedundant(sp) }
        collapseIfRedundant(inner)
        // The cascade of fixFractions during the rewrap leaves residue from
        // the previous normalizations, often shrinking the moved window to
        // an unusable sliver. Reset to a clean balanced state: workspace's
        // two halves are 50/50, and the surviving row/column inside is
        // evenly divided.
        for c in ws.children { c.fraction = 0.5 }
        if !inner.children.isEmpty {
            let eq = 1.0 / CGFloat(inner.children.count)
            for c in inner.children { c.fraction = eq }
        }
        applyAllLayouts()
        bar?.refresh()
    }

    func switchWorkspace(name: String) {
        pruneTerminatedApplications()
        recoverOrphanWindows()
        sweepPhantoms()
        let ws: Workspace
        if let existing = ledger.workspaces.first(where: { $0.name == name }) {
            ws = existing
        } else {
            ws = ledger.ensure(name: name)
            if ws.output == nil { ws.output = outputs.first }
        }
        if config.workspaceAutoBackAndForth, ledger.current?.name == name, let prev = ledger.previous {
            Logger.info("workspace: auto_back_and_forth → \(prev.name)")
            return switchWorkspace(name: prev.name)
        }
        guard let out = ws.output else { return }
        let previous = out.activeWorkspace
        if previous === ws {
            pendingSplit = .none
            ledger.setCurrent(ws)
            restoreFocus(in: ws)
            bar?.refresh()
            return
        }
        // pendingSplit is a one-shot scoped to "next window in this workspace
        // and moment" — leaving it set across a switch makes a stale split
        // intent get applied to an unrelated future window.
        pendingSplit = .none
        let nWindows = ws.tree.collectWindows().count
        Logger.info("workspace: \(previous?.name ?? "?") → \(ws.name) (\(nWindows) window\(nWindows == 1 ? "" : "s"))")
        out.activeWorkspace = ws
        ledger.setCurrent(ws)
        let previousRemainsVisible = previous.map { displaced in
            outputs.contains { $0 !== out && $0.activeWorkspace === displaced }
        } ?? false
        if let previous, !previousRemainsVisible {
            migrateStickyWindows(from: previous, to: ws)
        }
        // Restore windows on the workspace we're showing. Order matters:
        // first re-tile (positions them correctly), then make them visible —
        // otherwise the user briefly sees them at their stale off-screen rect.
        applyAllLayouts()
        for w in ws.tree.collectWindows() where w.hiddenByUs {
            showWindow(w)
        }
        // Hide windows we're leaving behind (skip ones the user minimized
        // themselves so they stay minimized when we come back).
        if !previousRemainsVisible {
            for w in (previous?.tree.collectWindows() ?? []) where !w.isSticky && !AX.isMinimized(w.element) {
                hideWindow(w)
            }
        }
        restoreFocus(in: ws)
        bar?.refresh()
    }

    func migrateStickyWindows(from source: Workspace, to destination: Workspace) {
        guard source !== destination else { return }
        let stickyContainers = collectStickyContainers(in: source.tree)
        guard !stickyContainers.isEmpty else { return }
        let destFocusOrder = destination.tree.focusOrder
        for container in stickyContainers {
            let prevParent = container.parent
            container.parent?.remove(container)
            destination.tree.add(container)
            if let prevParent { collapseIfRedundant(prevParent) }
        }
        let existing = Set(destFocusOrder)
        let migratedIDs = stickyContainers.map(\.id).filter { !existing.contains($0) }
        destination.tree.focusOrder = migratedIDs + destFocusOrder
    }

    private func collectStickyContainers(in container: Container) -> [Container] {
        if let w = container.window {
            return w.isSticky ? [container] : []
        }
        return container.children.flatMap { collectStickyContainers(in: $0) }
    }

    private func focusableLeaf(in container: Container) -> Container? {
        if let w = container.window {
            return w.isSticky ? nil : container
        }
        for child in container.childrenInFocusOrder.reversed() {
            if let hit = focusableLeaf(in: child) { return hit }
        }
        return nil
    }

    private func restoreFocus(in workspace: Workspace) {
        if let leaf = focusableLeaf(in: workspace.tree), let window = leaf.window {
            focused = leaf
            if let branch = stackedBranch(containing: leaf) {
                raiseStackedSubtree(branch, excluding: leaf)
            }
            intentFocus(window)
            if config.mouseFollowsFocus { warpMouseToFocus(leaf) }
        } else {
            focused = workspace.tree
        }
    }

    func moveContainerToWorkspace(name: String) {
        syncFocusFromSystem()
        guard let cur = focused else { Logger.info("move-to-ws \(name): no current window"); return }
        let ws = ledger.workspaces.first(where: { $0.name == name }) ?? ledger.ensure(name: name)
        if ws.output == nil { ws.output = outputs.first }
        if workspaceContaining(cur) === ws { return }
        let from = ledger.current?.name ?? "?"
        Logger.info("move-to-ws: \(describe(cur)) — ws \(from) → ws \(name)")
        let prevParent = cur.parent
        let sourceWs = ledger.current
        cur.parent?.remove(cur)
        ws.tree.add(cur)
        if let p = prevParent { collapseIfRedundant(p) }

        let destVisible = outputs.contains { $0.activeWorkspace === ws }
        if !destVisible, let w = cur.window, !w.isSticky {
            hideWindow(w)
        }

        // The moved container was the focused one, so move focus to whatever
        // leaf is left in the source workspace.
        if let src = sourceWs {
            restoreFocus(in: src)
        }

        applyAllLayouts()
        bar?.refresh()
    }

    func killFocused() {
        syncFocusFromSystem()
        if let cur = focused { Logger.info("kill: \(describe(cur))") }
        focused?.window?.close()
    }

    private func resolveLayout(_ name: String, current: Layout) -> Layout? {
        let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
        switch trimmed {
        case "splith", "default": return .splitH
        case "splitv": return .splitV
        case "stacking": return .stacking
        case "toggle", "toggle split":
            return current == .splitH ? .splitV : .splitH
        case "toggle all":
            let cycle: [Layout] = [.splitH, .splitV, .stacking]
            if let idx = cycle.firstIndex(of: current) {
                return cycle[(idx + 1) % cycle.count]
            }
            return cycle[0]
        default:
            let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.first == "toggle", tokens.count > 1 else { return nil }
            var cycle: [Layout] = []
            for tok in tokens.dropFirst() {
                switch tok {
                case "split": cycle.append(contentsOf: [.splitH, .splitV])
                case "splith": cycle.append(.splitH)
                case "splitv": cycle.append(.splitV)
                case "stacking": cycle.append(.stacking)
                case "all": cycle.append(contentsOf: [.splitH, .splitV, .stacking])
                default: break
                }
            }
            guard !cycle.isEmpty else { return nil }
            if let idx = cycle.firstIndex(of: current) {
                return cycle[(idx + 1) % cycle.count]
            }
            return cycle[0]
        }
    }

    func setLayout(_ name: String) {
        syncFocusFromSystem()
        guard let cur = focused, let parent = cur.parent else { return }
        guard let nextLayout = resolveLayout(name, current: parent.layout) else { return }

        let targetContainer: Container
        if pendingSplit != .none, nextLayout == .stacking,
           let stack = wrapInContainer(cur, layout: nextLayout) {
            pendingSplit = .none
            targetContainer = stack
        } else {
            parent.layout = nextLayout
            targetContainer = parent
        }

        if targetContainer.layout == .stacking {
            targetContainer.bumpFocus(cur)
        }
        applyAllLayouts()
        if targetContainer.layout == .stacking {
            let leaf = cur.deepestFocusedLeaf()
            raiseStackedSubtree(cur, excluding: leaf)
            if let win = leaf.window {
                intentFocus(win)
            }
        }
        bar?.refresh()
    }

    func split(_ orient: Orientation) {
        syncFocusFromSystem()
        if orient == .none {
            pendingSplit = .none
            return
        }
        let targetLayout: Layout = orient == .horizontal ? .splitH : .splitV
        guard let cur = focused else {
            pendingSplit = orient
            return
        }
        guard let parent = cur.parent else {
            if cur.tileableChildren.count <= 1 && (cur.layout == .splitH || cur.layout == .splitV) {
                cur.layout = targetLayout
                applyAllLayouts()
                bar?.refresh()
            } else {
                pendingSplit = orient
            }
            return
        }
        if (parent.layout == .splitH || parent.layout == .splitV) && parent.tileableChildren.count <= 1 {
            parent.layout = targetLayout
            applyAllLayouts()
            bar?.refresh()
            return
        }
        wrapInContainer(cur, layout: targetLayout)
        applyAllLayouts()
        bar?.refresh()
    }

    func toggleFullscreen() {
        syncFocusFromSystem()
        guard let cur = focused, let mw = cur.window else { return }
        let wasFs = fullscreenWindow == mw.id
        Logger.info("fullscreen \(wasFs ? "off" : "on"): \(describe(cur))")
        if wasFs { fullscreenWindow = nil } else { fullscreenWindow = mw.id }
        applyAllLayouts()
    }

    func setFloating(_ enabled: Bool) {
        syncFocusForFloatingCommand()
        guard let container = focused, let window = container.window, window.isFloating != enabled else { return }
        changeFloating(container)
    }

    func toggleFloating() {
        syncFocusForFloatingCommand()
        guard let container = focused else { return }
        changeFloating(container)
    }

    /// The sync layout must not let an automatic role check reclassify the target before the command reads it.
    private func syncFocusForFloatingCommand() {
        let layoutOwed = resolveSystemFocus()
        focused?.window?.automaticallyFloatedDialog = false
        if layoutOwed { applyAllLayouts() }
    }

    func setSticky(_ enabled: Bool) {
        syncFocusForFloatingCommand()
        guard let container = focused, let window = container.window, window.isSticky != enabled else { return }
        applySticky(container, enabled: enabled)
    }

    func toggleSticky() {
        syncFocusForFloatingCommand()
        guard let container = focused, let window = container.window else { return }
        applySticky(container, enabled: !window.isSticky)
    }

    private func applySticky(_ cur: Container, enabled: Bool) {
        guard let mw = cur.window else { return }
        mw.automaticallyFloatedDialog = false
        Logger.info("sticky \(enabled ? "on" : "off"): \(describe(cur))")
        if enabled {
            if !mw.isFloating {
                mw.savedFloatingFrame = readWindowFrame(mw.element)
                if mw.savedFloatingFrame == nil {
                    let r = currentWorkspace().tree.rect
                    mw.savedFloatingFrame = CGRect(x: r.midX - 300, y: r.midY - 200, width: 600, height: 400)
                }
                mw.isFloating = true
                floatingWindows.insert(mw.id)
            }
            mw.isSticky = true
        } else {
            mw.isSticky = false
        }
        applyAllLayouts()
        bar?.refresh()
    }

    private func changeFloating(_ cur: Container) {
        guard let mw = cur.window else { return }
        mw.automaticallyFloatedDialog = false
        Logger.info("float \(mw.isFloating ? "off" : "on"): \(describe(cur))")
        // Toggle the flag only — the container stays in its workspace tree
        // either way, so the per-window-per-workspace invariant holds.
        if mw.isFloating {
            mw.isFloating = false
            mw.isSticky = false
            floatingWindows.remove(mw.id)
        } else {
            mw.savedFloatingFrame = readWindowFrame(mw.element)
            if mw.savedFloatingFrame == nil {
                let r = currentWorkspace().tree.rect
                mw.savedFloatingFrame = CGRect(x: r.midX - 300, y: r.midY - 200, width: 600, height: 400)
            }
            mw.isFloating = true
            floatingWindows.insert(mw.id)
        }
        applyAllLayouts()
    }

    func resizeFocused(direction: Direction, pixels: CGFloat, ppt: CGFloat) {
        syncFocusFromSystem()
        guard let cur = focused else {
            Logger.info("resize \(direction): no focused window")
            return
        }
        // Walk up to find an ancestor whose parent's layout matches the
        // requested axis. The container we resize is a child of that
        // matching parent. This mirrors i3's `resize_neighboring_cons`
        // search: a `resize grow height` on a window inside a horizontal
        // row resizes the row itself within its vertical workspace, not
        // bails like the previous implementation did.
        var node: Container = cur
        var matchedParent: Container? = nil
        while let p = node.parent {
            let matchesAxis = (direction.orientation == .horizontal && p.layout == .splitH)
                || (direction.orientation == .vertical && p.layout == .splitV)
            if matchesAxis, p.tileableChildren.count >= 2 {
                matchedParent = p
                break
            }
            node = p
        }
        guard let parent = matchedParent else {
            Logger.info("resize \(direction): no axis-matching ancestor for \(describe(cur))")
            return
        }
        let siblings = parent.tileableChildren
        guard let idx = siblings.firstIndex(where: { $0 === node }) else {
            Logger.info("resize \(direction): node not tileable in parent for \(describe(cur))")
            return
        }
        let n = siblings.count
        let span = direction.orientation == .horizontal ? parent.rect.width : parent.rect.height
        let delta: CGFloat = pixels > 0 ? pixels / max(span, 1) : ppt / 100.0
        let signed: CGFloat = direction.positive ? +delta : -delta
        // Pick the neighbor whose slot we'll trade space with — the one on
        // the side of `direction`. If we're at the edge, fall back to the
        // other neighbor so resize still works at the boundary.
        let primaryNeighbor = direction.positive ? idx + 1 : idx - 1
        let fallbackNeighbor = direction.positive ? idx - 1 : idx + 1
        let neighborIdx: Int
        if primaryNeighbor >= 0 && primaryNeighbor < n {
            neighborIdx = primaryNeighbor
        } else if fallbackNeighbor >= 0 && fallbackNeighbor < n {
            neighborIdx = fallbackNeighbor
        } else {
            return
        }
        let me = node
        let other = siblings[neighborIdx]
        // Directional semantic: the directional key moves the shared edge
        // in the key's direction. If the neighbor is on the *positive*
        // side of me (idx+1, below/right), moving the shared edge in the
        // positive direction grows me. If the neighbor is on the *negative*
        // side (idx-1, above/left), moving the shared edge positive shrinks
        // me. Hence the sign on my fraction flips when we use the negative-
        // side neighbor.
        let neighborSign: CGFloat = neighborIdx > idx ? 1 : -1
        let myDelta = signed * neighborSign
        let minF: CGFloat = 0.05
        // Bound the trade so neither side collapses below minF.
        let bounded: CGFloat
        if myDelta >= 0 {
            bounded = min(myDelta, max(other.fraction - minF, 0))
        } else {
            bounded = -min(-myDelta, max(me.fraction - minF, 0))
        }
        me.fraction = me.fraction + bounded
        other.fraction = other.fraction - bounded
        Logger.info("resize \(direction) on \(describe(cur)): Δ=\(String(format: "%.3f", bounded)) (neighbor \(neighborIdx > idx ? "below/right" : "above/left"))")
        applyAllLayouts()
    }


    func gapsAdjust(kind: String, delta: CGFloat) {
        switch kind {
        case "inner": config.innerGap = max(0, config.innerGap + delta)
        case "outer": config.outerGap = max(0, config.outerGap + delta)
        default: break
        }
        applyAllLayouts()
    }

    func enterMode(_ name: String) {
        if name == "default" {
            mode = "default"
        } else {
            mode = name
        }
        bar?.refresh()
    }

    func focusModeToggle() {
        guard let cur = focused, let mw = cur.window else { return }
        let candidates = currentWorkspace().tree.collectWindows()
        let target: ManagedWindow?
        if mw.isFloating {
            target = candidates.first { !$0.isFloating }
        } else {
            target = candidates.first { $0.isFloating }
        }
        guard let t = target, let c = containerByWindowID[t.id] else { return }
        focusContainer(c)
    }

    func focusParent() {
        guard let cur = focused, let parent = cur.parent else { return }
        focused = parent
        bar?.refresh()
    }

    func moveWorkspaceToOutput(direction: String) {
        guard let cur = ledger.current, let curOut = cur.output, let idx = outputs.firstIndex(where: { $0 === curOut }) else { return }
        let target: Output
        switch direction {
        case "left": target = outputs[max(0, idx - 1)]
        case "right": target = outputs[min(outputs.count - 1, idx + 1)]
        default: return
        }
        if target === curOut { return }
        cur.output = target
        if !target.workspaces.contains(where: { $0 === cur }) { target.workspaces.append(cur) }
        target.activeWorkspace = cur
        applyAllLayouts()
        bar?.refresh()
    }
}
