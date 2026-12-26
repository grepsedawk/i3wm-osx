import AppKit
import CoreFoundation
import Darwin
import Foundation

private struct PangoFont {
    var family: String?
    var size: CGFloat = 13
    var traits: NSFontTraitMask = []
    var weight: Int = 5
}

private func parsePangoFont(_ raw: String?) -> PangoFont {
    var out = PangoFont()
    guard var s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return out }
    if s.lowercased().hasPrefix("pango:") { s = String(s.dropFirst("pango:".count)).trimmingCharacters(in: .whitespaces) }
    if let spaceIdx = s.lastIndex(of: " ") {
        let tail = s[s.index(after: spaceIdx)...].trimmingCharacters(in: .whitespaces)
        if let n = Double(tail) {
            out.size = CGFloat(n)
            s = s[..<spaceIdx].trimmingCharacters(in: .whitespaces)
        }
    }
    var parts = s.split(separator: " ").map(String.init)
    while let last = parts.last?.lowercased() {
        switch last {
        case "italic", "oblique": out.traits.insert(.italicFontMask); parts.removeLast()
        case "bold": out.traits.insert(.boldFontMask); out.weight = 9; parts.removeLast()
        case "ultralight", "thin": out.weight = 2; parts.removeLast()
        case "light": out.weight = 3; parts.removeLast()
        case "medium": out.weight = 6; parts.removeLast()
        case "semibold": out.weight = 8; parts.removeLast()
        case "heavy", "black": out.weight = 10; parts.removeLast()
        case "condensed": out.traits.insert(.condensedFontMask); parts.removeLast()
        case "expanded": out.traits.insert(.expandedFontMask); parts.removeLast()
        default: out.family = parts.joined(separator: " "); return out
        }
    }
    return out
}

func barFont(for cfg: I3Config) -> NSFont {
    let p = parsePangoFont(cfg.bar.font)
    if let f = p.family, !f.isEmpty {
        if let nf = resolveFamilyMember(family: f, traits: p.traits, weight: p.weight, size: p.size) {
            return nf
        }
        if let nf = NSFontManager.shared.font(withFamily: f, traits: p.traits, weight: p.weight, size: p.size) {
            return nf
        }
        if let nf = NSFont(name: f, size: p.size) { return nf }
    }
    return NSFont.monospacedSystemFont(ofSize: p.size, weight: .regular)
}

private func resolveFamilyMember(family: String, traits: NSFontTraitMask, weight: Int, size: CGFloat) -> NSFont? {
    guard let members = NSFontManager.shared.availableMembers(ofFontFamily: family), !members.isEmpty else { return nil }
    struct Member { let name: String; let weight: Int; let traits: UInt }
    let parsed: [Member] = members.compactMap { m in
        guard m.count >= 4,
              let name = m[0] as? String,
              let w = m[2] as? Int,
              let t = m[3] as? UInt else { return nil }
        // Skip the ambiguous bare-family PostScript name (e.g. "MonoLisa") —
        // when two TTFs export the same PostScript name, NSFont(name:) returns
        // whichever was registered first, often the italic file.
        if name.caseInsensitiveCompare(family) == .orderedSame { return nil }
        return Member(name: name, weight: w, traits: t)
    }
    let wantItalic = traits.contains(.italicFontMask)
    let wantBold = traits.contains(.boldFontMask)
    let italicMask: UInt = 1
    let boldMask: UInt = 2
    let matchingItalic = parsed.filter { (($0.traits & italicMask) != 0) == wantItalic }
    let pool = matchingItalic.isEmpty ? parsed : matchingItalic
    let boldFiltered = pool.filter { (($0.traits & boldMask) != 0) == wantBold }
    let finalPool = boldFiltered.isEmpty ? pool : boldFiltered
    let best = finalPool.min { abs($0.weight - weight) < abs($1.weight - weight) }
    guard let pick = best else { return nil }
    return NSFont(name: pick.name, size: size)
}

private func parseHexColor(_ s: String?) -> NSColor? {
    guard let s = s else { return nil }
    var v = s
    if v.hasPrefix("#") { v.removeFirst() }
    guard v.count == 6 || v.count == 8, let n = UInt32(v, radix: 16) else { return nil }
    let r, g, b, a: CGFloat
    if v.count == 8 {
        r = CGFloat((n >> 24) & 0xff) / 255
        g = CGFloat((n >> 16) & 0xff) / 255
        b = CGFloat((n >>  8) & 0xff) / 255
        a = CGFloat( n        & 0xff) / 255
    } else {
        r = CGFloat((n >> 16) & 0xff) / 255
        g = CGFloat((n >>  8) & 0xff) / 255
        b = CGFloat( n        & 0xff) / 255
        a = 1.0
    }
    return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

private func hex(_ s: String?, fallback: NSColor) -> NSColor {
    parseHexColor(s) ?? fallback
}

final class BarController {
    private(set) var windows: [BarWindow] = []
    weak var manager: WindowManager?
    var config: I3Config = I3Config()
    private var statusFeed: StatusFeed?
    private(set) var statusBlocks: [StatusBlock] = []
    private var i3Fullscreen = false

    func setHidden(_ hidden: Bool) {
        guard hidden != i3Fullscreen else { return }
        i3Fullscreen = hidden
        updateVisibility()
    }

    func updateVisibility() {
        guard !windows.isEmpty else { return }
        if i3Fullscreen {
            for w in windows { w.setSuppressed(true) }
            return
        }
        let snapshot = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let frames = onscreenAppWindowFrames(snapshot)
        for w in windows {
            w.setSuppressed(frames.contains(w.displayFrame))
        }
    }

    func bind(config: I3Config, manager: WindowManager) {
        self.config = config
        self.manager = manager
        startStatusFeed()
    }

    func start() {
        rebuildWindows()
    }

    func stopStatusFeed() {
        statusFeed?.stop()
        statusFeed = nil
    }

    func triggerStatusRefresh(reason: String) {
        statusFeed?.triggerRefresh(reason: reason)
    }

    func handleScreensChanged() {
        rebuildWindows()
    }

    func rebuildWindows() {
        for w in windows { w.close() }
        windows = []
        for screen in NSScreen.screens {
            let w = BarWindow(screen: screen, controller: self)
            windows.append(w)
        }
        updateVisibility()
        for w in windows { w.orderFront(nil) }
        refresh()
    }

    func refresh() {
        for w in windows { w.refresh() }
    }

    private func startStatusFeed() {
        statusFeed?.stop()
        guard let cmd = config.bar.statusCommand, !cmd.isEmpty else { return }
        let feed = StatusFeed(command: cmd) { [weak self] blocks in
            self?.statusBlocks = blocks
            self?.refresh()
        }
        feed.start()
        statusFeed = feed
    }
}

struct StatusTextRun {
    var text: String
    var color: NSColor?
}

struct StatusBlock {
    static let legacySeparatorPadding: CGFloat = 16
    static let iconTextSpacing: CGFloat = 4

    var text: String
    var color: NSColor?
    var markup: String?
    var icon: String?
    var separator: Bool
    var separatorBlockWidth: CGFloat?
    private(set) var textRuns: [StatusTextRun]

    init(
        text: String,
        color: NSColor?,
        markup: String? = nil,
        icon: String? = nil,
        separator: Bool = true,
        separatorBlockWidth: CGFloat? = nil
    ) {
        self.text = text
        self.color = color
        self.markup = markup
        let trimmedIcon = icon?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.icon = (trimmedIcon?.isEmpty == false) ? trimmedIcon : nil
        self.separator = separator
        self.separatorBlockWidth = separatorBlockWidth
        self.textRuns = markup == "pango"
            ? PangoMarkupParser.parse(text) ?? [StatusTextRun(text: text, color: nil)]
            : [StatusTextRun(text: text, color: nil)]
    }

    func boundaryWidth(separatorGlyphWidth: CGFloat) -> CGFloat {
        separatorBlockWidth ?? separatorGlyphWidth + Self.legacySeparatorPadding
    }

    func attributedText(font: NSFont, defaultColor: NSColor) -> NSAttributedString {
        let attributed = NSMutableAttributedString(string: "")
        let blockColor = color ?? defaultColor
        for run in textRuns {
            attributed.append(NSAttributedString(
                string: run.text,
                attributes: [
                    .font: font,
                    .foregroundColor: run.color ?? blockColor,
                ]
            ))
        }
        return attributed
    }
}

private final class PangoMarkupParser: NSObject, XMLParserDelegate {
    private var runs: [StatusTextRun] = []
    private var colors: [NSColor?] = []
    private var valid = true

    static func parse(_ markup: String) -> [StatusTextRun]? {
        guard let data = "<status>\(markup)</status>".data(using: .utf8) else { return nil }
        let delegate = PangoMarkupParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), delegate.valid, delegate.colors.isEmpty else { return nil }
        return delegate.runs
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "status" {
            guard colors.isEmpty else {
                valid = false
                parser.abortParsing()
                return
            }
            colors.append(nil)
            return
        }
        guard elementName == "span", !colors.isEmpty else {
            valid = false
            parser.abortParsing()
            return
        }
        let inherited = colors.last ?? nil
        let rawColor = attributeDict["foreground"] ?? attributeDict["color"]
        let explicit = parseHexColor(rawColor)
        if rawColor != nil, explicit == nil {
            valid = false
            parser.abortParsing()
            return
        }
        colors.append(explicit ?? inherited)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard !colors.isEmpty else {
            valid = false
            parser.abortParsing()
            return
        }
        colors.removeLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else {
            valid = false
            parser.abortParsing()
            return
        }
        append(string)
    }

    private func append(_ string: String) {
        guard !string.isEmpty, !colors.isEmpty else { return }
        let color = colors.last ?? nil
        if let last = runs.indices.last, runs[last].color == color {
            runs[last].text += string
        } else {
            runs.append(StatusTextRun(text: string, color: color))
        }
    }
}

struct StatusLayoutItem: Equatable {
    var blockIndex: Int
    var textX: CGFloat
    var separatorX: CGFloat?
}

func statusLayout(
    blocks: [StatusBlock],
    textWidths: [CGFloat],
    separatorGlyphWidth: CGFloat,
    rightEdge: CGFloat
) -> [StatusLayoutItem] {
    guard blocks.count == textWidths.count else { return [] }
    var x = rightEdge
    return blocks.indices.reversed().map { index in
        x -= textWidths[index]
        let textX = x
        var separatorX: CGFloat?
        if index > 0 {
            let owner = blocks[index - 1]
            let boundaryWidth = owner.boundaryWidth(separatorGlyphWidth: separatorGlyphWidth)
            x -= boundaryWidth
            if owner.separator {
                separatorX = x + (boundaryWidth - separatorGlyphWidth) / 2
            }
        }
        return StatusLayoutItem(
            blockIndex: index,
            textX: textX,
            separatorX: separatorX
        )
    }
}

final class StatusIconCache {
    static let shared = StatusIconCache()

    private struct Entry {
        let modifiedAt: Date?
        let image: NSImage?
    }

    private var entries: [String: Entry] = [:]

    func image(for rawPath: String) -> NSImage? {
        let path = (rawPath as NSString).expandingTildeInPath
        guard !path.isEmpty else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            entries.removeValue(forKey: path)
            return nil
        }
        let modifiedAt = attrs[.modificationDate] as? Date
        if let cached = entries[path], cached.modifiedAt == modifiedAt {
            return cached.image
        }
        let loaded: NSImage?
        if let image = NSImage(contentsOfFile: path),
           image.size.width > 0,
           image.size.height > 0 {
            image.isTemplate = false
            loaded = image
        } else {
            loaded = nil
        }
        entries[path] = Entry(modifiedAt: modifiedAt, image: loaded)
        return loaded
    }
}

func statusIconDrawSize(imageSize: NSSize, font: NSFont, barHeight: CGFloat) -> NSSize {
    guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
    let targetHeight = min(max(ceil(font.pointSize * 1.15), 12), max(barHeight - 8, 12))
    let aspect = imageSize.width / imageSize.height
    return NSSize(width: targetHeight * aspect, height: targetHeight)
}

func statusIconOriginY(
    iconHeight: CGFloat,
    textHeight: CGFloat,
    font: NSFont,
    barHeight: CGFloat
) -> CGFloat {
    let textY = (barHeight - textHeight) / 2 - 1
    let baselineY = textY + textHeight - font.ascender
    let capCenterY = baselineY + font.capHeight / 2
    return round((capCenterY - iconHeight / 2) * 2) / 2
}

struct RenderedStatusBlock {
    var block: StatusBlock
    var image: NSImage?
    var iconSize: NSSize
    var attributedText: NSAttributedString?
    var textSize: NSSize

    var totalWidth: CGFloat {
        switch (image != nil, attributedText != nil) {
        case (true, true):
            return iconSize.width + StatusBlock.iconTextSpacing + textSize.width
        case (true, false):
            return iconSize.width
        case (false, true):
            return textSize.width
        case (false, false):
            return 0
        }
    }
}

func renderStatusBlocks(
    _ blocks: [StatusBlock],
    font: NSFont,
    defaultColor: NSColor,
    barHeight: CGFloat,
    iconLoader: (String) -> NSImage? = { StatusIconCache.shared.image(for: $0) }
) -> [RenderedStatusBlock] {
    blocks.compactMap { block in
        let image = block.icon.flatMap(iconLoader)
        let iconSize = image.map { statusIconDrawSize(imageSize: $0.size, font: font, barHeight: barHeight) } ?? .zero
        let hasText = !block.text.isEmpty
        guard image != nil || hasText else { return nil }
        let attributed = hasText ? block.attributedText(font: font, defaultColor: defaultColor) : nil
        let textSize = attributed?.size() ?? .zero
        return RenderedStatusBlock(
            block: block,
            image: image,
            iconSize: iconSize,
            attributedText: attributed,
            textSize: textSize
        )
    }
}

func parseStatusBlocks(_ jsonText: String) -> [StatusBlock]? {
    guard let data = jsonText.data(using: .utf8),
          let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return nil
    }
    return items.map { item in
        let text = item["full_text"] as? String ?? ""
        let color = (item["color"] as? String).flatMap(parseHexColor)
        let markup = item["markup"] as? String
        let icon = item["icon"] as? String
        let separator = item["separator"] as? Bool ?? true
        let separatorBlockWidth: CGFloat?
        if let number = item["separator_block_width"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            separatorBlockWidth = max(0, CGFloat(truncating: number))
        } else {
            separatorBlockWidth = nil
        }
        return StatusBlock(
            text: text,
            color: color,
            markup: markup,
            icon: icon,
            separator: separator,
            separatorBlockWidth: separatorBlockWidth
        )
    }
}

final class StatusFeed {
    let command: String
    let debounceInterval: TimeInterval
    let inFlightTimeout: TimeInterval
    let onUpdate: ([StatusBlock]) -> Void
    private let stateQueue = DispatchQueue(label: "i3wm-osx.status-feed")
    private var process: Process?
    private var pipe: Pipe?
    private var inputPipe: Pipe?
    private var buffer = Data()
    private var debounceTimer: DispatchSourceTimer?
    private var inFlightTimer: DispatchSourceTimer?
    private var inFlight = false
    private var queuedReason: String?
    private var deferredReason: String?
    private var stopped = false

    init(
        command: String,
        debounceInterval: TimeInterval = 0.25,
        inFlightTimeout: TimeInterval = 2.0,
        onUpdate: @escaping ([StatusBlock]) -> Void
    ) {
        self.command = command
        self.debounceInterval = debounceInterval
        self.inFlightTimeout = inFlightTimeout
        self.onUpdate = onUpdate
    }

    deinit {
        stop()
    }

    func start() {
        stop()
        let p = Process()
        p.launchPath = "/bin/sh"
        p.arguments = ["-c", command]
        let inPipe = Pipe()
        let writeFD = inPipe.fileHandleForWriting.fileDescriptor
        let fdFlags = fcntl(writeFD, F_GETFD)
        if fdFlags >= 0 {
            _ = fcntl(writeFD, F_SETFD, fdFlags | FD_CLOEXEC)
        }
        let flFlags = fcntl(writeFD, F_GETFL)
        if flFlags >= 0 {
            _ = fcntl(writeFD, F_SETFL, flFlags | O_NONBLOCK)
        }
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        p.standardInput = inPipe

        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.stateQueue.async {
                self?.consumeOnStateQueue(data)
            }
        }

        stateQueue.sync {
            stopped = false
            inFlight = false
            queuedReason = nil
            deferredReason = nil
            buffer.removeAll()
            inputPipe = inPipe
            pipe = out
            do {
                try p.run()
                process = p
            } catch {
                Logger.warn("status_command failed: \(error)")
                out.fileHandleForReading.readabilityHandler = nil
                _ = try? inPipe.fileHandleForWriting.close()
                inputPipe = nil
                pipe = nil
                process = nil
            }
        }
    }

    func stop() {
        var runningProcess: Process?
        var outPipe: Pipe?
        stateQueue.sync {
            stopped = true
            debounceTimer?.cancel()
            debounceTimer = nil
            inFlightTimer?.cancel()
            inFlightTimer = nil
            queuedReason = nil
            deferredReason = nil
            inFlight = false
            buffer.removeAll()
            _ = try? inputPipe?.fileHandleForWriting.close()
            inputPipe = nil
            runningProcess = process
            process = nil
            outPipe = pipe
            pipe = nil
        }
        outPipe?.fileHandleForReading.readabilityHandler = nil
        if let runningProcess {
            runningProcess.terminate()
            for _ in 0..<50 where runningProcess.isRunning {
                usleep(10_000)
            }
            if runningProcess.isRunning {
                kill(runningProcess.processIdentifier, SIGKILL)
                runningProcess.waitUntilExit()
            }
        }
    }

    func triggerRefresh(reason: String) {
        stateQueue.async { [weak self] in
            guard let self, !self.stopped, self.process != nil else { return }
            self.queuedReason = reason
            self.deferredReason = nil
            self.debounceTimer?.cancel()
            self.debounceTimer = nil
            let timer = DispatchSource.makeTimerSource(queue: self.stateQueue)
            timer.schedule(deadline: .now() + self.dispatchInterval(self.debounceInterval))
            timer.setEventHandler { [weak self, weak timer] in
                guard let self, let timer, self.debounceTimer === timer else { return }
                self.debounceTimer?.cancel()
                self.debounceTimer = nil
                guard !self.stopped, let nextReason = self.queuedReason else { return }
                self.queuedReason = nil
                if self.inFlight {
                    self.deferredReason = nextReason
                } else {
                    self.dispatchWakeup(reason: nextReason)
                }
            }
            self.debounceTimer = timer
            timer.resume()
        }
    }

    private func dispatchWakeup(reason: String) {
        guard !stopped, let process, process.isRunning, let inputPipe else { return }
        Logger.debug("status wakeup: \(reason)")
        inFlight = true
        inFlightTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + dispatchInterval(inFlightTimeout))
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let timer, self.inFlightTimer === timer else { return }
            self.markEmissionComplete()
        }
        inFlightTimer = timer
        timer.resume()

        let fd = inputPipe.fileHandleForWriting.fileDescriptor
        if fd >= 0 {
            let line = Array("\(reason)\n".utf8)
            _ = line.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.write(fd, base, buf.count)
            }
        }
        Self.signalI3StatusDescendants(rootPID: process.processIdentifier)
    }

    private func markEmissionComplete() {
        inFlightTimer?.cancel()
        inFlightTimer = nil
        inFlight = false
        guard !stopped, debounceTimer == nil, let nextReason = deferredReason else { return }
        deferredReason = nil
        dispatchWakeup(reason: nextReason)
    }

    private func dispatchInterval(_ seconds: TimeInterval) -> DispatchTimeInterval {
        .nanoseconds(Int((max(0, seconds) * 1_000_000_000).rounded()))
    }

    private func consumeOnStateQueue(_ data: Data) {
        guard !stopped else { return }
        buffer.append(data)
        var emitted = false
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.prefix(upTo: nl)
            buffer.removeSubrange(0...nl)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("{") { continue }
            var jsonText = trimmed
            if jsonText.hasPrefix(",") { jsonText.removeFirst() }
            if !jsonText.hasPrefix("[") {
                emitted = true
                DispatchQueue.main.async { [weak self] in self?.onUpdate([StatusBlock(text: trimmed, color: nil)]) }
                continue
            }
            guard let blocks = parseStatusBlocks(jsonText) else { continue }
            emitted = true
            DispatchQueue.main.async { [weak self] in self?.onUpdate(blocks) }
        }
        if emitted {
            markEmissionComplete()
        }
    }

    static func signalI3StatusDescendants(rootPID: pid_t) {
        guard rootPID > 0 else { return }
        var queue: [pid_t] = [rootPID]
        var visited: Set<pid_t> = [rootPID]
        var index = 0
        while index < queue.count {
            let pid = queue[index]
            index += 1
            if processName(for: pid) == "i3status" {
                kill(pid, SIGUSR1)
            }
            for child in childPIDs(of: pid) where child > 0 && visited.insert(child).inserted {
                queue.append(child)
            }
        }
    }

    private static func processName(for pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        let len = proc_name(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private static func childPIDs(of pid: pid_t) -> [pid_t] {
        var capacity = 64
        while capacity <= 4096 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return proc_listchildpids(pid, base, Int32(raw.count))
            }
            guard count > 0 else { return [] }
            let n = Int(count)
            if n < capacity || capacity == 4096 {
                return Array(pids.prefix(min(n, capacity)))
            }
            capacity *= 2
        }
        return []
    }
}

func onscreenAppWindowFrames(_ windows: [[String: Any]]) -> [CGRect] {
    windows.compactMap { window in
        guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let alpha = window[kCGWindowAlpha as String] as? NSNumber, alpha.doubleValue > 0,
              let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }
}

struct StackIndicatorItem: Equatable {
    var containerID: Int
    var label: String
    var isFocused: Bool
}

struct StackIndicatorState: Equatable {
    var activeIndex: Int
    var items: [StackIndicatorItem]
}

private func truncateStackLabel(_ label: String, limit: Int = 18) -> String {
    guard label.count > limit else { return label }
    return String(label.prefix(max(limit - 1, 0))) + "…"
}

func stackIndicator(for workspace: Workspace, focused: Container?) -> StackIndicatorState? {
    let anchor: Container
    if let f = focused, (f === workspace.tree || f.isDescendant(of: workspace.tree)), !f.isFloatingWindow {
        anchor = f
    } else {
        anchor = workspace.tree.deepestFocusedLeaf()
    }

    var stack: Container?
    var activeChild: Container?
    if anchor.layout == .stacking {
        stack = anchor
        activeChild = anchor.childrenInFocusOrder.last(where: { !$0.isFloatingWindow })
    } else {
        var cur = anchor
        while let parent = cur.parent {
            if parent.layout == .stacking {
                stack = parent
                activeChild = cur
                break
            }
            cur = parent
        }
    }

    guard let stack else { return nil }
    let slots = stack.tileableChildren
    guard !slots.isEmpty else { return nil }

    if activeChild == nil || activeChild?.isFloatingWindow == true {
        activeChild = stack.childrenInFocusOrder.last(where: { !$0.isFloatingWindow }) ?? slots.last
    }

    var leafAppCounts: [String: Int] = [:]
    for slot in slots {
        if let w = slot.window, !w.appName.isEmpty {
            leafAppCounts[w.appName, default: 0] += 1
        }
    }

    let items = slots.map { slot -> StackIndicatorItem in
        let rawLabel: String
        if let w = slot.window {
            let base = !w.appName.isEmpty ? w.appName : (!w.title.isEmpty ? w.title : "Window")
            if !w.appName.isEmpty, leafAppCounts[w.appName, default: 0] >= 2, !w.title.isEmpty {
                rawLabel = "\(base): \(w.title)"
            } else {
                rawLabel = base
            }
        } else {
            let activeWindows = slot.activeVisibleWindows().filter { !$0.isFloating }
            let sourceWindows = activeWindows.isEmpty ? slot.collectWindows().filter { !$0.isFloating } : activeWindows
            var seenApps = Set<String>()
            var names: [String] = []
            for w in sourceWindows where !w.appName.isEmpty {
                if seenApps.insert(w.appName).inserted {
                    names.append(w.appName)
                }
            }
            rawLabel = names.isEmpty ? "Split" : names.joined(separator: "+")
        }
        return StackIndicatorItem(
            containerID: slot.id,
            label: truncateStackLabel(rawLabel),
            isFocused: slot === activeChild
        )
    }
    let activeIndex = items.firstIndex(where: \.isFocused) ?? 0
    return StackIndicatorState(activeIndex: activeIndex, items: items)
}

final class BarWindow: NSPanel {
    let view: BarView
    let displayFrame: CGRect
    static let defaultHeight: CGFloat = 28

    static func height(for cfg: I3Config) -> CGFloat {
        let f = barFont(for: cfg)
        return max(defaultHeight, ceil(f.ascender - f.descender + f.leading) + 10)
    }

    init(screen: NSScreen, controller: BarController) {
        let visible = screen.visibleFrame
        let atBottom = controller.config.bar.position == "bottom"
        let h = BarWindow.height(for: controller.config)
        let barY = atBottom ? visible.minY : visible.maxY - h
        let barFrame = NSRect(x: visible.minX, y: barY, width: visible.width, height: h)
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        self.displayFrame = displayID.map { CGDisplayBounds($0.uint32Value) } ?? .null
        self.view = BarView(frame: NSRect(origin: .zero, size: barFrame.size))
        super.init(contentRect: barFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.isFloatingPanel = true
        self.isMovable = false
        self.hidesOnDeactivate = false
        self.level = .statusBar
        // Deliberately NOT .canJoinAllSpaces: that flag forces the bar onto
        // every Space including the separate Space macOS creates for a
        // native-fullscreen window, where it would float over the window's
        // edge. Bound to its own Space, the bar stays on the i3 workspace
        // (the only Space we ever use) and fullscreen windows cover it.
        self.collectionBehavior = [.stationary, .ignoresCycle]
        self.backgroundColor = .clear
        self.hasShadow = false
        self.contentView = view
        view.controller = controller
        view.screenRef = screen
    }

    func setSuppressed(_ suppressed: Bool) {
        guard ignoresMouseEvents != suppressed else { return }
        ignoresMouseEvents = suppressed
        alphaValue = suppressed ? 0 : 1
    }

    func refresh() {
        view.needsDisplay = true
    }
}

final class BarView: NSView {
    weak var controller: BarController?
    weak var screenRef: NSScreen?
    private var pillRects: [(NSRect, String)] = []
    private var stackItemRects: [(NSRect, Int)] = []

    override var isFlipped: Bool { false }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        for (r, name) in pillRects where r.contains(p) {
            controller?.manager?.switchWorkspace(name: name)
            return
        }
        for (r, id) in stackItemRects where r.contains(p) {
            controller?.manager?.focusContainer(id: id)
            return
        }
    }

    private func drawPill(_ text: String, rect: NSRect, font: NSFont, palette: [String], fillFallback: String) {
        let label = text as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: hex(palette.count > 2 ? palette[2] : "#F8F8F2", fallback: .white),
        ]
        let textSize = label.size(withAttributes: attrs)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        hex(palette.count > 1 ? palette[1] : fillFallback, fallback: .darkGray).setFill()
        path.fill()
        hex(palette.first ?? fillFallback, fallback: .darkGray).setStroke()
        path.lineWidth = 1
        path.stroke()
        label.draw(at: NSPoint(x: rect.minX + (rect.width - textSize.width) / 2, y: rect.minY + (rect.height - textSize.height) / 2 - 1), withAttributes: attrs)
    }

    override func draw(_ dirtyRect: NSRect) {
        pillRects = []
        stackItemRects = []
        guard let ctrl = controller else { return }
        let cfg = ctrl.config

        let bg = hex(cfg.bar.colors.background, fallback: NSColor(srgbRed: 0x28/255.0, green: 0x2a/255.0, blue: 0x36/255.0, alpha: 1.0))
        bg.setFill()
        bounds.fill()

        let mgr = ctrl.manager
        let screen = screenRef

        var x: CGFloat = 6
        let y: CGFloat = 0
        let h = bounds.height

        let font = barFont(for: cfg)

        let curWS = mgr?.ledger.current
        let activePerOutput: Set<ObjectIdentifier> = Set((mgr?.outputs ?? []).compactMap { $0.activeWorkspace.map { ObjectIdentifier($0) } })

        let workspaces = (mgr?.ledger.workspaces ?? []).filter { ws in
            // Only show workspaces assigned to this output, and only if they
            // have a window OR they're the focused workspace. Empty unfocused
            // workspaces stay accessible via $mod+1..0 but don't clutter.
            guard let out = ws.output, let s = screen else { return true }
            if out.screen !== s { return false }
            let nonEmpty = !ws.tree.collectWindows().isEmpty
            let isFocused = curWS === ws
            return nonEmpty || isFocused
        }

        for ws in workspaces {
            let isFocused = curWS === ws
            let isActive = activePerOutput.contains(ObjectIdentifier(ws))
            let pillColors: [String]
            if isFocused {
                pillColors = cfg.bar.colors.focusedWorkspace.isEmpty
                    ? ["#44475A", "#44475A", "#F8F8F2"]
                    : cfg.bar.colors.focusedWorkspace
            } else if isActive {
                pillColors = cfg.bar.colors.activeWorkspace.isEmpty
                    ? ["#282A36", "#44475A", "#F8F8F2"]
                    : cfg.bar.colors.activeWorkspace
            } else {
                pillColors = cfg.bar.colors.inactiveWorkspace.isEmpty
                    ? ["#282A36", "#282A36", "#BFBFBF"]
                    : cfg.bar.colors.inactiveWorkspace
            }

            let textSize = (ws.name as NSString).size(withAttributes: [.font: font])
            let minWidth = CGFloat(max(cfg.bar.workspaceMinWidth, 25))
            let pillWidth = max(textSize.width + 14, minWidth)
            let rect = NSRect(x: x, y: y + 2, width: pillWidth, height: h - 4)
            drawPill(ws.name, rect: rect, font: font, palette: pillColors, fillFallback: "#44475A")
            pillRects.append((rect, ws.name))
            x = rect.maxX + 4
        }

        if let m = mgr?.mode, m != "default" {
            let modeText = m as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: hex(cfg.bar.colors.bindingMode.count > 2 ? cfg.bar.colors.bindingMode[2] : "#F8F8F2", fallback: .white),
            ]
            let s = modeText.size(withAttributes: attrs)
            let pad: CGFloat = 8
            let rect = NSRect(x: x, y: y + 2, width: s.width + pad * 2, height: h - 4)
            hex(cfg.bar.colors.bindingMode.count > 1 ? cfg.bar.colors.bindingMode[1] : "#FF5555", fallback: .red).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            modeText.draw(at: NSPoint(x: rect.minX + pad, y: rect.minY + (rect.height - s.height) / 2 - 1), withAttributes: attrs)
            x = rect.maxX + 6
        }

        let statusColor = hex(cfg.bar.colors.statusline, fallback: NSColor(srgbRed: 0xF8/255.0, green: 0xF8/255.0, blue: 0xF2/255.0, alpha: 1.0))
        let separatorColor = hex(cfg.bar.colors.separator, fallback: NSColor(srgbRed: 0xA0/255.0, green: 0xA4/255.0, blue: 0xB8/255.0, alpha: 1.0))
        let rendered = renderStatusBlocks(
            ctrl.statusBlocks,
            font: font,
            defaultColor: statusColor,
            barHeight: h
        )
        let sep = "|" as NSString
        let sepAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: separatorColor]
        let separatorSize = sep.size(withAttributes: sepAttrs)
        let layout = statusLayout(
            blocks: rendered.map(\.block),
            textWidths: rendered.map(\.totalWidth),
            separatorGlyphWidth: separatorSize.width,
            rightEdge: bounds.width - 8
        )
        let statusLeftEdge = layout.map { min($0.textX, $0.separatorX ?? $0.textX) }.min() ?? (bounds.width - 8)

        let outputWS = mgr?.outputs.first(where: { $0.screen === screen })?.activeWorkspace ?? curWS
        if let ws = outputWS, let stack = stackIndicator(for: ws, focused: mgr?.focused) {
            let maxX = statusLeftEdge - 12
            var stackX = x + 4
            let activePalette = cfg.bar.colors.activeWorkspace.isEmpty
                ? ["#282A36", "#44475A", "#F8F8F2"]
                : cfg.bar.colors.activeWorkspace
            let focusedPalette = cfg.bar.colors.focusedWorkspace.isEmpty
                ? ["#44475A", "#44475A", "#F8F8F2"]
                : cfg.bar.colors.focusedWorkspace
            let inactivePalette = cfg.bar.colors.inactiveWorkspace.isEmpty
                ? ["#282A36", "#282A36", "#BFBFBF"]
                : cfg.bar.colors.inactiveWorkspace

            let badge = "stack \(stack.activeIndex + 1)/\(stack.items.count)"
            let badgeSize = (badge as NSString).size(withAttributes: [.font: font])
            let badgeRect = NSRect(x: stackX, y: y + 2, width: badgeSize.width + 12, height: h - 4)
            if badgeRect.maxX <= maxX {
                drawPill(badge, rect: badgeRect, font: font, palette: activePalette, fillFallback: "#44475A")
                stackX = badgeRect.maxX + 4

                for item in stack.items {
                    let palette = item.isFocused ? focusedPalette : inactivePalette
                    let itemSize = (item.label as NSString).size(withAttributes: [.font: font])
                    let itemRect = NSRect(x: stackX, y: y + 2, width: itemSize.width + 12, height: h - 4)
                    guard itemRect.maxX <= maxX else { break }
                    drawPill(item.label, rect: itemRect, font: font, palette: palette, fillFallback: "#44475A")
                    stackItemRects.append((itemRect, item.containerID))
                    stackX = itemRect.maxX + 4
                }
            }
        }

        let referenceTextHeight = ("0" as NSString).size(withAttributes: [.font: font]).height
        for item in layout {
            let entry = rendered[item.blockIndex]
            var drawX = item.textX
            if let image = entry.image {
                let textHeight = entry.attributedText != nil ? entry.textSize.height : referenceTextHeight
                let iconRect = NSRect(
                    x: drawX,
                    y: statusIconOriginY(
                        iconHeight: entry.iconSize.height,
                        textHeight: textHeight,
                        font: font,
                        barHeight: h
                    ),
                    width: entry.iconSize.width,
                    height: entry.iconSize.height
                )
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.imageInterpolation = .high
                image.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                NSGraphicsContext.restoreGraphicsState()
                drawX += entry.iconSize.width + StatusBlock.iconTextSpacing
            }
            if let text = entry.attributedText {
                text.draw(at: NSPoint(x: drawX, y: (h - entry.textSize.height) / 2 - 1))
            }
            if let separatorX = item.separatorX {
                sep.draw(
                    at: NSPoint(x: separatorX, y: (h - separatorSize.height) / 2 - 1),
                    withAttributes: sepAttrs
                )
            }
        }
    }
}
