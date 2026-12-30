import Cocoa
import Carbon
import UserNotifications
import ServiceManagement
import UniformTypeIdentifiers
import ImageIO
import SQLite3

typealias MessageRenderCacheEntry = (role: String, text: String, fontSize: CGFloat, placeholder: Bool, attachmentKey: String, width: CGFloat, attributed: NSAttributedString, contentBlocks: [NSRange])

final class HermesPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class ApprovalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct SlashCommand: Decodable {
    let name: String
    let description: String
    let category: String
    let argsHint: String
    let aliases: [String]
}

struct PersistedPending: Codable {
    let query: String
    let userVisible: String
    let imagePath: String?
    let attachmentPaths: [String]?
    let requestID: String?
}

struct ActivityStep: Codable {
    var kind: String
    var title: String
    var detail: String
    var result: String?
    var duration: Double?
    var isError: Bool
    var isRunning: Bool
    var callID: String?

    init(kind: String, title: String, detail: String = "", result: String? = nil,
         duration: Double? = nil, isError: Bool = false, isRunning: Bool = false,
         callID: String? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.result = result
        self.duration = duration
        self.isError = isError
        self.isRunning = isRunning
        self.callID = callID
    }
}

struct PersistedSession: Codable {
    let sessionID: String?
    let conversation: [[String]]
    let draft: String?
    let queued: [PersistedPending]?
    let attachmentMap: [String: [String]]?
    let pendingAttachments: [String]?
    let customTitle: String?
    let remoteHost: String?
    let activities: [String: [ActivityStep]]?
    let responseDurations: [String: Double]?
    let scrollOffset: Double?
    let scrollAtBottom: Bool?
    let messageTimes: [String: Double]?
    let replayEpoch: String?
    let replaySeq: Int?
    let inputHistory: [String]?
}

struct PersistedState: Codable {
    let sessionID: String?
    let conversation: [[String]]
    let draft: String?
    let queued: [PersistedPending]?
    let attachmentMap: [String: [String]]?
    let sessions: [PersistedSession]?
    let currentSessionIndex: Int?
    let pendingAttachments: [String]?
    let inputHistory: [String]?

    init(sessionID: String?, conversation: [[String]], draft: String? = nil,
         queued: [PersistedPending]? = nil, attachmentMap: [String: [String]]? = nil,
         sessions: [PersistedSession]? = nil, currentSessionIndex: Int? = nil,
         pendingAttachments: [String]? = nil, inputHistory: [String]? = nil) {
        self.sessionID = sessionID
        self.conversation = conversation
        self.draft = draft
        self.queued = queued
        self.attachmentMap = attachmentMap
        self.sessions = sessions
        self.currentSessionIndex = currentSessionIndex
        self.pendingAttachments = pendingAttachments
        self.inputHistory = inputHistory
    }
}

func newRequestID() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

struct PendingRequest {
    let query: String
    let userVisible: String
    let imagePath: String?
    let attachmentPaths: [String]
    /// Stable admission identity: a retry submits the same id, so the gateway replays the
    /// existing admission instead of running the turn twice.
    let requestID: String

    init(query: String, userVisible: String, imagePath: String? = nil, attachmentPaths: [String] = [],
         requestID: String = newRequestID()) {
        self.query = query
        self.userVisible = userVisible
        self.imagePath = imagePath
        self.attachmentPaths = attachmentPaths
        self.requestID = requestID
    }
}

enum RunState {
    case idle, running, done, stopped, failed
}

final class PanelTintView: NSView {
    var tintAlpha: CGFloat = 0.03

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(tintAlpha).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class DropBackgroundView: NSVisualEffectView {
    var onFilesDropped: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else { return false }
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return false }
        onFilesDropped?(files)
        return true
    }
}

final class GatewaySSEDelegate: NSObject, URLSessionDataDelegate {
    var onEvent: (([String: Any]) -> Void)?
    var onComplete: ((Error?) -> Void)?
    private var buffer = Data()
    private var dataLines: [String] = []
    private var statusCode = 200
    private var errorBody = Data()
    private var finished = false

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { statusCode = http.statusCode }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if statusCode != 200 {
            errorBody.append(data)
            return
        }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            let line = String(data: lineData, encoding: .utf8) ?? ""
            process(line: line.trimmingCharacters(in: .newlines))
        }
    }

    private func process(line: String) {
        if line.isEmpty {
            if !dataLines.isEmpty {
                let payload = dataLines.joined(separator: "\n")
                if let d = payload.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    onEvent?(obj)
                }
            }
            dataLines.removeAll()
            return
        }
        if line.hasPrefix(":") { return }
        if line.hasPrefix("data:") {
            var s = String(line.dropFirst(5))
            if s.hasPrefix(" ") { s.removeFirst() }
            dataLines.append(s)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if finished { return }
        finished = true
        if statusCode != 200 {
            let body = String(data: errorBody, encoding: .utf8) ?? ""
            let err = NSError(domain: "GatewaySSE", code: statusCode, userInfo: [
                NSLocalizedDescriptionKey: body.isEmpty ? "HTTP \(statusCode)" : String(body.prefix(300))
            ])
            onComplete?(err)
            return
        }
        if !dataLines.isEmpty { process(line: "") }
        onComplete?(error)
    }
}

struct ChatBubbleRange {
    let range: NSRange
    let isUser: Bool
    let isPlaceholder: Bool
    var minWidth: CGFloat = 0
    var messageIndex: Int = -1
}

struct ContentBlockRange {
    let range: NSRange
    let isUser: Bool
}

struct CodeBlockRange {
    let range: NSRange
    let source: String
}

let hermesCodeBlockAttribute = NSAttributedString.Key("HermesCodeBlockSource")
let hermesContentBlockAttribute = NSAttributedString.Key("HermesContentBlock")
let hermesInlineCodeAttribute = NSAttributedString.Key("HermesInlineCodeBg")
let hermesContentBlockLinkAttribute = NSAttributedString.Key("HermesContentBlockLink")

var internalPasteboardChangeCount = -1

func markInternalPasteboardWrite(_ pb: NSPasteboard = .general) {
    internalPasteboardChangeCount = pb.changeCount
}

func copyURLPathToPasteboard(_ url: URL) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(url.standardizedFileURL.path, forType: .string)
    markInternalPasteboardWrite(pb)
}

func copyURLFileToPasteboard(_ url: URL) {
    let pb = NSPasteboard.general
    pb.clearContents()
    if !pb.writeObjects([url as NSURL]) {
        pb.setString(url.standardizedFileURL.path, forType: .string)
    }
    markInternalPasteboardWrite(pb)
}

/// Scroll view for the tab strip: a plain vertical wheel/trackpad swipe scrolls the strip
/// sideways when tabs overflow, so hidden tabs are reachable without a horizontal gesture.
final class TabScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) < 0.01, abs(event.scrollingDeltaY) > 0.01 {
            let maxX = max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width)
            if maxX > 0 {
                let x = min(max(0, contentView.bounds.origin.x - event.scrollingDeltaY), maxX)
                contentView.scroll(NSPoint(x: x, y: contentView.bounds.origin.y))
                reflectScrolledClipView(contentView)
                return
            }
        }
        super.scrollWheel(with: event)
    }
}

final class TabButton: NSButton {
    let titleLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    var onRename: (() -> Void)?
    var onCloseSession: (() -> Void)?
    var onInjectQueued: (() -> Void)?
    var onCancelLastQueued: (() -> Void)?
    var onCancelAllQueued: (() -> Void)?
    var queuedCount = 0
    var queuedRunning = false
    var widthConstraint: NSLayoutConstraint?
    var titleWidthConstraint: NSLayoutConstraint?
    var onBeginDrag: (() -> Void)?
    var onDrag: ((NSPoint) -> Void)?
    var onEndDrag: ((NSPoint) -> Void)?
    private var pressPoint: NSPoint?
    private var pressClickCount = 1
    private var isDraggingTab = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLabels()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLabels()
    }

    private func setupLabels() {
        title = ""
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.alignment = .right
        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(titleLabel)
        addSubview(statusLabel)
        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -4),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "Rename Tab…", action: #selector(renameFromMenu), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        menu.addItem(.separator())
        let closeItem = NSMenuItem(title: "End Session (Keep History)…", action: #selector(closeSessionFromMenu), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        if queuedCount > 0 {
            menu.addItem(.separator())
            let inject = NSMenuItem(title: "Inject Queued Message Into Running Turn (\(queuedCount))",
                                    action: #selector(injectQueuedFromMenu), keyEquivalent: "")
            inject.target = self
            inject.isEnabled = queuedRunning
            menu.addItem(inject)
            let cancelLast = NSMenuItem(title: "Cancel Last Queued Message (\(queuedCount))",
                                        action: #selector(cancelLastQueuedFromMenu), keyEquivalent: "")
            cancelLast.target = self
            menu.addItem(cancelLast)
            let cancelAll = NSMenuItem(title: "Cancel All Queued Messages (\(queuedCount))",
                                       action: #selector(cancelAllQueuedFromMenu), keyEquivalent: "")
            cancelAll.target = self
            menu.addItem(cancelAll)
        }
        return menu
    }

    @objc private func renameFromMenu() {
        onRename?()
    }

    @objc private func closeSessionFromMenu() {
        onCloseSession?()
    }

    @objc private func injectQueuedFromMenu() {
        onInjectQueued?()
    }

    @objc private func cancelLastQueuedFromMenu() {
        onCancelLastQueued?()
    }

    @objc private func cancelAllQueuedFromMenu() {
        onCancelAllQueued?()
    }

    override func mouseDown(with event: NSEvent) {
        pressPoint = event.locationInWindow
        pressClickCount = event.clickCount
        isDraggingTab = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressPoint else { return }
        if !isDraggingTab {
            if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) < 4 {
                return
            }
            isDraggingTab = true
            onBeginDrag?()
        }
        onDrag?(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        guard pressPoint != nil else { return }
        pressPoint = nil
        if isDraggingTab {
            isDraggingTab = false
            onEndDrag?(event.locationInWindow)
        } else if pressClickCount >= 2 {
            onRename?()
        } else {
            performClick(nil)
        }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Remappable shortcuts

/// One key combination: a normalized key name (`"e"`, `"space"`, `"left"`, `"digit"` = any of 1–9)
/// plus its modifiers. Stored in UserDefaults as its `signature` string.
struct KeyCombo: Equatable {
    static let digitKey = "digit"

    var key: String
    var command: Bool
    var control: Bool
    var option: Bool
    var shift: Bool

    init(key: String, command: Bool = false, control: Bool = false, option: Bool = false, shift: Bool = false) {
        self.key = key
        self.command = command
        self.control = control
        self.option = option
        self.shift = shift
    }

    var signature: String {
        var parts: [String] = []
        if control { parts.append("ctl") }
        if option { parts.append("opt") }
        if command { parts.append("cmd") }
        if shift { parts.append("shift") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    var display: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        return s + KeyCombo.keyDisplay(key)
    }

    init?(signature: String) {
        let parts = signature.lowercased().split(separator: "+").map(String.init)
        guard let last = parts.last, !last.isEmpty else { return nil }
        var combo = KeyCombo(key: last)
        for mod in parts.dropLast() {
            switch mod {
            case "ctl": combo.control = true
            case "opt": combo.option = true
            case "cmd": combo.command = true
            case "shift": combo.shift = true
            default: return nil
            }
        }
        self = combo
    }

    init?(event: NSEvent) {
        guard let name = KeyCombo.keyName(for: event) else { return nil }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        self.init(key: name, command: flags.contains(.command), control: flags.contains(.control),
                  option: flags.contains(.option), shift: flags.contains(.shift))
    }

    static func keyDisplay(_ key: String) -> String {
        switch key {
        case "space": return "Space"
        case "tab": return "Tab"
        case "return": return "↩"
        case "delete": return "⌫"
        case "esc": return "Esc"
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        case digitKey: return "1…9/0"
        default: return key.count == 1 ? key.uppercased() : key.capitalized
        }
    }

    /// ANSI keyCode → normalized name (the whole app keys off ANSI keyCodes, so Option+letter
    /// still names the physical letter instead of the composed character).
    static let keyCodes: [String: UInt32] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    private static let nameByKeyCode: [UInt32: String] = Dictionary(
        uniqueKeysWithValues: keyCodes.map { ($0.value, $0.key) })

    static func keyName(for event: NSEvent) -> String? {
        if let name = nameByKeyCode[UInt32(event.keyCode)] { return name }
        guard let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1,
              let scalar = chars.unicodeScalars.first, scalar.value >= 32, scalar.value < 127,
              chars != " " else { return nil }
        return chars
    }
}

/// Every remappable action. Defaults mirror the historical hardcoded bindings; a user override
/// lives in UserDefaults `HermesBarShortcuts` as [rawValue: signature].
enum ShortcutAction: String, CaseIterable {
    case newTabChord, newTabOption, renameTab, renameTabOption
    case endSession, compressCommand, compressControl, clearTranscript, closeTab, interruptReply
    case selectAllCommand, selectAllOption, copyLastReply, increaseFont, decreaseFont
    case nextTabControlTab, prevTabControlTab, nextTabControlArrow, prevTabControlArrow
    case tabCommandDigits, tabControlDigits
    case scrollUpHalf, scrollDownHalf, scrollUpLine, scrollDownLine
    case globalHotkey

    var title: String {
        switch self {
        case .newTabChord: return "New Tab — chord leader (then L / R / E / 1–9)"
        case .newTabOption: return "New Tab"
        case .renameTab: return "Rename Tab"
        case .renameTabOption: return "Rename Tab (Option variant)"
        case .endSession: return "End Session (new session on next message)"
        case .compressCommand: return "Compress Session"
        case .compressControl: return "Compress Session (Control variant)"
        case .clearTranscript: return "Clear Transcript"
        case .closeTab: return "Close Tab"
        case .interruptReply: return "Interrupt Reply"
        case .selectAllCommand: return "Select All Input"
        case .selectAllOption: return "Select All Input (Option variant)"
        case .copyLastReply: return "Copy Last Reply"
        case .increaseFont: return "Increase Font Size"
        case .decreaseFont: return "Decrease Font Size"
        case .nextTabControlTab: return "Next Tab (Control-Tab)"
        case .prevTabControlTab: return "Previous Tab (Control-Shift-Tab)"
        case .nextTabControlArrow: return "Next Tab (Control-Shift-Right)"
        case .prevTabControlArrow: return "Previous Tab (Control-Shift-Left)"
        case .tabCommandDigits: return "Switch to Tab 1–9, 0=10 (Command digits)"
        case .tabControlDigits: return "Switch to Tab 1–9, 0=10 (Control digits)"
        case .scrollUpHalf: return "Scroll Up Half Page"
        case .scrollDownHalf: return "Scroll Down Half Page"
        case .scrollUpLine: return "Scroll Up One Line"
        case .scrollDownLine: return "Scroll Down One Line"
        case .globalHotkey: return "Show / Hide Panel (global hotkey)"
        }
    }

    var defaultCombo: KeyCombo {
        switch self {
        case .newTabChord: return KeyCombo(key: "t", command: true)
        case .newTabOption: return KeyCombo(key: "t", option: true)
        case .renameTab: return KeyCombo(key: "r", command: true)
        case .renameTabOption: return KeyCombo(key: "r", option: true)
        case .endSession: return KeyCombo(key: "e", control: true)
        case .compressCommand: return KeyCombo(key: "n", command: true)
        case .compressControl: return KeyCombo(key: "n", control: true)
        case .clearTranscript: return KeyCombo(key: "k", command: true)
        case .closeTab: return KeyCombo(key: "w", command: true)
        case .interruptReply: return KeyCombo(key: "c", control: true)
        case .selectAllCommand: return KeyCombo(key: "a", command: true)
        case .selectAllOption: return KeyCombo(key: "a", option: true)
        case .copyLastReply: return KeyCombo(key: "c", command: true, shift: true)
        case .increaseFont: return KeyCombo(key: "=", command: true)
        case .decreaseFont: return KeyCombo(key: "-", command: true)
        case .nextTabControlTab: return KeyCombo(key: "tab", control: true)
        case .prevTabControlTab: return KeyCombo(key: "tab", control: true, shift: true)
        case .nextTabControlArrow: return KeyCombo(key: "right", control: true, shift: true)
        case .prevTabControlArrow: return KeyCombo(key: "left", control: true, shift: true)
        case .tabCommandDigits: return KeyCombo(key: KeyCombo.digitKey, command: true)
        case .tabControlDigits: return KeyCombo(key: KeyCombo.digitKey, control: true)
        case .scrollUpHalf: return KeyCombo(key: "u", control: true)
        case .scrollDownHalf: return KeyCombo(key: "d", control: true)
        case .scrollUpLine: return KeyCombo(key: "k", control: true)
        case .scrollDownLine: return KeyCombo(key: "j", control: true)
        case .globalHotkey: return KeyCombo(key: "space", control: true, option: true)
        }
    }
}

/// Accessory view for the "Preferences" alert: one row per ShortcutAction with a button that
/// records the next key combination (Esc cancels; only combos with ⌘/⌃/⌥ are accepted).
final class ShortcutEditor: NSObject {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 430))
    private let scroll = NSScrollView(frame: NSRect(x: 0, y: 42, width: 460, height: 384))
    private let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: 460, height: 384))
    private var rows: [(action: ShortcutAction, label: NSTextField, button: NSButton)] = []
    private var initial: [ShortcutAction: KeyCombo] = [:]
    private var pending: [ShortcutAction: KeyCombo] = [:]
    private var recording: ShortcutAction?

    init(current: [ShortcutAction: KeyCombo]) {
        super.init()
        initial = current
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = docView
        view.addSubview(scroll)
        let reset = NSButton(title: "Reset All to Defaults", target: self, action: #selector(resetClicked))
        reset.bezelStyle = .rounded
        reset.frame = NSRect(x: 0, y: 6, width: 190, height: 28)
        view.addSubview(reset)
        let hint = NSTextField(labelWithString: "Click a shortcut, then press the new keys (Esc cancels).")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 192, y: 12, width: 268, height: 16)
        view.addSubview(hint)
        for action in ShortcutAction.allCases {
            let label = NSTextField(labelWithString: action.title)
            label.font = NSFont.systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingTail
            let button = NSButton(title: "", target: self, action: #selector(buttonClicked(_:)))
            button.bezelStyle = .rounded
            button.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            docView.addSubview(label)
            docView.addSubview(button)
            rows.append((action, label, button))
        }
        refreshTitles()
        relayout()
    }

    private func relayout() {
        let rowHeight: CGFloat = 24
        let step: CGFloat = 30
        var y: CGFloat = 4
        for row in rows {
            row.label.frame = NSRect(x: 4, y: y + 4, width: 252, height: 18)
            row.button.frame = NSRect(x: 260, y: y, width: 192, height: rowHeight)
            y += step
        }
        docView.frame = NSRect(x: 0, y: 0, width: 456, height: max(y + 4, scroll.contentSize.height))
        docView.needsDisplay = true
    }

    private func refreshTitles() {
        for row in rows {
            if recording == row.action {
                row.button.title = "Press keys…"
            } else {
                row.button.title = (pending[row.action] ?? initial[row.action] ?? row.action.defaultCombo).display
            }
        }
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard let idx = rows.firstIndex(where: { $0.button === sender }) else { return }
        recording = rows[idx].action
        refreshTitles()
    }

    @objc private func resetClicked() {
        recording = nil
        for action in ShortcutAction.allCases { pending[action] = action.defaultCombo }
        refreshTitles()
    }

    /// Called from the app-wide keyDown monitor before any shortcut: true swallows the event.
    func capture(_ event: NSEvent) -> Bool {
        guard let action = recording else { return false }
        if event.keyCode == 53 {  // Esc cancels recording
            recording = nil
            refreshTitles()
            return true
        }
        guard var combo = KeyCombo(event: event),
              combo.command || combo.control || combo.option,
              KeyCombo.keyCodes[combo.key] != nil else { return true }
        if action == .tabCommandDigits || action == .tabControlDigits {
            guard let ch = combo.key.first, ch.isNumber else { return true }
            combo.key = KeyCombo.digitKey
        }
        recording = nil
        pending[action] = combo
        refreshTitles()
        return true
    }

    func combos() -> [ShortcutAction: KeyCombo] {
        var out: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            out[action] = pending[action] ?? initial[action] ?? action.defaultCombo
        }
        return out
    }
}

/// Accessory view for the "Edit SSH Remote Hosts" alert: one editable host field per row
/// with a − button to remove it, plus a trailing blank row (and an add button) for new
/// hosts. Manual frames inside a flipped scroll view keep the row order top-down.
final class RemoteHostEditor: NSObject {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 204))
    private let scroll = NSScrollView(frame: NSRect(x: 0, y: 34, width: 320, height: 170))
    private let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: 320, height: 170))

    private final class Row {
        let container = FlippedView()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 258, height: 24))
        let minus = NSButton(title: "−", target: nil, action: nil)
        let original: String
        init(original: String) {
            self.original = original
            field.placeholderString = "user@host or ssh alias"
            container.addSubview(field)
            minus.bezelStyle = .rounded
            container.addSubview(minus)
        }
    }

    private var rows: [Row] = []
    private var removedOriginals: [String] = []

    init(hosts: [String]) {
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = docView
        view.addSubview(scroll)
        let add = NSButton(title: "＋ Add another host", target: self, action: #selector(addRowClicked))
        add.bezelStyle = .rounded
        add.frame = NSRect(x: 0, y: 0, width: 320, height: 28)
        view.addSubview(add)
        for host in hosts { addRow(host) }
        addRow("")
    }

    private func addRow(_ host: String) {
        let row = Row(original: host)
        row.field.stringValue = host
        row.minus.target = self
        row.minus.action = #selector(removeRowClicked(_:))
        rows.append(row)
        docView.addSubview(row.container)
        relayout()
    }

    @objc private func addRowClicked() {
        addRow("")
    }

    @objc private func removeRowClicked(_ sender: NSButton) {
        guard let idx = rows.firstIndex(where: { $0.minus === sender }) else { return }
        let row = rows.remove(at: idx)
        if !row.original.isEmpty { removedOriginals.append(row.original) }
        row.container.removeFromSuperview()
        relayout()
    }

    private func relayout() {
        let rowHeight: CGFloat = 24
        let step: CGFloat = 30
        var y: CGFloat = 4
        for row in rows {
            row.container.frame = NSRect(x: 0, y: y, width: 316, height: rowHeight)
            row.field.frame = NSRect(x: 0, y: 0, width: 280, height: rowHeight)
            row.minus.frame = NSRect(x: 286, y: 0, width: 30, height: rowHeight)
            y += step
        }
        docView.frame = NSRect(x: 0, y: 0, width: 316, height: max(y + 4, scroll.contentSize.height))
        docView.needsDisplay = true
    }

    /// Hosts in row order, trimmed, blanks dropped.
    func hosts() -> [String] {
        rows.map { $0.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// In-place edits of an existing row: (old host, new host).
    func renames() -> [(String, String)] {
        var out: [(String, String)] = []
        for row in rows where !row.original.isEmpty {
            let new = row.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !new.isEmpty && new != row.original { out.append((row.original, new)) }
        }
        return out
    }

    func removedHosts() -> [String] {
        removedOriginals
    }
}

/// Multi-line input field. While editing a draft longer than the five-line cap, the shared field
/// editor grows inside a private NSClipView (`_NSKeyboardFocusClipView`) with no NSScrollView
/// ancestor, so wheel events fell through to the transcript and the overflow text could not be
/// scrolled. Scroll that clip view ourselves when the editor is taller than it.
final class ScrollableInputField: NSTextField {
    override func scrollWheel(with event: NSEvent) {
        if let editor = currentEditor() as? NSTextView,
           let clip = editor.superview as? NSClipView,
           editor.frame.height > clip.bounds.height + 1 {
            let maxY = max(0, editor.frame.height - clip.bounds.height)
            let dy = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
            let y = min(max(0, clip.bounds.origin.y - dy), maxY)
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            needsDisplay = true
            return
        }
        super.scrollWheel(with: event)
    }
}

final class ClickableTextView: NSTextView {
    override func copy(_ sender: Any?) {
        super.copy(sender)
        markInternalPasteboardWrite()
    }

    /// Dragging to the end of a wrapped paragraph pulls its paragraph terminator into the
    /// selection; AppKit then paints the newline as a full-width band past the bubble edge.
    /// Drop trailing newlines from mouse selections so the highlight stops at the text
    /// (and copied text has no stray trailing blank line).
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let r = selectedRange()
        guard r.length > 0 else { return }
        let ns = string as NSString
        var len = r.length
        while len > 0 {
            let ch = ns.character(at: r.location + len - 1)
            if ch == 10 || ch == 0x2028 || ch == 0x2029 { len -= 1 } else { break }
        }
        if len > 0 && len != r.length {
            setSelectedRange(NSRange(location: r.location, length: len))
        }
    }

    private var bubbles: [ChatBubbleRange] = []
    private var contentBlocks: [ContentBlockRange] = []
    private var codeBlocks: [CodeBlockRange] = []
    private var copiedCodeLocation: Int?
    private var bubbleRectCache: [Int: (range: NSRange, rect: NSRect)] = [:]
    private var blockRectCache: [Int: (range: NSRange, rect: NSRect)] = [:]
    private var cachedGeometryWidth: CGFloat = -1
    private var cachedGeometryOrigin: NSPoint = .zero

    func setBubbles(_ bubbles: [ChatBubbleRange]) {
        self.bubbles = bubbles
        needsDisplay = true
    }

    func setContentBlocks(_ blocks: [ContentBlockRange]) {
        self.contentBlocks = blocks
        needsDisplay = true
    }

    func setCodeBlocks(_ blocks: [CodeBlockRange]) {
        self.codeBlocks = blocks
        needsDisplay = true
    }

    private func codeCopyButtonRect(for block: CodeBlockRange) -> NSRect? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              block.range.length > 0,
              block.range.location + block.range.length <= storage.length else { return nil }
        let glyphRange = lm.glyphRange(forCharacterRange: block.range, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let origin = textContainerOrigin
        let w: CGFloat = 50
        let singleLine = !block.source.contains("\n")
        let h: CGFloat = singleLine ? 20 : 22
        let y: CGFloat = singleLine
            ? origin.y + rect.minY + max(3, (rect.height - h) / 2)
            : origin.y + rect.minY + 6
        // boundingRect excludes the block's 68 pt right padding gutter; put the
        // button inside that gutter, 10 pt past the text and 8 pt from the edge.
        return NSRect(x: origin.x + rect.maxX + 10, y: y, width: w, height: h)
    }

    private func drawCodeCopyButtons() {
        guard !codeBlocks.isEmpty, let storage = textStorage else { return }
        for block in codeBlocks where block.range.location + block.range.length <= storage.length {
            guard let rect = codeCopyButtonRect(for: block) else { continue }
            let copied = copiedCodeLocation == block.range.location
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            if copied {
                NSColor.systemGreen.withAlphaComponent(0.22).setFill()
            } else {
                NSColor.labelColor.withAlphaComponent(0.10).setFill()
            }
            path.fill()
            (copied ? NSColor.systemGreen : NSColor.labelColor.withAlphaComponent(0.35)).setStroke()
            path.lineWidth = 1
            path.stroke()
            let title = copied ? "Copied" : "Copy"
            let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            let color: NSColor = copied ? .systemGreen : NSColor.labelColor.withAlphaComponent(0.8)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = (title as NSString).size(withAttributes: attrs)
            let textOrigin = NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
            (title as NSString).draw(at: textOrigin, withAttributes: attrs)
        }
    }

    private func copyCodeBlock(_ block: CodeBlockRange) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(block.source, forType: .string)
        markInternalPasteboardWrite(pb)
        copiedCodeLocation = block.range.location
        needsDisplay = true
        let location = block.range.location
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.copiedCodeLocation == location else { return }
            self.copiedCodeLocation = nil
            self.needsDisplay = true
        }
    }

    func invalidateGeometryCaches() {
        bubbleRectCache.removeAll()
        blockRectCache.removeAll()
        cachedGeometryWidth = -1
    }

    private func prepareGeometryCache() {
        let origin = textContainerOrigin
        if abs(bounds.width - cachedGeometryWidth) > 0.5 || origin != cachedGeometryOrigin {
            bubbleRectCache.removeAll()
            blockRectCache.removeAll()
            cachedGeometryWidth = bounds.width
            cachedGeometryOrigin = origin
        }
    }

    private func visibleCharacterRange(for dirtyRect: NSRect) -> NSRange? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let containerRect = dirtyRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
            .insetBy(dx: -60, dy: -60)
        let glyphRange = lm.glyphRange(forBoundingRect: containerRect, in: tc)
        guard glyphRange.length > 0 else { return nil }
        return lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        prepareGeometryCache()
        // Finish layout before measuring bubbles: with non-contiguous layout the
        // trailing line may not be laid out yet when draw() runs, so a bubble can
        // be measured one line short and cached that way for the rest of the render.
        if let lm = layoutManager, let tc = textContainer {
            lm.ensureLayout(for: tc)
        }
        let visible = visibleCharacterRange(for: dirtyRect)
        drawBubbles(in: visible)
        drawContentBlocks(in: visible)
        drawInlineCodeBackgrounds(in: visible)
        // AppKit paints a selected paragraph terminator as a band across the whole line
        // fragment, which reaches past the bubble when a selection spans several paragraphs
        // (mouseUp only trims the trailing newline). Clip the text/selection pass to the
        // bubble geometry so the highlight stops at the bubble edge.
        NSGraphicsContext.saveGraphicsState()
        if let clipPath = textDrawClipPath(visible: visible) {
            clipPath.addClip()
        }
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        drawCodeCopyButtons()
    }

    /// Union of bubble rects plus used rects for any text that sits outside a bubble
    /// (event lines, the empty-state hint), used to clip text drawing and selection fill.
    private func textDrawClipPath(visible: NSRange?) -> NSBezierPath? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        let path = NSBezierPath()
        var bubbleRanges: [NSRange] = []
        for (index, bubble) in bubbles.enumerated() {
            if let visible, NSIntersectionRange(bubble.range, visible).length == 0 { continue }
            guard let rect = cachedBubbleRect(for: bubble, index: index, layoutManager: lm) else { continue }
            path.appendRoundedRect(rect.insetBy(dx: -1, dy: -1), xRadius: 12, yRadius: 12)
            bubbleRanges.append(bubble.range)
        }
        let full = NSRange(location: 0, length: storage.length)
        let limit = visible.map { NSIntersectionRange($0, full) } ?? full
        var cursor = limit.location
        let limitEnd = NSMaxRange(limit)
        for r in bubbleRanges.sorted(by: { $0.location < $1.location }) {
            if r.location > cursor {
                appendFallbackTextRect(NSRange(location: cursor, length: min(r.location, limitEnd) - cursor),
                                       to: path, layoutManager: lm, container: tc, origin: origin)
            }
            cursor = max(cursor, NSMaxRange(r))
        }
        if cursor < limitEnd {
            appendFallbackTextRect(NSRange(location: cursor, length: limitEnd - cursor),
                                   to: path, layoutManager: lm, container: tc, origin: origin)
        }
        return path.isEmpty ? nil : path
    }

    private func appendFallbackTextRect(_ range: NSRange, to path: NSBezierPath,
                                        layoutManager lm: NSLayoutManager,
                                        container tc: NSTextContainer, origin: NSPoint) {
        // Trim whitespace/newlines from the gap: a bare paragraph terminator's boundingRect
        // spans the whole container, which would re-open the very spill this clip prevents.
        guard let storage = textStorage else { return }
        let ns = storage.string as NSString
        var lo = range.location
        var hi = NSMaxRange(range)
        let ws = CharacterSet.whitespacesAndNewlines
        while lo < hi, let scalar = UnicodeScalar(ns.character(at: lo)), ws.contains(scalar) { lo += 1 }
        while hi > lo, let scalar = UnicodeScalar(ns.character(at: hi - 1)), ws.contains(scalar) { hi -= 1 }
        guard hi > lo else { return }
        let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lo, length: hi - lo), actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return }
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        guard rect.width > 0.1, rect.height > 0.1 else { return }
        path.appendRect(rect.insetBy(dx: -8, dy: -3).offsetBy(dx: origin.x, dy: origin.y))
    }

    // NSAttributedString.backgroundColor paints the whole line fragment for a range that
    // wraps across lines, which made inline-code / path highlights spill outside the bubble.
    // We record inline code highlights under a custom attribute and draw them per glyph run.
    private func drawInlineCodeBackgrounds(in visible: NSRange?) {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        let limit = visible.map { NSIntersectionRange($0, full) } ?? full
        guard limit.length > 0 else { return }
        let origin = textContainerOrigin
        storage.enumerateAttribute(hermesInlineCodeAttribute, in: limit) { value, range, _ in
            guard let color = value as? NSColor, range.length > 0 else { return }
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            color.setFill()
            lm.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedLineRect, _, lineGlyphRange, _ in
                let inter = NSIntersectionRange(glyphRange, lineGlyphRange)
                guard inter.length > 0 else { return }
                var rect = lm.boundingRect(forGlyphRange: inter, in: tc)
                rect.origin.x -= 1
                rect.size.width += 2
                rect.origin.x += origin.x
                rect.origin.y = usedLineRect.origin.y + 2 + origin.y
                rect.size.height = max(0, usedLineRect.height - 4)
                rect.fill()
            }
        }
    }

    private func usedRect(forCharacterRange range: NSRange, layoutManager lm: NSLayoutManager) -> NSRect {
        let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return .null }
        var used = NSRect.null
        var glyphIndex = glyphRange.location
        let end = NSMaxRange(glyphRange)
        while glyphIndex < end {
            var effective = NSRange()
            let lineUsed = lm.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: &effective)
            if lineUsed.width > 0.1 && lineUsed.height > 0.1 {
                used = used.isNull ? lineUsed : used.union(lineUsed)
            }
            let next = NSMaxRange(effective)
            glyphIndex = next > glyphIndex ? next : glyphIndex + 1
        }
        return used
    }

    private func bubbleRect(for bubble: ChatBubbleRange, layoutManager lm: NSLayoutManager) -> NSRect? {
        guard bubble.range.length > 0, bubble.range.location >= 0,
              bubble.range.location + bubble.range.length <= (textStorage?.length ?? 0) else { return nil }
        // With non-contiguous layout, a freshly appended last line may not be laid
        // out yet when bubbles are drawn before super.draw(); force layout for the
        // whole bubble range so its rect covers every line.
        lm.ensureLayout(forCharacterRange: bubble.range)
        var used = usedRect(forCharacterRange: bubble.range, layoutManager: lm)
        if used.isNull, let tc = textContainer {
            let glyphRange = lm.glyphRange(forCharacterRange: bubble.range, actualCharacterRange: nil)
            used = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        }
        guard used.width > 0.1, used.height > 0.1 else { return nil }
        var rect = used.insetBy(dx: -10, dy: -6)
        // The last line's used rect stops near the baseline and can leave text
        // touching the bottom edge of the bubble; add a little extra bottom room.
        rect.size.height += 6
        if bubble.minWidth > 0 && rect.width < bubble.minWidth + 20 {
            rect.size.width = bubble.minWidth + 20
        }
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        if rect.maxX > bounds.width - 3 { rect.origin.x = bounds.width - 3 - rect.width }
        if rect.origin.x < 3 { rect.origin.x = 3 }
        return rect
    }

    private func cachedBubbleRect(for bubble: ChatBubbleRange, index: Int, layoutManager lm: NSLayoutManager) -> NSRect? {
        if let cached = bubbleRectCache[index], cached.range == bubble.range { return cached.rect }
        guard let rect = bubbleRect(for: bubble, layoutManager: lm) else {
            bubbleRectCache.removeValue(forKey: index)
            return nil
        }
        bubbleRectCache[index] = (bubble.range, rect)
        return rect
    }

    /// Card rect for a content block (activity card, approval/clarify card), matching
    /// what drawContentBlocks fills. Used both for drawing and for click hit-testing.
    private func contentBlockCardRect(index: Int, layoutManager lm: NSLayoutManager,
                                      storage: NSTextStorage) -> NSRect? {
        guard index >= 0, index < contentBlocks.count else { return nil }
        let block = contentBlocks[index]
        let range = block.range
        guard range.length > 0, range.location >= 0, range.location + range.length <= storage.length else { return nil }
        if let cached = blockRectCache[index], cached.range == range { return cached.rect }
        lm.ensureLayout(forCharacterRange: range)
        let used = usedRect(forCharacterRange: range, layoutManager: lm)
        guard !used.isNull else { return nil }
        let origin = textContainerOrigin
        var rect = used.insetBy(dx: -7, dy: -4)
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        // Stretch horizontally to the enclosing bubble's inner width so the card
        // lines up with the bubble instead of hugging the longest preview line.
        if let hostIndex = bubbles.firstIndex(where: { NSLocationInRange(range.location, $0.range) }),
           let hostRect = cachedBubbleRect(for: bubbles[hostIndex], index: hostIndex, layoutManager: lm) {
            let inset: CGFloat = 4
            rect.origin.x = hostRect.minX + inset
            rect.size.width = max(0, hostRect.width - inset * 2)
        }
        blockRectCache[index] = (range, rect)
        return rect
    }

    private func drawContentBlocks(in visible: NSRange?) {
        guard !contentBlocks.isEmpty, let lm = layoutManager, let storage = textStorage else { return }
        for (index, block) in contentBlocks.enumerated() {
            let range = block.range
            guard range.length > 0, range.location >= 0, range.location + range.length <= storage.length else { continue }
            if let visible, NSIntersectionRange(range, visible).length == 0 { continue }
            guard let rect = contentBlockCardRect(index: index, layoutManager: lm, storage: storage) else { continue }
            let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            if block.isUser {
                // Opaque neutral card so none of the accent bubble color shows through.
                NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
            } else {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
            }
            path.fill()
        }
    }

    private func drawBubbles(in visible: NSRange?) {
        guard !bubbles.isEmpty, let lm = layoutManager else { return }
        for (index, bubble) in bubbles.enumerated() {
            if let visible, NSIntersectionRange(bubble.range, visible).length == 0 { continue }
            guard let rect = cachedBubbleRect(for: bubble, index: index, layoutManager: lm) else { continue }
            let color: NSColor
            if bubble.isUser {
                color = NSColor.controlAccentColor.withAlphaComponent(0.78)
            } else if bubble.isPlaceholder {
                color = NSColor.labelColor.withAlphaComponent(0.045)
            } else {
                color = NSColor.labelColor.withAlphaComponent(0.07)
            }
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseDown, !codeBlocks.isEmpty {
            for block in codeBlocks {
                if let rect = codeCopyButtonRect(for: block), rect.contains(point) {
                    copyCodeBlock(block)
                    return
                }
            }
        }
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        if let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 {
            let idx = lm.characterIndex(for: containerPoint, in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
            if idx < storage.length {
                let attrs = storage.attributes(at: idx, effectiveRange: nil)
                if attrs[.attachment] != nil, let link = attrs[.link] {
                    // characterIndex(for:) returns the nearest glyph even for clicks in
                    // empty margins, so require the click to land inside the attachment.
                    let glyphIndex = lm.glyphIndexForCharacter(at: idx)
                    let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
                    if glyphRect.contains(containerPoint),
                       let d = delegate as? AppDelegate,
                       d.textView(self, clickedOnLink: link, at: idx) {
                        return
                    }
                }
                if let link = attrs[hermesContentBlockLinkAttribute] as? URL {
                    // A fast second click (clickCount 2) must not toggle the same block back:
                    // expansion/collapse toggles twice and re-renders mid-layout, scrambling bubbles.
                    guard event.clickCount <= 1 else { return }
                    // characterIndex(for:) resolves a click in the empty right margin beyond
                    // the bubble to the nearest glyph, so require the click to land on the
                    // content-block card itself before firing its link.
                    if let blockIndex = contentBlocks.firstIndex(where: { NSLocationInRange(idx, $0.range) }),
                       let cardRect = contentBlockCardRect(index: blockIndex, layoutManager: lm, storage: storage),
                       cardRect.contains(point),
                       let d = delegate as? AppDelegate,
                       d.textView(self, clickedOnLink: link, at: idx) {
                        return
                    }
                }
            }
        }
        super.mouseDown(with: event)
    }

    private func fileURL(at event: NSEvent) -> URL? {
        let point = convert(event.locationInWindow, from: nil)
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let idx = lm.characterIndex(for: containerPoint, in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
        guard idx < storage.length else { return nil }
        let attrs = storage.attributes(at: idx, effectiveRange: nil)
        var resolved: URL?
        if let url = attrs[.link] as? URL {
            resolved = url
        } else if let text = attrs[.link] as? String {
            if text.hasPrefix("file://") {
                resolved = URL(string: text)
            } else if text.hasPrefix("/") || text.hasPrefix("~") {
                resolved = URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
            }
        }
        if resolved == nil {
            resolved = attrs[hermesContentBlockLinkAttribute] as? URL
        }
        guard let url = resolved, url.isFileURL else { return nil }
        if attrs[.attachment] != nil {
            let glyphIndex = lm.glyphIndexForCharacter(at: idx)
            let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
            guard glyphRect.contains(containerPoint) else { return nil }
        }
        return url
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event)
        var extra: [NSMenuItem] = []
        if let bubble = bubble(at: event), bubble.messageIndex >= 0,
           let d = delegate as? AppDelegate, d.canQuoteMessage(bubble.messageIndex) {
            let title = bubble.isUser ? "Quote Message" : "Quote Reply"
            let quoteItem = NSMenuItem(title: title, action: #selector(quoteBubble(_:)), keyEquivalent: "")
            quoteItem.target = self
            quoteItem.representedObject = bubble.messageIndex
            extra.append(quoteItem)
        }
        if let bubble = bubble(at: event), bubble.isUser, bubble.messageIndex >= 0,
           let d = delegate as? AppDelegate, d.isQueuedMessage(at: bubble.messageIndex) {
            let withdrawItem = NSMenuItem(title: "Withdraw Queued Message",
                                          action: #selector(withdrawQueuedBubble(_:)), keyEquivalent: "")
            withdrawItem.target = self
            withdrawItem.representedObject = bubble.messageIndex
            extra.append(withdrawItem)
        }
        if let url = fileURL(at: event) {
            let info = (delegate as? AppDelegate)?.linkTargetInfo(url)
            let isRemote = info?.isRemote ?? false
            let isDir = info?.isDirectory ?? url.hasDirectoryPath
            let pathItem = NSMenuItem(title: "Copy Absolute Path", action: #selector(copyAbsolutePath(_:)), keyEquivalent: "")
            pathItem.target = self
            pathItem.representedObject = url
            extra.append(pathItem)
            let fileTitle: String
            if isRemote {
                fileTitle = isDir ? "Copy Folder To Local" : "Copy File To Local"
            } else {
                fileTitle = isDir ? "Copy Folder" : "Copy File"
            }
            let fileItem = NSMenuItem(title: fileTitle, action: #selector(copyFile(_:)), keyEquivalent: "")
            fileItem.target = self
            fileItem.representedObject = url
            extra.append(fileItem)
        }
        guard !extra.isEmpty else { return base }
        let menu = NSMenu()
        for item in extra { menu.addItem(item) }
        if let base = base, !base.items.isEmpty {
            menu.addItem(.separator())
            for item in base.items {
                base.removeItem(item)
                menu.addItem(item)
            }
        }
        return menu
    }

    private func bubble(at event: NSEvent) -> ChatBubbleRange? {
        guard let lm = layoutManager, let tc = textContainer,
              let storage = textStorage, storage.length > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let idx = lm.characterIndex(for: containerPoint, in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
        guard idx >= 0, idx < storage.length else { return nil }
        return bubbles.first { NSLocationInRange(idx, $0.range) }
    }

    @objc private func quoteBubble(_ sender: NSMenuItem) {
        guard let idx = sender.representedObject as? Int,
              let d = delegate as? AppDelegate else { return }
        d.quoteMessage(at: idx)
    }

    @objc private func withdrawQueuedBubble(_ sender: NSMenuItem) {
        guard let idx = sender.representedObject as? Int,
              let d = delegate as? AppDelegate else { return }
        d.withdrawQueuedMessage(at: idx)
    }

    @objc private func copyAbsolutePath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        copyURLPathToPasteboard(url)
    }

    @objc private func copyFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if let d = delegate as? AppDelegate {
            d.copyFileLink(url)
        } else {
            copyURLFileToPasteboard(url)
        }
    }
}

final class AttachmentChipButton: NSButton {
    var fileURL: URL?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url = fileURL, url.isFileURL else { return super.menu(for: event) }
        let menu = NSMenu()
        let pathItem = NSMenuItem(title: "Copy Absolute Path", action: #selector(copyAbsolutePath(_:)), keyEquivalent: "")
        pathItem.target = self
        pathItem.representedObject = url
        menu.addItem(pathItem)
        let fileItem = NSMenuItem(title: "Copy File", action: #selector(copyFile(_:)), keyEquivalent: "")
        fileItem.target = self
        fileItem.representedObject = url
        menu.addItem(fileItem)
        return menu
    }

    @objc private func copyAbsolutePath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        copyURLPathToPasteboard(url)
    }

    @objc private func copyFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        copyURLFileToPasteboard(url)
    }
}

final class SessionStore {
    var conversation: [(String, String)] = []
    var sessionID: String?
    var queuedRequests: [PendingRequest] = []
    var activeRequest: PendingRequest?
    var activeAssistantIndex: Int?
    var assistantText = ""
    var visibleAssistantText = ""
    var runState: RunState = .idle
    var isRunning = false
    var interruptedRequest = false
    var messageAttachments: [Int: [String]] = [:]
    var revealTimer: Timer?
    var revealIndex: Int?
    var activeRunID: String?
    var gatewaySession: URLSession?
    var gatewaySSEDelegate: GatewaySSEDelegate?
    var gatewayRunFinished = false
    var nativeBridgeProcess: Process?
    var nativeBridgeInput: FileHandle?
    var nativeBridgeOutput: Pipe?
    var nativeBridgeError: Pipe?
    var nativeBridgeBuffer = ""
    var nativeBridgeErrorText = ""
    var nativeBridgeMode = ""
    var nativeBridgeTempFile: URL?
    var silentSlash = false
    /// Remote-run stall watchdog (half-open ssh tunnel: keepalives answered, no data, ssh never exits).
    var remoteStallTimer: Timer?
    var remoteStallProbeAt: Date?
    /// Local bridge was terminated by the stall watchdog: reconnect (reattach) instead of failing.
    var localStallReattachPending = false
    /// This tab's run is an attach-only bridge to a turn HermesBar did not start (watch wake).
    var externalAttach = false
    var pendingApprovals: [[String: Any]] = []
    var pendingClarifies: [[String: Any]] = []
    /// requestID of this tab's queued message whose inject is in flight (bridge answers steer.result).
    var injectingRequestID: String?
    var lastProcessActivity = Date()
    var process: Process?
    var stdoutBuffer = ""
    var stderrText = ""
    var draft = ""
    var lastRequest: PendingRequest?
    var remoteOffline = false
    var remoteBusy = false
    var autoReconnectTimer: Timer?
    var autoReconnectAttempt = 0
    let autoReconnectMax = 5
    var autoReconnecting = false
    var probeInFlight = false
    /// Same-title remote continuation lookup/history import is in flight for this tab.
    var titleAttachInFlight = false
    var lastProbeAt: Date?
    /// Last seen gateway event-stream cursor for this session ("replay_epoch", "last_sequence").
    /// Used to ask `session.events.since` for missed frames and reattach instead of re-running.
    var replayEpoch: String?
    var replaySeq: Int?
    var inputHistory: [String] = []
    var inputHistoryIndex: Int?
    var inputHistoryDraft = ""
    var pendingAttachments: [URL] = []
    var customTitle: String?
    var remoteHost: String?
    var pendingSeedContext: String?
    /// Cross-surface transcript sync: last gateway history fetch for this tab and in-flight flag.
    var lastTranscriptSyncAt: Date?
    var transcriptSyncInFlight = false
    /// One-shot topic note for the next message of an ongoing session: a tab rename while the
    /// session already exists prepends `topicInstructions` once (it then lives in the history).
    var pendingTopicNote: String?
    var unreadDone = false
    var activities: [Int: [ActivityStep]] = [:]
    var activityExpanded: [Int: Bool] = [:]
    var responseStartedAt: [Int: Date] = [:]
    var responseDurations: [Int: Double] = [:]
    var messageTimes: [Int: Date] = [:]
    var scrollOffset: CGFloat?
    var scrollAtBottom = true
    /// Explicit window start after the user clicks "show earlier"; nil = automatic tail window.
    var transcriptRenderFloor: Int?
    var messageRenderCache: [Int: MessageRenderCacheEntry] = [:]
    var messageRenderCacheWeights: [Int: Int] = [:]
    var lastImageRenderPlan: [Int: Int] = [:]

    init(remoteHost: String? = nil) {
        self.remoteHost = remoteHost
    }

    func removeMessageTime(at idx: Int) {
        messageTimes.removeValue(forKey: idx)
        var shifted: [Int: Date] = [:]
        for (key, value) in messageTimes {
            shifted[key > idx ? key - 1 : key] = value
        }
        messageTimes = shifted
    }
}

/// Rename-field helper: Tab lists the remote host's session titles (a menu filtered by the
/// typed prefix) and fills the picked one; a single match completes immediately. The alert's
/// field editor forwards `control(_:textView:doCommandBy:)` here for `insertTab:`.
final class RenameFieldDelegate: NSObject, NSTextFieldDelegate {
    var titles: [String] = []
    var onRequestTitles: (() -> Void)?
    weak var pickTextView: NSTextView?
    weak var pickControl: NSControl?

    static func matches(_ titles: [String], typed raw: String) -> [String] {
        let typed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if typed.isEmpty { return titles }
        let prefix = titles.filter { $0.lowercased().hasPrefix(typed) }
        if !prefix.isEmpty { return prefix }
        return titles.filter { $0.lowercased().contains(typed) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertTab(_:)) else { return false }
        if titles.isEmpty { onRequestTitles?(); return true }
        let matches = Self.matches(titles, typed: textView.string)
        if matches.isEmpty { return true }
        if matches.count == 1 {
            setField(control, textView: textView, to: matches[0])
            return true
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for title in matches {
            let item = NSMenuItem(title: title, action: #selector(pickMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = title
            menu.addItem(item)
        }
        pickTextView = textView
        pickControl = control
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: control.bounds.height + 2), in: control)
        return true
    }

    @objc func pickMenuItem(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String, let tv = pickTextView,
              let control = pickControl else { return }
        setField(control, textView: tv, to: title)
        pickTextView = nil
    }

    private func setField(_ control: NSControl, textView: NSTextView, to title: String) {
        textView.string = title
        textView.selectedRange = NSRange(location: (title as NSString).length, length: 0)
        control.stringValue = title
    }
}

final class ClickableLabel: NSTextField {
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    private var hoverTracking: NSTrackingArea?
    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTracking { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private var statusItem: NSStatusItem!
    private var panel: HermesPanel!
    private var transcript: ClickableTextView!
    private var transcriptScroll: NSScrollView!
    private var inputField: NSTextField!
    private var sendButton: NSButton!
    private var stateSaveTimer: Timer?
    private var dailyResetTimer: Timer?
    private let stateSaveQueue = DispatchQueue(label: "com.lysander.hermesbar.state-save", qos: .utility)
    private var headerLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var spinner: NSProgressIndicator!
    private var attachmentBar: NSStackView!
    private var attachmentHeight: NSLayoutConstraint!

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private var sessions: [SessionStore] = [SessionStore()]
    private var currentIndex = 0
    private var session: SessionStore { sessions[currentIndex] }
    private var suppressUI = false

    private var process: Process? { get { session.process } set { session.process = newValue } }
    private var stdoutBuffer: String { get { session.stdoutBuffer } set { session.stdoutBuffer = newValue } }
    private var stderrText: String { get { session.stderrText } set { session.stderrText = newValue } }
    private var assistantText: String { get { session.assistantText } set { session.assistantText = newValue } }
    private var conversation: [(String, String)] { get { session.conversation } set { session.conversation = newValue } }
    private var sessionID: String? { get { session.sessionID } set { session.sessionID = newValue } }
    private var isRunning: Bool { get { session.isRunning } set { session.isRunning = newValue } }
    private var runState: RunState { get { session.runState } set { session.runState = newValue } }
    private var queuedRequests: [PendingRequest] { get { session.queuedRequests } set { session.queuedRequests = newValue } }
    /// Set by Cmd+Return while a turn is running: the message just sent is queued and then injected
    /// into the running turn instead of waiting for it to finish.
    private var injectNextQueued = false
    private var injectingRequestID: String? {
        get { session.injectingRequestID }
        set { session.injectingRequestID = newValue }
    }
    private var activeRequest: PendingRequest? { get { session.activeRequest } set { session.activeRequest = newValue } }
    private var activeAssistantIndex: Int? { get { session.activeAssistantIndex } set { session.activeAssistantIndex = newValue } }
    private var interruptedRequest: Bool { get { session.interruptedRequest } set { session.interruptedRequest = newValue } }
    private var visibleAssistantText: String { get { session.visibleAssistantText } set { session.visibleAssistantText = newValue } }
    private var revealTimer: Timer? { get { session.revealTimer } set { session.revealTimer = newValue } }
    private var revealIndex: Int? { get { session.revealIndex } set { session.revealIndex = newValue } }
    private var activityRenderTimer: Timer?
    private var workingDotsTimer: Timer?
    private var workingDotsCount = 1
    private var activeRunID: String? { get { session.activeRunID } set { session.activeRunID = newValue } }
    private var gatewaySession: URLSession? { get { session.gatewaySession } set { session.gatewaySession = newValue } }
    private var gatewaySSEDelegate: GatewaySSEDelegate? { get { session.gatewaySSEDelegate } set { session.gatewaySSEDelegate = newValue } }
    private var gatewayRunFinished: Bool { get { session.gatewayRunFinished } set { session.gatewayRunFinished = newValue } }
    private var pendingApprovals: [[String: Any]] { get { session.pendingApprovals } set { session.pendingApprovals = newValue } }
    private var pendingClarifies: [[String: Any]] { get { session.pendingClarifies } set { session.pendingClarifies = newValue } }
    private var lastProcessActivity: Date { get { session.lastProcessActivity } set { session.lastProcessActivity = newValue } }
    private var messageAttachments: [Int: [String]] { get { session.messageAttachments } set { session.messageAttachments = newValue } }
    private var messageTimes: [Int: Date] { get { session.messageTimes } set { session.messageTimes = newValue } }
    private var silentSlash: Bool { get { session.silentSlash } set { session.silentSlash = newValue } }

    private var attachments: [URL] = []
    private var previousApp: NSRunningApplication?
    private var lastOtherApp: NSRunningApplication?
    private var inputSourceToRestore: TISInputSource?
    private var fontSize: CGFloat = 13
    private var panelReady = false
    private var inputHeight: NSLayoutConstraint!
    private var sendButtonHeight: NSLayoutConstraint!
    private var scrollTimer: Timer?
    private var resizeRenderTimer: Timer?
    private var fontRenderTimer: Timer?
    private var transcriptStaleWhileHidden = false
    /// Conversation index where the last full transcript render started (for "show earlier" paging).
    private var transcriptRenderedStart = 0
    private var scrollTargetY: CGFloat = 0
    private var needsInitialScrollToBottom = true
    private var pendingScrollRestoreTarget: SessionStore?
    private var watchdogTimer: Timer?
    private var autoApproveCommands = false
    private var useGatewayMode = true
    /// 10 s timer that pulls the gateway transcript for idle tabs while the panel is open, so
    /// another surface's turns show up here too.
    private var sessionSyncTimer: Timer?
    private var staleSessionTimer: Timer?
    private let staleSessionMaxAge: TimeInterval = 7 * 24 * 60 * 60
    private var gatewayBaseURL = URL(string: "http://127.0.0.1:8642")!
    private var gatewayAPIKey = ""
    private var activeApprovalAlert: NSAlert?
    /// Three-way close dialog (Close Tab Only / End Session & Close / Cancel).
    private var closeTabAlert: NSAlert?
    /// Rename dialog field delegate (Tab completes remote session titles) + its tab-title cache.
    private var renameFieldDelegate: RenameFieldDelegate?
    private var remoteTabTitlesCache: [String: (titles: [String], at: Date)] = [:]
    private var closeTabChoice: String?
    private var lastActivityToggle: (index: Int, time: TimeInterval)?
    private var activeApprovalButtons: [NSButton] = []
    private var activeApprovalChoices: [String] = []
    private var approvalModalChoice: String?
    /// prompt_id the active approval alert shows (a matching `approval.settled` from another
    /// viewer's answer dismisses it instead of leaving a stale dialog).
    private var activeApprovalRequestID: String?
    private var approvalPreviousApp: NSRunningApplication?
    private var closingApproval = false
    private let localImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 12
        return cache
    }()
    private let remoteImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 12
        return cache
    }()
    private var currentMessageCacheImages = true
    private var currentMessageImageBudget = 0
    private var currentImageRenderPlan: [Int: Int] = [:]
    private let imageRenderWindowMessages = 40
    private let imageRenderMaxTotal = 8
    private let imageRenderMaxPerMessage = 4
    private let messageRenderCacheMaxWeight = 40_000
    private let messageRenderCacheMaxTotalWeight = 240_000
    private let localImageCacheMaxMessageChars = 2_000
    private var memoryTimer: Timer?
    private var clipboardTimer: Timer?
    private var lastClipboardChangeCount = NSPasteboard.general.changeCount
    private var memoryPressureCompactImages = false
    private let memoryTrimThresholdMB: Double = 320
    private let memoryCompactThresholdMB: Double = 420
    private let memoryRecoverThresholdMB: Double = 280
    private var memoryTrimmed = false
    private var remoteImageLoading: Set<String> = []
    private var remoteImageFailed: Set<String> = []
    private var imagePreviewPanel: NSPanel?
    private weak var imagePreviewScrollView: NSScrollView?
    private var pendingDraft = ""
    private var messageRenderCache: [Int: MessageRenderCacheEntry] {
        get { session.messageRenderCache }
        set { session.messageRenderCache = newValue }
    }
    private var messageRenderCacheWeights: [Int: Int] {
        get { session.messageRenderCacheWeights }
        set { session.messageRenderCacheWeights = newValue }
    }
    private var streamPrefixSession: SessionStore?
    private var streamPrefixMessageIndex = -1
    private var streamPrefixConversationCount = 0
    private var streamPrefixFontSize: CGFloat = 0
    private var streamPrefixUsableWidth: CGFloat = 0
    private var streamPrefixLength = 0
    private var streamPrefixBubbles: [ChatBubbleRange] = []
    private var streamPrefixContentBlocks: [ContentBlockRange] = []
    private var streamPrefixCodeBlocks: [CodeBlockRange] = []

    /// Code-block spans (merged across syntax-highlight color runs) in a rendered message.
    private func extractedCodeBlocks(from attributed: NSAttributedString) -> [CodeBlockRange] {
        guard attributed.length > 0 else { return [] }
        var result: [CodeBlockRange] = []
        attributed.enumerateAttribute(hermesCodeBlockAttribute,
                                      in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let source = value as? String, range.length > 0 else { return }
            if let last = result.last,
               last.range.location + last.range.length == range.location,
               last.source == source {
                result[result.count - 1] = CodeBlockRange(
                    range: NSRange(location: last.range.location, length: last.range.length + range.length),
                    source: source)
            } else {
                result.append(CodeBlockRange(range: range, source: source))
            }
        }
        return result
    }

    private var tabStack: NSStackView!
    private var tabScroll: NSScrollView!
    private var addTabButton: NSButton!
    private var usageLabel: NSTextField!
    private var tokenStack: NSStackView!
    private var tokLabel: ClickableLabel!
    private var costLabel: NSTextField!
    private var ctxLabel: ClickableLabel!
    private var winLabel: ClickableLabel!
    private var infoPopover: NSPopover?
    private var headerHoverTimer: Timer?
    private var usageTimer: Timer?
    private var usageBalance: String?
    private var usageTodayCalls = 0
    private var usageTodayCost = 0.0
    private var usageTodaySpend: String?
    private var contextTokensBySession: [String: Int] = [:]
    private var contextMaxBySession: [String: Int] = [:]
    private var promptTotalsBySession: [String: Int] = [:]
    private var tokenStatsCache: [String: (input: Int, output: Int, cacheRead: Int, cacheWrite: Int, calls: Int, cost: Double)] = [:]
    private var dragTabIndex: Int?
    private var dragTabButton: TabButton?
    private var slashCommands: [SlashCommand] = []
    private var filteredCommands: [SlashCommand] = []
    private var suggestionsScroll: NSScrollView!
    private var suggestionsTable: NSTableView!
    private var suggestionHeight: NSLayoutConstraint!
    private var suggestionsVisible = false
    private var selectedSuggestion = 0

    private var hermesPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let custom = env["HERMES_BIN"], !custom.isEmpty { candidates.append(custom) }
        candidates.append("\(home)/.hermes/hermes-agent/.hermes/bin/hermes")
        if let path = env["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/hermes" })
        }
        candidates.append(contentsOf: ["/opt/homebrew/bin/hermes", "/usr/local/bin/hermes", "/usr/bin/hermes"])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? "\(home)/.hermes/hermes-agent/.hermes/bin/hermes"
    }

    private var nativeBridgeProcess: Process? { get { session.nativeBridgeProcess } set { session.nativeBridgeProcess = newValue } }
    private var nativeBridgeInput: FileHandle? { get { session.nativeBridgeInput } set { session.nativeBridgeInput = newValue } }
    private var nativeBridgeOutput: Pipe? { get { session.nativeBridgeOutput } set { session.nativeBridgeOutput = newValue } }
    private var nativeBridgeError: Pipe? { get { session.nativeBridgeError } set { session.nativeBridgeError = newValue } }
    private var nativeBridgeBuffer: String { get { session.nativeBridgeBuffer } set { session.nativeBridgeBuffer = newValue } }
    private var nativeBridgeErrorText: String { get { session.nativeBridgeErrorText } set { session.nativeBridgeErrorText = newValue } }
    private var nativeBridgeMode: String { get { session.nativeBridgeMode } set { session.nativeBridgeMode = newValue } }
    private var nativeBridgeTempFile: URL? { get { session.nativeBridgeTempFile } set { session.nativeBridgeTempFile = newValue } }

    private var hermesPythonPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let custom = env["HERMES_PYTHON"], !custom.isEmpty { candidates.append(custom) }
        candidates.append("\(home)/.hermes/hermes-agent/venv/bin/python")
        candidates.append("\(home)/.hermes/hermes-agent/.venv/bin/python")
        if let path = env["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/python3" })
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
    }

    private var gatewayBridgeScriptPath: String {
        if let path = Bundle.main.path(forResource: "hermes_gateway_bridge", ofType: "py") {
            return path
        }
        return "\(FileManager.default.currentDirectoryPath)/hermes_gateway_bridge.py"
    }

    private func isNativeLocalSession() -> Bool {
        guard useGatewayMode else { return false }
        guard let sid = sessionID, !sid.isEmpty else { return true }
        return sid.hasPrefix("local-")
    }

    /// Main-queue hop that also runs while a modal NSAlert owns the main thread: NSAlert.runModal
    /// does not service the main GCD queue, so post into the modal run-loop mode instead —
    /// otherwise bridge output (e.g. an `approval.settled` from another viewer) sits behind the
    /// modal until the user answers a prompt that was already resolved.
    private func dispatchToMain(_ block: @escaping () -> Void) {
        if NSApp.modalWindow != nil {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), RunLoop.Mode.modalPanel.rawValue as CFString, block)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func logBridgeError(_ text: String) {
        let path = "/tmp/hermesbar-native-bridge.log"
        let line = String(format: "%.0f ", Date().timeIntervalSince1970) + text + "\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path), let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func installMainMenu() {
        // Accessory apps still need an Edit menu: AppKit routes Cmd+C/V/X/Z/A
        // through menu key equivalents, otherwise only custom-handled keys work.
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        restoreInputSourceAfterKitty()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        if !CommandLine.arguments.contains("--allow-multiple") {
            let bid = Bundle.main.bundleIdentifier ?? "com.lysander.hermesbar"
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid).filter {
                $0 != NSRunningApplication.current && !$0.isTerminated
            }
            if let other = others.first {
                other.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
                return
            }
        }
        if let saved = UserDefaults.standard.object(forKey: "HermesBarFontSize") as? Double {
            fontSize = min(max(CGFloat(saved), 11), 20)
        }
        if let saved = UserDefaults.standard.object(forKey: "HermesBarAutoApprove") as? Bool {
            autoApproveCommands = saved
        }
        if let saved = UserDefaults.standard.object(forKey: "HermesBarUseGateway") as? Bool {
            useGatewayMode = saved
        }
        loadGatewayConfig()
        loadSlashCommands()
        loadState()
        // Visibility-driven attach lives in applySyncedTranscript (current tab only).
        if let saved = UserDefaults.standard.dictionary(forKey: "HermesBarContextTokens") {
            for (k, v) in saved {
                if let n = v as? NSNumber { contextTokensBySession[k] = n.intValue }
            }
            if let storedMax = UserDefaults.standard.dictionary(forKey: "HermesBarContextMax") as? [String: NSNumber] {
                for (k, v) in storedMax { contextMaxBySession[k] = v.intValue }
            }
            if let storedPrompt = UserDefaults.standard.dictionary(forKey: "HermesBarPromptTotals") as? [String: NSNumber] {
                for (k, v) in storedPrompt { promptTotalsBySession[k] = v.intValue }
            }
        }
        if let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns"),
           let appIcon = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = appIcon
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        buildStatusItem()
        buildPanel()
        inputField.stringValue = session.draft
        updateInputHeight()
        attachments = session.pendingAttachments
        updateAttachmentLabel()
        updateSessionHeader()
        let resumeItems = sessions.filter { !$0.queuedRequests.isEmpty }
        if !resumeItems.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for item in resumeItems {
                    self.withSession(item) {
                        self.resumeRestoredQueue()
                    }
                }
            }
        }
        loadShortcutOverrides()
        registerHotKey()
        installEscapeMonitor()
        startMemoryMonitor()
        startClipboardMonitor()
        startStaleSessionCleanup()
        startUsageMonitor()
        startDailyTopicReset()
        probeRemoteSessionsIfNeeded()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.showPanel()
            }
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"), idx + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[idx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.saveSnapshot(to: path)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            }
        }
    }

    // MARK: - UI

    private var appSupportDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var customIconURL: URL { appSupportDirectory.appendingPathComponent("icon.png") }
    private var mediaDirectoryURL: URL {
        if let custom = UserDefaults.standard.string(forKey: "HermesBarMediaDirectory"),
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let dir = URL(fileURLWithPath: custom, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let dir = appSupportDirectory.appendingPathComponent("media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    /// Category subfolder under the media directory (`images`, `videos`, `audio`,
    /// `documents`, `archives`, `other`) chosen from the file extension.
    private func mediaCategory(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "svg"].contains(ext) { return "images" }
        if ["mp4", "mov", "m4v", "avi", "mkv", "webm"].contains(ext) { return "videos" }
        if ["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus"].contains(ext) { return "audio" }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "csv", "json", "xml", "yaml", "yml", "log"].contains(ext) { return "documents" }
        if ["zip", "tar", "gz", "tgz", "7z", "rar", "bz2", "xz"].contains(ext) { return "archives" }
        return "other"
    }

    private func mediaCategoryDirectory(for url: URL) -> URL {
        let dir = mediaDirectoryURL.appendingPathComponent(mediaCategory(for: url), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var stateURL: URL { appSupportDirectory.appendingPathComponent("state.json") }
    private var backupStateURL: URL { appSupportDirectory.appendingPathComponent("state.json.bak") }

    private func savePanelFrame() {
        guard panelReady, let panel = panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: "HermesBarPanelFrame")
    }

    private func savedPanelFrame() -> NSRect? {
        guard let text = UserDefaults.standard.string(forKey: "HermesBarPanelFrame") else { return nil }
        let frame = NSRectFromString(text)
        guard frame.width >= 360, frame.height >= 240 else { return nil }
        guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return nil }
        return frame
    }

    private func loadState() {
        let fm = FileManager.default
        func decodeState(_ url: URL) -> PersistedState? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(PersistedState.self, from: data)
        }
        var loaded = decodeState(stateURL)
        if loaded == nil {
            if fm.fileExists(atPath: stateURL.path) {
                // Corrupt or undecodable: keep the bad copy for inspection, then fall back to
                // the last good backup instead of silently starting blank.
                let stamp = Int(Date().timeIntervalSince1970)
                let corrupt = appSupportDirectory.appendingPathComponent("state.json.corrupt-\(stamp)")
                try? fm.moveItem(at: stateURL, to: corrupt)
                loaded = decodeState(backupStateURL)
                logBridgeError("state.json unreadable; moved to \(corrupt.lastPathComponent); backup "
                               + (loaded == nil ? "missing" : "restored"))
            } else {
                loaded = decodeState(backupStateURL)
            }
        }
        guard let state = loaded else { return }
        if let stored = state.sessions, !stored.isEmpty {
            sessions = stored.map { ps in
                let item = SessionStore()
                item.sessionID = ps.sessionID
                item.conversation = ps.conversation.compactMap { pair in
                    guard pair.count == 2 else { return nil }
                    return (pair[0], pair[1])
                }
                item.draft = ps.draft ?? ""
                item.queuedRequests = (ps.queued ?? []).map {
                    PendingRequest(query: $0.query, userVisible: $0.userVisible, imagePath: $0.imagePath,
                                   attachmentPaths: $0.attachmentPaths ?? [],
                                   requestID: $0.requestID ?? newRequestID())
                }
                for (key, value) in ps.attachmentMap ?? [:] {
                    if let idx = Int(key) { item.messageAttachments[idx] = value }
                }
                item.pendingAttachments = (ps.pendingAttachments ?? []).map { URL(fileURLWithPath: $0) }
                item.customTitle = ps.customTitle
                item.remoteHost = ps.remoteHost
                if let acts = ps.activities {
                    for (key, value) in acts {
                        if let idx = Int(key) { item.activities[idx] = value }
                    }
                }
                if let durations = ps.responseDurations {
                    for (key, value) in durations {
                        if let idx = Int(key) { item.responseDurations[idx] = value }
                    }
                }
                if let times = ps.messageTimes {
                    for (key, value) in times {
                        if let idx = Int(key) { item.messageTimes[idx] = Date(timeIntervalSince1970: value) }
                    }
                }
                if let offset = ps.scrollOffset { item.scrollOffset = CGFloat(offset) }
                if let atBottom = ps.scrollAtBottom { item.scrollAtBottom = atBottom }
                item.replayEpoch = ps.replayEpoch
                item.replaySeq = ps.replaySeq
                item.inputHistory = ps.inputHistory ?? []
                return item
            }
            currentIndex = min(max(0, state.currentSessionIndex ?? 0), sessions.count - 1)
        } else {
            let item = SessionStore()
            item.sessionID = state.sessionID
            item.inputHistory = state.inputHistory ?? []
            item.conversation = state.conversation.compactMap { pair in
                guard pair.count == 2 else { return nil }
                return (pair[0], pair[1])
            }
            item.draft = state.draft ?? ""
            item.queuedRequests = (state.queued ?? []).map {
                PendingRequest(query: $0.query, userVisible: $0.userVisible, imagePath: $0.imagePath,
                               attachmentPaths: $0.attachmentPaths ?? [],
                               requestID: $0.requestID ?? newRequestID())
            }
            for (key, value) in state.attachmentMap ?? [:] {
                if let idx = Int(key) { item.messageAttachments[idx] = value }
            }
            item.pendingAttachments = (state.pendingAttachments ?? []).map { URL(fileURLWithPath: $0) }
            sessions = [item]
            currentIndex = 0
        }
        for item in sessions {
            finalizeLoadedSession(item)
        }
        // Only clear legacy API-server connection state, and only when this is the
        // sole HermesBar instance. Calling this for `local-*` sessions (or from a
        // temporary/test copy sharing real state) deletes the live gateway turn
        // lease and aborts an in-flight reply with storage_unavailable.
        let runningCopies = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? ""
        ).filter { !$0.isTerminated }
        if runningCopies.count <= 1 {
            for item in sessions {
                if let sid = item.sessionID, sid.hasPrefix("hermesbar-") {
                    cleanupStaleSession(sid)
                }
            }
        }
    }

    private func withSession(_ target: SessionStore, _ body: () -> Void) {
        guard let idx = sessions.firstIndex(where: { $0 === target }) else { return }
        let previousIndex = currentIndex
        let previousSuppress = suppressUI
        let isBackground = target !== sessions[previousIndex]
        currentIndex = idx
        if isBackground { suppressUI = true }
        body()
        currentIndex = previousIndex
        suppressUI = previousSuppress
    }

    private func updateSessionHeader() {
        refreshCurrentTabTokens()
        guard !suppressUI, headerLabel != nil else { return }
        if let host = session.remoteHost, !host.isEmpty {
            if session.remoteOffline {
                headerLabel.stringValue = "Remote [\(host)] · offline"
                headerLabel.textColor = .systemOrange
                headerLabel.toolTip = "Remote tab: the last SSH attempt to \(host) failed. Send again or click Retry in the failed reply."
            } else if session.remoteBusy {
                headerLabel.stringValue = "Remote [\(host)] · busy"
                headerLabel.textColor = .systemBlue
                headerLabel.toolTip = "Remote tab: a turn is still running on \(host) though this client is not attached. Press Retry on the last failed reply to reattach, or send a new message."
            } else {
                headerLabel.stringValue = "Remote [\(host)]"
                headerLabel.textColor = .systemBlue
                headerLabel.toolTip = "Remote tab: this tab talks to the Hermes on \(host) over SSH. Its sessions, skills, memory and media live on that host."
            }
        } else {
            headerLabel.stringValue = "Local"
            headerLabel.textColor = .secondaryLabelColor
            headerLabel.toolTip = "Local tab: this tab talks to the Hermes on this Mac."
        }
        updateSessionTabs()
    }

    private func tabBaseTitle(for item: SessionStore) -> String {
        var base = "Chat"
        if let custom = item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let compact = custom.replacingOccurrences(of: "\n", with: " ")
            base = compact.count > 30 ? String(compact.prefix(29)) + "…" : compact
        } else if let first = item.conversation.first(where: {
            $0.0 == "user" && !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            var snippet = first.1.replacingOccurrences(of: "\n", with: " ")
            while snippet.contains("  ") { snippet = snippet.replacingOccurrences(of: "  ", with: " ") }
            snippet = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            if snippet.count > 22 { snippet = String(snippet.prefix(21)) + "…" }
            if !snippet.isEmpty { base = snippet }
        }
        return base
    }

    private func tabTitle(for item: SessionStore, index: Int) -> String {
        let scope = (item.remoteHost?.isEmpty == false) ? "R" : "L"
        return "\(index + 1)  \(scope) \(tabBaseTitle(for: item))"
    }

    private func approvalTabTopic(for item: SessionStore) -> String {
        var topic = ""
        if let custom = item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            topic = custom.replacingOccurrences(of: "\n", with: " ")
        } else if let first = item.conversation.first(where: {
            $0.0 == "user" && !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            var snippet = first.1.replacingOccurrences(of: "\n", with: " ")
            while snippet.contains("  ") { snippet = snippet.replacingOccurrences(of: "  ", with: " ") }
            topic = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if topic.count > 24 { topic = String(topic.prefix(23)) + "…" }
        return topic
    }

    private func tabStatus(for item: SessionStore) -> (String, NSColor) {
        if !item.pendingApprovals.isEmpty || !item.pendingClarifies.isEmpty { return ("⚠", .systemOrange) }
        if item.isRunning { return item.queuedRequests.isEmpty ? ("●", .systemBlue) : ("●\(item.queuedRequests.count)", .systemBlue) }
        guard item.unreadDone else { return ("", .clear) }
        switch item.runState {
        case .done: return ("✓", .systemGreen)
        case .stopped: return ("■", .systemOrange)
        case .failed: return ("!", .systemRed)
        default: return ("", .clear)
        }
    }

    private func updateSessionTabs() {
        guard !suppressUI, tabStack != nil else { return }
        let existing = tabStack.arrangedSubviews.compactMap { $0 as? TabButton }
        for (idx, item) in sessions.enumerated() {
            let button: TabButton
            if idx < existing.count {
                button = existing[idx]
            } else {
                button = TabButton(frame: .zero)
                button.target = self
                button.action = #selector(tabButtonClicked(_:))
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 6
                button.translatesAutoresizingMaskIntoConstraints = false
                button.heightAnchor.constraint(equalToConstant: 28).isActive = true
                button.setContentHuggingPriority(.defaultLow, for: .horizontal)
                button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                tabStack.addArrangedSubview(button)
            }
            button.onRename = { [weak self] in self?.renameSession(at: idx) }
            button.onCloseSession = { [weak self] in self?.closeSession(at: idx) }
            button.queuedCount = item.queuedRequests.count
            button.queuedRunning = item.isRunning
            button.onInjectQueued = { [weak self, weak item] in
                guard let self, let target = item else { return }
                self.withSession(target) {
                    guard let last = self.queuedRequests.last else { return }
                    self.injectQueuedRequest(last)
                }
            }
            button.onCancelLastQueued = { [weak self, weak item] in
                guard let self, let target = item else { return }
                self.withSession(target) { self.cancelLastQueued() }
            }
            button.onCancelAllQueued = { [weak self, weak item] in
                guard let self, let target = item else { return }
                self.withSession(target) { self.cancelAllQueued() }
            }
            button.onBeginDrag = { [weak self, weak button] in
                guard let self, let button else { return }
                self.beginTabDrag(from: idx, button: button)
            }
            button.onDrag = { [weak self] point in
                self?.updateTabDrag(at: point)
            }
            button.onEndDrag = { [weak self] point in
                self?.endTabDrag(at: point)
            }
            button.layer?.backgroundColor = (idx == currentIndex
                ? NSColor.controlAccentColor.withAlphaComponent(0.22)
                : NSColor.clear).cgColor
            let tabFont = NSFont.systemFont(ofSize: 12, weight: idx == currentIndex ? .semibold : .regular)
            let tabColor = idx == currentIndex ? NSColor.labelColor : NSColor.secondaryLabelColor
            let tabText = tabTitle(for: item, index: idx)
            let tabPara = NSMutableParagraphStyle()
            tabPara.lineBreakMode = .byTruncatingTail   // never wrap onto a hidden second line
            let tabAttr = NSMutableAttributedString(string: tabText, attributes: [
                .font: tabFont,
                .foregroundColor: tabColor,
                .paragraphStyle: tabPara,
            ])
            let scopeIndex = ("\(idx + 1)  " as NSString).length
            if scopeIndex < (tabText as NSString).length {
                let isRemoteTab = item.remoteHost?.isEmpty == false
                tabAttr.addAttribute(.foregroundColor,
                                     value: isRemoteTab ? NSColor.systemBlue : NSColor.secondaryLabelColor,
                                     range: NSRange(location: scopeIndex, length: 1))
            }
            button.titleLabel.attributedStringValue = tabAttr
            let status = tabStatus(for: item)
            button.statusLabel.stringValue = status.0
            button.statusLabel.textColor = status.1
            button.tag = idx
            let scope = item.remoteHost.map { "Remote [\($0)]" } ?? "Local"
            var tabTip = scope + " · " + (item.customTitle == nil ? "Chat \(idx + 1)" : "Custom tab")
            if let title = item.customTitle, !title.isEmpty { tabTip += " · \(title)" }
            tabTip += "\nSession: " + ((item.sessionID?.isEmpty == false) ? item.sessionID! : "—")
            button.toolTip = tabTip
            // Equal-width tabs (fillEqually): names longer than the shared width ellipsize
            // via the paragraph style's .byTruncatingTail instead of wrapping or clipping.
        }
        if existing.count > sessions.count {
            for view in existing[sessions.count...] {
                tabStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }
        if currentIndex >= 0, currentIndex < sessions.count {
            tabStack.layoutSubtreeIfNeeded()
            let all = tabStack.arrangedSubviews.compactMap { $0 as? TabButton }
            if currentIndex < all.count {
                let selected = all[currentIndex]
                let rect = selected.convert(selected.bounds, to: tabScroll.contentView).insetBy(dx: -10, dy: 0)
                tabScroll.contentView.scrollToVisible(rect)
            }
        }
        if addTabButton != nil {
            addTabButton.isHidden = false
        }
    }

    @objc private func tabButtonClicked(_ sender: NSButton) {
        guard sender.tag >= 0 else { return }
        switchToSession(sender.tag)
    }

    private func beginTabDrag(from index: Int, button: TabButton) {
        guard index >= 0, index < sessions.count else { return }
        dragTabIndex = index
        dragTabButton = button
        button.alphaValue = 0.55
    }

    /// Live pre-position preview: while dragging, the tab is reordered into the slot it would be
    /// dropped in (browser-style), so the final drop just settles the same move. The "held" tab is
    /// dimmed at its preview slot and scrolled into view.
    private func updateTabDrag(at locationInWindow: NSPoint) {
        guard let from = dragTabIndex, from < sessions.count, dragTabButton != nil,
              tabStack != nil else { return }
        let target = tabDropIndex(at: locationInWindow)
        guard target != from, target >= 0, target < sessions.count else { return }
        applyTabReorder(from: from, to: target)
        dragTabIndex = target
        let views = tabStack.arrangedSubviews
        for (i, view) in views.enumerated() { view.alphaValue = (i == target ? 0.55 : 1.0) }
        if target < views.count {
            tabStack.layoutSubtreeIfNeeded()
            let hit = views[target]
            let rect = hit.convert(hit.bounds, to: tabScroll.contentView).insetBy(dx: -12, dy: 0)
            tabScroll.contentView.scrollToVisible(rect)
        }
        saveState()
    }

    private func endTabDrag(at locationInWindow: NSPoint) {
        guard let from = dragTabIndex, from < sessions.count else {
            dragTabIndex = nil
            dragTabButton = nil
            return
        }
        dragTabButton?.alphaValue = 1.0
        for view in tabStack.arrangedSubviews { view.alphaValue = 1.0 }
        dragTabIndex = nil
        dragTabButton = nil
        let target = tabDropIndex(at: locationInWindow)
        guard target != from, target >= 0, target < sessions.count else { return }
        applyTabReorder(from: from, to: target)
        saveState()
    }

    /// Moves `sessions[from]` to `to`, keeping the active tab active.
    private func applyTabReorder(from: Int, to target: Int) {
        guard from >= 0, target >= 0, from != target, from < sessions.count, target < sessions.count else { return }
        let active = currentIndex
        let moved = sessions.remove(at: from)
        sessions.insert(moved, at: target)
        if from == active {
            currentIndex = target
        } else if from < active && target >= active {
            currentIndex = active - 1
        } else if from > active && target <= active {
            currentIndex = active + 1
        } else {
            currentIndex = active
        }
        updateSessionTabs()
        updateSessionHeader()
    }

    private func tabDropIndex(at locationInWindow: NSPoint) -> Int {
        guard tabStack != nil else { return currentIndex }
        let point = tabStack.convert(locationInWindow, from: nil)
        let buttons = tabStack.arrangedSubviews.compactMap { $0 as? TabButton }
        guard !buttons.isEmpty else { return currentIndex }
        for (idx, button) in buttons.enumerated() {
            if point.x < button.frame.midX { return idx }
        }
        return buttons.count - 1
    }

    private func renameSession(at index: Int) {
        guard index >= 0, index < sessions.count else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Tab"
        alert.informativeText = "Leave empty to use the automatic conversation title."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = sessions[index].customTitle ?? ""
        field.placeholderString = "Tab name · Tab lists remote titles"
        let titleDelegate = RenameFieldDelegate()
        renameFieldDelegate = titleDelegate
        field.delegate = titleDelegate
        if let host = sessions[index].remoteHost, !host.isEmpty {
            titleDelegate.onRequestTitles = { [weak self, weak titleDelegate] in
                guard let self else { return }
                self.loadRemoteTabTitles(host: host) { [weak titleDelegate] titles in
                    titleDelegate?.titles = titles
                }
            }
            loadRemoteTabTitles(host: host) { [weak titleDelegate] titles in
                titleDelegate?.titles = titles
            }
        }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                self.sessions[index].customTitle = name.isEmpty ? nil : String(name.prefix(40))
                // An ongoing session already carries its own context, so the new topic is only
                // sent as a one-shot prefix on the next message (new sessions get the seed instead).
                if let sid = self.sessions[index].sessionID, !sid.isEmpty,
                   let note = self.topicInstructions(for: self.sessions[index]) {
                    self.sessions[index].pendingTopicNote = note
                } else {
                    self.sessions[index].pendingTopicNote = nil
                }
                self.updateSessionTabs()
                self.saveState()
                // A fresh remote tab renamed to the title of a tab that exists on the host
                // continues that host session (see attachRemoteByTitle).
                self.attachRemoteByTitle(index: index)
            }
            self.renameFieldDelegate = nil
            self.panel.makeFirstResponder(self.inputField)
        }
        if panel.isVisible {
            alert.beginSheetModal(for: panel, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    private func refreshTabsSoon() {
        if suppressUI {
            DispatchQueue.main.async { [weak self] in
                self?.updateSessionTabs()
            }
        } else {
            updateSessionTabs()
        }
    }

    private func finalizeLoadedSession(_ item: SessionStore) {
        if let last = item.conversation.last, last.0 == "assistant",
           last.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            item.conversation.removeLast()
        }
        if !item.queuedRequests.isEmpty {
            var removed = 0
            while removed < item.queuedRequests.count, let last = item.conversation.last, last.0 == "user" {
                let expected = item.queuedRequests[item.queuedRequests.count - 1 - removed].userVisible
                if last.1 == expected {
                    item.conversation.removeLast()
                    removed += 1
                } else {
                    break
                }
            }
            if let last = item.conversation.last, last.0 == "assistant",
               last.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                item.conversation[item.conversation.count - 1] = ("assistant", "(interrupted)")
            }
        }
        item.messageAttachments = item.messageAttachments.filter {
            $0.key >= 0 && $0.key < item.conversation.count
        }
        item.messageTimes = item.messageTimes.filter {
            $0.key >= 0 && $0.key < item.conversation.count
        }
        for (idx, var steps) in item.activities {
            if idx < 0 || idx >= item.conversation.count {
                item.activities.removeValue(forKey: idx)
                continue
            }
            for i in steps.indices where steps[i].isRunning {
                steps[i].isRunning = false
            }
            item.activities[idx] = steps
        }
        item.responseDurations = item.responseDurations.filter {
            $0.key >= 0 && $0.key < item.conversation.count
        }
        let draft = item.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty, let last = item.conversation.last, last.0 == "user",
           last.1.trimmingCharacters(in: .whitespacesAndNewlines) == draft {
            item.draft = ""
        }
    }

    private func resumeRestoredQueue() {
        guard !isRunning, !queuedRequests.isEmpty else { return }
        let req = queuedRequests.removeFirst()
        let idx = conversation.count
        conversation.append(("user", req.userVisible))
        session.messageTimes[idx] = Date()
        if !req.attachmentPaths.isEmpty {
            messageAttachments[idx] = req.attachmentPaths
        }
        saveState()
        renderTranscript()
        startRequest(req)
    }

    private func cleanupStaleSession(_ sid: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sessionsPath = "\(home)/.hermes/sessions/sessions.json"
        if let data = FileManager.default.contents(atPath: sessionsPath),
           let obj = try? JSONSerialization.jsonObject(with: data),
           var root = obj as? [String: Any] {
            var changed = false
            for (key, value) in root {
                guard var entry = value as? [String: Any] else { continue }
                let entrySid = entry["session_id"] as? String
                if key.contains(sid) || entrySid == sid {
                    if entry["active_turn_token"] != nil {
                        entry["active_turn_token"] = NSNull()
                        changed = true
                    }
                    if entry["active_turn_started_at"] != nil {
                        entry["active_turn_started_at"] = NSNull()
                        changed = true
                    }
                    root[key] = entry
                }
            }
            if changed, let out = try? JSONSerialization.data(withJSONObject: root) {
                try? out.write(to: URL(fileURLWithPath: sessionsPath), options: .atomic)
            }
        }
        let db = "\(home)/.hermes/state.db"
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sqlite3"),
              FileManager.default.fileExists(atPath: db) else { return }
        let escaped = sid.replacingOccurrences(of: "'", with: "''")
        let sql = """
        BEGIN;
        UPDATE session_admissions SET status='terminal', outcome='cancelled_by_recovery' WHERE target_session_id='\(escaped)' AND status IN ('queued','started','unknown');
        DELETE FROM session_turn_leases WHERE conversation_id='\(escaped)';
        UPDATE gateway_routing SET entry_json=json_set(entry_json, '$.active_turn_token', NULL, '$.active_turn_started_at', NULL)
          WHERE json_extract(entry_json, '$.session_id')='\(escaped)'
            AND (json_extract(entry_json, '$.active_turn_token') IS NOT NULL OR json_extract(entry_json, '$.active_turn_started_at') IS NOT NULL);
        COMMIT;
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, sql]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    private func saveSnapshot(to path: String) {
        guard let view = panel.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private func saveState(sync: Bool = false) {
        stateSaveTimer?.invalidate()
        stateSaveTimer = nil
        if !suppressUI, let field = inputField {
            session.draft = field.stringValue
            session.pendingAttachments = attachments
        }
        captureCurrentScrollPosition()
        let storedSessions = sessions.map { item -> PersistedSession in
            let pending = item.queuedRequests.map {
                PersistedPending(query: $0.query, userVisible: $0.userVisible, imagePath: $0.imagePath,
                                 attachmentPaths: $0.attachmentPaths.isEmpty ? nil : $0.attachmentPaths,
                                 requestID: $0.requestID)
            }
            let map = Dictionary(uniqueKeysWithValues: item.messageAttachments.map { (String($0.key), $0.value) })
            let acts = item.activities.isEmpty ? nil : Dictionary(uniqueKeysWithValues: item.activities.map { (String($0.key), $0.value) })
            let durations = item.responseDurations.isEmpty ? nil : Dictionary(uniqueKeysWithValues: item.responseDurations.map { (String($0.key), $0.value) })
            let times = item.messageTimes.isEmpty ? nil : Dictionary(uniqueKeysWithValues: item.messageTimes.map { (String($0.key), $0.value.timeIntervalSince1970) })
            return PersistedSession(sessionID: item.sessionID,
                                    conversation: item.conversation.map { [$0.0, $0.1] },
                                    draft: item.draft,
                                    queued: pending.isEmpty ? nil : pending,
                                    attachmentMap: map.isEmpty ? nil : map,
                                    pendingAttachments: item.pendingAttachments.isEmpty ? nil : item.pendingAttachments.map { $0.path },
                                    customTitle: item.customTitle,
                                    remoteHost: item.remoteHost,
                                    activities: acts,
                                    responseDurations: durations,
                                    scrollOffset: item.scrollOffset.map { Double($0) },
                                    scrollAtBottom: item.scrollAtBottom,
                                    messageTimes: times,
                                    replayEpoch: item.replayEpoch,
                                    replaySeq: item.replaySeq,
                                    inputHistory: item.inputHistory.isEmpty ? nil : item.inputHistory)
        }
        let current = session
        let pending = current.queuedRequests.map {
            PersistedPending(query: $0.query, userVisible: $0.userVisible, imagePath: $0.imagePath,
                             attachmentPaths: $0.attachmentPaths.isEmpty ? nil : $0.attachmentPaths,
                             requestID: $0.requestID)
        }
        let map = Dictionary(uniqueKeysWithValues: current.messageAttachments.map { (String($0.key), $0.value) })
        let state = PersistedState(sessionID: current.sessionID,
                                   conversation: current.conversation.map { [$0.0, $0.1] },
                                   draft: current.draft,
                                   queued: pending.isEmpty ? nil : pending,
                                   attachmentMap: map.isEmpty ? nil : map,
                                   sessions: storedSessions,
                                   currentSessionIndex: currentIndex,
                                   pendingAttachments: current.pendingAttachments.isEmpty ? nil : current.pendingAttachments.map { $0.path },
                                   inputHistory: current.inputHistory.isEmpty ? nil : current.inputHistory)
        let url = stateURL
        let backup = backupStateURL
        let writeState = {
            guard let data = try? JSONEncoder().encode(state) else {
                self.logBridgeError("state save failed: encode error")
                return
            }
            // Keep the last good copy so a bad write or a truncated file can be recovered.
            if let existing = try? Data(contentsOf: url), !existing.isEmpty {
                try? existing.write(to: backup, options: .atomic)
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                self.logBridgeError("state save failed: \(error.localizedDescription)")
            }
        }
        if sync {
            stateSaveQueue.sync(execute: writeState)
        } else {
            stateSaveQueue.async(execute: writeState)
        }
    }

    private func applyStatusIcon() {
        guard let button = statusItem.button else { return }
        if let custom = NSImage(contentsOf: customIconURL) {
            custom.size = NSSize(width: 18, height: 18)
            button.image = custom
            button.image?.isTemplate = false
            return
        }
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        if let symbol = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Hermes")?.withSymbolConfiguration(config) {
            symbol.isTemplate = true
            button.image = symbol
        } else {
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Hermes")
            button.image?.isTemplate = true
        }
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.toolTip = "Hermes Bar"
            button.imagePosition = .imageLeft
            button.imageHugsTitle = true
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            applyStatusIcon()
            updateUnreadBadge()
        }
    }

    private func updateUnreadBadge() {
        guard let button = statusItem.button else { return }
        var approvalCount = 0
        var clarifyCount = 0
        var runningCount = 0
        var doneCount = 0
        var stoppedCount = 0
        var errorCount = 0
        var activeQueued = 0
        let inWindow = (panel?.isVisible ?? false) && NSApp.isActive
        for (idx, item) in sessions.enumerated() {
            let hasApproval = !item.pendingApprovals.isEmpty
            let hasClarify = !item.pendingClarifies.isEmpty
            if hasApproval || hasClarify {
                if hasApproval { approvalCount += 1 }
                if hasClarify { clarifyCount += 1 }
            } else if item.isRunning {
                runningCount += 1
                if idx == currentIndex { activeQueued = item.queuedRequests.count }
            } else if item.unreadDone && !inWindow {
                switch item.runState {
                case .done: doneCount += 1
                case .stopped: stoppedCount += 1
                case .failed: errorCount += 1
                default: break
                }
            }
        }
        var parts: [String] = []
        if approvalCount > 0 { parts.append(approvalCount > 1 ? "Approval \(approvalCount)" : "Approval") }
        if clarifyCount > 0 { parts.append(clarifyCount > 1 ? "Clarify \(clarifyCount)" : "Clarify") }
        if runningCount == 1 {
            parts.append(activeQueued > 0 ? "Running +\(activeQueued)" : "Running")
        } else if runningCount > 1 {
            parts.append("Running \(runningCount)")
        }
        if doneCount > 0 { parts.append(doneCount > 1 ? "Done \(doneCount)" : "Done") }
        if stoppedCount > 0 { parts.append(stoppedCount > 1 ? "Stopped \(stoppedCount)" : "Stopped") }
        if errorCount > 0 { parts.append(errorCount > 1 ? "Error \(errorCount)" : "Error") }
        let title = parts.joined(separator: " · ")
        if button.title != title {
            button.title = title
        }
        let toolTip = parts.isEmpty ? "Hermes Bar" : "Hermes: " + parts.joined(separator: ", ")
        if button.toolTip != toolTip {
            button.toolTip = toolTip
        }
    }

    private func buildPanel() {
        let rect = NSRect(x: 0, y: 0, width: 600, height: 390)
        panel = HermesPanel(contentRect: rect,
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered,
                            defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 420, height: 260)
        panel.delegate = self
        panel.title = "Hermes"
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let background = DropBackgroundView()
        background.onFilesDropped = { [weak self] urls in
            self?.attachFiles(urls)
            if let self { self.panel.makeFirstResponder(self.inputField) }
        }
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        let tint = PanelTintView(frame: background.bounds)
        tint.autoresizingMask = [.width, .height]
        tint.wantsLayer = true
        tint.layer?.cornerRadius = 14
        background.addSubview(tint)
        panel.contentView = background

        headerLabel = NSTextField(labelWithString: "Local")
        headerLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerLabel.setContentHuggingPriority(.required, for: .horizontal)

        statusLabel = NSTextField(labelWithString: "Ready")
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        tokLabel = ClickableLabel(frame: .zero)
        tokLabel.stringValue = "Tok 0"
        tokLabel.isEditable = false
        tokLabel.isBordered = false
        tokLabel.drawsBackground = false
        tokLabel.isSelectable = false
        tokLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        tokLabel.textColor = .secondaryLabelColor
        tokLabel.lineBreakMode = .byTruncatingTail
        tokLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        tokLabel.onClick = { [weak self] in self?.showTokenBreakdown() }
        tokLabel.onHover = { [weak self] inside in self?.setHeaderHover("tok", inside: inside) }

        costLabel = NSTextField(labelWithString: "· $0.000")
        costLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        costLabel.textColor = .secondaryLabelColor
        costLabel.lineBreakMode = .byTruncatingTail
        costLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        ctxLabel = ClickableLabel(frame: .zero)
        ctxLabel.stringValue = "· Ctx —"
        ctxLabel.isEditable = false
        ctxLabel.isBordered = false
        ctxLabel.drawsBackground = false
        ctxLabel.isSelectable = false
        ctxLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        ctxLabel.textColor = .secondaryLabelColor
        ctxLabel.lineBreakMode = .byTruncatingTail
        ctxLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        ctxLabel.onClick = { [weak self] in self?.showCtxBreakdown() }
        ctxLabel.onHover = { [weak self] inside in self?.setHeaderHover("ctx", inside: inside) }

        winLabel = ClickableLabel(frame: .zero)
        winLabel.stringValue = "· Win —"
        winLabel.isEditable = false
        winLabel.isBordered = false
        winLabel.drawsBackground = false
        winLabel.isSelectable = false
        winLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        winLabel.textColor = .secondaryLabelColor
        winLabel.lineBreakMode = .byTruncatingTail
        winLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        winLabel.onClick = { [weak self] in self?.showContextBreakdown(anchor: self?.winLabel) }
        winLabel.onHover = { [weak self] inside in self?.setHeaderHover("win", inside: inside) }

        tokenStack = NSStackView(views: [tokLabel, costLabel, ctxLabel, winLabel])
        tokenStack.orientation = .horizontal
        tokenStack.alignment = .centerY
        tokenStack.spacing = 4
        tokenStack.translatesAutoresizingMaskIntoConstraints = false

        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let headerSpacer = NSView()
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let headerStack = NSStackView(views: [headerLabel, statusLabel, headerSpacer, tokenStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.distribution = .fill
        headerStack.spacing = 8
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        tabStack = NSStackView()
        tabStack.orientation = .horizontal
        tabStack.alignment = .centerY
        tabStack.distribution = .fillEqually
        tabStack.spacing = 4
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        tabStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tabStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Horizontal scroll so the tab strip works past the old 9-tab cap: tabs keep a minimum
        // width, and the strip scrolls once they no longer fit.
        tabScroll = TabScrollView()
        tabScroll.drawsBackground = false
        tabScroll.borderType = .noBorder
        tabScroll.hasVerticalScroller = false
        tabScroll.hasHorizontalScroller = false
        tabScroll.autohidesScrollers = true
        tabScroll.verticalScrollElasticity = .none
        tabScroll.horizontalScrollElasticity = .automatic
        tabScroll.translatesAutoresizingMaskIntoConstraints = false
        tabScroll.documentView = tabStack

        addTabButton = NSButton(title: "+", target: self, action: #selector(showNewTabMenu(_:)))
        addTabButton.isBordered = false
        addTabButton.wantsLayer = true
        addTabButton.layer?.cornerRadius = 6
        addTabButton.attributedTitle = NSAttributedString(string: "+", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        addTabButton.toolTip = "New tab: ⌘T L local · ⌘T R remote (SSH)"
        addTabButton.translatesAutoresizingMaskIntoConstraints = false
        addTabButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        addTabButton.heightAnchor.constraint(equalToConstant: 28).isActive = true
        addTabButton.setContentHuggingPriority(.required, for: .horizontal)
        addTabButton.setContentCompressionResistancePriority(.required, for: .horizontal)


        usageLabel = NSTextField(labelWithString: "DeepSeek")
        usageLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        usageLabel.textColor = .secondaryLabelColor
        usageLabel.lineBreakMode = .byTruncatingTail
        usageLabel.translatesAutoresizingMaskIntoConstraints = false
        usageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        transcript = ClickableTextView()
        transcript.delegate = self
        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.drawsBackground = false
        transcript.textColor = .labelColor
        transcript.font = NSFont.systemFont(ofSize: 13)
        transcript.textContainerInset = NSSize(width: 8, height: 8)
        transcript.isAutomaticQuoteSubstitutionEnabled = false
        transcript.isAutomaticDashSubstitutionEnabled = false
        transcript.isHorizontallyResizable = false
        transcript.isVerticallyResizable = true
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        transcript.textContainer?.lineFragmentPadding = 4
        transcript.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        transcript.layoutManager?.allowsNonContiguousLayout = true

        let scroll = NSScrollView()
        transcriptScroll = scroll
        scroll.documentView = transcript
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        suggestionsTable = NSTableView()
        suggestionsTable.headerView = nil
        suggestionsTable.rowHeight = 36
        suggestionsTable.intercellSpacing = NSSize(width: 0, height: 1)
        suggestionsTable.selectionHighlightStyle = .regular
        suggestionsTable.backgroundColor = .clear
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        column.resizingMask = .autoresizingMask
        suggestionsTable.addTableColumn(column)
        suggestionsTable.dataSource = self
        suggestionsTable.delegate = self
        suggestionsTable.target = self
        suggestionsTable.action = #selector(suggestionClicked)

        suggestionsScroll = NSScrollView()
        suggestionsScroll.documentView = suggestionsTable
        suggestionsScroll.hasVerticalScroller = true
        suggestionsScroll.drawsBackground = false
        suggestionsScroll.isHidden = true
        suggestionsScroll.translatesAutoresizingMaskIntoConstraints = false

        attachmentBar = NSStackView()
        attachmentBar.orientation = .horizontal
        attachmentBar.alignment = .centerY
        attachmentBar.spacing = 6
        attachmentBar.isHidden = true
        attachmentBar.translatesAutoresizingMaskIntoConstraints = false



        inputField = ScrollableInputField()
        inputField.placeholderString = "Message Hermes…"
        inputField.font = NSFont.systemFont(ofSize: fontSize)
        inputField.focusRingType = .none
        inputField.bezelStyle = .roundedBezel
        inputField.usesSingleLineMode = false
        inputField.maximumNumberOfLines = 5
        inputField.lineBreakMode = .byWordWrapping
        inputField.cell?.wraps = true
        inputField.cell?.isScrollable = false
        inputField.delegate = self
        inputField.translatesAutoresizingMaskIntoConstraints = false

        sendButton = NSButton(title: "Send", target: self, action: #selector(sendMessage))
        sendButton.bezelStyle = .rounded
        sendButton.keyEquivalent = ""
        sendButton.isHidden = true
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        sendButtonHeight = sendButton.heightAnchor.constraint(equalToConstant: 30)
        sendButtonHeight.isActive = true

        let inputStack = NSStackView(views: [inputField])
        inputStack.orientation = .horizontal
        inputStack.alignment = .bottom
        inputStack.spacing = 6
        inputStack.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(usageLabel)
        background.addSubview(tabScroll)
        background.addSubview(addTabButton)
        background.addSubview(headerStack)
        background.addSubview(scroll)
        background.addSubview(suggestionsScroll)
        background.addSubview(attachmentBar)
        background.addSubview(inputStack)

        NSLayoutConstraint.activate([
            usageLabel.topAnchor.constraint(equalTo: background.topAnchor, constant: 9),
            usageLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            usageLabel.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -14),
            usageLabel.heightAnchor.constraint(equalToConstant: 14),
            tabScroll.topAnchor.constraint(equalTo: background.topAnchor, constant: 34),
            tabScroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            tabScroll.trailingAnchor.constraint(equalTo: addTabButton.leadingAnchor, constant: -4),
            tabScroll.heightAnchor.constraint(equalToConstant: 26),
            tabStack.leadingAnchor.constraint(equalTo: tabScroll.contentView.leadingAnchor),
            tabStack.topAnchor.constraint(equalTo: tabScroll.contentView.topAnchor),
            tabStack.heightAnchor.constraint(equalTo: tabScroll.heightAnchor),
            tabStack.widthAnchor.constraint(equalTo: tabScroll.contentView.widthAnchor),
            addTabButton.centerYAnchor.constraint(equalTo: tabScroll.centerYAnchor),
            addTabButton.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),

            headerStack.topAnchor.constraint(equalTo: tabScroll.bottomAnchor, constant: 4),
            headerStack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            headerStack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: suggestionsScroll.topAnchor, constant: -4),

            suggestionsScroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            suggestionsScroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
            suggestionsScroll.bottomAnchor.constraint(equalTo: attachmentBar.topAnchor, constant: -4),

            attachmentBar.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            attachmentBar.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -14),
            attachmentBar.bottomAnchor.constraint(equalTo: inputStack.topAnchor, constant: -4),

            inputStack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            inputStack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            inputStack.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12),
            inputField.heightAnchor.constraint(equalTo: inputStack.heightAnchor, constant: -2)
        ])
        inputHeight = inputStack.heightAnchor.constraint(equalToConstant: 32)
        inputHeight.isActive = true
        attachmentHeight = attachmentBar.heightAnchor.constraint(equalToConstant: 0)
        attachmentHeight.isActive = true
        suggestionHeight = suggestionsScroll.heightAnchor.constraint(equalToConstant: 0)
        suggestionHeight.isActive = true

        applyFonts()
        if let frame = savedPanelFrame() {
            panel.setFrame(frame, display: false)
        } else {
            positionPanel()
        }
        panelReady = true
    }

    func windowDidResize(_ notification: Notification) {
        savePanelFrame()
        resizeRenderTimer?.invalidate()
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.resizeRenderTimer = nil
            // A narrower panel re-wraps the draft; re-measure the composer after layout so
            // the last wrapped line is not clipped (it used to keep the old height).
            self.panel.layoutIfNeeded()
            self.updateInputHeight()
            self.panel.layoutIfNeeded()
            self.renderTranscript()
        }
        RunLoop.main.add(timer, forMode: .common)
        resizeRenderTimer = timer
    }

    func windowDidMove(_ notification: Notification) {
        savePanelFrame()
    }

    private func applyFonts(renderTranscriptNow: Bool = true) {
        guard headerLabel != nil else { return }
        let regular = NSFont.systemFont(ofSize: fontSize)
        headerLabel.font = NSFont.systemFont(ofSize: max(10, fontSize - 3), weight: .semibold)
        statusLabel.font = regular
        inputField.font = regular
        sendButton.font = regular
        if let table = suggestionsTable {
            table.rowHeight = max(36, fontSize * 2.2)
            table.reloadData()
        }
        updateInputHeight()
        updateAttachmentLabel()
        clearMessageRenderCache()
        if renderTranscriptNow {
            renderTranscript()
        }
    }

    private func positionPanel() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        var x = visible.midX - size.width / 2
        if statusItem != nil, let button = statusItem.button, let window = button.window {
            let frame = window.frame
            x = frame.midX - size.width / 2
        }
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        let y = visible.maxY - size.height - 10
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func installEscapeMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let editor = self?.shortcutEditor, editor.capture(event) { return nil }
            if let self, self.activeApprovalAlert != nil,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let key = event.charactersIgnoringModifiers,
               let number = Int(key), number >= 1, number <= self.activeApprovalButtons.count {
                self.activeApprovalButtons[number - 1].performClick(nil)
                return nil
            }
            if let self, self.panel.isKeyWindow, !self.pendingApprovals.isEmpty,
               self.inputField.currentEditor() != nil,
               self.inputField.stringValue.isEmpty,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let key = event.charactersIgnoringModifiers,
               let number = Int(key), number >= 1, number <= 4 {
                let choices = self.approvalChoices(for: self.pendingApprovals[0])
                if number <= choices.count {
                    self.respondToInlineApproval(choices[number - 1])
                    return nil
                }
            }
            if let self, self.panel.isKeyWindow, !self.pendingClarifies.isEmpty,
               self.inputField.currentEditor() != nil,
               self.inputField.stringValue.isEmpty,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let key = event.charactersIgnoringModifiers,
               let number = Int(key), number >= 1 {
                let choices = self.clarifyChoices(for: self.pendingClarifies[0])
                if number <= choices.count {
                    self.respondToInlineClarify(choices[number - 1])
                    return nil
                }
            }
            if let self, self.tabChordStage > 0, self.panel.isKeyWindow,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let key = event.charactersIgnoringModifiers?.lowercased() {
                if self.handleTabChord(key) { return nil }
            }
            // Zoom the floating image preview with Cmd+= / Cmd+- / Cmd+0 (pinch and
            // double-click also zoom).
            if let preview = self?.imagePreviewPanel, preview.isKeyWindow,
               event.modifierFlags.contains(.command),
               let key = event.charactersIgnoringModifiers?.lowercased() {
                if key == "+" || key == "=" {
                    self?.zoomImagePreview(by: 1.25)
                    return nil
                } else if key == "-" || key == "_" {
                    self?.zoomImagePreview(by: 0.8)
                    return nil
                } else if key == "0" {
                    self?.imagePreviewScrollView?.magnification = 1.0
                    return nil
                }
            }
            // A floating preview window owns Esc / Cmd+W while it is visible.
            if let preview = self?.imagePreviewPanel, preview.isKeyWindow,
               event.keyCode == 53 ||
               (event.modifierFlags.contains(.command) &&
                event.charactersIgnoringModifiers?.lowercased() == "w") {
                preview.close()
                self?.imagePreviewPanel = nil
                self?.imagePreviewScrollView = nil
                if let self, self.panel.isVisible { self.panel.makeKeyAndOrderFront(nil) }
                return nil
            }
            if event.keyCode == 53 {
                // A modal alert (e.g. End Session confirmation) owns Esc itself.
                if NSApp.modalWindow != nil { return event }
                // Let a sheet (e.g. Rename Tab) handle Esc itself to cancel.
                if self?.panel.attachedSheet != nil { return event }
                if self?.panel.isVisible == true {
                    if self?.suggestionsVisible == true {
                        self?.hideSuggestions()
                    } else {
                        self?.hidePanel()
                    }
                    return nil
                }
            }
            if self?.handleShortcutEvent(event) == true { return nil }
            if event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers?.lowercased() == "v",
               self?.panel.isVisible == true,
               self?.panel.isKeyWindow == true {
                let pb = NSPasteboard.general
                if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                    self?.attachFiles(urls)
                    return nil
                }
                if let image = self?.saveClipboardImage() {
                    self?.attachFiles([image])
                    return nil
                }
            }
            return event
        }
    }

    // MARK: - Hotkey / status item

    private var shortcutEditor: ShortcutEditor?
    private var shortcutOverrides: [String: String] = [:]
    private var hotKeyHandlerInstalled = false

    private func loadShortcutOverrides() {
        shortcutOverrides = UserDefaults.standard.dictionary(forKey: "HermesBarShortcuts") as? [String: String] ?? [:]
    }

    /// Effective bindings: built-in defaults with the user's overrides applied.
    private func currentShortcutCombos() -> [ShortcutAction: KeyCombo] {
        var out: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            if let sig = shortcutOverrides[action.rawValue], let combo = KeyCombo(signature: sig) {
                out[action] = combo
            } else {
                out[action] = action.defaultCombo
            }
        }
        return out
    }

    private func combo(for action: ShortcutAction) -> KeyCombo {
        if let sig = shortcutOverrides[action.rawValue], let combo = KeyCombo(signature: sig) {
            return combo
        }
        return action.defaultCombo
    }

    private func saveShortcutOverrides(_ combos: [ShortcutAction: KeyCombo]) {
        var dict: [String: String] = [:]
        for action in ShortcutAction.allCases {
            guard let combo = combos[action], combo != action.defaultCombo else { continue }
            dict[action.rawValue] = combo.signature
        }
        shortcutOverrides = dict
        UserDefaults.standard.set(dict, forKey: "HermesBarShortcuts")
    }

    private func eventMatches(_ action: ShortcutAction, _ event: NSEvent) -> Bool {
        guard let combo = KeyCombo(event: event) else { return false }
        let want = self.combo(for: action)
        if want.key == KeyCombo.digitKey {
            return combo.command == want.command && combo.control == want.control
                && combo.option == want.option && combo.shift == want.shift
                && combo.key.count == 1 && (combo.key.first?.isNumber ?? false)
        }
        return combo == want
    }

    /// Runs the remappable shortcut bound to *event*; true when it consumed the key.
    private func handleShortcutEvent(_ event: NSEvent) -> Bool {
        guard panel.isKeyWindow else { return false }
        for action in ShortcutAction.allCases where eventMatches(action, event) {
            if performShortcut(action, event: event) { return true }
        }
        return false
    }

    private func performShortcut(_ action: ShortcutAction, event: NSEvent) -> Bool {
        switch action {
        case .nextTabControlTab, .nextTabControlArrow:
            guard sessions.count > 1 else { return false }
            switchToSession((currentIndex + 1) % sessions.count)
            return true
        case .prevTabControlTab, .prevTabControlArrow:
            guard sessions.count > 1 else { return false }
            switchToSession((currentIndex - 1 + sessions.count) % sessions.count)
            return true
        case .tabCommandDigits, .tabControlDigits:
            guard let key = KeyCombo(event: event)?.key, let ch = key.first,
                  let digit = ch.wholeNumberValue, digit >= 0, digit <= 9 else { return false }
            // Digits 1–9 pick tabs 1–9; 0 picks the 10th tab.
            let number = digit == 0 ? 10 : digit
            guard number - 1 < sessions.count else { return false }
            switchToSession(number - 1)
            return true
        case .scrollUpHalf, .scrollDownHalf, .scrollUpLine, .scrollDownLine:
            guard (inputField.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return false }
            let half = (transcriptScroll?.contentView.bounds.height ?? 300) * 0.5
            switch action {
            case .scrollUpHalf: scrollTranscript(by: -half)
            case .scrollDownHalf: scrollTranscript(by: half)
            case .scrollUpLine: scrollTranscript(by: -fontSize * 1.6)
            default: scrollTranscript(by: fontSize * 1.6)
            }
            return true
        case .interruptReply:
            guard isRunning else { return false }
            interruptCurrentRequest()
            return true
        case .compressCommand, .compressControl:
            compressCurrentSession()
            return true
        case .selectAllCommand, .selectAllOption:
            selectAllInputText()
            return true
        case .newTabOption:
            newSession()
            return true
        case .newTabChord:
            beginTabChord()
            return true
        case .renameTab, .renameTabOption:
            renameSession(at: currentIndex)
            return true
        case .endSession:
            endSessionAndStartFresh()
            return true
        case .clearTranscript:
            guard !isRunning else { return false }
            clearTranscript()
            return true
        case .closeTab:
            // Cmd+W on a tab: end the session first (it won't be reused), then close the tab.
            closeSession(at: currentIndex)
            return true
        case .copyLastReply:
            copyLastReply()
            return true
        case .increaseFont:
            increaseFont()
            return true
        case .decreaseFont:
            decreaseFont()
            return true
        case .globalHotkey:
            return false
        }
    }

    @objc private func preferencesFromMenu() {
        shortcutEditor = nil
        let editor = ShortcutEditor(current: currentShortcutCombos())
        shortcutEditor = editor
        let alert = NSAlert()
        alert.messageText = "HermesBar Preferences"
        alert.informativeText = "Shortcuts. Click a shortcut, then press the new key combination (Esc cancels). Saving applies immediately. Chord sub-keys (L / R / E / 1–9 after the chord leader), Enter / Shift+Enter, Esc and the digit keys in approval/clarify prompts stay fixed."
        alert.accessoryView = editor.view
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        shortcutEditor = nil
        guard response == .alertFirstButtonReturn else { return }
        saveShortcutOverrides(editor.combos())
        registerHotKey()
    }

    private func registerHotKey() {
        if let existing = hotKeyRef {
            UnregisterEventHotKey(existing)
            hotKeyRef = nil
        }
        let combo = self.combo(for: .globalHotkey)
        guard let code = KeyCombo.keyCodes[combo.key] else { return }
        var modifiers: UInt32 = 0
        if combo.control { modifiers |= UInt32(controlKey) }
        if combo.option { modifiers |= UInt32(optionKey) }
        if combo.command { modifiers |= UInt32(cmdKey) }
        if combo.shift { modifiers |= UInt32(shiftKey) }
        let hotKeyID = EventHotKeyID(signature: 0x48426172, id: 1) // HBar
        RegisterEventHotKey(code, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard !hotKeyHandlerInstalled else { return }
        hotKeyHandlerInstalled = true
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { delegate.togglePanel() }
            return noErr
        }, 1, &eventSpec, selfPtr, &eventHandlerRef)
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(makeMenuItem(panel.isVisible ? "Hide" : "Show", #selector(toggleFromMenu)))
            menu.addItem(makeMenuItem("Preferences…", #selector(preferencesFromMenu)))
            menu.addItem(makeMenuItem("Choose Icon…", #selector(chooseIcon)))
            menu.addItem(makeMenuItem("Reset Icon", #selector(resetIcon)))
            menu.addItem(makeMenuItem("Set Media Storage…", #selector(chooseMediaDirectory)))
            menu.addItem(makeMenuItem("Reset Media Storage", #selector(resetMediaDirectory)))
            let loginItem = makeMenuItem("Launch at Login", #selector(toggleLaunchAtLogin))
            loginItem.state = isLaunchAtLoginEnabled() ? .on : .off
            menu.addItem(loginItem)
            let gatewayItem = makeMenuItem("Use Gateway API (Approvals)", #selector(toggleGatewayMode))
            gatewayItem.state = useGatewayMode ? .on : .off
            menu.addItem(gatewayItem)
            let yoloItem = makeMenuItem("Auto-approve Dangerous Commands", #selector(toggleAutoApprove))
            yoloItem.state = autoApproveCommands ? .on : .off
            menu.addItem(yoloItem)
            menu.addItem(NSMenuItem.separator())
            let cancelLast = makeMenuItem("Cancel Last Queued Message", #selector(cancelLastQueued))
            cancelLast.isEnabled = !queuedRequests.isEmpty
            menu.addItem(cancelLast)
            let cancelAll = makeMenuItem("Cancel All Queued Messages", #selector(cancelAllQueued))
            cancelAll.isEnabled = !queuedRequests.isEmpty
            menu.addItem(cancelAll)
            let injectQueued = makeMenuItem("Inject Queued Message Into Running Turn", #selector(injectQueuedFromMenu))
            injectQueued.isEnabled = !queuedRequests.isEmpty && isRunning
            menu.addItem(injectQueued)
            menu.addItem(NSMenuItem.separator())
            menu.addItem(makeMenuItem("Add SSH Remote Host…", #selector(addRemoteHostFromMenu)))
            menu.addItem(makeMenuItem("Edit SSH Remote Hosts…", #selector(manageRemoteHostsFromMenu)))
            menu.addItem(makeMenuItem("End Session (Keep History)…", #selector(closeCurrentSessionPrompt)))
            menu.addItem(NSMenuItem.separator())
            let restartItem = makeMenuItem("Restart HermesBar", #selector(restartApp))
            menu.addItem(restartItem)
            menu.addItem(makeMenuItem("Quit HermesBar", #selector(quitApp), "q"))
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        togglePanel()
    }

    private func makeMenuItem(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize)
        ])
        return item
    }

    @objc private func toggleFromMenu() { togglePanel() }

    private func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    @objc private func cancelLastQueued() {
        guard let last = queuedRequests.popLast() else { return }
        if let idx = conversation.lastIndex(where: { $0.0 == "user" && $0.1 == last.userVisible }) {
            conversation.remove(at: idx)
            messageAttachments.removeValue(forKey: idx)
            session.removeMessageTime(at: idx)
        }
        updateQueueStatus()
        refreshTabsSoon()
        saveState()
        renderTranscript()
    }

    @objc private func cancelAllQueued() {
        guard !queuedRequests.isEmpty else { return }
        let pending = queuedRequests
        queuedRequests.removeAll()
        for req in pending.reversed() {
            if let idx = conversation.lastIndex(where: { $0.0 == "user" && $0.1 == req.userVisible }) {
                conversation.remove(at: idx)
                messageAttachments.removeValue(forKey: idx)
                session.removeMessageTime(at: idx)
            }
        }
        updateQueueStatus()
        refreshTabsSoon()
        saveState()
        renderTranscript()
    }

    /// Conversation indices of the still-queued user bubbles, oldest first. Queued messages are
    /// appended as "user" rows at the tail while the running reply's bubble sits before them.
    private func queuedConversationIndices() -> [Int] {
        var indices: [Int] = []
        var i = conversation.count - 1
        while i >= 0, indices.count < queuedRequests.count, conversation[i].0 == "user" {
            indices.append(i)
            i -= 1
        }
        return indices.reversed()
    }

    func isQueuedMessage(at index: Int) -> Bool {
        queuedConversationIndices().contains(index)
    }

    /// Right-click withdraw of one queued message: drop it from the queue and the transcript,
    /// shift the per-index side tables, and hand the text back to the composer when it's empty.
    func withdrawQueuedMessage(at index: Int) {
        let indices = queuedConversationIndices()
        guard let pos = indices.firstIndex(of: index), pos < queuedRequests.count else { return }
        let request = queuedRequests.remove(at: pos)
        conversation.remove(at: index)
        session.messageAttachments = shiftIndices(session.messageAttachments, removing: index)
        session.removeMessageTime(at: index)
        session.activities = shiftIndices(session.activities, removing: index)
        session.responseStartedAt = shiftIndices(session.responseStartedAt, removing: index)
        session.responseDurations = shiftIndices(session.responseDurations, removing: index)
        if let a = activeAssistantIndex, a > index { activeAssistantIndex = a - 1 }
        var restored = false
        if request.attachmentPaths.isEmpty,
           inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inputField.stringValue = request.userVisible
            session.draft = request.userVisible
            updateInputHeight()
            restored = true
        }
        updateQueueStatus()
        if !suppressUI {
            statusLabel.stringValue = restored ? "Withdrew queued message — back in the composer"
                                               : "Withdrew queued message"
        }
        refreshTabsSoon()
        saveState()
        renderTranscript()
    }

    private func shiftIndices<T>(_ dict: [Int: T], removing idx: Int) -> [Int: T] {
        var out: [Int: T] = [:]
        for (key, value) in dict where key != idx {
            out[key > idx ? key - 1 : key] = value
        }
        return out
    }

    /// Join the newest queued message to the running turn (gateway session.redirect: aborts only the
    /// in-flight model request, degrades to steer while tools run, rejected when nothing is live —
    /// then the message simply stays queued).
    private func injectQueuedRequest(_ request: PendingRequest) {
        guard isRunning, queuedRequests.contains(where: { $0.requestID == request.requestID }) else { return }
        guard request.attachmentPaths.isEmpty else {
            if !suppressUI { statusLabel.stringValue = "Attachments can't be injected — stays queued" }
            return
        }
        guard nativeBridgeInput != nil else {
            if !suppressUI { statusLabel.stringValue = "Inject needs the gateway bridge — stays queued" }
            return
        }
        injectingRequestID = request.requestID
        writeNativeBridgeCommand(["cmd": "steer", "text": request.query])
    }

    @objc private func injectQueuedFromMenu() {
        guard let last = queuedRequests.last else { return }
        injectQueuedRequest(last)
    }

    private func handleSteerResult(_ event: [String: Any]) {
        guard let rid = injectingRequestID else { return }
        injectingRequestID = nil
        let status = (event["status"] as? String) ?? ""
        if status == "redirected" || status == "queued" {
            if let idx = queuedRequests.firstIndex(where: { $0.requestID == rid }) {
                queuedRequests.remove(at: idx)
            }
            updateQueueStatus()
            if !suppressUI, isRunning { statusLabel.stringValue = "Injected · Replying…" }
            refreshTabsSoon()
            scheduleStateSave()
        } else if !suppressUI {
            statusLabel.stringValue = "Inject rejected — kept queued"
        }
    }

    private func updateQueueStatus() {
        if !suppressUI {
            if isRunning {
                let count = queuedRequests.count
                statusLabel.stringValue = count == 0 ? "Replying…" : "Queued (\(count))"
            } else {
                statusLabel.stringValue = "Ready"
            }
        }
        updateUnreadBadge()
    }

    @objc private func toggleGatewayMode() {
        useGatewayMode.toggle()
        UserDefaults.standard.set(useGatewayMode, forKey: "HermesBarUseGateway")
        statusLabel.stringValue = useGatewayMode ? "Gateway API mode" : "CLI mode"
    }

    @objc private func toggleAutoApprove() {
        autoApproveCommands.toggle()
        UserDefaults.standard.set(autoApproveCommands, forKey: "HermesBarAutoApprove")
        statusLabel.stringValue = autoApproveCommands
            ? "Auto-approve enabled (--yolo)"
            : "Dangerous commands will be denied"
    }

    @objc private func toggleLaunchAtLogin() {
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if service.status == .enabled {
                    try service.unregister()
                    statusLabel.stringValue = "Launch at Login disabled"
                } else {
                    try service.register()
                    statusLabel.stringValue = "Launch at Login enabled"
                }
            } catch {
                statusLabel.stringValue = "Login item: \(error.localizedDescription)"
            }
        } else {
            statusLabel.stringValue = "Launch at Login requires macOS 13+"
        }
    }
    @objc private func quitApp() { NSApp.terminate(nil) }

    @objc private func restartApp() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundle = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"\(bundle)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    @objc private func chooseIcon() {
        let open = NSOpenPanel()
        open.allowedContentTypes = [.image]
        open.allowsMultipleSelection = false
        open.message = "Choose a menu bar icon"
        if open.runModal() == .OK, let url = open.url {
            saveIcon(from: url)
            applyStatusIcon()
        }
    }

    @objc private func resetIcon() {
        try? FileManager.default.removeItem(at: customIconURL)
        applyStatusIcon()
    }

    @objc private func chooseMediaDirectory() {
        let open = NSOpenPanel()
        open.canChooseFiles = false
        open.canChooseDirectories = true
        open.canCreateDirectories = true
        open.allowsMultipleSelection = false
        open.message = "Choose a folder for HermesBar media cache"
        open.prompt = "Choose"
        if open.runModal() == .OK, let url = open.url {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            UserDefaults.standard.set(url.path, forKey: "HermesBarMediaDirectory")
        }
    }

    @objc private func resetMediaDirectory() {
        UserDefaults.standard.removeObject(forKey: "HermesBarMediaDirectory")
    }

    private func saveIcon(from url: URL) {
        guard let img = NSImage(contentsOf: url) else { return }
        let target = NSSize(width: 64, height: 64)
        let out = NSImage(size: target)
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let s = img.size
        let side = min(s.width, s.height)
        let crop = NSRect(x: (s.width - side) / 2, y: (s.height - side) / 2, width: side, height: side)
        img.draw(in: NSRect(origin: .zero, size: target), from: crop, operation: .copy, fraction: 1)
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: customIconURL)
    }

    private var isInputFieldFocused: Bool {
        guard panel.isVisible, panel.isKeyWindow else { return false }
        if let editor = inputField.currentEditor() {
            return panel.firstResponder === editor
        }
        return panel.firstResponder === inputField
    }

    private func selectAllInputText() {
        if inputField.currentEditor() == nil {
            panel.makeFirstResponder(inputField)
        }
        if let editor = inputField.currentEditor() as? NSTextView {
            editor.selectAll(nil)
        }
    }

    private func focusInputField() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(inputField)
        if let editor = inputField.currentEditor() {
            let end = (inputField.stringValue as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
        restoreInputSource()
        scrollTranscriptToBottomIfNeeded()
    }

    private func togglePanel() {
        if panel.isVisible {
            if isInputFieldFocused {
                hidePanel()
            } else {
                focusInputField()
            }
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        lastClipboardChangeCount = NSPasteboard.general.changeCount
        session.unreadDone = false
        if runState != .running {
            runState = .idle
        }
        updateUnreadBadge()
        updateSessionTabs()
        startSessionSyncTimer()
        syncSessionTranscript(session, force: true)
        if let remote = session.remoteHost, !remote.isEmpty {
            probeRemoteSessionsIfNeeded(only: session, minInterval: 15)
        }
        if let recent = lastOtherApp, !recent.isTerminated {
            previousApp = recent
        } else if previousApp == nil {
            let front = NSWorkspace.shared.frontmostApplication
            if front != NSRunningApplication.current {
                previousApp = front
            }
        }
        if let savedID = UserDefaults.standard.string(forKey: "HermesBarLastInputSourceID"),
           let saved = inputSource(withID: savedID) {
            inputSourceToRestore = saved
        } else {
            inputSourceToRestore = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        }
        if savedPanelFrame() == nil {
            positionPanel()
        }
        // Floating only while HermesBar is the active panel; windowDidResignKey drops it back
        // to normal so other apps' windows cover it again.
        panel.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        // Accessory apps can fail to activate (e.g. a browser owns the front space); ordering
        // front regardless still lifts the floating panel above normal windows.
        panel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.inputField.currentEditor() == nil {
                self.panel.makeFirstResponder(self.inputField)
                if let editor = self.inputField.currentEditor() {
                    let end = (self.inputField.stringValue as NSString).length
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            }
            if self.transcriptStaleWhileHidden || (self.transcript.string.isEmpty && !self.conversation.isEmpty) {
                self.renderTranscript()
            }
            self.scrollTranscriptToBottomIfNeeded()
            self.restoreInputSource()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.restoreInputSource()
        }
    }

    private func scrollTranscriptToBottomIfNeeded(retries: Int = 3) {
        guard needsInitialScrollToBottom, let scroll = transcriptScroll, let tc = transcript.textContainer else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        transcript.layoutManager?.ensureLayout(for: tc)
        guard transcript.frame.height > 0 else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.scrollTranscriptToBottomIfNeeded(retries: retries - 1)
                }
            }
            return
        }
        let clip = scroll.contentView
        let maxY = max(0, transcript.frame.height - clip.bounds.height)
        scrollTargetY = maxY
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: maxY))
        scroll.reflectScrolledClipView(clip)
        needsInitialScrollToBottom = false
    }

    private var isComposingInline: Bool {
        (inputField.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    private func currentInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func inputSource(withID id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }

    private func saveCurrentInputSource() {
        if let id = currentInputSourceID() {
            UserDefaults.standard.set(id, forKey: "HermesBarLastInputSourceID")
        }
    }

    private func restoreInputSource() {
        guard let source = inputSourceToRestore, !isComposingInline else { return }
        TISSelectInputSource(source)
    }

    @objc private func workspaceDidActivateApplication(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastOtherApp = app
    }

    private func restorePreviousApp() {
        let target = (lastOtherApp?.isTerminated == false) ? lastOtherApp : previousApp
        guard let app = target, app != NSRunningApplication.current else {
            previousApp = nil
            return
        }
        previousApp = nil
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: app)
            app.activate(options: [.activateAllWindows])
        } else {
            app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Keep floating while an approval sheet is up; otherwise let it sit at normal level.
        if activeApprovalAlert == nil, panel.attachedSheet == nil {
            panel.level = .normal
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if inputField.isEnabled && inputField.currentEditor() == nil {
            panel.makeFirstResponder(inputField)
        }
        restoreInputSource()
        if session.unreadDone {
            session.unreadDone = false
            updateSessionTabs()
        }
        updateUnreadBadge()
    }

    private func hidePanel() {
        saveCurrentInputSource()
        panel.orderOut(nil)
        inputSourceToRestore = nil
        restorePreviousApp()
    }

    func windowWillClose(_ notification: Notification) {
        restorePreviousApp()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if panel.isVisible { saveCurrentInputSource() }
        if isRunning {
            interruptedRequest = true
            if useGatewayMode {
                stopGatewayRunSync()
            } else {
                terminateChildProcess()
            }
            stopWatchdog()
            if let sid = sessionID {
                cleanupStaleSession(sid)
            }
        }
        saveState(sync: true)
        savePanelFrame()
    }

    private func terminateChildProcess() {
        guard let p = process, p.isRunning else { return }
        p.interrupt()
        let deadline = Date().addingTimeInterval(0.8)
        while p.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if p.isRunning {
            let childKill = Process()
            childKill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            childKill.arguments = ["-TERM", "-P", "\(p.processIdentifier)"]
            try? childKill.run()
            childKill.waitUntilExit()
            p.terminate()
        }
    }

    // MARK: - Slash commands

    private func loadSlashCommands() {
        guard let url = Bundle.main.url(forResource: "commands", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let commands = try? JSONDecoder().decode([SlashCommand].self, from: data) else { return }
        slashCommands = commands
    }

    /// A leading `/` is a Hermes command only when the first token is a bare command name
    /// (known command/alias) — absolute paths like `/Users/lysander/bt.log 你看下` are plain
    /// messages and must not be sent to the gateway as slash commands.
    private func looksLikeSlashCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        let firstToken = trimmed.dropFirst().prefix { !$0.isWhitespace }
        let name = String(firstToken)
        guard !name.isEmpty else { return false }
        // Paths have another slash, a dot-extension, a tilde, or exist on disk.
        if name.contains("/") || name.contains("~") || name.contains(".") { return false }
        if FileManager.default.fileExists(atPath: trimmed) { return false }
        let lower = name.lowercased()
        if slashCommands.isEmpty {
            return lower.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
        return slashCommands.contains { cmd in
            cmd.name.lowercased() == lower || cmd.aliases.contains { $0.lowercased() == lower }
        }
    }

    private func updateSuggestions() {
        let text = inputField.stringValue
        guard text.hasPrefix("/"), !text.contains(where: { $0.isWhitespace }) else {
            hideSuggestions()
            return
        }
        let prefix = String(text.dropFirst()).lowercased()
        let matches = slashCommands.filter { cmd in
            if prefix.isEmpty { return true }
            if cmd.name.lowercased().hasPrefix(prefix) { return true }
            return cmd.aliases.contains { $0.lowercased().hasPrefix(prefix) }
        }
        if matches.isEmpty {
            hideSuggestions()
            return
        }
        filteredCommands = matches
        selectedSuggestion = 0
        suggestionsTable.reloadData()
        suggestionsTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        suggestionsTable.scrollRowToVisible(0)
        suggestionsScroll.isHidden = false
        suggestionsVisible = true
        suggestionHeight.constant = 176
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private func hideSuggestions() {
        guard suggestionsVisible || !suggestionsScroll.isHidden else { return }
        suggestionsVisible = false
        suggestionHeight.constant = 0
        suggestionsScroll.isHidden = true
        filteredCommands = []
        suggestionsTable.reloadData()
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private func completeSuggestion() {
        guard suggestionsVisible, selectedSuggestion >= 0, selectedSuggestion < filteredCommands.count else { return }
        let cmd = filteredCommands[selectedSuggestion]
        inputField.stringValue = "/" + cmd.name + " "
        updateInputHeight()
        hideSuggestions()
        panel.makeFirstResponder(inputField)
        if let editor = inputField.currentEditor() {
            editor.selectedRange = NSRange(location: (inputField.stringValue as NSString).length, length: 0)
        }
    }

    private func moveSuggestion(_ delta: Int) {
        guard suggestionsVisible, !filteredCommands.isEmpty else { return }
        let next = min(max(selectedSuggestion + delta, 0), filteredCommands.count - 1)
        selectedSuggestion = next
        suggestionsTable.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        suggestionsTable.scrollRowToVisible(next)
    }

    @objc private func suggestionClicked() {
        let row = suggestionsTable.clickedRow
        guard row >= 0, row < filteredCommands.count else { return }
        selectedSuggestion = row
        completeSuggestion()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredCommands.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < filteredCommands.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("CommandCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            let c = NSTableCellView()
            c.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.identifier = NSUserInterfaceItemIdentifier("commandText")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingTail
            tf.cell?.usesSingleLineMode = true
            c.textField = tf
            c.addSubview(tf)
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor)
            ])
            cell = c
        }
        let cmd = filteredCommands[row]
        let attr = NSMutableAttributedString(
            string: "/" + cmd.name,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
        )
        if !cmd.argsHint.isEmpty {
            attr.append(NSAttributedString(string: " " + cmd.argsHint, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        attr.append(NSAttributedString(string: "  —  " + cmd.description, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor
        ]))
        if !cmd.aliases.isEmpty {
            attr.append(NSAttributedString(string: "  (" + cmd.aliases.map { "/" + $0 }.joined(separator: ", ") + ")", attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]))
        }
        cell.textField?.attributedStringValue = attr
        return cell
    }

    private func scheduleStateSave() {
        stateSaveTimer?.invalidate()
        let timer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
            self?.stateSaveTimer = nil
            self?.saveState()
        }
        RunLoop.main.add(timer, forMode: .common)
        stateSaveTimer = timer
    }

    func controlTextDidChange(_ obj: Notification) {
        lastTypingAt = Date()
        updateSuggestions()
        updateInputHeight()
        // While editing, the field editor owns the live text; inputField.stringValue can lag.
        session.draft = (obj.object as? NSTextView)?.string ?? inputField.stringValue
        scheduleStateSave()
    }

    private func updateInputHeight() {
        guard inputHeight != nil, inputField != nil else { return }
        // Setting NSTextFieldCell.isScrollable = true (the past-5-lines overflow mode) also
        // clears `wraps`, and isScrollable = false does not put it back. Left false, the next
        // field-editor session lays the whole draft out on one clipped line (no wrap). Repair
        // it and restart the live editing session so the current text re-wraps before measuring.
        if inputField.cell?.isScrollable == false, inputField.cell?.wraps == false {
            inputField.cell?.wraps = true
            if let live = inputField.currentEditor() as? NSTextView, !live.hasMarkedText() {
                let sel = live.selectedRange()
                panel.makeFirstResponder(nil)
                panel.makeFirstResponder(inputField)
                (inputField.currentEditor() as? NSTextView)?.setSelectedRange(sel)
            }
        }
        let editor = inputField.currentEditor() as? NSTextView
        let font = (editor?.typingAttributes[.font] as? NSFont) ?? inputField.font ?? NSFont.systemFont(ofSize: fontSize)
        let lineHeight = ceil(("Ag" as NSString).size(withAttributes: [.font: font]).height)
        let minHeight = max(32, lineHeight + 14)
        let maxHeight = min(260, max(120, lineHeight * 5 + 16))
        var needed: CGFloat
        if let editor = editor, let lm = editor.layoutManager, let tc = editor.textContainer {
            // Measure what the layout manager actually laid out: wrapping, hard newlines,
            // IME marked text and a trailing empty line are all included, so the box can
            // never end up one line short (which made the editor scroll and slice the top line).
            lm.ensureLayout(for: tc)
            needed = ceil(lm.usedRect(for: tc).height) + 12
        } else {
            let live = inputField.stringValue
            let sample = live.isEmpty ? " " : live
            let width = max(120, inputField.bounds.width - 12)
            let rect = (sample as NSString).boundingRect(
                with: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            needed = ceil(rect.height) + 12
        }
        let target = min(maxHeight, max(minHeight, needed))
        if abs(inputHeight.constant - target) > 0.5 {
            inputHeight.constant = target
        }
        // Past the five-line cap the box stays put and the field editor scrolls instead. The
        // editor must stay vertically resizable so it grows taller than its private clip view
        // (_NSKeyboardFocusClipView); the wheel handler in ScrollableInputField scrolls that clip.
        let overflow = needed > maxHeight + 0.5
        if overflow {
            if inputField.cell?.isScrollable != true {
                inputField.cell?.isScrollable = true
            }
        } else if inputField.cell?.isScrollable != false || inputField.cell?.wraps != true {
            inputField.cell?.isScrollable = false
            inputField.cell?.wraps = true
        }
        if overflow {
            editor?.isVerticallyResizable = true
        } else if let clip = editor?.superview as? NSClipView, clip.bounds.origin.y != 0 {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))  // text fits again: back to the top
        }
        let buttonHeight = min(40, max(28, target - 2))
        if abs(sendButtonHeight.constant - buttonHeight) > 0.5 {
            sendButtonHeight.constant = buttonHeight
        }
    }

    // MARK: - Actions

    @objc private func clearTranscript() {
        guard !isRunning else { return }
        conversation.removeAll()
        messageAttachments.removeAll()
        messageTimes.removeAll()
        clearMessageRenderCache()
        activeAssistantIndex = nil
        stopRevealTimer()
        revealIndex = nil
        visibleAssistantText = ""
        assistantText = ""
        runState = .idle
        updateUnreadBadge()
        statusLabel.stringValue = "Cleared"
        updateSessionHeader()
        renderTranscript()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    private func syncActiveUIState() {
        if let field = inputField {
            session.draft = field.stringValue
        }
        session.pendingAttachments = attachments
    }

    private func confirmEndSession() -> Bool {
        let alert = NSAlert()
        let topic = (session.customTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        alert.messageText = topic.isEmpty ? "End current session?" : "End session “\(topic)”?"
        alert.informativeText = "History stays in this tab. The next message starts a fresh session with the tab topic as context."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "End Session")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Ctrl+E: end the current gateway session (history kept in this tab), note the event in
    /// the transcript, and rotate the tab onto a fresh session seeded with only the tab topic.
    private func endSessionAndStartFresh() {
        if isRunning {
            statusLabel.stringValue = "Cannot end a running session"
            return
        }
        guard let sidToEnd = sessionID, !sidToEnd.isEmpty else {
            statusLabel.stringValue = "No session to end"
            return
        }
        guard confirmEndSession() else { return }
        finishReveal()
        stopWatchdog()
        let oldSID: String? = sidToEnd
        let topic = (session.customTitle ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        if let sid = oldSID, !sid.isEmpty {
            if let host = session.remoteHost, !host.isEmpty {
                endRemoteSession(sid: sid, host: host)
            } else if sid.hasPrefix("local-") {
                endLocalSession(sid: sid)
            } else if loadGatewayConfig() {
                gatewayRequest(path: "/api/sessions/\(sid)", method: "PATCH", body: ["end_reason": "closed"]) { _ in }
            }
        }
        sessionID = nil
        activeRunID = nil
        queuedRequests.removeAll()
        activeRequest = nil
        activeAssistantIndex = nil
        interruptedRequest = false
        pendingApprovals.removeAll()
        pendingClarifies.removeAll()
        runState = .idle
        session.pendingSeedContext = topic.isEmpty ? nil : Self.topicSeedText(topic)
        let note = topic.isEmpty
            ? "— Session ended · history kept · new session starts on the next message —"
            : "— Session ended · history kept · new session starts on the next message (topic: \(topic)) —"
        conversation.append(("event", note))
        renderTranscript()
        requestTranscriptScrollToEnd()
        statusLabel.stringValue = "New session"
        updateSessionHeader()
        updateSessionTabs()
        updateUnreadBadge()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    /// Local gateway-native (`local-*`) session end through the gateway WS RPC the tab already
    /// uses for turns: bridge `end` → `session.resume` + `session.detach(end_reason=closed)`,
    /// stamped in state.db like the PATCH /api/sessions/<sid> does (that HTTP API needs
    /// API_SERVER_KEY from ~/.hermes/.env and is absent on a laptop running only the gateway).
    private func endLocalSession(sid: String, completion: ((Bool) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: self.hermesPythonPath)
            p.arguments = [self.gatewayBridgeScriptPath, "end", "--session-id", sid, "--command", ""]
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PYTHONPATH"] = "\(home)/.hermes/hermes-agent"
            if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
                env["HERMES_HOME"] = "\(home)/.hermes"
            }
            p.environment = env
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var parsed: [String: Any]?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                    if obj["event"] as? String == "end.result" { parsed = obj; break }
                }
            } catch {
                parsed = nil
            }
            let ok = (parsed?["ok"] as? Bool) ?? false
            if ok {
                self.logBridgeError("local end ok: \(sid) found=\((parsed?["found"] as? Bool) ?? true)")
            } else {
                let err = (parsed?["error"] as? String) ?? "no reply from local bridge"
                self.logBridgeError("local end failed: \(sid) err=\(err)")
                DispatchQueue.main.async { self.statusLabel.stringValue = "End failed: \(err)" }
            }
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    /// Ctrl+E on a remote tab: end the session on the remote gateway. The bridge `end` mode
    /// resumes it for a viewer subscription and sends `session.detach {end_reason}` — the same
    /// viewer close the TUI's /new uses, which stamps `sessions.end_reason` like the local
    /// PATCH /api/sessions/<sid> does (that HTTP API is not reachable from another Mac).
    private func endRemoteSession(sid: String, host: String, completion: ((Bool) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            guard self.ensureRemoteBridge(host: host) else {
                self.logBridgeError("remote end failed: \(host) \(sid) err=cannot reach host")
                DispatchQueue.main.async {
                    self.statusLabel.stringValue = "End failed: cannot reach \(host)"
                    completion?(false)
                }
                return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + self.sshOptions + [host, self.remoteBridgeCommand(
                mode: "end", sid: sid, text: nil, command: nil)]
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var parsed: [String: Any]?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                    if obj["event"] as? String == "end.result" { parsed = obj; break }
                }
            } catch {
                parsed = nil
            }
            let ok = (parsed?["ok"] as? Bool) ?? false
            if ok {
                let found = (parsed?["found"] as? Bool) ?? true
                self.logBridgeError("remote end ok: \(host) \(sid) found=\(found)")
            } else {
                let err = (parsed?["error"] as? String) ?? "no reply from \(host)"
                self.logBridgeError("remote end failed: \(host) \(sid) err=\(err)")
                DispatchQueue.main.async { self.statusLabel.stringValue = "End failed on \(host): \(err)" }
            }
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    // MARK: - Remote (SSH) tabs

    private var remoteHosts: [String] {
        get { UserDefaults.standard.stringArray(forKey: "HermesBarRemoteHosts") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "HermesBarRemoteHosts") }
    }

    private func rememberRemoteHost(_ host: String) {
        var hosts = remoteHosts
        if !hosts.contains(host) {
            hosts.append(host)
            remoteHosts = hosts
        }
        UserDefaults.standard.set(host, forKey: "HermesBarLastRemoteHost")
    }

    private func saveRemoteHosts(_ hosts: [String]) {
        var seen = Set<String>()
        let unique = hosts.filter { seen.insert($0).inserted }
        remoteHosts = unique
        if let host = unique.last {
            UserDefaults.standard.set(host, forKey: "HermesBarLastRemoteHost")
        } else {
            UserDefaults.standard.removeObject(forKey: "HermesBarLastRemoteHost")
        }
    }

    /// Edit the saved SSH host list: rename, remove, reorder or add hosts. New/changed hosts
    /// must pass the same ssh + remote Hermes probe as Add before the list is saved; a single
    /// replaced entry is treated as a rename so open tabs follow the new name.
    @objc private func manageRemoteHostsFromMenu() {
        let hosts = remoteHosts
        let alert = NSAlert()
        alert.messageText = "Edit SSH Remote Hosts"
        alert.informativeText = "Edit a host to rename or change it, click − to remove it, type a new host in a blank row or press ＋. Order here is the ⌘T R 1..9 order. Saving probes new or changed hosts over ssh."
        let editor = RemoteHostEditor(hosts: hosts)
        alert.accessoryView = editor.view
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let proposed = editor.hosts()
        let renames = editor.renames()
        let renameTargets = Set(renames.map { $0.1 })
        let toProbe = proposed.filter { !hosts.contains($0) || renameTargets.contains($0) }
        if let host = toProbe.first, !suppressUI, panel.isVisible { statusLabel.stringValue = "Testing \(host)…" }
        probeRemoteHosts(toProbe) { [weak self] failed in
            guard let self else { return }
            if let failed = failed {
                let fail = NSAlert()
                fail.messageText = "Cannot save remote hosts"
                fail.informativeText = failed
                fail.alertStyle = .warning
                fail.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                _ = fail.runModal()
                return
            }
            self.saveRemoteHosts(proposed)
            self.applyRemoteHostChange(renames: renames, removed: editor.removedHosts())
        }
    }

    private func probeRemoteHosts(_ hosts: [String], completion: @escaping (String?) -> Void) {
        guard let host = hosts.first else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        testRemoteHost(host) { [weak self] ok, detail in
            if ok {
                self?.probeRemoteHosts(Array(hosts.dropFirst()), completion: completion)
            } else {
                completion("\(host): \(detail)")
            }
        }
    }

    /// Renamed rows move their open tabs to the new host name; removed and renamed hosts drop
    /// cached state keyed by the old name.
    private func applyRemoteHostChange(renames: [(String, String)], removed: [String]) {
        for host in removed + renames.map({ $0.0 }) {
            provisionedRemoteHosts.remove(host)
            remoteHomeCache.removeValue(forKey: host)
            remoteMediaFailed = remoteMediaFailed.filter { !$0.hasPrefix(host + "|") }
        }
        guard !renames.isEmpty else { return }
        var touched = false
        for (oldHost, newHost) in renames {
            for item in sessions where item.remoteHost == oldHost {
                item.remoteHost = newHost
                touched = true
            }
        }
        if touched {
            updateSessionHeader()
            updateSessionTabs()
            saveState()
        }
    }

    private var tabChordStage = 0   // 1 = after Cmd+T, 2 = after Cmd+T R
    private var tabChordTimer: Timer?
    private var provisionedRemoteHosts: Set<String> = []

    private func beginTabChord() {
        tabChordStage = 1
        tabChordTimer?.invalidate()
        tabChordTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            self?.tabChordStage = 0
            self?.tabChordTimer = nil
        }
        if !suppressUI { statusLabel.stringValue = "New tab: L local · R remote" }
    }

    private func cancelTabChord() {
        tabChordStage = 0
        tabChordTimer?.invalidate()
        tabChordTimer = nil
    }

    /// Returns true when the key was consumed by the Cmd+T chord.
    private func handleTabChord(_ key: String) -> Bool {
        switch tabChordStage {
        case 1:
            if key == "l" {
                cancelTabChord()
                newSession(remoteHost: nil)
                return true
            }
            if key == "r" {
                let hosts = remoteHosts
                if hosts.isEmpty {
                    cancelTabChord()
                    addRemoteHostFromMenu()
                } else {
                    tabChordStage = 2
                    let list = hosts.prefix(9).enumerated().map { "\($0.offset + 1) \($0.element)" }.joined(separator: "  ·  ")
                    statusLabel.stringValue = "Remote host: " + list + "  ·  A add host  ·  E edit hosts"
                }
                return true
            }
        case 2:
            if key == "a" || key == "+" {
                cancelTabChord()
                addRemoteHostFromMenu()
                return true
            }
            if key == "e" {
                cancelTabChord()
                manageRemoteHostsFromMenu()
                return true
            }
            if let n = Int(key), n >= 1, n <= min(9, remoteHosts.count) {
                let host = remoteHosts[n - 1]
                cancelTabChord()
                newSession(remoteHost: host)
                return true
            }
        default:
            break
        }
        cancelTabChord()
        return false
    }

    @objc private func showNewTabMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let local = NSMenuItem(title: "New Local Tab   ⌘T L", action: #selector(newLocalTabFromMenu), keyEquivalent: "")
        local.target = self
        menu.addItem(local)
        let hosts = remoteHosts
        menu.addItem(.separator())
        let header = NSMenuItem(title: hosts.isEmpty ? "Remote tabs (SSH) — none yet" : "Remote tabs (SSH)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if hosts.isEmpty {
            let add = NSMenuItem(title: "＋ Add SSH Remote Host…", action: #selector(addRemoteHostFromMenu), keyEquivalent: "")
            add.target = self
            menu.addItem(add)
            let edit = NSMenuItem(title: "Edit SSH Remote Hosts…", action: #selector(manageRemoteHostsFromMenu), keyEquivalent: "")
            edit.target = self
            menu.addItem(edit)
        } else {
            for (i, host) in hosts.enumerated() {
                let item = NSMenuItem(title: "New Tab on \(i + 1). \(host)   ⌘T R \(i + 1)", action: #selector(newRemoteTabFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let add = NSMenuItem(title: "＋ Add SSH Remote Host…", action: #selector(addRemoteHostFromMenu), keyEquivalent: "")
            add.target = self
            menu.addItem(add)
            let edit = NSMenuItem(title: "Edit SSH Remote Hosts…", action: #selector(manageRemoteHostsFromMenu), keyEquivalent: "")
            edit.target = self
            menu.addItem(edit)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    @objc private func newLocalTabFromMenu() { newSession(remoteHost: nil) }

    @objc private func newRemoteTabFromMenu(_ sender: NSMenuItem) {
        let hosts = remoteHosts
        guard sender.tag >= 0, sender.tag < hosts.count else { return }
        newSession(remoteHost: hosts[sender.tag])
    }

    @objc private func addRemoteHostFromMenu() {
        let alert = NSAlert()
        alert.messageText = "Add SSH Remote Host"
        alert.informativeText = "Enter the host you use with ssh: a ~/.ssh/config alias (e.g. macos — use one for non-22 ports) or user@host. Key-based ssh must work without a password prompt. After adding, press ⌘T R 1 to open a remote tab."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "user@host or ssh alias"
        field.stringValue = UserDefaults.standard.string(forKey: "HermesBarLastRemoteHost") ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let host = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return }
            if !suppressUI, panel.isVisible { statusLabel.stringValue = "Testing \(host)…" }
            testRemoteHost(host) { [weak self] ok, detail in
                guard let self else { return }
                if ok {
                    self.rememberRemoteHost(host)
                    self.newSession(remoteHost: host)
                } else {
                    let fail = NSAlert()
                    fail.messageText = "Cannot add \(host)"
                    fail.informativeText = detail
                    fail.alertStyle = .warning
                    fail.addButton(withTitle: "OK")
                    NSApp.activate(ignoringOtherApps: true)
                    _ = fail.runModal()
                }
            }
        }
    }

    /// Verify ssh reaches the host and that its Hermes has the gateway WS RPC module before
    /// the host is stored in the persisted list.
    private func testRemoteHost(_ host: String, completion: @escaping (Bool, String) -> Void) {
        let opts = sshOptions
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            let probe = "PYTHONPATH=\"$HOME/.hermes/hermes-agent\" \"$HOME/.hermes/hermes-agent/venv/bin/python\" -c \"import hermes_cli.gateway_client; print('HERMES_OK')\" 2>&1 || true"
            p.arguments = opts + [host, probe]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                DispatchQueue.main.async { completion(false, "Cannot run ssh: \(error.localizedDescription)") }
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                if text.contains("HERMES_OK") {
                    completion(true, "")
                } else if p.terminationStatus == 255 || text.isEmpty {
                    completion(false, "ssh failed: " + (text.isEmpty ? "exit \(p.terminationStatus)" : String(text.suffix(400))))
                } else {
                    completion(false, "ssh works, but the remote Hermes lacks hermes_cli.gateway_client (update Hermes on that host):\n" + String(text.suffix(400)))
                }
            }
        }
    }

    private func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var sshOptions: [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new", "-o", "ServerAliveInterval=15"]
    }

    /// Copy the bridge script to the remote host's ~/.hermes/hermesbar once per launch; the
    /// remote python is the host's own Hermes venv, so the tab behaves like a local one.
    private let remoteBridgeLock = NSLock()

    /// Probe remote tabs (launch, tab switch, panel open) so the header shows offline/busy
    /// before the next send fails. Debounced by *minInterval*; runs off the main thread.
    private func probeRemoteSessionsIfNeeded(only item: SessionStore? = nil, minInterval: TimeInterval = 0) {
        let targets: [SessionStore]
        if let item {
            targets = [item]
        } else {
            targets = sessions.filter { !($0.remoteHost ?? "").isEmpty }
        }
        for (offset, target) in targets.enumerated() {
            guard let host = target.remoteHost, !host.isEmpty, !target.isRunning else { continue }
            if minInterval > 0, let last = target.lastProbeAt, Date().timeIntervalSince(last) < minInterval { continue }
            let delay = (item == nil ? 0.6 : 0.15) + Double(offset) * 1.2
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak target] in
                guard let self, let target, self.sessions.contains(where: { $0 === target }) else { return }
                self.probeRemoteSession(target)
            }
        }
    }

    private func probeRemoteSession(_ item: SessionStore) {
        guard let host = item.remoteHost, !host.isEmpty, !item.probeInFlight, !item.isRunning else { return }
        item.probeInFlight = true
        item.lastProbeAt = Date()
        let sid = item.sessionID ?? ""
        let targetProbe = item
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            guard self.ensureRemoteBridge(host: host) else {
                DispatchQueue.main.async { self.finishRemoteProbe(targetProbe, result: ["ok": false]) }
                return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + self.sshOptions + [host, self.remoteBridgeCommand(
                mode: "probe", sid: sid.isEmpty ? nil : sid, text: nil, command: nil)]
            let out = Pipe()
            let errPipe = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = errPipe
            var parsed: [String: Any]?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                    if obj["event"] as? String == "probe.result" {
                        parsed = obj
                        break
                    }
                }
            } catch {
                parsed = nil
            }
            let result = parsed ?? ["ok": false]
            DispatchQueue.main.async { self.finishRemoteProbe(targetProbe, result: result) }
        }
    }

    private func finishRemoteProbe(_ item: SessionStore, result: [String: Any]) {
        item.probeInFlight = false
        guard sessions.contains(where: { $0 === item }) else { return }
        let ok = (result["ok"] as? Bool) ?? false
        if ok {
            item.remoteOffline = false
            let running = (result["running"] as? Bool) ?? false
            item.remoteBusy = running && !item.isRunning
            if let epoch = result["replay_epoch"] as? String, !epoch.isEmpty { item.replayEpoch = epoch }
            if let seq = result["last_sequence"] as? NSNumber { item.replaySeq = seq.intValue }
        } else {
            item.remoteOffline = true
            item.remoteBusy = false
        }
        if sessions.indices.contains(currentIndex), sessions[currentIndex] === item {
            updateSessionHeader()
        }
        updateSessionTabs()
        updateUnreadBadge()
        scheduleStateSave()
    }

    // MARK: - Same-title continuation on a remote host (approach A: host state.json)

    /// A fresh remote tab renamed to the title of a tab that already exists on its host
    /// continues that session: the host HermesBar's own `state.json` maps `customTitle` →
    /// `sessionID` (bridge mode `tabs`), and the stored transcript is imported
    /// (bridge mode `history`) so the tab shows the history before the next message resumes it.
    /// Titles that can be continued on `host` (bridge `tabs`: its open HermesBar tabs plus
    /// titles remembered for closed ones). Cached 60 s so Tab completes without waiting on ssh.
    private func loadRemoteTabTitles(host: String, completion: @escaping ([String]) -> Void) {
        if let cached = remoteTabTitlesCache[host], Date().timeIntervalSince(cached.at) < 60 {
            completion(cached.titles)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.ensureRemoteBridge(host: host) else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            var titles: [String] = []
            for obj in self.remoteBridgeEvents(host: host, mode: "tabs", sid: nil, timeout: 15)
            where obj["event"] as? String == "tabs.list" {
                titles = (obj["tabs"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
                break
            }
            DispatchQueue.main.async {
                if !titles.isEmpty { self.remoteTabTitlesCache[host] = (titles, Date()) }
                completion(titles)
            }
        }
    }

    private func attachRemoteByTitle(index: Int) {
        guard index >= 0, index < sessions.count else { return }
        let target = sessions[index]
        guard let host = target.remoteHost, !host.isEmpty, !target.titleAttachInFlight else { return }
        guard (target.sessionID ?? "").isEmpty, target.conversation.isEmpty,
              let title = target.customTitle, !title.isEmpty else { return }
        target.titleAttachInFlight = true
        if sessions.indices.contains(currentIndex), sessions[currentIndex] === target, !suppressUI {
            statusLabel.stringValue = "Looking up remote tab · \(title)"
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.ensureRemoteBridge(host: host) else {
                DispatchQueue.main.async { target.titleAttachInFlight = false }
                return
            }
            var matchSid: String?
            for obj in self.remoteBridgeEvents(host: host, mode: "tabs", sid: nil, timeout: 20)
            where obj["event"] as? String == "tabs.list" {
                let tabs = obj["tabs"] as? [[String: Any]] ?? []
                matchSid = tabs.first { ($0["title"] as? String) == title }?["session_id"] as? String
                break
            }
            guard let sid = matchSid, !sid.isEmpty else {
                DispatchQueue.main.async {
                    target.titleAttachInFlight = false
                    if self.sessions.indices.contains(self.currentIndex),
                       self.sessions[self.currentIndex] === target, !self.suppressUI {
                        self.statusLabel.stringValue = "No remote tab named \(title)"
                    }
                }
                return
            }
            let events = self.remoteBridgeEvents(host: host, mode: "history", sid: sid, timeout: 30)
            DispatchQueue.main.async {
                target.titleAttachInFlight = false
                self.applyRemoteHistory(target: target, sid: sid, events: events, title: title)
            }
        }
    }

    /// Run one bridge mode over ssh and parse its JSON lines. Blocking — call off the main thread.
    private func remoteBridgeEvents(host: String, mode: String, sid: String?, timeout: TimeInterval) -> [[String: Any]] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-T"] + sshOptions + [host, remoteBridgeCommand(mode: mode, sid: sid, text: nil, command: nil)]
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return []
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            if p.isRunning { p.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var events: [[String: Any]] = []
        for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
            if let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                events.append(obj)
            }
        }
        return events
    }

    /// Apply the imported transcript to the tab: sessionID + conversation + times + replay cursor,
    /// so the next message resumes that host session through the normal remote bridge path.
    private func applyRemoteHistory(target: SessionStore, sid: String, events: [[String: Any]], title: String) {
        guard sessions.contains(where: { $0 === target }) else { return }
        guard (target.sessionID ?? "").isEmpty, target.conversation.isEmpty else { return }
        var epoch: String?
        var seq: Int?
        var running = false
        var imported: [(String, String)] = []
        var times: [Int: Date] = [:]
        var errorText: String?
        for obj in events {
            switch obj["event"] as? String {
            case "history.begin":
                if let e = obj["replay_epoch"] as? String, !e.isEmpty { epoch = e }
                if let n = obj["last_sequence"] as? NSNumber { seq = n.intValue }
                running = (obj["running"] as? Bool) ?? false
            case "history.messages":
                for m in obj["messages"] as? [[String: Any]] ?? [] {
                    guard let role = m["role"] as? String, let text = m["text"] as? String, !text.isEmpty else { continue }
                    imported.append((role, text))
                    var ts = (m["timestamp"] as? NSNumber)?.doubleValue ?? 0
                    if ts > 1_000_000_000_000 { ts /= 1000 }   // milliseconds guard
                    if ts > 0 { times[imported.count - 1] = Date(timeIntervalSince1970: ts) }
                }
            case "history.error":
                errorText = (obj["error"] as? String) ?? "history failed"
            default:
                break
            }
        }
        guard errorText == nil, !imported.isEmpty else {
            if sessions.indices.contains(currentIndex), sessions[currentIndex] === target, !suppressUI {
                statusLabel.stringValue = errorText.map { "Continue failed: \($0)" } ?? "Remote session is empty"
            }
            return
        }
        target.sessionID = sid
        target.conversation = imported
        target.messageTimes = times
        if let epoch { target.replayEpoch = epoch }
        if let seq { target.replaySeq = seq }
        if running { target.remoteBusy = true }
        target.remoteOffline = false
        if sessions.indices.contains(currentIndex), sessions[currentIndex] === target {
            renderTranscript()
            requestTranscriptScrollToEnd()
            updateSessionHeader()
            if !suppressUI {
                statusLabel.stringValue = running
                    ? "Continued remote tab · \(title) · \(imported.count) msgs (turn running on host)"
                    : "Continued remote tab · \(title) · \(imported.count) msgs"
            }
        }
        updateSessionTabs()
        scheduleStateSave()
    }

    private func ensureRemoteBridge(host: String) -> Bool {
        remoteBridgeLock.lock()
        defer { remoteBridgeLock.unlock() }
        if provisionedRemoteHosts.contains(host) { return true }
        let local = gatewayBridgeScriptPath
        guard FileManager.default.fileExists(atPath: local) else { return false }
        func run(_ exe: String, _ args: [String]) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        guard run("/usr/bin/ssh", sshOptions + [host, "mkdir -p \"$HOME/.hermes/hermesbar\""]) else { return false }
        guard run("/usr/bin/scp", ["-q"] + sshOptions + [local, "\(host):.hermes/hermesbar/hermes_gateway_bridge.py"]) else { return false }
        provisionedRemoteHosts.insert(host)
        return true
    }

    /// Command string for running the bridge through ssh on the remote host.
    private func remoteBridgeCommand(mode: String, sid: String?, text: String?, command: String?,
                                     inputID: String? = nil, reattach: Bool = false,
                                     attachOnly: Bool = false) -> String {
        var parts = [
            "PYTHONPATH=\"$HOME/.hermes/hermes-agent\"",
            "HERMES_HOME=\"$HOME/.hermes\"",
            "HERMESBAR_TURN_HINT=" + shellQuoted(Self.absolutePathHint),
            "\"$HOME/.hermes/hermes-agent/venv/bin/python\"",
            "\"$HOME/.hermes/hermesbar/hermes_gateway_bridge.py\"",
            mode,
        ]
        if let sid = sid, !sid.isEmpty {
            parts += ["--session-id", shellQuoted(sid)]
        }
        if mode == "run" {
            // Prompt is written as one JSON line to stdin (no argv limit, not visible in ps);
            // the stable input id makes a retry replay the admission instead of re-running it.
            if let inputID, !inputID.isEmpty {
                parts += ["--input-id", shellQuoted(inputID)]
            }
            if reattach {
                parts += ["--reattach"]
                if let epoch = session.replayEpoch, !epoch.isEmpty {
                    parts += ["--replay-epoch", shellQuoted(epoch)]
                }
                if let seq = session.replaySeq {
                    parts += ["--last-sequence", String(seq)]
                }
            }
            if attachOnly { parts += ["--attach-only"] }
            parts += ["--prompt-stdin"]
        } else if mode == "remember" {
            parts += ["--title", shellQuoted(command ?? "")]
        } else {
            parts += ["--command", shellQuoted(command ?? "")]
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Remote media (origin tracking + transfer)

    private var remoteHomeCache: [String: String] = [:]
    private var remoteMediaLoading: Set<String> = []
    private var remoteMediaFailed: Set<String> = []
    /// Deferred click action for a remote file that is still being fetched ("preview"/"open").
    private var remoteMediaWanted: [String: (action: String, title: String)] = [:]

    /// Files pulled from a remote host's Hermes are cached under media/remote/<host>/ so they
    /// never mix with the local Hermes media archive (category folders in media/).
    private func ensureWritableDirectory(_ dir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let probe = dir.appendingPathComponent(".write-probe-\(UUID().uuidString)")
            try Data().write(to: probe, options: .atomic)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    /// Base folder for fetched remote media. Uses <media library>/remote when it is writable;
    /// otherwise falls back to the user caches dir so a missing/unmounted custom media volume
    /// does not silently break remote image previews.
    private var remoteMediaRootURL: URL {
        let preferred = mediaDirectoryURL.appendingPathComponent("remote", isDirectory: true)
        if ensureWritableDirectory(preferred) { return preferred }
        let fallback = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesBar/remote", isDirectory: true)
        _ = ensureWritableDirectory(fallback)
        return fallback
    }

    private func remoteMediaDirectory(host: String) -> URL {
        let safe = host.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let dir = remoteMediaRootURL.appendingPathComponent(safe, isDirectory: true)
        _ = ensureWritableDirectory(dir)
        return dir
    }

    private func shortPathHash(_ path: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for b in path.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        return String(format: "%08llx", hash & 0xffffffff)
    }

    /// Where a file path printed in the transcript lives for the current tab. In a remote tab
    /// only paths under the local media library are local copies: `media/remote/<host>/`
    /// (fetched for in-app preview) and the category folders (archived outgoing attachments).
    /// Everything else belongs to the SSH host, regardless of whether a same-named file exists
    /// on this Mac. Local tabs stay plain local.
    private enum FileLinkOrigin { case localFile, remoteHost(String) }

    private func fileLinkOrigin(_ path: String) -> FileLinkOrigin {
        guard let host = session.remoteHost, !host.isEmpty else { return .localFile }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let library = mediaDirectoryURL.standardizedFileURL.path + "/"
        if std.hasPrefix(library) { return .localFile }
        let remoteCache = remoteMediaRootURL.standardizedFileURL.path + "/"
        if std.hasPrefix(remoteCache) { return .localFile }
        return .remoteHost(host)
    }

    private func remoteMediaCacheURL(host: String, path: String) -> URL {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return remoteMediaDirectory(host: host).appendingPathComponent(shortPathHash(path) + "-" + name)
    }

    /// Shell-quoted path for a remote command; a leading ~/ expands via the host's $HOME.
    private func remoteShellPath(_ path: String) -> String {
        if path.hasPrefix("~/") {
            let rest = String(path.dropFirst(2))
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$")
                .replacingOccurrences(of: "`", with: "\\`")
            return "\"$HOME\"/\"" + rest + "\""
        }
        return shellQuoted(path)
    }

    /// Suffix telling where a rendered media item came from; only remote tabs need it (local
    /// tabs are local by definition).
    private func mediaOriginSuffix(isRemoteCopy: Bool) -> String {
        guard let host = session.remoteHost, !host.isEmpty else { return "" }
        return isRemoteCopy ? " · remote [\(host)]" : " · local"
    }

    /// Resolve a media path mentioned by the current tab: existing local files are used as-is;
    /// in a remote tab a path that only exists on the SSH host is fetched once into
    /// media/remote/<host>/ and the cached copy is returned on later renders.
    private func resolveMediaPath(_ raw: String) -> (path: String, isRemoteCopy: Bool)? {
        guard let local = normalizedLocalPath(raw) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.hasPrefix("/") && !trimmed.hasPrefix("~") && !trimmed.hasPrefix("file://") {
            // Relative paths without a shell-expandable root are not remote file paths.
            return FileManager.default.fileExists(atPath: local) ? (local, false) : nil
        }
        if case .remoteHost(let host) = fileLinkOrigin(local) {
            let cached = remoteMediaCacheURL(host: host, path: local)
            if FileManager.default.fileExists(atPath: cached.path) { return (cached.path, true) }
            // Keep ~/ as-is so the remote shell expands it against the host's own $HOME.
            var remoteSpec = trimmed
            if remoteSpec.hasPrefix("file://"), let url = URL(string: remoteSpec) { remoteSpec = url.path }
            fetchRemoteMedia(host: host, remotePath: remoteSpec, to: cached)
            return nil
        }
        return FileManager.default.fileExists(atPath: local) ? (local, false) : nil
    }

    private func fetchRemoteMedia(host: String, remotePath: String, to cacheURL: URL) {
        let key = "\(host)|\(cacheURL.lastPathComponent)"
        guard !remoteMediaLoading.contains(key), !remoteMediaFailed.contains(key) else { return }
        remoteMediaLoading.insert(key)
        let opts = sshOptions
        let cmd = "cat -- " + remoteShellPath(remotePath)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + opts + [host, cmd]
            p.standardInput = FileHandle.nullDevice
            let out = Pipe()
            let errPipe = Pipe()
            p.standardOutput = out
            p.standardError = errPipe
            var ok = false
            var bytes = 0
            var errText = ""
            var writeError = ""
            do {
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let e = try? errPipe.fileHandleForReading.readToEnd(), let s = String(data: e, encoding: .utf8) {
                    errText = s.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                bytes = data.count
                if p.terminationStatus == 0, !data.isEmpty {
                    let part = cacheURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(cacheURL.lastPathComponent).part")
                    do {
                        try data.write(to: part, options: .atomic)
                        try? FileManager.default.removeItem(at: cacheURL)
                        try FileManager.default.moveItem(at: part, to: cacheURL)
                        ok = FileManager.default.fileExists(atPath: cacheURL.path)
                        if !ok { writeError = "moved file missing" }
                    } catch {
                        writeError = error.localizedDescription
                    }
                } else if p.terminationStatus != 0 {
                    writeError = "exit \(p.terminationStatus)"
                } else {
                    writeError = "empty output"
                }
            } catch {
                writeError = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.remoteMediaLoading.remove(key)
                let host = key.split(separator: "|", maxSplits: 1).first.map(String.init) ?? host
                let wanted = self.remoteMediaWanted.removeValue(forKey: key)
                let display = wanted?.title ?? String(cacheURL.lastPathComponent.split(separator: "-", maxSplits: 1).last ?? "")
                if !ok {
                    self.remoteMediaFailed.insert(key)
                    self.logBridgeError("remote fetch failed: \(host) \(remotePath) bytes=\(bytes) reason=\(writeError) err=\(errText.suffix(200)) cache=\(cacheURL.path)")
                    if !self.isRunning {
                        self.statusLabel.stringValue = "Cannot fetch \(display) from \(host) — click again to retry"
                    }
                } else {
                    self.logBridgeError("remote fetch ok: \(host) \(remotePath) bytes=\(bytes) cache=\(cacheURL.path)")
                    // A freshly fetched file replaced the cached one: drop decoded image
                    // caches so thumbnails re-render from the new bytes.
                    self.localImageCache.removeAllObjects()
                    if let wanted {
                        if wanted.action == "preview" {
                            if self.loadLocalImage(cacheURL.path) != nil {
                                NSWorkspace.shared.open(cacheURL)
                                if !self.isRunning { self.statusLabel.stringValue = "Opened \(wanted.title) from remote [\(host)]" }
                            } else if !self.isRunning {
                                self.statusLabel.stringValue = "Fetched \(wanted.title) but cannot decode it as an image"
                            }
                        } else if wanted.action == "open" {
                            NSWorkspace.shared.open(cacheURL)
                        } else if wanted.action == "copy" {
                            copyURLFileToPasteboard(cacheURL)
                            if !self.isRunning { self.statusLabel.stringValue = "Copied \(wanted.title) from \(host)" }
                        }
                    }
                }
                self.clearMessageRenderCache()
                self.renderTranscript()
            }
        }
    }

    private var remoteKindCache: [String: Bool] = [:]

    /// Right-click menu helper: is this link a remote-host path, and is it a directory?
    /// Remote kind is checked with `ssh test -d` (2 s connect timeout) and cached per path.
    func linkTargetInfo(_ url: URL) -> (isRemote: Bool, isDirectory: Bool) {
        let path = url.path
        if case .remoteHost(let host) = fileLinkOrigin(path) {
            return (true, remotePathIsDirectory(path, host: host))
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return (false, exists && isDir.boolValue)
    }

    private func remotePathIsDirectory(_ path: String, host: String) -> Bool {
        let key = "\(host)|\(path)"
        if let cached = remoteKindCache[key] { return cached }
        if path.hasSuffix("/") {
            remoteKindCache[key] = true
            return true
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=2",
                       "-o", "StrictHostKeyChecking=accept-new", host,
                       "test -d -- " + remoteShellPath(path)]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        var isDir = false
        do {
            try p.run()
            p.waitUntilExit()
            isDir = p.terminationStatus == 0
        } catch {
            isDir = false
        }
        remoteKindCache[key] = isDir
        return isDir
    }

    /// Copy a whole remote directory to the local media cache (tar stream over ssh) and put the
    /// local folder URL on the pasteboard.
    private func copyRemoteFolderToLocal(host: String, remotePath: String) {
        guard let local = normalizedLocalPath(remotePath) else { return }
        let ns = local as NSString
        let name = ns.lastPathComponent
        guard !name.isEmpty, name != "/" else { return }
        let safeHost = host.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let base = remoteMediaRootURL
            .appendingPathComponent(safeHost, isDirectory: true)
            .appendingPathComponent("folders", isDirectory: true)
        let dest = base.appendingPathComponent(name, isDirectory: true)
        if !isRunning { statusLabel.stringValue = "Copying folder \(name) from \(host)…" }
        logBridgeError("copy remote folder: \(remotePath) host=\(host)")
        let opts = sshOptions
        let parentPath = ns.deletingLastPathComponent
        let remoteCmd = "tar -cf - -C " + remoteShellPath(parentPath) + " " + shellQuoted(name)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let tmpParent = base.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
            let extract = tmpParent.appendingPathComponent(name, isDirectory: true)
            var ok = false
            var errText = ""
            do {
                try FileManager.default.createDirectory(at: tmpParent, withIntermediateDirectories: true)
                let sshP = Process()
                sshP.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                sshP.arguments = ["-T"] + opts + [host, remoteCmd]
                sshP.standardInput = FileHandle.nullDevice
                let pipe = Pipe()
                sshP.standardOutput = pipe
                let errPipe = Pipe()
                sshP.standardError = errPipe
                let tarP = Process()
                tarP.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                tarP.arguments = ["-xf", "-", "-C", tmpParent.path]
                tarP.standardInput = pipe
                tarP.standardError = errPipe
                try sshP.run()
                try tarP.run()
                sshP.waitUntilExit()
                tarP.waitUntilExit()
                if let e = try? errPipe.fileHandleForReading.readToEnd(), let text = String(data: e, encoding: .utf8) {
                    errText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                ok = sshP.terminationStatus == 0 && tarP.terminationStatus == 0
                    && FileManager.default.fileExists(atPath: extract.path)
                if ok {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: extract, to: dest)
                }
            } catch {
                ok = false
            }
            try? FileManager.default.removeItem(at: tmpParent)
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    copyURLFileToPasteboard(dest)
                    if !self.isRunning { self.statusLabel.stringValue = "Copied folder \(name) from \(host)" }
                    self.logBridgeError("copy remote folder ok: \(host) \(remotePath) -> \(dest.path)")
                } else {
                    if !self.isRunning { self.statusLabel.stringValue = "Cannot copy folder \(name) from \(host) — try again" }
                    self.logBridgeError("copy remote folder failed: \(host) \(remotePath) \(errText.suffix(160))")
                }
            }
        }
    }

    /// "Copy File" / "Copy Folder" for a transcript file link. Local items go straight to the
    /// pasteboard; a remote-tab path is fetched over ssh into the local cache first (a file via
    /// `cat`, a directory via a tar stream), then the local copy is put on the pasteboard so
    /// Finder can paste it.
    func copyFileLink(_ url: URL) {
        let path = url.path
        if case .remoteHost(let host) = fileLinkOrigin(path) {
            if remotePathIsDirectory(path, host: host) {
                copyRemoteFolderToLocal(host: host, remotePath: path)
                return
            }
            guard let local = normalizedLocalPath(path) else { return }
            let cacheURL = remoteMediaCacheURL(host: host, path: local)
            let name = url.lastPathComponent
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                copyURLFileToPasteboard(cacheURL)
                if !isRunning { statusLabel.stringValue = "Copied \(name) from \(host)" }
                return
            }
            let mediaKey = "\(host)|\(cacheURL.lastPathComponent)"
            remoteMediaFailed.remove(mediaKey)
            remoteMediaWanted[mediaKey] = ("copy", name)
            if !isRunning { statusLabel.stringValue = "Copying \(name) from \(host)…" }
            logBridgeError("copy remote file: \(path) host=\(host)")
            _ = resolveMediaPath(path)
            return
        }
        copyURLFileToPasteboard(url)
    }

    private func remoteHome(_ host: String) -> String? {
        if let cached = remoteHomeCache[host] { return cached }
        guard let out = runSSHCapture(host: host, command: "printf %s \"$HOME\""),
              !out.isEmpty else { return nil }
        remoteHomeCache[host] = out
        return out
    }

    private func runSSHCapture(host: String, command: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-T"] + sshOptions + [host, command]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func runSSH(host: String, command: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-T"] + sshOptions + [host, command]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Copy an outgoing attachment to the remote host's HermesBar incoming folder and return
    /// its absolute path there (the prompt's Attachments list must point at files that exist
    /// on the host running Hermes).
    private func uploadAttachmentToRemote(_ url: URL, host: String) -> String? {
        guard let home = remoteHome(host) else { return nil }
        let raw = url.lastPathComponent.map { $0.isWhitespace ? "_" : String($0) }.joined()
        let name = String(UUID().uuidString.prefix(8)) + "-" + raw
        let dir = home + "/.hermes/hermesbar/incoming"
        guard runSSH(host: host, command: "mkdir -p " + shellQuoted(dir)) else { return nil }
        let dest = dir + "/" + name
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
        p.arguments = ["-q"] + sshOptions + [url.path, host + ":" + dest]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? dest : nil
    }

    @objc private func newSession() {
        newSession(remoteHost: nil)
    }

    private func newSession(remoteHost: String?) {
        if isRunning {
            // A running tab must not block creating a new one: the run keeps going in
            // the background. Append an empty tab and switch to it the normal way
            // (switchToSession handles finishing the reveal and watchdog handoff).
            sessions.append(SessionStore(remoteHost: remoteHost))
            switchToSession(sessions.count - 1)
            if let host = remoteHost, !suppressUI { statusLabel.stringValue = "New remote chat · \(host)" }
            return
        }
        syncActiveUIState()
        if !conversation.isEmpty || !queuedRequests.isEmpty {
            finishReveal()
            stopWatchdog()
            sessions.append(SessionStore(remoteHost: remoteHost))
            currentIndex = sessions.count - 1
            session.unreadDone = false
            clearMessageRenderCache()
        } else {
            sessionID = nil
            session.remoteHost = remoteHost
            conversation.removeAll()
            messageAttachments.removeAll()
            messageTimes.removeAll()
            clearMessageRenderCache()
            stopRevealTimer()
            revealIndex = nil
            visibleAssistantText = ""
            assistantText = ""
            runState = .idle
            queuedRequests.removeAll()
            activeRequest = nil
            activeAssistantIndex = nil
            interruptedRequest = false
        }
        attachments.removeAll()
        updateAttachmentLabel()
        inputField.stringValue = ""
        updateInputHeight()
        hideSuggestions()
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        statusLabel.stringValue = remoteHost.map { "New remote chat · \($0)" } ?? "New chat"
        updateSessionHeader()
        renderTranscript()
        updateUnreadBadge()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    @objc private func closeCurrentSessionPrompt() {
        closeSession(at: currentIndex)
    }

    private func closeSession(at index: Int) {
        guard index >= 0, index < sessions.count else { return }
        if index != currentIndex {
            switchToSession(index)
        }
        guard !isRunning else {
            statusLabel.stringValue = "Cannot end a running session"
            return
        }
        guard let sid = sessionID, !sid.isEmpty else {
            closeCurrentSession()   // tab never had a session: nothing to end
            return
        }
        let target = session
        let host = (target.remoteHost?.isEmpty == false) ? target.remoteHost : nil
        let alert = NSAlert()
        alert.messageText = "Close This Tab?"
        alert.informativeText = "Close Tab Only leaves the session alive on \(host ?? "the gateway") — history stays and a later tab renamed to this title continues it.\nEnd Session marks the session ended (history stays saved).\n\(sid)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.buttons[0].isHidden = true
        alert.buttons[0].keyEquivalent = ""
        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.distribution = .fillEqually
        let options: [(String, String)] = [
            ("close", "Close Tab Only"),
            ("end", "End Session & Close"),
            ("cancel", "Cancel"),
        ]
        for (i, opt) in options.enumerated() {
            let button = NSButton(title: opt.1, target: self, action: #selector(closeTabAlertButtonClicked(_:)))
            button.bezelStyle = .rounded
            button.font = NSFont.systemFont(ofSize: 12)
            button.tag = i
            if opt.0 == "cancel" { button.keyEquivalent = "\u{1b}" }
            buttonStack.addArrangedSubview(button)
        }
        buttonStack.frame = NSRect(x: 0, y: 0, width: 532, height: 28)
        alert.accessoryView = buttonStack
        closeTabAlert = alert
        closeTabChoice = nil
        let finish: (String) -> Void = { [weak self] choice in
            guard let self else { return }
            self.closeTabAlert = nil
            self.closeTabChoice = nil
            switch choice {
            case "close":
                self.closeTabKeepingSession(target)
            case "end":
                self.deleteGatewaySession(id: sid, target: target)
            default:
                break
            }
        }
        if panel.isVisible {
            alert.beginSheetModal(for: panel) { [weak self] _ in
                guard let self, self.closeTabAlert === alert else { return }
                finish(self.closeTabChoice ?? "cancel")
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            _ = alert.runModal()
            guard closeTabAlert === alert else { return }
            finish(closeTabChoice ?? "cancel")
        }
    }

    @objc private func closeTabAlertButtonClicked(_ sender: NSButton) {
        guard let alert = closeTabAlert else { return }
        let index = sender.tag
        let choices = ["close", "end", "cancel"]
        guard index >= 0, index < choices.count else { return }
        closeTabChoice = choices[index]
        let window = alert.window
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: .alertFirstButtonReturn)
        } else {
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
    }

    /// "Close Tab Only": close the tab but leave the gateway session alive (no PATCH/`end`).
    /// A later tab renamed to the same title continues it: the title → session id mapping is
    /// remembered on the host (bridge `remember`, merged into `tabs` lookups).
    private func closeTabKeepingSession(_ target: SessionStore) {
        guard let idx = sessions.firstIndex(where: { $0 === target }) else { return }
        if idx != currentIndex { switchToSession(idx) }
        guard !isRunning else {
            statusLabel.stringValue = "Cannot close a running tab"
            return
        }
        let sid = target.sessionID ?? ""
        let title = (target.customTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, !sid.isEmpty {
            rememberClosedTabTitle(title, sid: sid, host: target.remoteHost)
        }
        if sessions.count <= 1 {
            // Last tab: the panel hides instead of closing — clear the session id so the next
            // message here starts a fresh session (the old one stays alive on the gateway).
            sessionID = nil
            session.pendingSeedContext = title.isEmpty ? nil : Self.topicSeedText(title)
            session.draft = ""
            saveState()
        }
        closeCurrentSession()
    }

    /// Persist title → session id for a kept session on its host (remote: bridge `remember`
    /// over ssh; local: the same bridge locally). Fire-and-forget, off the main thread.
    private func rememberClosedTabTitle(_ title: String, sid: String, host: String?) {
        guard !title.isEmpty, !sid.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let p = Process()
            if let host, !host.isEmpty {
                guard self.ensureRemoteBridge(host: host) else { return }
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                p.arguments = ["-T"] + self.sshOptions + [host, self.remoteBridgeCommand(
                    mode: "remember", sid: sid, text: nil, command: title)]
            } else {
                p.executableURL = URL(fileURLWithPath: self.hermesPythonPath)
                p.arguments = [self.gatewayBridgeScriptPath, "remember", "--session-id", sid, "--title", title]
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                env["PYTHONPATH"] = "\(home)/.hermes/hermes-agent"
                if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
                    env["HERMES_HOME"] = "\(home)/.hermes"
                }
                p.environment = env
            }
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }

    private func deleteGatewaySession(id: String, target: SessionStore) {
        // Remote tab: end it on its own gateway (bridge `end`), then close the tab. The local
        // PATCH /api/sessions/<id> cannot reach the other Mac's API server.
        if let host = target.remoteHost, !host.isEmpty {
            statusLabel.stringValue = "Ending session…"
            endRemoteSession(sid: id, host: host) { [weak self] ok in
                guard let self, ok else { return }
                self.finishEndedTabClose(target)
                if !self.isRunning, self.statusLabel.stringValue == "Ending session…" {
                    self.statusLabel.stringValue = "Session ended"
                }
            }
            return
        }
        // Gateway-native local tab (`local-*`): end it over the gateway WS RPC the tab already
        // uses for turns. The HTTP PATCH needs API_SERVER_KEY, which a Mac that only runs the
        // gateway socket (laptop's own Hermes) may not have — that was "Gateway config missing".
        if id.hasPrefix("local-") {
            statusLabel.stringValue = "Ending session…"
            endLocalSession(sid: id) { [weak self] ok in
                guard let self, ok else { return }
                self.finishEndedTabClose(target)
                if !self.isRunning, self.statusLabel.stringValue == "Ending session…" {
                    self.statusLabel.stringValue = "Session ended"
                }
            }
            return
        }
        guard loadGatewayConfig() else {
            statusLabel.stringValue = "Gateway config missing"
            return
        }
        statusLabel.stringValue = "Ending session…"
        gatewayRequest(path: "/api/sessions/\(id)", method: "PATCH", body: ["end_reason": "closed"]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.finishEndedTabClose(target)
                if !self.isRunning, self.statusLabel.stringValue == "Ending session…" {
                    self.statusLabel.stringValue = "Session ended"
                }
            case .failure(let error):
                self.statusLabel.stringValue = "End failed: \(error.localizedDescription)"
            }
        }
    }

    /// After a tab's session was ended from the UI: close the tab. Closing the last tab
    /// hides the panel, so clear its session id (next message starts a fresh session with
    /// the tab topic as context) instead of leaving an ended id attached to the tab.
    private func finishEndedTabClose(_ target: SessionStore) {
        guard let idx = sessions.firstIndex(where: { $0 === target }) else { return }
        if idx != currentIndex { switchToSession(idx) }
        if sessions.count <= 1 {
            let topic = (session.customTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sessionID = nil
            session.pendingSeedContext = topic.isEmpty ? nil : Self.topicSeedText(topic)
            session.draft = ""
            saveState()
        }
        closeCurrentSession()
    }

    private func closeCurrentSession() {
        guard sessions.count > 1 else {
            hidePanel()
            return
        }
        guard !isRunning else {
            statusLabel.stringValue = "Cannot close a running tab"
            return
        }
        syncActiveUIState()
        if revealTimer != nil { finishReveal() }
        stopWatchdog()
        sessions.remove(at: currentIndex)
        currentIndex = min(currentIndex, sessions.count - 1)
        session.unreadDone = false
        clearMessageRenderCache()
        hideSuggestions()
        inputField.stringValue = session.draft
        updateInputHeight()
        attachments = session.pendingAttachments
        updateAttachmentLabel()
        updateSessionHeader()
        if isRunning {
            spinner.isHidden = false
            spinner.startAnimation(nil)
            statusLabel.stringValue = queuedRequests.isEmpty ? "Replying…" : "Queued (\(queuedRequests.count))"
            startWatchdog()
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            switch session.runState {
            case .done: statusLabel.stringValue = "Done"
            case .failed: statusLabel.stringValue = "Error"
            case .stopped: statusLabel.stringValue = "Interrupted"
            default: statusLabel.stringValue = "Ready"
            }
        }
        renderTranscript()
        updateUnreadBadge()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    // MARK: - Cross-surface transcript sync

    private func startSessionSyncTimer() {
        guard sessionSyncTimer == nil else { return }
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            self?.syncVisibleTabs()
        }
        RunLoop.main.add(timer, forMode: .common)
        sessionSyncTimer = timer
    }

    /// Panel visible: pull every idle tab's gateway transcript (staggered), so messages written
    /// by another surface (air's remote tab, mini's local tab, Telegram, TUI) appear here.
    private func syncVisibleTabs() {
        guard panel.isVisible else { return }
        var order = 0
        for item in sessions where !item.isRunning && !(item.sessionID ?? "").isEmpty {
            let delay = Double(order) * 0.6
            order += 1
            if delay <= 0 {
                syncSessionTranscript(item)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak item] in
                    guard let self, let item else { return }
                    self.syncSessionTranscript(item)
                }
            }
        }
    }

    private func syncSessionTranscript(_ item: SessionStore, force: Bool = false) {
        guard !item.isRunning, !item.transcriptSyncInFlight,
              let sid = item.sessionID, !sid.isEmpty else { return }
        if !force, let last = item.lastTranscriptSyncAt, Date().timeIntervalSince(last) < 4 { return }
        item.transcriptSyncInFlight = true
        item.lastTranscriptSyncAt = Date()
        let host = item.remoteHost
        DispatchQueue.global(qos: .utility).async { [weak self, weak item] in
            guard let self else { return }
            var events: [[String: Any]] = []
            if let host, !host.isEmpty {
                if self.ensureRemoteBridge(host: host) {
                    events = self.remoteBridgeEvents(host: host, mode: "history", sid: sid, timeout: 30)
                }
            } else {
                events = self.localBridgeEvents(mode: "history", sid: sid, timeout: 30)
            }
            DispatchQueue.main.async {
                guard let item else { return }
                item.transcriptSyncInFlight = false
                self.applySyncedTranscript(item, sid: sid, events: events)
            }
        }
    }

    /// Blocking: run one bridge mode through the local python and parse its JSON lines.
    /// Call off the main thread.
    private func localBridgeEvents(mode: String, sid: String?, timeout: TimeInterval) -> [[String: Any]] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: hermesPythonPath)
        p.arguments = [gatewayBridgeScriptPath, mode, "--session-id", sid ?? ""]
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PYTHONPATH"] = "\(home)/.hermes/hermes-agent"
        if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
            env["HERMES_HOME"] = "\(home)/.hermes"
        }
        p.environment = env
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return []
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            if p.isRunning { p.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var events: [[String: Any]] = []
        for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
            if let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                events.append(obj)
            }
        }
        return events
    }

    /// Merge a fresh gateway transcript into an idle tab: append only rows the other surface
    /// added (the local user/assistant rows must be an exact prefix, so metadata, attachments,
    /// queued text and diverged histories are left untouched), and adopt cursor / busy flag.
    private func applySyncedTranscript(_ item: SessionStore, sid: String, events: [[String: Any]]) {
        guard sessions.contains(where: { $0 === item }), item.sessionID == sid, !item.isRunning else { return }
        var epoch: String?
        var seq: Int?
        var running = false
        var rows: [(role: String, text: String, ts: Double)] = []
        var failed = false
        for obj in events {
            switch obj["event"] as? String {
            case "history.begin":
                if let e = obj["replay_epoch"] as? String, !e.isEmpty { epoch = e }
                if let n = obj["last_sequence"] as? NSNumber { seq = n.intValue }
                running = (obj["running"] as? Bool) ?? false
            case "history.messages":
                for m in obj["messages"] as? [[String: Any]] ?? [] {
                    guard let role = m["role"] as? String, let text = m["text"] as? String, !text.isEmpty else { continue }
                    var ts = (m["timestamp"] as? NSNumber)?.doubleValue ?? 0
                    if ts > 1_000_000_000_000 { ts /= 1000 }
                    rows.append((role, text, ts))
                }
            case "history.error":
                failed = true
            default:
                break
            }
        }
        if let epoch { item.replayEpoch = epoch }
        if let seq { item.replaySeq = seq }
        let isRemote = item.remoteHost?.isEmpty == false
        if isRemote { item.remoteBusy = running && !item.isRunning }
        // Only the tab the user is actually looking at attaches to a turn started on another
        // surface (local or remote); background tabs keep just the busy badge so no extra
        // ssh bridges fan out.
        if running, !item.isRunning, item === self.session, item.sessionID == sid,
           panel.isVisible, item.nativeBridgeProcess == nil, !item.autoReconnecting {
            attachExternalRun(sid: sid)
            return
        }
        guard !failed, !rows.isEmpty else { return }
        // Locate the last local bubble the gateway transcript also has: everything it has after
        // that anchor was written by another surface while this tab was idle. Local rows after
        // the anchor are only tolerated when they are HermesBar-made artifacts.
        let loc: [(convIndex: Int, role: String, text: String)] = item.conversation.enumerated().compactMap { entry in
            let (role, text) = entry.element
            return (role == "user" || role == "assistant") ? (entry.offset, role, text) : nil
        }
        var anchorLocal: Int?
        var anchorGateway: Int?
        if !loc.isEmpty {
            for li in stride(from: loc.count - 1, through: 0, by: -1) {
                let text = loc[li].text
                if let gj = rows.lastIndex(where: { $0.role == loc[li].role && $0.text == text }) {
                    anchorLocal = li
                    anchorGateway = gj
                    break
                }
                if !(text == "(interrupted)" || text.hasPrefix("(error)")
                     || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    return   // a local row the store lacks (queued, unsent, diverged): touch nothing
                }
            }
        }
        var inserts: [(convIndex: Int, role: String, text: String, ts: Double)] = []
        var trailing: [(role: String, text: String, ts: Double)] = []
        if let al = anchorLocal, let ag = anchorGateway {
            // A turn started on another surface that this tab attached to mid-flight
            // (attachExternalRun) recorded only the assistant bubble: backfill the user prompt
            // that immediately precedes that exact assistant reply.
            if loc[al].role == "assistant", ag >= 1, rows[ag - 1].role == "user",
               loc[al].convIndex == item.conversation.count - 1 {
                let prevHasPrompt = al >= 1 && loc[al - 1].role == "user" && loc[al - 1].text == rows[ag - 1].text
                if !prevHasPrompt {
                    inserts.append((loc[al].convIndex, rows[ag - 1].role, rows[ag - 1].text, rows[ag - 1].ts))
                }
            }
            if ag + 1 < rows.count { trailing = Array(rows[(ag + 1)...]) }
        } else if loc.isEmpty {
            trailing = rows          // brand-new/cleared tab: take the whole gateway transcript
        } else {
            return                   // no shared bubble at all: unrelated or heavily rewritten
        }
        guard !inserts.isEmpty || !trailing.isEmpty else { return }
        for ins in inserts.sorted(by: { $0.convIndex > $1.convIndex }) {
            insertConversationRow(role: ins.role, text: ins.text, ts: ins.ts, at: ins.convIndex, into: item)
        }
        for r in trailing {
            let idx = item.conversation.count
            item.conversation.append((r.role, r.text))
            if r.ts > 0 { item.messageTimes[idx] = Date(timeIntervalSince1970: r.ts) }
        }
        if item === self.session {
            renderTranscript()
            if item.scrollAtBottom { requestTranscriptScrollToEnd() }
            updateSessionHeader()
        }
        updateSessionTabs()
        scheduleStateSave()
    }

    /// Insert one bubble at *index* and shift every per-message side table (same convention as
    /// withdrawQueuedMessage), so backfilled rows keep attachments/activity/timings aligned.
    private func insertConversationRow(role: String, text: String, ts: Double, at index: Int, into item: SessionStore) {
        item.conversation.insert((role, text), at: index)
        item.messageAttachments = shiftIndicesAdding(item.messageAttachments, from: index)
        item.messageTimes = shiftIndicesAdding(item.messageTimes, from: index)
        item.activities = shiftIndicesAdding(item.activities, from: index)
        item.activityExpanded = shiftIndicesAdding(item.activityExpanded, from: index)
        item.responseStartedAt = shiftIndicesAdding(item.responseStartedAt, from: index)
        item.responseDurations = shiftIndicesAdding(item.responseDurations, from: index)
        if let idx = item.activeAssistantIndex, idx >= index { item.activeAssistantIndex = idx + 1 }
        item.messageRenderCache.removeAll()
        item.messageRenderCacheWeights.removeAll()
        if ts > 0 { item.messageTimes[index] = Date(timeIntervalSince1970: ts) }
    }

    private func shiftIndicesAdding<T>(_ dict: [Int: T], from idx: Int) -> [Int: T] {
        var out: [Int: T] = [:]
        for (key, value) in dict {
            out[key >= idx ? key + 1 : key] = value
        }
        return out
    }

    private func switchToSession(_ index: Int) {
        guard index >= 0, index < sessions.count, index != currentIndex else { return }
        syncActiveUIState()
        if revealTimer != nil { finishReveal(render: false) }
        activityRenderTimer?.invalidate()
        activityRenderTimer = nil
        stopWatchdog()
        captureCurrentScrollPosition()
        currentIndex = index
        session.unreadDone = false
        session.inputHistoryIndex = nil
        hideSuggestions()
        inputField.stringValue = session.draft
        updateInputHeight()
        attachments = session.pendingAttachments
        updateAttachmentLabel()
        updateSessionHeader()
        if isRunning {
            spinner.isHidden = false
            spinner.startAnimation(nil)
            statusLabel.stringValue = queuedRequests.isEmpty ? "Replying…" : "Queued (\(queuedRequests.count))"
            startWatchdog()
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            switch session.runState {
            case .done: statusLabel.stringValue = "Done"
            case .failed: statusLabel.stringValue = "Error"
            case .stopped: statusLabel.stringValue = "Interrupted"
            default: statusLabel.stringValue = "Ready"
            }
        }
        pendingScrollRestoreTarget = session
        renderTranscript()
        restoreSessionScrollPosition(for: session)
        updateUnreadBadge()
        updateSessionTabs()
        syncSessionTranscript(session, force: true)
        if let remote = session.remoteHost, !remote.isEmpty {
            probeRemoteSessionsIfNeeded(only: session, minInterval: 15)
        }
        if panel.isVisible, panel.isKeyWindow, inputField.currentEditor() == nil {
            panel.makeFirstResponder(inputField)
        }
        scheduleStateSave()
    }

    @objc private func chooseAttachments() {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = true
        open.message = "Choose files, images, audio or video to send to Hermes"
        if open.runModal() == .OK {
            attachFiles(open.urls)
        }
        panel.makeFirstResponder(inputField)
    }

    private func attachFiles(_ urls: [URL]) {
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            if !attachments.contains(url) {
                attachments.append(url)
            }
        }
        updateAttachmentLabel()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    private func saveClipboardImage() -> URL? {
        let pb = NSPasteboard.general
        var pngData: Data?
        if let data = pb.data(forType: .png) {
            pngData = data
        } else if let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) {
            pngData = rep.representation(using: .png, properties: [:])
        } else if let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            pngData = rep.representation(using: .png, properties: [:])
        }
        guard let data = pngData else { return nil }
        let dir = mediaCategoryDirectory(for: URL(fileURLWithPath: "pasted.png"))
        let url = dir.appendingPathComponent("pasted-\(UUID().uuidString.prefix(8)).png")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Copy an outgoing attachment into the configured media directory so every piece of
    /// media sent to HermesBar keeps a durable record there (files already inside it are
    /// left alone). Returns the path that should be referenced and sent.
    private func archiveAttachment(_ url: URL) -> URL {
        let root = mediaDirectoryURL.standardizedFileURL
        let dir = mediaCategoryDirectory(for: url)
        let rootPath = root.path
        if url.standardizedFileURL.path.hasPrefix(rootPath + "/") { return url }
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        var name = url.lastPathComponent
        var dest = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
            let ext = url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            name = "\(stem)-\(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)")
            dest = dir.appendingPathComponent(name)
        }
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            return dest
        } catch {
            return url
        }
    }

    private func pruneOldPastedMedia() {
        let dir = mediaDirectoryURL
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        for file in files where file.lastPathComponent.hasPrefix("pasted-") {
            if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func copyLastReply() {
        guard let last = conversation.last(where: { pair in
            pair.0 == "assistant" && !pair.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            statusLabel.stringValue = "No reply to copy"
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(last.1, forType: .string)
        markInternalPasteboardWrite(pb)
        statusLabel.stringValue = "Copied last reply"
    }

    func canQuoteMessage(_ index: Int) -> Bool {
        guard index >= 0, index < conversation.count else { return false }
        let (role, text) = conversation[index]
        return (role == "user" || role == "assistant")
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func quoteMessage(at index: Int) {
        guard canQuoteMessage(index) else { return }
        let marker = "[引用 #\(index)] "
        let existing = inputField.stringValue
        let ns = existing as NSString
        var range = NSRange(location: ns.length, length: 0)
        if let editor = inputField.currentEditor(), editor.selectedRange.location <= ns.length,
           editor.selectedRange.location + editor.selectedRange.length <= ns.length {
            range = editor.selectedRange
        }
        let updated = ns.replacingCharacters(in: range, with: marker)
        inputField.stringValue = updated
        syncActiveUIState()
        updateInputHeight()
        scheduleStateSave()
        panel.makeFirstResponder(inputField)
        if let editor = inputField.currentEditor() {
            let cursor = range.location + (marker as NSString).length
            editor.selectedRange = NSRange(location: cursor, length: 0)
        }
        statusLabel.stringValue = "Quoted"
    }

    /// Expand `[引用 #N]` markers into blockquotes of the referenced transcript message right
    /// before sending, so the draft input stays short. Unknown indices are left as-is.
    private func expandQuoteMarkers(in text: String) -> String {
        guard text.contains("[引用"), let regex = try? NSRegularExpression(pattern: "\\[引用\\s*#(\\d+)\\]") else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var last = 0
        for m in matches {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let num = Int(ns.substring(with: m.range(at: 1))) ?? -1
            if num >= 0, num < conversation.count, canQuoteMessage(num) {
                let role = conversation[num].0 == "user" ? "user" : "assistant"
                // The latest message is already the tail of the model's context: keep only the
                // marker (zero extra tokens). Older messages get a short 200-char opening snippet
                // so the model can recognise which message is meant without re-sending it whole.
                if num >= conversation.count - 1 {
                    out += "[引用 #\(num) · \(role)]"
                } else {
                    let trimmed = conversation[num].1.trimmingCharacters(in: .whitespacesAndNewlines)
                    var snippet = trimmed
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                    while snippet.contains("  ") { snippet = snippet.replacingOccurrences(of: "  ", with: " ") }
                    let limit = 200
                    if snippet.count > limit { snippet = String(snippet.prefix(limit - 1)) + "…" }
                    out += "[引用 #\(num) · \(role)]\n> " + snippet
                }
            } else {
                out += ns.substring(with: m.range)
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    private func updateAttachmentLabel() {
        guard attachmentBar != nil else { return }
        for view in attachmentBar.arrangedSubviews {
            attachmentBar.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if attachments.isEmpty {
            attachmentBar.isHidden = true
            attachmentHeight?.constant = 0
            return
        }
        attachmentBar.isHidden = false
        attachmentHeight?.constant = 22
        for (idx, url) in attachments.enumerated() {
            var name = url.lastPathComponent
            if name.count > 28 {
                name = String(name.prefix(14)) + "…" + String(name.suffix(10))
            }
            let button = AttachmentChipButton(title: "\(name)  ✕", target: self, action: #selector(removeAttachment(_:)))
            button.fileURL = url
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = NSFont.systemFont(ofSize: max(10, fontSize - 1))
            button.tag = idx
            button.toolTip = "Remove \(url.lastPathComponent)"
            attachmentBar.addArrangedSubview(button)
        }
    }

    @objc private func removeAttachment(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < attachments.count else { return }
        attachments.remove(at: sender.tag)
        updateAttachmentLabel()
        saveState()
        panel.makeFirstResponder(inputField)
    }

    @objc private func sendMessage() {
        let text = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && attachments.isEmpty { return }
        if session.autoReconnecting {
            // Until the dropped remote reply reconnects, this tab stays locked to that turn:
            // sending now would start a second turn next to the one being reattached. The user
            // can open a new chat/tab to send immediately.
            if !suppressUI {
                statusLabel.stringValue = "Connection lost — reconnecting \(session.autoReconnectAttempt)/\(session.autoReconnectMax)… wait, or start a new chat to send"
            }
            return
        }
        recordInputHistory(text)

        if attachments.isEmpty, !pendingApprovals.isEmpty, let number = Int(text), number >= 1 {
            let choices = approvalChoices(for: pendingApprovals[0])
            if number <= choices.count {
                inputField.stringValue = ""
                session.draft = ""
                updateInputHeight()
                hideSuggestions()
                respondToInlineApproval(choices[number - 1])
                return
            }
        }

        if attachments.isEmpty, !pendingClarifies.isEmpty {
            var answer = text
            if let number = Int(text), number >= 1 {
                let choices = clarifyChoices(for: pendingClarifies[0])
                if number <= choices.count { answer = choices[number - 1] }
            }
            inputField.stringValue = ""
            session.draft = ""
            updateInputHeight()
            hideSuggestions()
            respondToInlineClarify(answer)
            return
        }

        if text.lowercased() == "/clear" && attachments.isEmpty {
            inputField.stringValue = ""
            hideSuggestions()
            if isRunning {
                statusLabel.stringValue = "Cannot clear while replying"
            } else {
                clearTranscript()
            }
            return
        }

        // Hermes' /new and /reset: a fresh conversation, which HermesBar models as a new tab.
        let slashText = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if (slashText == "/new" || slashText == "/reset") && attachments.isEmpty {
            inputField.stringValue = ""
            hideSuggestions()
            if isRunning {
                statusLabel.stringValue = "Cannot start a new chat while replying"
            } else {
                newSession()
            }
            return
        }

        if useGatewayMode, looksLikeSlashCommand(text), attachments.isEmpty {
            if !isNativeLocalSession() {
                statusLabel.stringValue = "Hermes commands require a new tab"
                return
            }
            if isRunning {
                statusLabel.stringValue = "Cannot run a command while replying"
                return
            }
            runNativeSlashCommand(text)
            return
        }

        let localAttachments = attachments.map { archiveAttachment($0) }
        let remoteTargetHost = session.remoteHost.flatMap { $0.isEmpty ? nil : $0 }
        if let host = remoteTargetHost, !localAttachments.isEmpty {
            // The remote Hermes can only read files on its own disk: copy every outgoing
            // attachment to the host's ~/.hermes/hermesbar/incoming and list those paths.
            // Upload off the main thread so a slow link does not freeze the UI.
            let targetSession = session
            let pendingText = text
            inputField.isEnabled = false
            statusLabel.stringValue = "Uploading to \(host)…"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var uploaded: [URL] = []
                var failedName: String?
                for url in localAttachments {
                    if let self, let remotePath = self.uploadAttachmentToRemote(url, host: host) {
                        uploaded.append(URL(fileURLWithPath: remotePath))
                    } else {
                        failedName = url.lastPathComponent
                        break
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.withSession(targetSession) {
                        self.inputField.isEnabled = true
                        if let failedName {
                            self.statusLabel.stringValue = "Cannot upload \(failedName) to \(host)"
                            return
                        }
                        self.finishSendingMessage(text: pendingText, localAttachments: localAttachments,
                                                  outgoingAttachments: uploaded)
                    }
                }
            }
            return
        }
        finishSendingMessage(text: text, localAttachments: localAttachments, outgoingAttachments: localAttachments)
    }

    private func finishSendingMessage(text: String, localAttachments: [URL], outgoingAttachments: [URL]) {
        var query = expandQuoteMarkers(in: text)
        if !outgoingAttachments.isEmpty {
            query += "\n\nAttachments:\n" + outgoingAttachments.map { "- \($0.path)" }.joined(separator: "\n")
        }
        let imagePath = outgoingAttachments.first(where: { ["png", "jpg", "jpeg", "webp", "heic", "gif"].contains($0.pathExtension.lowercased()) })?.path
        let names = localAttachments.map { $0.lastPathComponent }
        let visible: String
        if names.isEmpty {
            visible = text
        } else if text.isEmpty {
            visible = ""
        } else {
            visible = text
        }
        let attachmentPaths = localAttachments.map { $0.path }
        let request = PendingRequest(query: query, userVisible: visible, imagePath: imagePath,
                                     attachmentPaths: attachmentPaths)

        let userIndex = conversation.count
        conversation.append(("user", request.userVisible))
        session.messageTimes[userIndex] = Date()
        if !attachmentPaths.isEmpty {
            messageAttachments[userIndex] = attachmentPaths
        }
        inputField.stringValue = ""
        session.draft = ""
        updateInputHeight()
        attachments.removeAll()
        updateAttachmentLabel()
        hideSuggestions()

        let injectNow = injectNextQueued
        injectNextQueued = false
        if isRunning {
            renderTranscript()
            requestTranscriptScrollToEnd()
            updateSessionTabs()
            queuedRequests.append(request)
            statusLabel.stringValue = "Queued (\(queuedRequests.count))"
            updateUnreadBadge()
            scheduleStateSave()
            if injectNow { injectQueuedRequest(request) }
            return
        }
        startRequest(request)
        updateSessionTabs()
        scheduleStateSave()
    }

    /// Re-run the last request after a failed turn: drops the trailing error placeholder and
    /// starts a fresh assistant bubble (the user message stays where it is).
    private func retryLastRequest() {
        guard !isRunning, let request = session.lastRequest else { return }
        if let last = conversation.last, last.0 == "assistant", last.1.hasPrefix("(error)") {
            removeCachedMessage(conversation.count - 1)
            conversation.removeLast()
            session.messageTimes.removeValue(forKey: conversation.count)
            session.activities.removeValue(forKey: conversation.count)
        }
        startRequest(request, isRetry: true)
        updateSessionTabs()
        scheduleStateSave()
    }

    private func startRequest(_ request: PendingRequest, isRetry: Bool = false) {
        finishReveal()
        session.externalAttach = false
        activeRequest = request
        session.lastRequest = request
        interruptedRequest = false
        assistantText = ""
        visibleAssistantText = ""
        conversation.append(("assistant", ""))
        activeAssistantIndex = conversation.count - 1
        if let idx = activeAssistantIndex {
            session.messageTimes[idx] = Date()
            session.activities[idx] = []
            session.activityExpanded.removeValue(forKey: idx)
            session.responseStartedAt[idx] = Date()
            session.responseDurations.removeValue(forKey: idx)
            removeCachedMessage(idx)
        }
        renderTranscript()
        requestTranscriptScrollToEnd()
        setRunning(true)
        runState = .running
        updateUnreadBadge()
        refreshTabsSoon()
        if !suppressUI { statusLabel.stringValue = "" }

        if useGatewayMode {
            if isNativeLocalSession() {
                startNativeGatewayRun(request, reattach: isRetry)
            } else {
                startGatewayRun(request)
            }
        } else {
            startCLIRequest(request)
        }
    }

    private static func topicSeedText(_ topic: String) -> String {
        "Context carried over in this HermesBar tab: the tab's topic is \"\(topic)\". Treat that as the conversation's focus unless the user changes the subject: when the user sends a bare greeting or an ambiguous message, continue that topic instead of asking what to work on."
    }

    /// Always-on hint so replies stay clickable, especially in remote tabs where relative
    /// vault paths are not linkified (see linkifyVaultPaths).
    private static let absolutePathHint = "When your reply mentions a file on disk, write its absolute path (e.g. /Users/... or /Volumes/...) instead of a relative path, so HermesBar can link it."

    private func topicInstructions(for item: SessionStore) -> String? {
        guard let raw = item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let title = raw.replacingOccurrences(of: "\n", with: " ")
        return "This HermesBar tab is manually named \"\(title)\". Treat that title as the conversation's primary topic and focus. Prioritize and proactively use Hermes skills, tools, and standing instructions relevant to that topic (for example, a tab named \"notes\" or \"笔记\" should prioritize note-taking/knowledge-base skills such as obsidian and knowledge-note-editing). Keep answers aligned with the tab topic unless the user explicitly changes the subject."
    }

    private func startCLIRequest(_ request: PendingRequest) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermesbar-query-\(UUID().uuidString).txt")
        do {
            try request.query.write(to: tmp, atomically: true, encoding: .utf8)
        } catch {
            if let idx = activeAssistantIndex, idx < conversation.count {
                conversation[idx] = ("assistant", "Failed to write query: \(error.localizedDescription)")
            }
            activeAssistantIndex = nil
            activeRequest = nil
            runState = .failed
            updateUnreadBadge()
            saveState()
            renderTranscript()
            finishOrNext()
            return
        }
        launchProcess(request, tmp: tmp)
    }

    @discardableResult
    private func loadGatewayConfig() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var key = ""
        var host = "127.0.0.1"
        var port = "8642"
        if let content = try? String(contentsOfFile: "\(home)/.hermes/.env", encoding: .utf8) {
            for raw in content.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("API_SERVER_KEY=") {
                    key = String(line.dropFirst("API_SERVER_KEY=".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                } else if line.hasPrefix("API_SERVER_HOST=") {
                    let v = String(line.dropFirst("API_SERVER_HOST=".count)).trimmingCharacters(in: .whitespaces)
                    if !v.isEmpty { host = v }
                } else if line.hasPrefix("API_SERVER_PORT=") {
                    let v = String(line.dropFirst("API_SERVER_PORT=".count)).trimmingCharacters(in: .whitespaces)
                    if !v.isEmpty { port = v }
                }
            }
        }
        if let envKey = ProcessInfo.processInfo.environment["API_SERVER_KEY"], !envKey.isEmpty {
            key = envKey
        }
        gatewayAPIKey = key
        if let url = URL(string: "http://\(host):\(port)") {
            gatewayBaseURL = url
        }
        return !key.isEmpty
    }

    private func gatewayRequest(path: String, method: String = "GET", body: [String: Any]? = nil,
                                timeout: TimeInterval = 30,
                                completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let url = URL(string: path, relativeTo: gatewayBaseURL) else {
            completion(.failure(NSError(domain: "HermesGateway", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid gateway URL"])))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(gatewayAPIKey)", forHTTPHeaderField: "Authorization")
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        URLSession.shared.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                if let error = error {
                    completion(.failure(error))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    completion(.failure(NSError(domain: "HermesGateway", code: -1, userInfo: [NSLocalizedDescriptionKey: "No HTTP response"])))
                    return
                }
                let obj = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                if http.statusCode >= 400 {
                    var message = "HTTP \(http.statusCode)"
                    if let err = obj["error"] as? [String: Any] {
                        if let m = err["message"] as? String { message = m }
                        else if let c = err["code"] as? String { message = c }
                    }
                    completion(.failure(NSError(domain: "HermesGateway", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: message])))
                } else {
                    completion(.success(obj))
                }
            }
        }.resume()
    }

    private func startStaleSessionCleanup() {
        guard staleSessionTimer == nil else { return }
        let timer = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            self?.cleanupStaleSessions()
        }
        RunLoop.main.add(timer, forMode: .common)
        staleSessionTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            self?.cleanupStaleSessions()
        }
    }

    private func cleanupStaleSessions() {
        guard useGatewayMode else { return }
        let inUse = Set(sessions.compactMap { $0.sessionID })
        fetchStaleSessionIds(offset: 0, inUse: inUse, accumulated: [])
    }

    // Clears connection state (turn tokens, pending admissions, turn leases) of
    // hermesbar sessions that are no longer open in any tab and have been idle
    // past staleSessionMaxAge. Conversation history stays in the session store.

    private func fetchStaleSessionIds(offset: Int, inUse: Set<String>, accumulated: [String]) {
        gatewayRequest(path: "/api/sessions?source=api_server&limit=200&offset=\(offset)") { [weak self] result in
            guard let self, case .success(let obj) = result else { return }
            let items = obj["data"] as? [[String: Any]] ?? []
            let cutoff = Date().timeIntervalSince1970 - self.staleSessionMaxAge
            var stale = accumulated
            for item in items {
                guard let id = item["id"] as? String, id.hasPrefix("hermesbar-") else { continue }
                if inUse.contains(id) { continue }
                let lastActive = (item["last_active"] as? NSNumber)?.doubleValue
                    ?? (item["started_at"] as? NSNumber)?.doubleValue ?? 0
                if lastActive > 0, lastActive < cutoff { stale.append(id) }
            }
            if obj["has_more"] as? Bool == true, !items.isEmpty, offset < 5000 {
                self.fetchStaleSessionIds(offset: offset + items.count, inUse: inUse, accumulated: stale)
                return
            }
            for id in stale {
                self.cleanupStaleSession(id)
            }
        }
    }

    private func buildGatewayMigrationHistory() -> [[String: String]] {
        var items = conversation
        if let last = items.last, last.0 == "user" { items.removeLast() }
        var history: [[String: String]] = []
        for (role, text) in items where role == "user" || role == "assistant" {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                history.append(["role": role, "content": text])
            }
        }
        return history
    }

    private func compressCurrentSession() {
        if !isNativeLocalSession() {
            statusLabel.stringValue = "Hermes commands require a new tab"
            return
        }
        if isRunning {
            statusLabel.stringValue = "Cannot run a command while replying"
            return
        }
        runNativeSlashCommand("/compress")
    }

    private func runNativeSlashCommand(_ text: String) {
        finishReveal()
        interruptedRequest = false
        assistantText = ""
        visibleAssistantText = ""
        let userIndex = conversation.count
        conversation.append(("user", text))
        session.messageTimes[userIndex] = Date()
        conversation.append(("assistant", ""))
        activeAssistantIndex = conversation.count - 1
        if let idx = activeAssistantIndex {
            session.messageTimes[idx] = Date()
            session.activities[idx] = []
            session.activityExpanded.removeValue(forKey: idx)
            session.responseStartedAt[idx] = Date()
            session.responseDurations.removeValue(forKey: idx)
            removeCachedMessage(idx)
        }
        inputField.stringValue = ""
        session.draft = ""
        updateInputHeight()
        hideSuggestions()
        renderTranscript()
        requestTranscriptScrollToEnd()
        setRunning(true)
        runState = .running
        gatewayRunFinished = false
        activeRunID = "local-slash-" + UUID().uuidString
        lastProcessActivity = Date()
        startWatchdog()
        updateUnreadBadge()
        refreshTabsSoon()
        if !suppressUI { statusLabel.stringValue = "Running command…" }
        let sid = (sessionID?.hasPrefix("local-") == true) ? sessionID : nil
        startNativeBridge(mode: "slash", sessionID: sid, text: nil, command: text)
        updateSessionTabs()
        scheduleStateSave()
    }

    private func startNativeGatewayRun(_ request: PendingRequest, reattach: Bool = false, autoReconnect: Bool = false) {
        gatewayRunFinished = false
        // Unique per run: interruptCurrentRequest's 4 s fallback timer compares activeRunID to the
        // id captured at interrupt time; a constant id made it fire on the NEXT run started within
        // those 4 s and finish that new reply as "(interrupted)".
        activeRunID = "local-gateway-" + request.requestID
        lastProcessActivity = Date()
        startWatchdog()
        let sid = (sessionID?.hasPrefix("local-") == true) ? sessionID : nil
        if session.externalAttach, let sid, !sid.isEmpty {
            // Attachment to a turn HermesBar did not start: never submit a prompt.
            startNativeBridge(mode: "run", sessionID: sid, text: "", command: nil,
                              inputID: nil, reattach: true, autoReconnect: autoReconnect, attachOnly: true)
            return
        }
        var text = request.query
        if sid == nil {
            if let seed = session.pendingSeedContext {
                text = seed + "\n\n" + text
                session.pendingSeedContext = nil
            } else if let raw = session.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty {
                let topic = raw.replacingOccurrences(of: "\n", with: " ")
                text = Self.topicSeedText(topic) + "\n\n" + text
            }
            session.pendingTopicNote = nil
        } else if let note = session.pendingTopicNote {
            // Tab renamed mid-conversation: tell the model the new focus once; it stays in history.
            text = note + "\n\n" + text
            session.pendingTopicNote = nil
        }
        startNativeBridge(mode: "run", sessionID: sid, text: text, command: nil,
                          inputID: request.requestID, reattach: reattach, autoReconnect: autoReconnect)
    }

    private func startNativeBridge(mode: String, sessionID sid: String?, text: String?, command: String?,
                                   inputID: String? = nil, reattach: Bool = false, autoReconnect: Bool = false,
                                   attachOnly: Bool = false) {
        stopNativeBridge()
        nativeBridgeBuffer = ""
        nativeBridgeErrorText = ""
        nativeBridgeMode = mode
        nativeBridgeTempFile = nil
        let targetSession = session
        var promptOverStdin = false
        let p = Process()
        if let host = targetSession.remoteHost, !host.isEmpty {
            guard ensureRemoteBridge(host: host) else {
                if autoReconnect {
                    startAutoReconnect(reason: "ssh unreachable")
                } else {
                    failGatewayRun("Cannot reach \(host) via ssh (or copy the bridge script there)")
                }
                return
            }
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + sshOptions + [host, remoteBridgeCommand(mode: mode, sid: sid, text: text,
                                                                           command: command, inputID: inputID,
                                                                           reattach: reattach, attachOnly: attachOnly)]
            promptOverStdin = mode == "run"
        } else {
            p.executableURL = URL(fileURLWithPath: hermesPythonPath)
            var args = [gatewayBridgeScriptPath, mode]
            if let sid = sid, !sid.isEmpty {
                args += ["--session-id", sid]
            }
            if mode == "run" {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("hermesbar-native-\(UUID().uuidString).txt")
                do {
                    try (text ?? "").write(to: tmp, atomically: true, encoding: .utf8)
                } catch {
                    failGatewayRun("Cannot write request: \(error.localizedDescription)")
                    return
                }
                nativeBridgeTempFile = tmp
                if let inputID, !inputID.isEmpty {
                    args += ["--input-id", inputID]
                }
                if reattach {
                    args += ["--reattach"]
                    if let epoch = targetSession.replayEpoch, !epoch.isEmpty {
                        args += ["--replay-epoch", epoch]
                    }
                    if let seq = targetSession.replaySeq {
                        args += ["--last-sequence", String(seq)]
                    }
                }
                if attachOnly { args += ["--attach-only"] }
                args += ["--input-file", tmp.path]
            } else {
                args += ["--command", command ?? ""]
            }
            p.arguments = args
        }
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let hermesRoot = "\(home)/.hermes/hermes-agent"
        env["PYTHONPATH"] = hermesRoot
        if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
            env["HERMES_HOME"] = "\(home)/.hermes"
        }
        p.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        nativeBridgeProcess = p
        nativeBridgeInput = inPipe.fileHandleForWriting
        nativeBridgeOutput = outPipe
        nativeBridgeError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            self?.dispatchToMain {
                guard let self else { return }
                self.withSession(targetSession) {
                    self.lastProcessActivity = Date()
                    self.nativeBridgeBuffer += text
                    while let nl = self.nativeBridgeBuffer.firstIndex(of: "\n") {
                        let line = String(self.nativeBridgeBuffer[..<nl])
                        self.nativeBridgeBuffer = String(self.nativeBridgeBuffer[self.nativeBridgeBuffer.index(after: nl)...])
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty { continue }
                        guard let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
                            self.logBridgeError("non-json: " + trimmed)
                            continue
                        }
                        self.handleNativeBridgeEvent(obj)
                    }
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            self?.dispatchToMain {
                guard let self else { return }
                self.withSession(targetSession) {
                    self.nativeBridgeErrorText += text
                    self.logBridgeError("stderr: " + text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            self?.dispatchToMain {
                guard let self else { return }
                self.withSession(targetSession) {
                    guard self.nativeBridgeProcess === proc else { return }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    if let rest = try? outPipe.fileHandleForReading.readToEnd(), let text = String(data: rest, encoding: .utf8) {
                        self.nativeBridgeBuffer += text
                        while let nl = self.nativeBridgeBuffer.firstIndex(of: "\n") {
                            let line = String(self.nativeBridgeBuffer[..<nl])
                            self.nativeBridgeBuffer = String(self.nativeBridgeBuffer[self.nativeBridgeBuffer.index(after: nl)...])
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty { continue }
                            if let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] {
                                self.handleNativeBridgeEvent(obj)
                            }
                        }
                    }
                    if let rest = try? errPipe.fileHandleForReading.readToEnd(), let text = String(data: rest, encoding: .utf8) {
                        self.nativeBridgeErrorText += text
                    }
                    let mode = self.nativeBridgeMode
                    let errText = self.nativeBridgeErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let tmp = self.nativeBridgeTempFile {
                        try? FileManager.default.removeItem(at: tmp)
                        self.nativeBridgeTempFile = nil
                    }
                    self.nativeBridgeProcess = nil
                    self.nativeBridgeInput = nil
                    self.nativeBridgeOutput = nil
                    self.nativeBridgeError = nil
                    self.nativeBridgeMode = ""
                    self.silentSlash = false
                    if self.isRunning && !self.gatewayRunFinished {
                        if self.interruptedRequest {
                            self.cancelAutoReconnect()
                            self.finishGatewayRun(status: .stopped, message: "Interrupted")
                        } else if mode == "slash" {
                            if proc.terminationStatus != 0
                                && self.assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let msg = errText.isEmpty
                                    ? "gateway bridge exited (\(proc.terminationStatus))"
                                    : String(errText.suffix(200))
                                self.finishGatewayRun(status: .failed, message: "Error: \(msg)")
                            } else {
                                self.finishGatewayRun(status: .done, message: "Done")
                            }
                        } else if let host = self.session.remoteHost, !host.isEmpty {
                            // Remote reply lost its ssh stream mid-turn: auto-reconnect instead of failing.
                            let reason = proc.terminationStatus == 0
                                ? "bridge ended without a terminal event"
                                : (errText.isEmpty ? "ssh exited \(proc.terminationStatus)" : String(errText.suffix(160)))
                            self.startAutoReconnect(reason: reason)
                        } else if self.session.localStallReattachPending {
                            // Local bridge was killed by the stall watchdog while the gateway turn kept
                            // running (or had already finished): reattach to replay the missed frames.
                            self.session.localStallReattachPending = false
                            self.startAutoReconnect(reason: "local stall watchdog: bridge stream silent")
                        } else if proc.terminationStatus != 0 && self.assistantText.isEmpty {
                            let msg = errText.isEmpty ? "gateway bridge exited (\(proc.terminationStatus))" : String(errText.suffix(200))
                            self.markRemoteOffline()
                            self.finishGatewayRun(status: .failed, message: "Error: \(msg)")
                        } else {
                            self.markRemoteOffline()
                            self.finishGatewayRun(status: .failed, message: "Error: gateway bridge ended early")
                        }
                    }
                }
            }
        }
        do {
            try p.run()
            if mode == "run" {
                if let host = targetSession.remoteHost, !host.isEmpty {
                    startRemoteStallWatch(targetSession, host: host)
                } else {
                    startLocalStallWatch(targetSession)
                }
            }
            if promptOverStdin, let h = nativeBridgeInput {
                let b64 = Data((text ?? "").utf8).base64EncodedString()
                if let line = ("{\"cmd\":\"prompt\",\"prompt_b64\":\"" + b64 + "\"}\n").data(using: .utf8) {
                    try? h.write(contentsOf: line)
                }
            }
        } catch {
            nativeBridgeProcess = nil
            nativeBridgeInput = nil
            if autoReconnect {
                startAutoReconnect(reason: "cannot start bridge: \(error.localizedDescription)")
            } else {
                failGatewayRun("Cannot start gateway bridge: \(error.localizedDescription)")
            }
        }
    }

    private func stopNativeBridge() {
        session.remoteStallTimer?.invalidate()
        session.remoteStallTimer = nil
        if let h = nativeBridgeInput {
            try? h.close()
        }
        nativeBridgeInput = nil
        if let p = nativeBridgeProcess, p.isRunning {
            p.terminate()
        }
        nativeBridgeProcess = nil
        nativeBridgeOutput?.fileHandleForReading.readabilityHandler = nil
        nativeBridgeError?.fileHandleForReading.readabilityHandler = nil
        nativeBridgeOutput = nil
        nativeBridgeError = nil
        nativeBridgeMode = ""
        silentSlash = false
        if let tmp = nativeBridgeTempFile {
            try? FileManager.default.removeItem(at: tmp)
            nativeBridgeTempFile = nil
        }
    }

    private func writeNativeBridgeCommand(_ obj: [String: Any]) {
        guard let h = nativeBridgeInput,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        try? h.write(contentsOf: Data(line.utf8))
    }

    private func handleNativeBridgeEvent(_ event: [String: Any]) {
        guard let name = event["event"] as? String else { return }
        if session.remoteOffline || session.remoteBusy {
            session.remoteOffline = false
            session.remoteBusy = false
            updateSessionHeader()
        }
        if name != "replay.cursor", session.autoReconnectAttempt > 0 || session.autoReconnecting {
            // Real progress after a reconnect: reset the outage counter. (replay.cursor is
            // sent on every attach, even a handshake that dies right after, so it does not count.)
            session.autoReconnectTimer?.invalidate()
            session.autoReconnectTimer = nil
            session.autoReconnecting = false
            session.autoReconnectAttempt = 0
            if !suppressUI, runState == .running, panel?.isVisible == true {
                statusLabel.stringValue = "Replying…"
            }
        }
        switch name {
        case "session.created":
            if let sid = event["session_id"] as? String, !sid.isEmpty {
                sessionID = sid
                saveState()
            }
        case "session.recreated":
            // The stored remote session no longer exists on the host: the bridge created a new
            // one; adopt its id and reset the replay cursor instead of failing on a dead sid.
            if let sid = event["session_id"] as? String, !sid.isEmpty {
                sessionID = sid
                session.replayEpoch = nil
                session.replaySeq = nil
                saveState()
                if !suppressUI {
                    statusLabel.stringValue = "Remote session was missing — started a new remote chat"
                }
            }
        case "replay.cursor":
            if let epoch = event["replay_epoch"] as? String, !epoch.isEmpty {
                session.replayEpoch = epoch
            }
            if let seq = event["last_sequence"] as? NSNumber {
                session.replaySeq = seq.intValue
            }
            scheduleStateSave()
        case "local.output":
            if let text = event["text"] as? String {
                if session.silentSlash {
                    logBridgeError("daily-topic-reset: " + text)
                } else {
                    if !assistantText.isEmpty { assistantText += "\n" }
                    assistantText += text
                    updateAssistantMessage()
                    if !suppressUI { statusLabel.stringValue = "Running command…" }
                }
            }
        case "title":
            if let title = event["title"] as? String, !title.isEmpty {
                session.customTitle = title
                updateSessionTabs()
                updateSessionHeader()
                saveState()
            }
        case "local.error":
            if let text = event["text"] as? String {
                logBridgeError("local.error: " + text)
            }
        case "context.tokens":
            if let n = event["tokens"] as? NSNumber, n.intValue > 0 {
                let sid = (event["session_id"] as? String) ?? session.sessionID ?? ""
                if !sid.isEmpty {
                    contextTokensBySession[sid] = n.intValue
                    if let maxTok = event["context_max"] as? NSNumber, maxTok.intValue > 0 {
                        contextMaxBySession[sid] = maxTok.intValue
                        UserDefaults.standard.set(contextMaxBySession, forKey: "HermesBarContextMax")
                    }
                    UserDefaults.standard.set(contextTokensBySession, forKey: "HermesBarContextTokens")
                    refreshCurrentTabTokens()
                }
            }
        default:
            handleGatewayEvent(event)
        }
    }

    private func startGatewayRun(_ request: PendingRequest) {
        let targetSession = session
        guard loadGatewayConfig() else {
            failGatewayRun("API_SERVER_KEY is missing in ~/.hermes/.env")
            return
        }
        var body: [String: Any] = ["input": request.query]
        if let topic = topicInstructions(for: targetSession) {
            body["instructions"] = topic
        }
        if let seed = targetSession.pendingSeedContext, !(sessionID?.hasPrefix("hermesbar-") == true) {
            body["instructions"] = ((body["instructions"] as? String).map { $0 + "\n\n" } ?? "") + seed
            targetSession.pendingSeedContext = nil
        }
        body["instructions"] = ((body["instructions"] as? String).map { $0 + "\n\n" } ?? "") + Self.absolutePathHint
        var newSessionID: String?
        if let sid = sessionID, sid.hasPrefix("hermesbar-") {
            body["session_id"] = sid
        } else {
            let history = buildGatewayMigrationHistory()
            let generated = "hermesbar-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            body["session_id"] = generated
            newSessionID = generated
            if !history.isEmpty {
                body["conversation_history"] = history
            }
        }
        gatewayRunFinished = false
        gatewayRequest(path: "/v1/runs", method: "POST", body: body) { [weak self, weak targetSession] result in
            guard let self, let targetSession else { return }
            self.withSession(targetSession) {
            switch result {
            case .success(let obj):
                guard let runID = obj["run_id"] as? String, !runID.isEmpty else {
                    self.failGatewayRun("Gateway did not return a run_id")
                    return
                }
                if let newSessionID = newSessionID {
                    self.sessionID = newSessionID
                    self.saveState()
                }
                self.activeRunID = runID
                self.lastProcessActivity = Date()
                if self.interruptedRequest {
                    self.requestGatewayStop(runID: runID)
                    self.finishGatewayRun(status: .stopped, message: "Interrupted")
                    return
                }
                self.startWatchdog()
                self.openGatewayEventStream(runID: runID)
            case .failure(let error):
                let ns = error as NSError
                if !self.interruptedRequest,
                   ns.domain == NSURLErrorDomain,
                   ns.code == NSURLErrorCannotConnectToHost || ns.code == NSURLErrorCannotFindHost {
                    if !self.suppressUI { self.statusLabel.stringValue = "Gateway unavailable, using CLI…" }
                    if let sid = self.sessionID, sid.hasPrefix("hermesbar-") { self.sessionID = nil }
                    self.startCLIRequest(request)
                    return
                }
                self.failGatewayRun(error.localizedDescription)
            }
            }
        }
    }

    private func openGatewayEventStream(runID: String) {
        guard let url = URL(string: "/v1/runs/\(runID)/events", relativeTo: gatewayBaseURL) else {
            failGatewayRun("Invalid event stream URL")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3600
        req.setValue("Bearer \(gatewayAPIKey)", forHTTPHeaderField: "Authorization")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 0
        let targetSession = session
        let delegate = GatewaySSEDelegate()
        delegate.onEvent = { [weak self, weak targetSession] event in
            DispatchQueue.main.async {
                guard let self, let targetSession else { return }
                self.withSession(targetSession) { self.handleGatewayEvent(event) }
            }
        }
        delegate.onComplete = { [weak self, weak targetSession] error in
            DispatchQueue.main.async {
                guard let self, let targetSession else { return }
                self.withSession(targetSession) { self.handleGatewayStreamEnd(runID: runID, error: error) }
            }
        }
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        gatewaySession = session
        gatewaySSEDelegate = delegate
        session.dataTask(with: req).resume()
    }

    private func handleGatewayStreamEnd(runID: String, error: Error?) {
        guard isRunning, activeRunID == runID, !gatewayRunFinished else { return }
        if let ns = error as NSError?, ns.code == NSURLErrorCancelled { return }
        let targetSession = session
        gatewayRequest(path: "/v1/runs/\(runID)") { [weak self, weak targetSession] result in
            guard let self, let targetSession else { return }
            self.withSession(targetSession) {
            guard self.isRunning, self.activeRunID == runID, !self.gatewayRunFinished else { return }
            switch result {
            case .success(let obj):
                if let output = obj["output"] as? String, !output.isEmpty {
                    self.assistantText = output
                    self.updateAssistantMessage()
                }
                let status = obj["status"] as? String ?? ""
                if status == "completed" {
                    self.finishGatewayRun(status: .done, message: "Done")
                } else if status == "failed" {
                    let err = obj["error"] as? String ?? "run failed"
                    self.finishGatewayRun(status: .failed, message: "Error: \(err)")
                } else if status == "cancelled" || status == "interrupted" {
                    self.finishGatewayRun(status: .stopped, message: "Interrupted")
                } else if status == "waiting_for_approval" {
                    self.failGatewayRun("Event stream ended while waiting for approval")
                } else {
                    self.failGatewayRun("Event stream ended (status: \(status))")
                }
            case .failure(let err):
                self.failGatewayRun("Event stream ended: \(err.localizedDescription)")
            }
            }
        }
    }

    private func handleGatewayEvent(_ event: [String: Any]) {
        guard isRunning, !gatewayRunFinished else { return }
        lastProcessActivity = Date()
        guard let name = event["event"] as? String else { return }
        switch name {
        case "message.delta":
            if let delta = event["delta"] as? String {
                assistantText += delta
                updateAssistantMessage()
            }
        case "tool.started":
            let tool = event["tool"] as? String ?? "tool"
            let preview = event["preview"] as? String ?? ""
            let callID = event["tool_call_id"] as? String
            recordToolStarted(name: tool, preview: preview, callID: callID)
            if !suppressUI {
                statusLabel.stringValue = "Tool: \(tool)"
            }
        case "tool.completed", "tool.failed":
            let tool = event["tool"] as? String ?? "tool"
            let preview = event["preview"] as? String ?? ""
            let callID = event["tool_call_id"] as? String
            let duration = (event["duration"] as? NSNumber)?.doubleValue
            let isError = (event["error"] as? Bool ?? false)
                || (event["is_error"] as? Bool ?? false)
                || name == "tool.failed"
            recordToolCompleted(name: tool, callID: callID, duration: duration, isError: isError, preview: preview)
            if !suppressUI { statusLabel.stringValue = "Replying…" }
        case "reasoning.available", "reasoning.delta":
            if let text = (event["text"] as? String) ?? (event["delta"] as? String) {
                recordReasoning(text)
            }
        case "approval.request":
            presentApproval(event)
        case "clarify.request":
            presentClarify(event)
        case "clarify.settled":
            let sid = (event["prompt_id"] as? String) ?? (event["request_id"] as? String) ?? ""
            pendingClarifies.removeAll { (($0["prompt_id"] as? String) ?? ($0["request_id"] as? String) ?? "") == sid }
            if !suppressUI {
                if let idx = activeAssistantIndex { removeCachedMessage(idx) }
                renderTranscript()
            }
            refreshTabsSoon()
            updateUnreadBadge()
        case "approval.settled":
            // Answered (or timed out) on another surface: the gateway settles the prompt for
            // every viewer — drop it here and dismiss the alert if it is the one on screen.
            let settledID = (event["prompt_id"] as? String) ?? (event["request_id"] as? String) ?? ""
            let before = pendingApprovals.count
            pendingApprovals.removeAll { pendingRequestID($0) == settledID }
            if activeApprovalRequestID == settledID, let alert = activeApprovalAlert {
                activeApprovalAlert = nil
                activeApprovalButtons = []
                activeApprovalChoices = []
                activeApprovalRequestID = nil
                approvalModalChoice = nil
                closingApproval = true
                let window = alert.window
                if let parent = window.sheetParent {
                    parent.endSheet(window)
                } else {
                    NSApp.stopModal()
                    window.orderOut(nil)
                }
                closingApproval = false
            }
            if pendingApprovals.count != before || !suppressUI {
                if !suppressUI {
                    if let idx = activeAssistantIndex { removeCachedMessage(idx) }
                    renderTranscript()
                }
                showNextApproval()
            }
            refreshTabsSoon()
            updateUnreadBadge()
        case "approval.responded":
            if !suppressUI { statusLabel.stringValue = "Replying…" }
        case "steer.result":
            handleSteerResult(event)
        case "run.completed":
            recordContextTokens(from: event)
            if let output = event["output"] as? String, !output.isEmpty {
                assistantText = output
                updateAssistantMessage()
            }
            finishGatewayRun(status: .done, message: "Done")
        case "run.failed":
            let err = event["error"] as? String ?? "run failed"
            finishGatewayRun(status: .failed, message: "Error: \(err)")
        case "run.cancelled", "run.interrupted":
            finishGatewayRun(status: .stopped, message: "Interrupted")
        case "attach.idle":
            // External-run attach raced with the turn ending: drop the placeholder bubble quietly.
            if let idx = activeAssistantIndex, idx < conversation.count,
               conversation[idx].0 == "assistant",
               conversation[idx].1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                conversation.remove(at: idx)
                session.messageTimes.removeValue(forKey: idx)
                session.activities.removeValue(forKey: idx)
                session.responseStartedAt.removeValue(forKey: idx)
                session.responseDurations.removeValue(forKey: idx)
                activeAssistantIndex = nil
                renderTranscript()
            }
            finishGatewayRun(status: .done, message: "Done")
        default:
            break
        }
    }

    private func refreshActivityUI(messageIndex: Int) {
        removeCachedMessage(messageIndex)
        guard !suppressUI else { return }
        // Reasoning/tool events can arrive in rapid bursts; coalesce activity
        // updates into one render instead of saturating the main thread.
        guard activityRenderTimer == nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.activityRenderTimer = nil
            self.renderTranscript()
        }
        RunLoop.main.add(timer, forMode: .common)
        activityRenderTimer = timer
    }

    private func activityDetail(from input: Any?) -> String? {
        if let s = input as? String { return s }
        if let dict = input as? [String: Any] {
            for key in ["command", "cmd", "script", "query", "path", "url", "prompt", "text"] {
                if let v = dict[key] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return v
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let s = String(data: data, encoding: .utf8) {
                return s
            }
        }
        return nil
    }

    private func recordToolStarted(name: String, preview: String, callID: String?) {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        var steps = session.activities[idx] ?? []
        for i in steps.indices where steps[i].kind == "reasoning" && steps[i].isRunning {
            steps[i].isRunning = false
        }
        let detail = String(preview.prefix(2000))
        if let cid = callID, let p = steps.lastIndex(where: { $0.callID == cid && $0.kind == "tool" && $0.isRunning }) {
            steps[p].detail = detail
            steps[p].title = name
        } else {
            steps.append(ActivityStep(kind: "tool", title: name, detail: detail, isRunning: true, callID: callID))
        }
        session.activities[idx] = steps
        refreshActivityUI(messageIndex: idx)
    }

    private func recordToolCompleted(name: String, callID: String?, duration: Double?,
                                     isError: Bool, preview: String) {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        var steps = session.activities[idx] ?? []
        var pos: Int?
        if let cid = callID {
            pos = steps.lastIndex(where: { $0.callID == cid && $0.kind == "tool" })
        }
        if pos == nil {
            pos = steps.lastIndex(where: { $0.kind == "tool" && $0.title == name && $0.isRunning })
        }
        let result = preview.isEmpty ? nil : String(preview.prefix(1000))
        if let p = pos {
            steps[p].isRunning = false
            steps[p].isError = isError
            steps[p].duration = duration
            if let result = result { steps[p].result = result }
        } else {
            steps.append(ActivityStep(kind: "tool", title: name, detail: "",
                                      result: result, duration: duration,
                                      isError: isError, isRunning: false, callID: callID))
        }
        session.activities[idx] = steps
        refreshActivityUI(messageIndex: idx)
    }

    private func recordReasoning(_ text: String) {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var steps = session.activities[idx] ?? []
        if let last = steps.indices.last, steps[last].kind == "reasoning" && steps[last].isRunning {
            if clean.hasPrefix(steps[last].detail) {
                steps[last].detail = String(clean.prefix(4000))
            } else {
                steps[last].detail = String((steps[last].detail + clean).prefix(4000))
            }
        } else {
            steps.append(ActivityStep(kind: "reasoning", title: "Analysis", detail: String(clean.prefix(4000)), isRunning: true))
        }
        session.activities[idx] = steps
        refreshActivityUI(messageIndex: idx)
    }

    private func recordResponseDuration() {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        if let start = session.responseStartedAt.removeValue(forKey: idx) {
            session.responseDurations[idx] = max(0, Date().timeIntervalSince(start))
            removeCachedMessage(idx)
        }
    }

    private var syntaxRegexCache: [String: NSRegularExpression] = [:]
    private var syntaxKeywordRegexCache: [String: NSRegularExpression] = [:]

    private func cachedSyntaxRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        if let cached = syntaxRegexCache[key] { return cached }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        syntaxRegexCache[key] = regex
        return regex
    }

    private let messageDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private let messageFullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// Bubble header timestamps always carry the date: `MM-dd HH:mm` this year,
    /// `yyyy-MM-dd HH:mm` for older messages (today used to show `HH:mm` only).
    private func formatMessageTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let now = Date()
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return messageDateTimeFormatter.string(from: date)
        }
        return messageFullDateFormatter.string(from: date)
    }

    private func formatElapsed(_ seconds: Double) -> String {
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        }
        let total = Int(seconds.rounded())
        return String(format: "%dm %02ds", total / 60, total % 60)
    }

    private func finalizeActiveActivity(error: Bool) {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        guard var steps = session.activities[idx], !steps.isEmpty else { return }
        for i in steps.indices where steps[i].isRunning {
            steps[i].isRunning = false
            if error { steps[i].isError = true }
        }
        session.activities[idx] = steps
        removeCachedMessage(idx)
    }

    private func isActivityExpanded(_ index: Int, item: SessionStore) -> Bool {
        if let flag = item.activityExpanded[index] { return flag }
        return item.isRunning && item.activeAssistantIndex == index
    }

    private func toggleActivity(at index: Int) {
        guard index >= 0, index < conversation.count else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastActivityToggle, last.index == index, now - last.time < 0.35 { return }
        lastActivityToggle = (index, now)
        let expanded = isActivityExpanded(index, item: session)
        session.activityExpanded[index] = !expanded
        removeCachedMessage(index)
        renderTranscript()
        if let tc = transcript.textContainer {
            transcript.layoutManager?.ensureLayout(for: tc)
        }
        transcript.needsDisplay = true
        updateSessionTabs()
        scheduleStateSave()
    }

    private func finishGatewayRun(status: RunState, message: String) {
        guard isRunning, !gatewayRunFinished else { return }
        let wasExternalAttach = session.externalAttach
        let finishedTab = session
        gatewayRunFinished = true
        cancelAutoReconnect()
        if !suppressUI { stopWatchdog() }
        if !suppressUI {
            closeActiveApproval()
        } else if !pendingApprovals.isEmpty || !pendingClarifies.isEmpty {
            // The background tab's turn is over: nothing is waiting on the user any more.
            pendingApprovals.removeAll()
            pendingClarifies.removeAll()
        }
        gatewaySession?.invalidateAndCancel()
        gatewaySession = nil
        gatewaySSEDelegate = nil
        stopNativeBridge()
        activeRunID = nil
        if interruptedRequest || status == .stopped {
            if let idx = activeAssistantIndex, idx < conversation.count,
               assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                conversation[idx] = ("assistant", "(interrupted)")
            }
            if !suppressUI { statusLabel.stringValue = "Interrupted" }
            runState = .stopped
        } else if status == .failed {
            if let idx = activeAssistantIndex, idx < conversation.count,
               assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let retry = session.lastRequest == nil ? "" : "\n\n[Retry](hermesbar-retry://retry)"
                conversation[idx] = ("assistant", "(error) \(message)\(retry)")
            } else if session.lastRequest != nil, let idx = activeAssistantIndex, idx < conversation.count {
                // Partial reply kept: still offer Retry under the cut-off text.
                conversation[idx] = ("assistant", conversation[idx].1 + "\n\n[Retry](hermesbar-retry://retry)")
            }
            if !suppressUI { statusLabel.stringValue = message }
            runState = .failed
        } else {
            if !suppressUI { statusLabel.stringValue = message }
            runState = status
            notifyReplyIfNeeded(force: suppressUI)
        }
        recordResponseDuration()
        finalizeActiveActivity(error: runState == .failed)
        session.unreadDone = suppressUI || (panel?.isVisible != true) || !NSApp.isActive
        activeAssistantIndex = nil
        activeRequest = nil
        session.externalAttach = false
        interruptedRequest = false
        if revealTimer != nil { finishReveal() }
        activityRenderTimer?.invalidate()
        activityRenderTimer = nil
        saveState()
        renderTranscript()
        updateUnreadBadge()
        refreshTabsSoon()
        finishOrNext()
        if wasExternalAttach {
            // The attached turn carried no user bubble: reconcile now so the prompt appears.
            syncSessionTranscript(finishedTab, force: true)
        }
    }

    private func autoReconnectBackoff(_ attempt: Int) -> TimeInterval {
        switch attempt {
        case 1: return 1
        case 2: return 2
        case 3: return 4
        case 4: return 8
        default: return 8
        }
    }

    private func cancelAutoReconnect() {
        session.autoReconnectTimer?.invalidate()
        session.autoReconnectTimer = nil
        session.autoReconnectAttempt = 0
        session.autoReconnecting = false
    }

    /// A remote reply lost its ssh stream before any terminal event. Keep the turn running
    /// locally (partial text stays) and reattach automatically, at most 5 attempts with
    /// backoff. Reattach replays missed gateway frames and submits the same input_id, so a
    /// turn that kept running remotely is continued instead of duplicated.
    private func startAutoReconnect(reason: String) {
        let target = session
        withSession(target) {
            guard isRunning, !gatewayRunFinished, !interruptedRequest else { return }
            let host = (session.remoteHost?.isEmpty == false) ? session.remoteHost! : "gateway"
            if session.autoReconnectAttempt >= session.autoReconnectMax {
                let msg = "Error: connection to \(host) lost (\(session.autoReconnectMax) reconnect attempts failed)"
                logBridgeError("auto-reconnect giving up host=\(host): \(reason)")
                cancelAutoReconnect()
                markRemoteOffline()
                finishGatewayRun(status: .failed, message: msg)
                return
            }
            session.autoReconnectTimer?.invalidate()
            session.autoReconnecting = true
            markRemoteOffline()
            let attempt = session.autoReconnectAttempt + 1
            session.autoReconnectAttempt = attempt
            let delay = autoReconnectBackoff(attempt)
            logBridgeError("auto-reconnect \(attempt)/\(session.autoReconnectMax) host=\(host) delay=\(delay)s reason=\(reason)")
            if !suppressUI {
                statusLabel.stringValue = "Connection lost — reconnecting \(attempt)/\(session.autoReconnectMax) in \(Int(delay))s…"
            }
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self, weak target] _ in
                guard let self, let target else { return }
                target.autoReconnectTimer = nil
                self.withSession(target) {
                    guard self.isRunning, !self.gatewayRunFinished, !self.interruptedRequest else { return }
                    guard let request = self.activeRequest else {
                        self.cancelAutoReconnect()
                        self.finishGatewayRun(status: .failed, message: "Error: connection lost")
                        return
                    }
                    if !self.suppressUI {
                        self.statusLabel.stringValue = "Reconnecting \(self.session.autoReconnectAttempt)/\(self.session.autoReconnectMax)…"
                    }
                    self.lastProcessActivity = Date()
                    self.startNativeGatewayRun(request, reattach: true, autoReconnect: true)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            session.autoReconnectTimer = timer
            updateSessionHeader()
            refreshTabsSoon()
            updateUnreadBadge()
        }
    }

    /// A remote tab's bridge died without producing a usable reply: flag the tab as offline
    /// (header badge turns orange) until the next bridge event proves the host is back.
    private func markRemoteOffline() {
        guard let host = session.remoteHost, !host.isEmpty else { return }
        session.remoteOffline = true
        if !suppressUI { updateSessionHeader() }
    }

    private func failGatewayRun(_ message: String) {
        guard isRunning, !gatewayRunFinished else { return }
        markRemoteOffline()
        finishGatewayRun(status: .failed, message: "Error: \(message)")
    }

    private func requestGatewayStop(runID: String) {
        if nativeBridgeProcess != nil {
            writeNativeBridgeCommand(["cmd": "stop"])
            return
        }
        gatewayRequest(path: "/v1/runs/\(runID)/stop", method: "POST", body: [:]) { _ in }
    }

    private func approvalChoices(for event: [String: Any]) -> [String] {
        let raw = (event["choices"] as? [String]) ?? ["once", "deny"]
        let order = ["once", "session", "always", "deny"]
        return order.filter { raw.contains($0) } + raw.filter { !order.contains($0) }
    }

    private func approvalChoiceLabel(_ choice: String) -> String {
        let labels = ["once": "Approve Once", "session": "Approve Session", "always": "Approve Always", "deny": "Deny"]
        return labels[choice] ?? choice
    }

    private func pendingRequestID(_ event: [String: Any]) -> String {
        (event["request_id"] as? String) ?? (event["prompt_id"] as? String) ?? ""
    }

    private func presentApproval(_ event: [String: Any]) {
        pendingApprovals.append(event)
        // Approvals are always a sheet on the HermesBar panel: if the panel is hidden bring it
        // up instead of floating a separate modal that can get lost behind other windows.
        if !panel.isVisible, !suppressUI {
            showPanel()
        }
        if panel.isVisible, !suppressUI {
            if let idx = activeAssistantIndex {
                removeCachedMessage(idx)
            }
            renderTranscript()
            requestTranscriptScrollToEnd()
            statusLabel.stringValue = "Approval required"
        }
        // The tab warning (⚠) and the menu-bar title must switch to Approval even when the
        // request belongs to a background tab.
        refreshTabsSoon()
        updateUnreadBadge()
        if activeApprovalAlert == nil {
            showNextApproval()
        }
    }

    private func requestTranscriptScrollToEnd() {
        func scrollNow() {
            guard let scroll = transcriptScroll else { return }
            if let container = transcript.textContainer {
                transcript.layoutManager?.ensureLayout(for: container)
            }
            transcript.sizeToFit()
            let clip = scroll.contentView
            let maxY = max(0, transcript.frame.height - clip.bounds.height)
            scrollTargetY = maxY
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: maxY))
            scroll.reflectScrolledClipView(clip)
        }
        scrollNow()
        DispatchQueue.main.async { [weak self] in
            self?.transcript.layoutSubtreeIfNeeded()
            scrollNow()
        }
    }

    private func respondToInlineApproval(_ choice: String) {
        guard !pendingApprovals.isEmpty else { return }
        let event = pendingApprovals.removeFirst()
        let runID = activeRunID ?? (event["run_id"] as? String ?? "")
        let requestID = (event["request_id"] as? String) ?? (event["prompt_id"] as? String)
        let generation = event["execution_generation"]
        if !runID.isEmpty {
            sendApprovalResponse(runID: runID, requestID: requestID, generation: generation, choice: choice)
        }
        if !suppressUI {
            statusLabel.stringValue = choice == "deny" ? "Denied" : "Approved"
        }
        if let idx = activeAssistantIndex {
            removeCachedMessage(idx)
        }
        renderTranscript()
        updateSessionTabs()
        updateUnreadBadge()
    }

    private func showNextApproval() {
        guard activeApprovalAlert == nil, let event = pendingApprovals.first, isRunning else { return }
        let runID = activeRunID ?? (event["run_id"] as? String ?? "")
        guard !runID.isEmpty else {
            pendingApprovals.removeFirst()
            showNextApproval()
            return
        }
        let command = event["command"] as? String ?? ""
        let description = event["description"] as? String ?? ""
        let choices = approvalChoices(for: event)
        let requestID = (event["request_id"] as? String) ?? (event["prompt_id"] as? String)
        let generation = event["execution_generation"]
        let approvalSession = session

        if approvalPreviousApp == nil,
           let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !front.isTerminated {
            approvalPreviousApp = front
        }
        let alert = NSAlert()
        let alertTopic = approvalTabTopic(for: approvalSession)
        alert.messageText = sessions.count > 1
            ? "Approval Required · \(alertTopic.isEmpty ? "Chat \(currentIndex + 1)" : alertTopic)"
            : "Approval Required"
        // Long commands/scripts go in a scrollable, height-capped text view (see the
        // accessory view below) so the sheet can never grow past the screen and push
        // the action buttons out of reach.
        let screenFrame = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let alertWidth = max(420, min(680, min(screenFrame.width - 120, panel.frame.width - 60)))
        let proseStyle = NSMutableParagraphStyle()
        proseStyle.lineSpacing = 2
        proseStyle.lineBreakMode = .byCharWrapping
        let proseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: proseStyle
        ]
        let monoAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: proseStyle
        ]
        let infoAttr = NSMutableAttributedString()
        if !command.isEmpty {
            infoAttr.append(NSAttributedString(string: command, attributes: monoAttrs))
        }
        if !description.isEmpty {
            if infoAttr.length > 0 {
                infoAttr.append(NSAttributedString(string: "\n\n", attributes: proseAttrs))
            }
            infoAttr.append(NSAttributedString(string: description, attributes: proseAttrs))
        }
        if infoAttr.length == 0 {
            infoAttr.append(NSAttributedString(string: "Hermes is waiting for approval to run a command.",
                                               attributes: proseAttrs))
        }
        let textInset = NSSize(width: 10, height: 8)
        let measured = infoAttr.boundingRect(
            with: NSSize(width: max(100, alertWidth - textInset.width * 2 - 4), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let maxTextHeight = max(90, min(340, screenFrame.height * 0.36))
        let textHeight = min(maxTextHeight, max(44, ceil(measured.height) + textInset.height * 2 + 6))
        alert.informativeText = ""
        if let appIcon = NSApp.applicationIconImage {
            alert.icon = appIcon
        }

        // Keep the native alert look but place our own horizontal button row in
        // the accessory view; the built-in button is hidden to collapse its row.
        alert.addButton(withTitle: "OK")
        alert.buttons[0].isHidden = true
        alert.buttons[0].keyEquivalent = ""
        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.distribution = .fillEqually
        var buttons: [NSButton] = []
        for (index, choice) in choices.enumerated() {
            let button = NSButton(title: "\(index + 1). " + approvalChoiceLabel(choice), target: self,
                                  action: #selector(approvalAlertButtonClicked(_:)))
            button.bezelStyle = .rounded
            button.font = NSFont.systemFont(ofSize: 12)
            button.tag = index
            button.keyEquivalent = choice == "deny" ? "\r" : ""
            buttonStack.addArrangedSubview(button)
            buttons.append(button)
        }
        buttonStack.frame = NSRect(x: 0, y: 0, width: alertWidth, height: 28)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 38, width: alertWidth, height: textHeight))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.drawsBackground = true
        let infoView = NSTextView(frame: NSRect(x: 0, y: 0, width: alertWidth - 2, height: textHeight))
        infoView.isEditable = false
        infoView.isSelectable = true
        infoView.drawsBackground = true
        infoView.backgroundColor = NSColor.textBackgroundColor
        infoView.textContainerInset = textInset
        infoView.isVerticallyResizable = true
        infoView.isHorizontallyResizable = false
        infoView.autoresizingMask = [.width]
        infoView.minSize = NSSize(width: 0, height: textHeight)
        infoView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        infoView.textContainer?.widthTracksTextView = true
        infoView.textContainer?.lineFragmentPadding = 0
        infoView.textStorage?.setAttributedString(infoAttr)
        scrollView.documentView = infoView
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: alertWidth, height: textHeight + 38))
        accessory.addSubview(scrollView)
        accessory.addSubview(buttonStack)
        alert.accessoryView = accessory

        activeApprovalAlert = alert
        activeApprovalButtons = buttons
        activeApprovalChoices = choices
        activeApprovalRequestID = requestID ?? ""
        approvalModalChoice = nil

        let finish: (String) -> Void = { [weak self] choice in
            guard let self, !self.closingApproval else { return }
            self.activeApprovalAlert = nil
            self.activeApprovalButtons = []
            self.activeApprovalChoices = []
            self.activeApprovalRequestID = nil
            self.sendApprovalResponse(runID: runID, requestID: requestID, generation: generation, choice: choice)
            self.withSession(approvalSession) {
                // The event stays in pendingApprovals while the alert is up so the badge and
                // tab warning remain visible; drop it now that it has been answered.
                if let idx = self.pendingApprovals.firstIndex(where: { self.pendingRequestID($0) == (requestID ?? "") }) {
                    self.pendingApprovals.remove(at: idx)
                } else if !self.pendingApprovals.isEmpty {
                    self.pendingApprovals.removeFirst()
                }
                self.refreshTabsSoon()
                self.updateUnreadBadge()
                self.showNextApproval()
                if self.activeApprovalAlert == nil {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeApprovalAlert == nil else { return }
                        self.restoreApprovalFocus()
                    }
                }
            }
        }

        if !panel.isVisible {
            showPanel()
        }
        alert.beginSheetModal(for: panel) { [weak self] _ in
            guard let self, self.activeApprovalAlert === alert else { return }
            let choice = self.approvalModalChoice ?? "deny"
            self.approvalModalChoice = nil
            finish(choice)
        }
    }

    @objc private func approvalAlertButtonClicked(_ sender: NSButton) {
        guard let alert = activeApprovalAlert else { return }
        let index = sender.tag
        guard index >= 0, index < activeApprovalChoices.count else { return }
        approvalModalChoice = activeApprovalChoices[index]
        let window = alert.window
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: .alertFirstButtonReturn)
        } else {
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
    }

    private func restoreApprovalFocus() {
        if let prev = approvalPreviousApp, !prev.isTerminated {
            approvalPreviousApp = nil
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == prev.processIdentifier {
                return
            }
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: prev)
                prev.activate(options: [])
            } else {
                prev.activate(options: [.activateIgnoringOtherApps])
            }
        } else {
            approvalPreviousApp = nil
            if panel.isVisible {
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(inputField)
            }
        }
    }

    private func closeActiveApproval() {
        pendingApprovals.removeAll()
        pendingClarifies.removeAll()
        approvalPreviousApp = nil
        updateSessionTabs()
        updateUnreadBadge()
        guard let alert = activeApprovalAlert else { return }
        activeApprovalAlert = nil
        activeApprovalButtons = []
        activeApprovalChoices = []
        activeApprovalRequestID = nil
        approvalModalChoice = nil
        closingApproval = true
        let window = alert.window
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            NSApp.stopModal()
            window.orderOut(nil)
        }
        if !panel.isKeyWindow {
            panel.level = .normal
        }
        closingApproval = false
    }

    private func sendApprovalResponse(runID: String, requestID: String?, generation: Any?, choice: String) {
        if nativeBridgeProcess != nil {
            var cmd: [String: Any] = ["cmd": "approval", "choice": choice]
            if let requestID = requestID { cmd["request_id"] = requestID }
            if let generation = generation { cmd["execution_generation"] = generation }
            writeNativeBridgeCommand(cmd)
            statusLabel.stringValue = choice == "deny" ? "Denied" : "Approved"
            return
        }
        var body: [String: Any] = ["choice": choice]
        if let requestID = requestID { body["request_id"] = requestID }
        if let generation = generation { body["execution_generation"] = generation }
        gatewayRequest(path: "/v1/runs/\(runID)/approval", method: "POST", body: body) { [weak self] result in
            switch result {
            case .success:
                self?.statusLabel.stringValue = choice == "deny" ? "Denied" : "Approved"
            case .failure(let error):
                self?.statusLabel.stringValue = "Approval error: \(error.localizedDescription)"
            }
        }
    }

    private func stopGatewayRunSync() {
        if nativeBridgeProcess != nil {
            writeNativeBridgeCommand(["cmd": "stop"])
            stopNativeBridge()
            return
        }
        guard let runID = activeRunID, let url = URL(string: "/v1/runs/\(runID)/stop", relativeTo: gatewayBaseURL) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        req.setValue("Bearer \(gatewayAPIKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 1.2)
    }

    private func launchProcess(_ request: PendingRequest, tmp: URL) {
        let targetSession = session
        let p = Process()
        p.executableURL = URL(fileURLWithPath: hermesPath)
        var args = ["chat", "--query-file", tmp.path, "--format", "stream-json", "--source", "cli"]
        if let sid = sessionID, !sid.isEmpty {
            args += ["--resume", sid]
        }
        if let image = request.imagePath {
            args += ["--image", image]
        }
        if autoApproveCommands {
            args += ["--yolo"]
        }
        p.arguments = args

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.hermes/hermes-agent/.hermes/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
            env["HERMES_HOME"] = "\(home)/.hermes"
        }
        if let topic = topicInstructions(for: targetSession) {
            if let existing = env["HERMES_EPHEMERAL_SYSTEM_PROMPT"], !existing.isEmpty {
                env["HERMES_EPHEMERAL_SYSTEM_PROMPT"] = existing + "\n\n" + topic
            } else {
                env["HERMES_EPHEMERAL_SYSTEM_PROMPT"] = topic
            }
        }
        // The bridge forwards this as prompt.submit `api_text` (model-only, not persisted), so
        // replies print clickable absolute paths even in remote tabs where relative paths aren't linkified.
        env["HERMESBAR_TURN_HINT"] = Self.absolutePathHint
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        stdoutBuffer = ""
        stderrText = ""
        lastProcessActivity = Date()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.withSession(targetSession) {
                    self.lastProcessActivity = Date()
                    self.consumeStdout(text)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.withSession(targetSession) {
                    self.lastProcessActivity = Date()
                    self.stderrText += text
                }
            }
        }

        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self else { return }
                self.withSession(targetSession) {
                if !self.suppressUI { self.stopWatchdog() }
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                if let rest = try? outPipe.fileHandleForReading.readToEnd(), let s = String(data: rest, encoding: .utf8) {
                    self.consumeStdout(s)
                }
                if let rest = try? errPipe.fileHandleForReading.readToEnd(), let s = String(data: rest, encoding: .utf8) {
                    self.stderrText += s
                }
                if !self.stdoutBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let line = self.stdoutBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.stdoutBuffer = ""
                    self.handleEventLine(line)
                }
                try? FileManager.default.removeItem(at: tmp)

                if self.interruptedRequest {
                    if self.assistantText.isEmpty, let idx = self.activeAssistantIndex, idx < self.conversation.count {
                        self.conversation[idx] = ("assistant", "(interrupted)")
                    }
                    if !self.suppressUI { self.statusLabel.stringValue = "Interrupted" }
                    self.runState = .stopped
                } else if proc.terminationStatus != 0 && self.assistantText.isEmpty {
                    let err = self.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !self.suppressUI {
                        self.statusLabel.stringValue = "Failed: \(err.isEmpty ? "exit \(proc.terminationStatus)" : String(err.suffix(180)))"
                    }
                    self.runState = .failed
                } else if self.assistantText.isEmpty {
                    if !self.suppressUI { self.statusLabel.stringValue = "Done (no text)" }
                    self.runState = .done
                } else {
                    if !self.suppressUI { self.statusLabel.stringValue = "Done" }
                    self.runState = .done
                }

                self.recordResponseDuration()
                self.finalizeActiveActivity(error: self.runState == .failed)
                self.session.unreadDone = self.suppressUI || (self.panel?.isVisible != true) || !NSApp.isActive
                self.process = nil
                self.activeAssistantIndex = nil
                self.activeRequest = nil
                self.interruptedRequest = false
                self.saveState()
                self.renderTranscript()
                self.updateUnreadBadge()
                self.finishOrNext()
                }
            }
        }

        process = p
        do {
            try p.run()
            startWatchdog()
        } catch {
            stopWatchdog()
            if let idx = activeAssistantIndex, idx < conversation.count {
                conversation[idx] = ("assistant", "Failed to start: \(error.localizedDescription)")
            }
            activeAssistantIndex = nil
            activeRequest = nil
            process = nil
            runState = .failed
            updateUnreadBadge()
            saveState()
            renderTranscript()
            finishOrNext()
        }
    }

    private func startWatchdog() {
        guard !suppressUI else { return }
        stopWatchdog()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.checkWatchdog()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    /// Remote-run stall watchdog. On a half-open tunnel (e.g. frp/TUN) ssh keepalives are answered
    /// but no data arrives and the ssh process never exits, so the termination-based auto-reconnect
    /// never fires. After 2 silent minutes with no pending approval/clarify, probe the gateway over a
    /// fresh ssh; once the gateway is no longer running this turn, terminate the bridge so the normal
    /// reattach path replays the missed frames (session.events.since / prompt.receipt) and the
    /// terminal event. Runs per session (`withSession`), so background tabs recover too.
    private func startRemoteStallWatch(_ target: SessionStore, host: String) {
        target.remoteStallTimer?.invalidate()
        target.remoteStallProbeAt = nil
        let timer = Timer(timeInterval: 20.0, repeats: true) { [weak self, weak target] _ in
            guard let self, let target else { return }
            self.withSession(target) { self.checkRemoteStall(target: target, host: host) }
        }
        RunLoop.main.add(timer, forMode: .common)
        target.remoteStallTimer = timer
    }

    private func checkRemoteStall(target: SessionStore, host: String) {
        func stop() {
            target.remoteStallTimer?.invalidate()
            target.remoteStallTimer = nil
        }
        guard isRunning, !gatewayRunFinished, !session.autoReconnecting,
              nativeBridgeMode == "run", nativeBridgeProcess != nil else {
            if !isRunning || nativeBridgeProcess == nil { stop() }
            return
        }
        guard pendingApprovals.isEmpty, pendingClarifies.isEmpty else { return }
        let idle = Date().timeIntervalSince(lastProcessActivity)
        guard idle >= 120 else { return }
        if let last = target.remoteStallProbeAt, Date().timeIntervalSince(last) < 20 { return }
        target.remoteStallProbeAt = Date()
        let sid = sessionID ?? ""
        probeRemoteTurnState(host: host, sid: sid) { [weak self, weak target] result in
            guard let self, let target else { return }
            self.withSession(target) {
                guard self.isRunning, !self.gatewayRunFinished, !self.session.autoReconnecting,
                      let proc = self.nativeBridgeProcess, proc.isRunning else { return }
                let ok = (result["ok"] as? Bool) ?? false
                let running = (result["running"] as? Bool) ?? false
                if ok && running { return }  // gateway still mid-turn (long tool call): keep waiting
                let why = ok ? "gateway finished while the bridge stream was silent" : "stall probe failed"
                let idle = Int(Date().timeIntervalSince(self.lastProcessActivity))
                self.logBridgeError("remote stall: host=\(host) sid=\(sid) idle=\(idle)s — \(why); terminating bridge to reattach")
                proc.terminate()
            }
        }
    }

    /// Read-only gateway probe for the stall watchdog; unlike `probeRemoteSession` it runs while
    /// the tab is sending.
    private func probeRemoteTurnState(host: String, sid: String, completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.ensureRemoteBridge(host: host) else {
                DispatchQueue.main.async { completion(["ok": false, "error": "cannot reach host"]) }
                return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + self.sshOptions + [host, self.remoteBridgeCommand(
                mode: "probe", sid: sid, text: nil, command: nil)]
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var parsed: [String: Any]?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                    if obj["event"] as? String == "probe.result" { parsed = obj; break }
                }
            } catch {
                parsed = nil
            }
            let result = parsed ?? ["ok": false, "error": "no reply"]
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Local twin of the remote stall watchdog: a local bridge whose event stream goes silent
    /// while the turn is still live (gateway ran the turn server-side) is terminated so the
    /// normal auto-reconnect path reattaches with `--reattach` and replays missed frames.
    private func startLocalStallWatch(_ target: SessionStore) {
        target.remoteStallTimer?.invalidate()
        target.remoteStallProbeAt = nil
        let timer = Timer(timeInterval: 20.0, repeats: true) { [weak self, weak target] _ in
            guard let self, let target else { return }
            self.withSession(target) { self.checkLocalStall(target: target) }
        }
        RunLoop.main.add(timer, forMode: .common)
        target.remoteStallTimer = timer
    }

    private func checkLocalStall(target: SessionStore) {
        func stop() {
            target.remoteStallTimer?.invalidate()
            target.remoteStallTimer = nil
        }
        guard isRunning, !gatewayRunFinished, !session.autoReconnecting,
              nativeBridgeMode == "run", let proc = nativeBridgeProcess, proc.isRunning else {
            if !isRunning || nativeBridgeProcess == nil { stop() }
            return
        }
        guard pendingApprovals.isEmpty, pendingClarifies.isEmpty else { return }
        let idle = Date().timeIntervalSince(lastProcessActivity)
        guard idle >= 120 else { return }
        if let last = target.remoteStallProbeAt, Date().timeIntervalSince(last) < 20 { return }
        target.remoteStallProbeAt = Date()
        guard let sid = sessionID, !sid.isEmpty else { return }
        probeLocalTurnState(sid: sid) { [weak self, weak target] result in
            guard let self, let target else { return }
            self.withSession(target) {
                guard self.isRunning, !self.gatewayRunFinished, !self.session.autoReconnecting,
                      let proc = self.nativeBridgeProcess, proc.isRunning else { return }
                let ok = (result["ok"] as? Bool) ?? false
                let running = (result["running"] as? Bool) ?? false
                if ok && running { return }
                let why = ok ? "gateway finished while the bridge stream was silent" : "stall probe failed"
                let idle = Int(Date().timeIntervalSince(self.lastProcessActivity))
                self.logBridgeError("local stall: sid=\(sid) idle=\(idle)s — \(why); terminating bridge to reattach")
                self.session.localStallReattachPending = true
                proc.terminate()
            }
        }
    }

    /// Read-only local gateway probe (`hermes_gateway_bridge.py probe`): reports whether the
    /// session is running on the gateway side.
    private func probeLocalTurnState(sid: String, completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: self.hermesPythonPath)
            p.arguments = [self.gatewayBridgeScriptPath, "probe", "--session-id", sid]
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PYTHONPATH"] = "\(home)/.hermes/hermes-agent"
            if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
                env["HERMES_HOME"] = "\(home)/.hermes"
            }
            p.environment = env
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var parsed: [String: Any]?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                    if obj["event"] as? String == "probe.result" { parsed = obj; break }
                }
            } catch {
                parsed = nil
            }
            let result = parsed ?? ["ok": false, "error": "no reply"]
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func attachExternalRun(sid: String) {
        finishReveal()
        logBridgeError("external run detected sid=\(sid) — attaching bridge")
        session.externalAttach = true
        session.remoteBusy = false
        let request = PendingRequest(query: "", userVisible: "")
        activeRequest = request
        interruptedRequest = false
        assistantText = ""
        visibleAssistantText = ""
        conversation.append(("assistant", ""))
        activeAssistantIndex = conversation.count - 1
        if let idx = activeAssistantIndex {
            session.messageTimes[idx] = Date()
            session.activities[idx] = []
            session.activityExpanded.removeValue(forKey: idx)
            session.responseStartedAt[idx] = Date()
            session.responseDurations.removeValue(forKey: idx)
            removeCachedMessage(idx)
        }
        renderTranscript()
        requestTranscriptScrollToEnd()
        setRunning(true)
        runState = .running
        updateSessionTabs()
        refreshTabsSoon()
        scheduleStateSave()
        if !suppressUI { statusLabel.stringValue = "Attaching to running turn…" }
        gatewayRunFinished = false
        activeRunID = "local-attach-" + UUID().uuidString
        lastProcessActivity = Date()
        startWatchdog()
        startNativeBridge(mode: "run", sessionID: sid, text: "", command: nil,
                          inputID: nil, reattach: true, autoReconnect: false, attachOnly: true)
    }

    private func checkWatchdog() {
        guard isRunning, process?.isRunning == true || activeRunID != nil else {
            stopWatchdog()
            return
        }
        let idle = Int(Date().timeIntervalSince(lastProcessActivity))
        if idle >= 120, !session.autoReconnecting, session.autoReconnectTimer == nil {
            statusLabel.stringValue = "No output for \(idle / 60)m"
        }
    }

    private func interruptCurrentRequest() {
        guard isRunning else { return }
        cancelAutoReconnect()
        interruptedRequest = true
        statusLabel.stringValue = "Interrupted"
        if useGatewayMode, let runID = activeRunID {
            closeActiveApproval()
            requestGatewayStop(runID: runID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self, self.isRunning, self.activeRunID == runID else { return }
                self.finishGatewayRun(status: .stopped, message: "Interrupted")
            }
            return
        }
        if useGatewayMode, activeRunID == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.isRunning, self.activeRunID == nil else { return }
                self.finishGatewayRun(status: .stopped, message: "Interrupted")
            }
            return
        }
        guard let p = process, p.isRunning else { return }
        p.interrupt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.process === p, p.isRunning else { return }
            p.terminate()
        }
    }

    private func finishOrNext() {
        if !queuedRequests.isEmpty {
            let next = queuedRequests.removeFirst()
            startRequest(next)
        } else {
            setRunning(false)
        }
    }

    private func consumeStdout(_ text: String) {
        stdoutBuffer += text
        while let newline = stdoutBuffer.firstIndex(of: "\n") {
            let line = String(stdoutBuffer[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
            stdoutBuffer = String(stdoutBuffer[stdoutBuffer.index(after: newline)...])
            guard !line.isEmpty else { continue }
            handleEventLine(line)
        }
    }

    private func handleEventLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        if type == "text", let delta = obj["text"] as? String {
            assistantText += delta
            updateAssistantMessage()
        } else if type == "tool_use" {
            let name = obj["name"] as? String ?? "tool"
            let detail = activityDetail(from: obj["input"]) ?? (obj["preview"] as? String ?? "")
            recordToolStarted(name: name, preview: detail, callID: obj["tool_call_id"] as? String)
            if !suppressUI { statusLabel.stringValue = "Tool: \(name)" }
        } else if type == "tool_result" {
            let name = obj["name"] as? String ?? "tool"
            let output = obj["output"] as? String ?? ""
            let duration = (obj["duration_ms"] as? NSNumber).map { $0.doubleValue / 1000.0 }
            recordToolCompleted(name: name, callID: obj["tool_call_id"] as? String,
                                duration: duration, isError: obj["is_error"] as? Bool ?? false,
                                preview: output)
            if !suppressUI { statusLabel.stringValue = "Replying…" }
        } else if type == "result" {
            if let sid = obj["session_id"] as? String, !sid.isEmpty {
                sessionID = sid
            }
            if let final = obj["text"] as? String, !final.isEmpty {
                assistantText = final
            }
            updateAssistantMessage()
            saveState()
            if let error = obj["error"] as? String, !error.isEmpty {
                statusLabel.stringValue = "Error: \(error)"
            }
            notifyReplyIfNeeded()
        }
    }

    private func longestCommonPrefix(_ a: String, _ b: String) -> String {
        var i = a.startIndex
        var j = b.startIndex
        var end = a.startIndex
        while i < a.endIndex, j < b.endIndex, a[i] == b[j] {
            i = a.index(after: i)
            j = b.index(after: j)
            end = i
        }
        return String(a[a.startIndex..<end])
    }

    private func updateAssistantMessage() {
        guard let idx = activeAssistantIndex, idx < conversation.count else { return }
        if suppressUI {
            conversation[idx] = ("assistant", assistantText)
            return
        }
        revealIndex = idx
        if !assistantText.hasPrefix(visibleAssistantText) {
            // Final text may differ slightly from the streamed accumulation;
            // keep the shared prefix instead of clearing and replaying it all.
            visibleAssistantText = longestCommonPrefix(assistantText, visibleAssistantText)
        }
        if assistantText == visibleAssistantText || assistantText.isEmpty {
            conversation[idx] = ("assistant", visibleAssistantText)
            renderTranscript()
            return
        }
        if visibleAssistantText.isEmpty {
            conversation[idx] = ("assistant", visibleAssistantText)
            renderTranscript()
        }
        // Otherwise let the reveal timer drive rendering so bursts of SSE
        // deltas coalesce into one render per frame.
        startRevealTimer()
    }

    private var revealFrameRate: Double {
        // Cap at 30fps: each frame reparses the tail and relayouts the transcript,
        // so matching a 120Hz ProMotion display just starves keyboard input.
        return 30.0
    }

    private func startRevealTimer() {
        guard !suppressUI, revealTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / revealFrameRate, repeats: true) { [weak self] _ in
            self?.stepReveal()
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        revealTimer = timer
    }

    private func stopRevealTimer() {
        revealTimer?.invalidate()
        revealTimer = nil
    }

    private var lastTypingAt: Date?

    private func stepReveal() {
        guard let idx = revealIndex, idx < conversation.count else {
            stopRevealTimer()
            return
        }
        if let last = lastTypingAt, Date().timeIntervalSince(last) < 0.25 { return }
        let target = assistantText
        if !target.hasPrefix(visibleAssistantText) {
            visibleAssistantText = longestCommonPrefix(target, visibleAssistantText)
        }
        if visibleAssistantText.count >= target.count {
            conversation[idx] = ("assistant", target)
            renderTranscriptForReveal()
            stopRevealTimer()
            saveState()
            return
        }
        let targetFrames = max(30.0, 1.5 * revealFrameRate)
        let chunk = max(1, Int(ceil(Double(target.count) / targetFrames)))
        let nextCount = min(target.count, visibleAssistantText.count + chunk)
        visibleAssistantText = String(target.prefix(nextCount))
        conversation[idx] = ("assistant", visibleAssistantText)
        renderTranscriptForReveal()
        if visibleAssistantText == target {
            stopRevealTimer()
            saveState()
        }
    }

    private func renderTranscriptForReveal() {
        if panel?.isVisible == true {
            renderTranscript()
        } else {
            transcriptStaleWhileHidden = true
        }
    }

    private func finishReveal(render: Bool = true) {
        if let idx = revealIndex, idx < conversation.count, !assistantText.isEmpty {
            conversation[idx] = ("assistant", assistantText)
            if render { renderTranscriptForReveal() }
        }
        stopRevealTimer()
        revealIndex = nil
        visibleAssistantText = ""
    }

    private func normalizedLocalPath(_ path: String) -> String? {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("http://") || p.hasPrefix("https://") { return nil }
        if p.hasPrefix("file://"), let url = URL(string: p) { p = url.path }
        if p.hasPrefix("~") { p = (p as NSString).expandingTildeInPath }
        return p
    }

    private func isTextDocument(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ["txt", "md", "markdown", "log", "json", "jsonl", "yaml", "yml", "toml",
                "ini", "conf", "cfg", "csv", "tsv", "xml", "html", "htm", "css", "js", "ts",
                "py", "c", "h", "cpp", "hpp", "swift", "sh", "bash", "zsh", "sql", "rst",
                "tex", "plist", "env"].contains(ext)
    }

    private func syntaxLanguage(forPath path: String) -> String? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "py": return "python"
        case "sh", "bash", "zsh": return "shell"
        case "json": return "json"
        case "html", "htm", "xml": return "html"
        case "md", "markdown": return "markdown"
        case "yml", "yaml": return "yaml"
        case "toml", "ini", "conf", "cfg", "env": return ext
        case "sql": return "sql"
        case "js", "jsx", "ts", "tsx", "swift", "c", "h", "cpp", "hpp", "cc",
             "java", "go", "rs", "css", "scss", "less":
            return ext
        default: return nil
        }
    }

    private func styledTextPreview(_ preview: String, path: String, font: NSFont, color: NSColor,
                                   paragraphStyle: NSParagraphStyle, onDark: Bool, linkURL: URL) -> NSMutableAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle,
            hermesContentBlockAttribute: true,
            hermesContentBlockLinkAttribute: linkURL
        ]
        let attr = NSMutableAttributedString(string: preview, attributes: attrs)
        if let lang = syntaxLanguage(forPath: path) {
            applySyntaxHighlighting(to: attr, range: NSRange(location: 0, length: attr.length),
                                    language: lang, onDark: onDark)
        }
        attr.addAttribute(hermesContentBlockLinkAttribute, value: linkURL,
                          range: NSRange(location: 0, length: attr.length))
        return attr
    }

    private func textDocumentPreview(_ path: String, maxLines: Int = 4, maxChars: Int = 240) -> String? {
        guard let local = normalizedLocalPath(path), isTextDocument(local) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: local)) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16384), !data.isEmpty else { return nil }
        var text: String?
        if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else if data.contains(0), let utf16 = String(data: data, encoding: .utf16) {
            text = utf16
        } else {
            text = String(decoding: data, as: UTF8.self)
        }
        guard var body = text else { return nil }
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        body = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = body.components(separatedBy: "\n")
        var truncated = false
        if lines.count > maxLines {
            lines = Array(lines.prefix(maxLines))
            truncated = true
        }
        var preview = lines.map { $0.replacingOccurrences(of: "\t", with: "    ").trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        if preview.count > maxChars {
            preview = String(preview.prefix(maxChars))
            truncated = true
        }
        if truncated { preview += " …" }
        return preview.isEmpty ? "(empty file)" : preview
    }

    private func isImageFile(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "webp", "heic", "gif", "bmp", "tiff"].contains(ext)
    }

    private func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private func startClipboardMonitor() {
        guard clipboardTimer == nil else { return }
        lastClipboardChangeCount = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.checkClipboardForAttachments()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    private func checkClipboardForAttachments() {
        guard panel != nil, panel.isVisible else { return }
        let pb = NSPasteboard.general
        let change = pb.changeCount
        guard change != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = change
        guard change != internalPasteboardChangeCount else { return }
        // Ignore only text that echoes a selection inside HermesBar itself;
        // screenshots (Cmd+Ctrl+Shift+4) and clipboard updates from other tools
        // can arrive while the panel is still the key window.
        if let text = pb.string(forType: .string), isInternalTextCopy(text) {
            return
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            attachFiles(urls)
            return
        }
        if let imageURL = saveClipboardImage() {
            attachFiles([imageURL])
            return
        }
        if let text = pb.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendClipboardText(text)
        }
    }

    private func isInternalTextCopy(_ text: String) -> Bool {
        guard panel.isKeyWindow else { return false }
        if let editor = inputField.currentEditor() as? NSTextView {
            let range = editor.selectedRange()
            if range.length > 0,
               let selected = (editor.string as NSString?)?.substring(with: range),
               selected == text {
                return true
            }
        }
        let range = transcript.selectedRange()
        if range.length > 0 {
            let ns = transcript.string as NSString
            if range.location + range.length <= ns.length,
               ns.substring(with: range) == text {
                return true
            }
        }
        return false
    }

    private func appendClipboardText(_ text: String) {
        let combined = inputField.stringValue + text
        inputField.stringValue = combined
        session.draft = combined
        updateInputHeight()
        updateSuggestions()
        scheduleStateSave()
        if let editor = inputField.currentEditor(), !isComposingInline {
            editor.selectedRange = NSRange(location: (combined as NSString).length, length: 0)
        }
    }

    /// Daily 04:00 topic-only rollover: each tab with activity since the last boundary is
    /// compressed into a summary focused on its tab title, so the gateway rotates it to a
    /// fresh session that keeps only topic-relevant context.
    private func startDailyTopicReset() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        scheduleDailyResetTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.maybeRunDailyTopicReset()
        }
    }

    private func scheduleDailyResetTimer() {
        dailyResetTimer?.invalidate()
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 4
        comps.minute = 0
        comps.second = 5
        var fire = cal.date(from: comps) ?? Date()
        if fire <= Date() {
            fire = cal.date(byAdding: .day, value: 1, to: fire) ?? Date()
        }
        let timer = Timer(fire: fire, interval: 0, repeats: false) { [weak self] _ in
            self?.maybeRunDailyTopicReset()
            self?.scheduleDailyResetTimer()
        }
        RunLoop.main.add(timer, forMode: .common)
        dailyResetTimer = timer
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        maybeRunDailyTopicReset()
    }

    private func lastDailyResetBoundary() -> Date {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 4
        comps.minute = 0
        comps.second = 0
        var boundary = cal.date(from: comps) ?? Date()
        if boundary > Date() {
            boundary = cal.date(byAdding: .day, value: -1, to: boundary) ?? boundary
        }
        return boundary
    }

    private func maybeRunDailyTopicReset() {
        let boundary = lastDailyResetBoundary()
        let key = "HermesBarDailyResetStamp"
        let lastStamp = UserDefaults.standard.double(forKey: key)
        if lastStamp >= boundary.timeIntervalSince1970 { return }
        UserDefaults.standard.set(boundary.timeIntervalSince1970, forKey: key)
        // Tabs with activity in the window since the previous boundary (or since the last
        // run, when the app missed several days while asleep/closed).
        var windowStart = Calendar.current.date(byAdding: .day, value: -1, to: boundary) ?? boundary
        if lastStamp > 0 && lastStamp < windowStart.timeIntervalSince1970 {
            windowStart = Date(timeIntervalSince1970: lastStamp)
        }
        var delay = 0.0
        for tab in sessions {
            guard let sid = tab.sessionID, sid.hasPrefix("local-") else { continue }
            guard !tab.isRunning, tab.nativeBridgeProcess == nil else { continue }
            let hasUser = tab.conversation.contains {
                $0.0 == "user" && !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard hasUser else { continue }
            let activeInWindow = tab.messageTimes.isEmpty
                || tab.messageTimes.values.contains(where: { $0 >= windowStart })
            guard activeInWindow else { continue }
            let topic = (tab.customTitle ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            let command = topic.isEmpty
                ? "/compress"
                : "/compress 只保留与主题「\(topic)」相关的上下文；与主题无关的内容全部丢弃，不要写入摘要。"
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak tab] in
                guard let self, let tab, !tab.isRunning, tab.nativeBridgeProcess == nil else { return }
                self.withSession(tab) {
                    self.startNativeBridge(mode: "slash", sessionID: sid, text: nil, command: command)
                    self.session.silentSlash = true
                }
            }
            delay += 3.0
        }
    }

    private func startUsageMonitor() {
        refreshUsage()
        let timer = Timer(timeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.refreshUsage()
        }
        RunLoop.main.add(timer, forMode: .common)
        usageTimer = timer
    }

    private func refreshUsage() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let today = AppDelegate.todayDeepSeekUsage()
            let balance = AppDelegate.fetchDeepSeekBalance()
            DispatchQueue.main.async {
                guard let self else { return }
                self.usageTodayCalls = today.calls
                self.usageTodayCost = today.cost
                if let balance {
                    self.usageBalance = balance.display
                    self.updateTodaySpend(balance)
                }
                self.updateUsageLabel()
            }
        }
    }

    private func updateUsageLabel() {
        guard usageLabel != nil else { return }
        var parts = ["DeepSeek"]
        parts.append("Balance " + (usageBalance ?? "—"))
        if let spend = usageTodaySpend {
            parts.append("Today \(spend)")
        } else {
            let cost = String(format: "$%.2f", usageTodayCost)
            parts.append("Today \(cost)")
        }
        parts.append("\(usageTodayCalls) calls")
        let peak = AppDelegate.deepSeekPeakNow()
        parts.append(peak ? "PEAK ×2" : "OFF-PEAK")
        usageLabel.stringValue = parts.joined(separator: "  ·  ")
        usageLabel.toolTip = "DeepSeek peak pricing: 2x on Mon–Fri 01–04 & 06–10 UTC (Beijing 09:00–12:00, 14:00–18:00). Now: " + (peak ? "PEAK (2x)" : "off-peak (1x)")
        usageLabel.textColor = peak ? .systemOrange : .secondaryLabelColor
        refreshCurrentTabTokens()
    }

    private func refreshCurrentTabTokens() {
        guard tokenStack != nil else { return }
        guard let sid = session.sessionID else {
            tokLabel.stringValue = "Tok 0"
            costLabel.stringValue = ""
            ctxLabel.stringValue = "· Ctx —"
            winLabel.stringValue = "· Win —"
            return
        }
        if let host = session.remoteHost, !host.isEmpty {
            if let cached = tokenStatsCache[sid] {
                applyTokenLabel(sid: sid, stats: cached)
            } else {
                tokLabel.stringValue = "Tok —"
                costLabel.stringValue = ""
                if let total = promptTotalsBySession[sid] {
                    ctxLabel.stringValue = "· Ctx " + AppDelegate.compactTokenCount(total)
                } else {
                    ctxLabel.stringValue = "· Ctx —"
                }
                if let used = contextTokensBySession[sid], let maxTok = contextMaxBySession[sid], maxTok > 0 {
                    let pct = Int((Double(used) / Double(maxTok) * 100).rounded())
                    winLabel.stringValue = "· Win " + String(pct) + "%"
                } else {
                    winLabel.stringValue = "· Win —"
                }
            }
            // Tok/Cost come from the SSH host's own state.db; throttle to one ssh per 15 s.
            let last = remoteUsageFetchedAt[sid] ?? .distantPast
            if Date().timeIntervalSince(last) >= 15 {
                remoteUsageFetchedAt[sid] = Date()
                fetchRemoteUsageTotals(host: host, sid: sid)
            }
            return
        }
        if let cached = tokenStatsCache[sid] {
            applyTokenLabel(sid: sid, stats: cached)
        }
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/state.db").path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 200)
            var inputTokens = 0, outputTokens = 0, cacheRead = 0, cacheWrite = 0, calls = 0
            var cost = 0.0
            var stmt: OpaquePointer?
            let sql = "SELECT COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(cache_read_tokens),0), COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(api_call_count),0), COALESCE(SUM(estimated_cost_usd),0) FROM session_model_usage WHERE session_id=?"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                if sqlite3_step(stmt) == SQLITE_ROW {
                    inputTokens = Int(sqlite3_column_int64(stmt, 0))
                    outputTokens = Int(sqlite3_column_int64(stmt, 1))
                    cacheRead = Int(sqlite3_column_int64(stmt, 2))
                    cacheWrite = Int(sqlite3_column_int64(stmt, 3))
                    calls = Int(sqlite3_column_int64(stmt, 4))
                    cost = sqlite3_column_double(stmt, 5)
                }
            }
            if stmt != nil { sqlite3_finalize(stmt) }
            let stats = (input: inputTokens, output: outputTokens, cacheRead: cacheRead, cacheWrite: cacheWrite, calls: calls, cost: cost)
            DispatchQueue.main.async {
                guard let self else { return }
                self.tokenStatsCache[sid] = stats
                guard self.session.sessionID == sid else { return }
                self.applyTokenLabel(sid: sid, stats: stats)
            }
        }
    }

    private var remoteUsageFetchedAt: [String: Date] = [:]

    /// Read-only sqlite3 query on an SSH host's Hermes state.db (background; 8 s ssh cap).
    private func remoteSQLite(host: String, sql: String, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + self.sshOptions + [host,
                "sqlite3 -readonly \"$HOME/.hermes/state.db\" " + shellQuoted(sql)]
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var text: String?
            do {
                try p.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) {
                    if p.isRunning { p.terminate() }
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if p.terminationStatus == 0 { text = String(data: data, encoding: .utf8) }
            } catch {
                text = nil
            }
            DispatchQueue.main.async { completion(text) }
        }
    }

    /// Remote tab Tok/Cost: same `session_model_usage` sums the local path reads natively.
    private func fetchRemoteUsageTotals(host: String, sid: String) {
        let sql = "SELECT COALESCE(SUM(input_tokens),0)||'|'||COALESCE(SUM(output_tokens),0)||'|'||"
            + "COALESCE(SUM(cache_read_tokens),0)||'|'||COALESCE(SUM(cache_write_tokens),0)||'|'||"
            + "COALESCE(SUM(api_call_count),0)||'|'||COALESCE(SUM(estimated_cost_usd),0) "
            + "FROM session_model_usage WHERE session_id='\(sid)'"
        remoteSQLite(host: host, sql: sql) { [weak self] text in
            guard let self, let line = (text ?? "").split(separator: "\n").first.map(String.init) else { return }
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 6,
                  let input = Int(f[0]), let output = Int(f[1]),
                  let cacheRead = Int(f[2]), let cacheWrite = Int(f[3]),
                  let calls = Int(f[4]), let cost = Double(f[5]) else { return }
            let stats = (input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, calls: calls, cost: cost)
            self.tokenStatsCache[sid] = stats
            guard self.session.sessionID == sid else { return }
            self.applyTokenLabel(sid: sid, stats: stats)
        }
    }

    private func applyTokenLabel(sid: String, stats: (input: Int, output: Int, cacheRead: Int, cacheWrite: Int, calls: Int, cost: Double)) {
        guard tokenStack != nil, session.sessionID == sid else { return }
        let ioTotal = stats.input + stats.output
        let ctx = contextTokensBySession[sid]
        let costText = String(format: "$%.3f", stats.cost)
        tokLabel.stringValue = "Tok " + AppDelegate.compactTokenCount(ioTotal)
        costLabel.stringValue = "· " + costText
        if let total = promptTotalsBySession[sid] {
            ctxLabel.stringValue = "· Ctx " + AppDelegate.compactTokenCount(total)
        } else {
            ctxLabel.stringValue = "· Ctx —"
        }
        if let used = ctx {
            let maxTok = contextMaxBySession[sid] ?? 0
            if maxTok > 0 {
                let pct = Int((Double(used) / Double(maxTok) * 100).rounded())
                winLabel.stringValue = "· Win " + String(pct) + "%"
            } else {
                winLabel.stringValue = "· Win —"
            }
        } else {
            winLabel.stringValue = "· Win —"
        }
    }

    // MARK: - Header breakdown popovers

    private func setHeaderHover(_ kind: String, inside: Bool) {
        headerHoverTimer?.invalidate()
        headerHoverTimer = nil
        if inside {
            let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
                guard let self else { return }
                if kind == "tok" {
                    self.showTokenBreakdown()
                } else if kind == "ctx" {
                    self.showCtxBreakdown()
                } else if kind == "win" {
                    self.showContextBreakdown(anchor: self.winLabel)
                } else {
                    self.showContextBreakdown()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            headerHoverTimer = timer
        } else {
            let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
                guard let self else { return }
                if let popWin = self.infoPopover?.contentViewController?.view.window,
                   popWin.isVisible, popWin.frame.contains(NSEvent.mouseLocation) { return }
                self.infoPopover?.performClose(nil)
                self.infoPopover = nil
            }
            RunLoop.main.add(timer, forMode: .common)
            headerHoverTimer = timer
        }
    }

    private func showTextPopover(anchor: NSView?, text: String) {
        if let existing = infoPopover { existing.performClose(nil) }
        let width: CGFloat = 360
        let attr = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ])
        let bounding = attr.boundingRect(with: NSSize(width: width - 24, height: 2000),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = ceil(bounding.height) + 20
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = attr
        label.maximumNumberOfLines = 0
        label.isSelectable = true
        label.frame = NSRect(x: 12, y: 10, width: width - 24, height: height - 20)
        container.addSubview(label)
        let vc = NSViewController()
        vc.view = container
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = false
        pop.contentViewController = vc
        pop.contentSize = NSSize(width: width, height: height)
        infoPopover = pop
        guard let anchor = anchor else { return }
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    /// Shared Tok breakdown text for local and remote tabs (remote passes its host name).
    private static func tokenBreakdownText(title: String, host: String?,
                                           rows: [(task: String, calls: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double)]) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        func n(_ v: Int) -> String { nf.string(from: NSNumber(value: v)) ?? "\(v)" }
        let totalIn = rows.reduce(0) { $0 + $1.input }
        let totalOut = rows.reduce(0) { $0 + $1.output }
        let cacheR = rows.reduce(0) { $0 + $1.cacheRead }
        let cacheW = rows.reduce(0) { $0 + $1.cacheWrite }
        let calls = rows.reduce(0) { $0 + $1.calls }
        let cost = rows.reduce(0.0) { $0 + $1.cost }
        var lines: [String] = []
        lines.append("Tok breakdown" + (title.isEmpty ? "" : " · \(title)") + (host.map { " · remote \($0)" } ?? ""))
        lines.append("")
        lines.append("Input        " + n(totalIn))
        lines.append("Output       " + n(totalOut))
        lines.append("Cache read   " + n(cacheR))
        lines.append("Cache write  " + n(cacheW))
        lines.append("Calls        " + n(calls))
        lines.append("Cost         " + String(format: "$%.3f", cost))
        if rows.count > 1 || (rows.first?.task.isEmpty == false) {
            lines.append("")
            lines.append("By task")
            for r in rows {
                let name = r.task.isEmpty ? "main" : r.task
                lines.append("\(name)  \(n(r.calls)) calls · \(n(r.input + r.output)) tok · " + String(format: "$%.3f", r.cost))
            }
        }
        lines.append("")
        lines.append("Tok = Input + Output (excludes cache read/write)")
        return lines.joined(separator: "\n")
    }

    private func showTokenBreakdown() {
        let sid = session.sessionID ?? ""
        let title = session.customTitle ?? ""
        if let host = session.remoteHost, !host.isEmpty {
            guard !sid.isEmpty else {
                showTextPopover(anchor: tokLabel, text: "Remote tab · \(host)\nNo session yet.")
                return
            }
            let sql = "SELECT printf('%s|%d|%d|%d|%d|%d|%.6f', COALESCE(task,''), COALESCE(SUM(api_call_count),0), "
                + "COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(cache_read_tokens),0), "
                + "COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(estimated_cost_usd),0)) "
                + "FROM session_model_usage WHERE session_id='\(sid)' GROUP BY task ORDER BY SUM(estimated_cost_usd) DESC"
            remoteSQLite(host: host, sql: sql) { [weak self] text in
                guard let self else { return }
                let rows: [(task: String, calls: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double)] =
                    (text ?? "").split(separator: "\n").compactMap { line in
                        let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                        guard f.count == 7, let calls = Int(f[1]), let input = Int(f[2]), let output = Int(f[3]),
                              let cacheRead = Int(f[4]), let cacheWrite = Int(f[5]), let cost = Double(f[6]) else { return nil }
                        return (task: f[0], calls: calls, input: input, output: output,
                                cacheRead: cacheRead, cacheWrite: cacheWrite, cost: cost)
                    }
                let body = rows.isEmpty
                    ? "Remote tab · \(host)\nNo usage rows yet for this session."
                    : Self.tokenBreakdownText(title: title, host: host, rows: rows)
                self.showTextPopover(anchor: self.tokLabel, text: body)
            }
            return
        }
        let dbPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/state.db").path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var rows: [(task: String, calls: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double)] = []
            var db: OpaquePointer?
            if !sid.isEmpty, sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
                sqlite3_busy_timeout(db, 200)
                let sql = "SELECT COALESCE(task,''), COALESCE(SUM(api_call_count),0), COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(cache_read_tokens),0), COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(estimated_cost_usd),0) FROM session_model_usage WHERE session_id=? GROUP BY task ORDER BY 7 DESC"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let task = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                        rows.append((task,
                                     Int(sqlite3_column_int64(stmt, 1)),
                                     Int(sqlite3_column_int64(stmt, 2)),
                                     Int(sqlite3_column_int64(stmt, 3)),
                                     Int(sqlite3_column_int64(stmt, 4)),
                                     Int(sqlite3_column_int64(stmt, 5)),
                                     sqlite3_column_double(stmt, 6)))
                    }
                }
                if stmt != nil { sqlite3_finalize(stmt) }
                sqlite3_close(db)
            }
            let text = Self.tokenBreakdownText(title: title, host: nil, rows: rows)
            DispatchQueue.main.async {
                self?.showTextPopover(anchor: self?.tokLabel, text: text)
            }
        }
    }

    private func showCtxBreakdown() {
        if let host = session.remoteHost, !host.isEmpty {
            showTextPopover(anchor: ctxLabel, text: "Remote tab · \(host)\nCtx breakdown lives in the remote host's state.db.")
            return
        }
        let sid = session.sessionID ?? ""
        let title = session.customTitle ?? ""
        let dbPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/state.db").path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var rows: [(task: String, calls: Int, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double)] = []
            var db: OpaquePointer?
            if !sid.isEmpty, sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
                sqlite3_busy_timeout(db, 200)
                let sql = "SELECT COALESCE(task,''), COALESCE(SUM(api_call_count),0), COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(cache_read_tokens),0), COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(estimated_cost_usd),0) FROM session_model_usage WHERE session_id=? GROUP BY task ORDER BY 7 DESC"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let task = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                        rows.append((task,
                                     Int(sqlite3_column_int64(stmt, 1)),
                                     Int(sqlite3_column_int64(stmt, 2)),
                                     Int(sqlite3_column_int64(stmt, 3)),
                                     Int(sqlite3_column_int64(stmt, 4)),
                                     Int(sqlite3_column_int64(stmt, 5)),
                                     sqlite3_column_double(stmt, 6)))
                    }
                }
                if stmt != nil { sqlite3_finalize(stmt) }
                sqlite3_close(db)
            }
            let nf = NumberFormatter()
            nf.numberStyle = .decimal
            func n(_ v: Int) -> String { nf.string(from: NSNumber(value: v)) ?? "\(v)" }
            let totalIn = rows.reduce(0) { $0 + $1.input }
            let cacheR = rows.reduce(0) { $0 + $1.cacheRead }
            let cacheW = rows.reduce(0) { $0 + $1.cacheWrite }
            let totalOut = rows.reduce(0) { $0 + $1.output }
            let calls = rows.reduce(0) { $0 + $1.calls }
            let cost = rows.reduce(0.0) { $0 + $1.cost }
            let promptTotal = totalIn + cacheR + cacheW
            func pct(_ v: Int) -> String {
                guard promptTotal > 0 else { return "0.0%" }
                return String(format: "%.1f%%", Double(v) / Double(promptTotal) * 100)
            }
            var lines: [String] = []
            lines.append("Ctx (session prompt) breakdown" + (title.isEmpty ? "" : " · \(title)"))
            lines.append("")
            lines.append("Prompt total " + n(promptTotal))
            lines.append("  Cache read  " + n(cacheR) + "  " + pct(cacheR))
            lines.append("  Input       " + n(totalIn) + "  " + pct(totalIn))
            lines.append("  Cache write " + n(cacheW) + "  " + pct(cacheW))
            lines.append("Output       " + n(totalOut))
            lines.append("Calls        " + n(calls))
            lines.append("Cost         " + String(format: "$%.3f", cost))
            if rows.count > 1 || (rows.first?.task.isEmpty == false) {
                lines.append("")
                lines.append("By task")
                for r in rows {
                    let name = r.task.isEmpty ? "main" : r.task
                    let p = r.input + r.cacheRead + r.cacheWrite
                    lines.append("\(name)  \(n(r.calls)) calls · \(n(p)) prompt · " + String(format: "$%.3f", r.cost))
                }
            }
            lines.append("")
            lines.append("Ctx = cumulative prompt tokens = Input + Cache read + Cache write")
            let text = lines.joined(separator: "\n")
            DispatchQueue.main.async {
                self?.showTextPopover(anchor: self?.ctxLabel, text: text)
            }
        }
    }

    private func showContextBreakdown(anchor: NSView? = nil) {
        let anchorView = anchor ?? ctxLabel
        guard let sid = session.sessionID, !sid.isEmpty else {
            showTextPopover(anchor: anchorView, text: "Ctx —\nNo session yet.")
            return
        }
        showTextPopover(anchor: anchorView, text: "Loading context breakdown…")
        let p = Process()
        if let host = session.remoteHost, !host.isEmpty {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-T"] + sshOptions + [host, remoteBridgeCommand(mode: "context", sid: sid, text: nil, command: nil)]
        } else {
            p.executableURL = URL(fileURLWithPath: hermesPythonPath)
            p.arguments = [gatewayBridgeScriptPath, "context", "--session-id", sid]
        }
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PYTHONPATH"] = "\(home)/.hermes/hermes-agent"
        if env["HERMES_HOME"] == nil || env["HERMES_HOME"]!.isEmpty {
            env["HERMES_HOME"] = "\(home)/.hermes"
        }
        p.environment = env
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func finish(_ payload: [String: Any]?, _ error: String?) {
                DispatchQueue.main.async {
                    guard let self, self.session.sessionID == sid else { return }
                    if let payload = payload {
                        self.showTextPopover(anchor: anchorView, text: AppDelegate.formatContextBreakdown(payload))
                    } else {
                        self.showTextPopover(anchor: anchorView, text: "Context breakdown unavailable:\n\(error ?? "unknown error")")
                    }
                }
            }
            do {
                try p.run()
            } catch {
                finish(nil, error.localizedDescription)
                return
            }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            for line in text.split(separator: "\n") {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                if obj["event"] as? String == "context.breakdown", let payload = obj["payload"] as? [String: Any] {
                    finish(payload, nil)
                    return
                }
                if obj["event"] as? String == "context.error" {
                    finish(nil, (obj["error"] as? String) ?? "unknown error")
                    return
                }
            }
            finish(nil, text.isEmpty ? "No response from gateway." : text)
        }
    }

    private static func formatContextBreakdown(_ payload: [String: Any]) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        func fmt(_ v: Int) -> String { nf.string(from: NSNumber(value: v)) ?? "\(v)" }
        var lines: [String] = []
        let used = (payload["context_used"] as? NSNumber)?.intValue ?? 0
        let maxTok = (payload["context_max"] as? NSNumber)?.intValue ?? 0
        let percent = (payload["context_percent"] as? NSNumber)?.intValue ?? 0
        var header = "Ctx \(fmt(used))"
        if maxTok > 0 { header += " / \(fmt(maxTok)) (\(percent)%)" }
        lines.append(header)
        if let model = payload["model"] as? String, !model.isEmpty {
            lines.append("Model  \(model)")
        }
        lines.append("")
        let cats = payload["categories"] as? [[String: Any]] ?? []
        let estTotal = (payload["estimated_total"] as? NSNumber)?.intValue ?? 0
        for c in cats {
            let id = c["id"] as? String ?? ""
            let label = c["label"] as? String ?? id
            let tokens = (c["tokens"] as? NSNumber)?.intValue ?? 0
            let pct = estTotal > 0 ? Double(tokens) / Double(estTotal) * 100 : 0
            let padded = (label + String(repeating: " ", count: max(0, 22 - label.count)))
                .prefix(22)
            lines.append("\(padded) \(fmt(tokens))  " + String(format: "%5.1f%%", pct))
        }
        lines.append("")
        lines.append("Estimated total  \(fmt(estTotal))")
        let source = payload["context_source"] as? String ?? ""
        let estimated = (payload["context_estimated"] as? Bool) ?? false
        if !source.isEmpty {
            lines.append("Source  \(source)" + (estimated ? " (estimated)" : ""))
        }
        return lines.joined(separator: "\n")
    }

    private func recordContextTokens(from event: [String: Any]) {
        guard let usage = event["usage"] as? [String: Any],
              let sid = session.sessionID else { return }
        // `input_tokens` from the gateway is the session-cumulative prompt total (input + cache
        // read/write) shown as Ctx; current context occupancy (`context_used`) drives Win%.
        var changed = false
        if let total = usage["input_tokens"] as? NSNumber, total.intValue > 0 {
            promptTotalsBySession[sid] = total.intValue
            UserDefaults.standard.set(promptTotalsBySession, forKey: "HermesBarPromptTotals")
            changed = true
        }
        let used = (usage["context_used"] as? NSNumber)?.intValue ?? 0
        if used > 0 {
            contextTokensBySession[sid] = used
            UserDefaults.standard.set(contextTokensBySession, forKey: "HermesBarContextTokens")
            changed = true
        }
        if let maxTok = usage["context_max"] as? NSNumber, maxTok.intValue > 0 {
            contextMaxBySession[sid] = maxTok.intValue
            UserDefaults.standard.set(contextMaxBySession, forKey: "HermesBarContextMax")
            changed = true
        }
        if changed { refreshCurrentTabTokens() }
    }

    private static func compactTokenCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    private func updateTodaySpend(_ balance: (display: String, amount: Double, currency: String)) {
        let defaults = UserDefaults.standard
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        let savedDay = defaults.string(forKey: "HermesBarUsageBalanceDay")
        let savedCur = defaults.string(forKey: "HermesBarUsageCurrency")
        let symbol = balance.currency == "CNY" ? "¥" : (balance.currency == "USD" ? "$" : balance.currency + " ")
        if savedDay != today || savedCur != balance.currency {
            defaults.set(today, forKey: "HermesBarUsageBalanceDay")
            defaults.set(balance.amount, forKey: "HermesBarUsageBalanceStart")
            defaults.set(balance.currency, forKey: "HermesBarUsageCurrency")
            usageTodaySpend = symbol + "0.00"
            return
        }
        let start = defaults.double(forKey: "HermesBarUsageBalanceStart")
        let spend = max(0, start - balance.amount)
        usageTodaySpend = symbol + String(format: "%.2f", spend)
    }

    private static func deepSeekPeakNow(_ date: Date = Date()) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.weekday, .hour], from: date)
        let wd = c.weekday ?? 1  // 1 = Sunday
        let h = c.hour ?? 0
        let isWeekday = wd >= 2 && wd <= 6
        return isWeekday && ((1..<4).contains(h) || (6..<10).contains(h))
    }

    private static func todayDeepSeekUsage() -> (calls: Int, cost: Double) {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/state.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return (0, 0) }
        defer { sqlite3_close(db) }
        var calls = 0
        var cost = 0.0
        var stmt: OpaquePointer?
        let sql = "SELECT COALESCE(SUM(api_call_count),0), COALESCE(SUM(estimated_cost_usd),0) FROM session_model_usage WHERE billing_provider='deepseek' AND date(first_seen,'unixepoch','localtime') = date('now','localtime')"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                calls = Int(sqlite3_column_int64(stmt, 0))
                cost = sqlite3_column_double(stmt, 1)
            }
        }
        if stmt != nil { sqlite3_finalize(stmt) }
        return (calls, cost)
    }

    private static func fetchDeepSeekBalance() -> (display: String, amount: Double, currency: String)? {
        let envURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/.env")
        guard let raw = try? String(contentsOf: envURL, encoding: .utf8) else { return nil }
        var apiKey: String?
        for line in raw.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("DEEPSEEK_API_KEY=") {
                let v = String(t.dropFirst("DEEPSEEK_API_KEY=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !v.isEmpty { apiKey = v }
            }
        }
        guard let key = apiKey, let url = URL(string: "https://api.deepseek.com/user/balance") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var result: (display: String, amount: Double, currency: String)?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let infos = obj["balance_infos"] as? [[String: Any]],
                  let first = infos.first,
                  let total = first["total_balance"] as? String,
                  let amount = Double(total) else { return }
            let cur = (first["currency"] as? String) ?? "CNY"
            let display = cur == "CNY" ? "¥\(total)" : "\(total) \(cur)"
            result = (display, amount, cur)
        }.resume()
        sem.wait()
        return result
    }

    private func startMemoryMonitor() {
        guard memoryTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkMemoryUsage()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        memoryTimer = timer
    }

    private func checkMemoryUsage() {
        let mb = currentMemoryFootprintMB()
        guard mb > 0 else { return }
        if mb > memoryTrimThresholdMB {
            if !memoryTrimmed {
                memoryTrimmed = true
                localImageCache.removeAllObjects()
                remoteImageCache.removeAllObjects()
                clearMessageRenderCache()
            }
        } else if mb < memoryRecoverThresholdMB {
            memoryTrimmed = false
        }
        if mb > memoryCompactThresholdMB && !memoryPressureCompactImages {
            memoryPressureCompactImages = true
            localImageCache.removeAllObjects()
            remoteImageCache.removeAllObjects()
            clearMessageRenderCache()
            clearStreamingPrefix()
            for item in sessions { item.lastImageRenderPlan = [:] }
            currentImageRenderPlan = [:]
            renderTranscript()
            return
        }
        if memoryPressureCompactImages && mb < memoryRecoverThresholdMB {
            memoryPressureCompactImages = false
            clearMessageRenderCache()
            clearStreamingPrefix()
            for item in sessions { item.lastImageRenderPlan = [:] }
            renderTranscript()
        }
    }

    private func removeCachedMessage(_ index: Int) {
        messageRenderCache.removeValue(forKey: index)
        messageRenderCacheWeights.removeValue(forKey: index)
    }

    private func clearMessageRenderCache() {
        for item in sessions {
            item.messageRenderCache.removeAll()
            item.messageRenderCacheWeights.removeAll()
        }
    }

    private func enforceMessageRenderCacheLimit(keeping current: Int) {
        var total = messageRenderCacheWeights.values.reduce(0, +)
        while total > messageRenderCacheMaxTotalWeight,
              let oldest = messageRenderCache.keys.filter({ $0 != current }).min() {
            total -= messageRenderCacheWeights.removeValue(forKey: oldest) ?? 0
            messageRenderCache.removeValue(forKey: oldest)
        }
    }

    private func messageCacheWeight(text: String, attachmentCount: Int) -> Int {
        let markdownImages = max(0, text.components(separatedBy: "![").count - 1)
        return text.utf16.count + (attachmentCount + markdownImages) * 4_000
    }

    private func shouldCacheMessageRender(_ text: String, attachmentCount: Int) -> Bool {
        messageCacheWeight(text: text, attachmentCount: attachmentCount) <= messageRenderCacheMaxWeight
    }

    private func shouldCacheLocalImage(messageText: String, attachmentCount: Int) -> Bool {
        messageText.utf16.count <= localImageCacheMaxMessageChars && attachmentCount <= 2
    }

    private func imagePixelCost(_ image: NSImage) -> Int {
        let pixels = max(1.0, image.size.width * image.size.height)
        return max(1, Int(pixels * 4.0))
    }

    private func loadLocalImage(_ path: String, cache: Bool = true) -> NSImage? {
        if cache, let cached = localImageCache.object(forKey: path as NSString) { return cached }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        if cache {
            localImageCache.setObject(image, forKey: path as NSString, cost: imagePixelCost(image))
        }
        return image
    }

    private func loadDisplayImage(_ path: String, maxPixelSize: CGFloat, cache: Bool) -> NSImage? {
        let key = "\(path)#\(Int(maxPixelSize))" as NSString
        if cache, let cached = localImageCache.object(forKey: key) { return cached }
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return loadLocalImage(path, cache: false)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return loadLocalImage(path, cache: false)
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / 2.0, height: CGFloat(cgImage.height) / 2.0))
        if cache {
            localImageCache.setObject(image, forKey: key, cost: imagePixelCost(image))
        }
        return image
    }

    private func scaledImage(_ image: NSImage, maxWidth: CGFloat, maxHeight: CGFloat) -> NSImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = min(1.0, maxWidth / size.width, maxHeight / size.height)
        if scale >= 0.999 { return image }
        let target = NSSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
        let out = NSImage(size: target)
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }

    private func imageAttachmentString(_ image: NSImage, maxWidth: CGFloat, maxHeight: CGFloat,
                                       linkURL: URL, alignment: NSTextAlignment,
                                       headIndent: CGFloat = 0, tailIndent: CGFloat = 0,
                                       toolTip: String? = nil) -> NSAttributedString {
        let scaled = scaledImage(image, maxWidth: maxWidth, maxHeight: maxHeight)
        let attachment = NSTextAttachment()
        attachment.image = scaled
        attachment.bounds = NSRect(x: 0, y: -3, width: scaled.size.width, height: scaled.size.height)
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.paragraphSpacing = 4
        style.headIndent = headIndent
        style.tailIndent = tailIndent
        let out = NSMutableAttributedString(attachment: attachment)
        out.addAttributes([
            .link: linkURL,
            .paragraphStyle: style
        ], range: NSRange(location: 0, length: out.length))
        if let toolTip = toolTip {
            out.addAttribute(.toolTip, value: toolTip, range: NSRange(location: 0, length: out.length))
        }
        return out
    }

    private func fetchRemoteImage(_ urlString: String) {
        guard !remoteImageLoading.contains(urlString),
              remoteImageCache.object(forKey: urlString as NSString) == nil,
              !remoteImageFailed.contains(urlString),
              let url = URL(string: urlString) else { return }
        remoteImageLoading.insert(urlString)
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.remoteImageLoading.remove(urlString)
                if let data = data, let image = NSImage(data: data) {
                    self.remoteImageCache.setObject(image, forKey: urlString as NSString, cost: self.imagePixelCost(image))
                } else {
                    self.remoteImageFailed.insert(urlString)
                }
                self.clearMessageRenderCache()
                self.renderTranscript()
            }
        }.resume()
    }

    private func compactActivityText(_ raw: String, limit: Int) -> String {
        var s = raw.replacingOccurrences(of: "\n", with: " ")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > limit { return String(s.prefix(max(1, limit - 1))) + "…" }
        return s
    }

    private func activityAttributedString(for index: Int, item: SessionStore,
                                           bodyFont: NSFont, baseStyle: NSParagraphStyle) -> NSMutableAttributedString? {
        let steps = item.activities[index] ?? []
        let active = item.isRunning && item.activeAssistantIndex == index
        let hasApproval = !item.pendingApprovals.isEmpty
        if steps.isEmpty && !active && !hasApproval { return nil }
        let expanded = isActivityExpanded(index, item: item)
        let style = (baseStyle.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing = 1
        style.paragraphSpacingBefore = 3
        style.lineSpacing = 1
        let small = max(10, bodyFont.pointSize - 1)
        let headerFont = NSFont.systemFont(ofSize: small, weight: .semibold)
        let bodySmall = NSFont.systemFont(ofSize: small)
        let out = NSMutableAttributedString()
        var header = expanded ? "▾ " : "▸ "
        if steps.isEmpty {
            header += "Working" + String(repeating: ".", count: workingDotsCount)
        } else {
            header += "Task activity · \(steps.count) step\(steps.count == 1 ? "" : "s")"
            if !expanded, let last = steps.last {
                var summary = last.kind == "reasoning" ? "analysis" : last.title
                if !last.detail.isEmpty {
                    summary += ": " + compactActivityText(last.detail, limit: 70)
                }
                if last.isRunning {
                    summary += " · running"
                } else if last.isError {
                    summary += " · failed"
                } else if let d = last.duration, d > 0 {
                    summary += String(format: " · %.1fs", d)
                }
                header += " · " + summary
            }
        }
        out.append(NSAttributedString(string: header + "\n", attributes: [
            .font: headerFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style
        ]))
        if expanded {
            // Keep the expanded step list inside the current window height so the
            // newest activity (and the approval prompt below the reply) stays visible.
            let measureWidth = max(120, (transcriptScroll?.contentSize.width ?? 560) - 28)
            let viewportHeight = transcriptScroll?.contentSize.height ?? 300
            let maxStepsHeight = max(90, viewportHeight * 0.4)
            var renderedSteps: [(NSMutableAttributedString, CGFloat)] = []
            var usedHeight: CGFloat = 0
            var omittedCount = 0
            for step in steps.reversed() {
                let icon: String
                let iconColor: NSColor
                if step.kind == "reasoning" {
                    icon = "◇"
                    iconColor = NSColor.secondaryLabelColor
                } else if step.isRunning {
                    icon = "●"
                    iconColor = .systemBlue
                } else if step.isError {
                    icon = "!"
                    iconColor = .systemRed
                } else {
                    icon = "✓"
                    iconColor = .systemGreen
                }
                let lineAttr = NSMutableAttributedString()
                let title = step.kind == "reasoning" ? "Analysis" : step.title
                var line = title
                let detail = compactActivityText(step.detail, limit: 320)
                if !detail.isEmpty { line += " · " + detail }
                if let d = step.duration, d > 0 {
                    line += String(format: " · %.1fs", d)
                }
                if !step.isRunning && step.isError { line += " · failed" }
                lineAttr.append(NSAttributedString(string: "\(icon) ", attributes: [
                    .font: bodySmall,
                    .foregroundColor: iconColor,
                    .paragraphStyle: style
                ]))
                lineAttr.append(NSAttributedString(string: line + "\n", attributes: [
                    .font: bodySmall,
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: style
                ]))
                if let result = step.result, !result.isEmpty {
                    let compactResult = compactActivityText(result, limit: 240)
                    if !compactResult.isEmpty {
                        lineAttr.append(NSAttributedString(string: "   → " + compactResult + "\n", attributes: [
                            .font: bodySmall,
                            .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.85),
                            .paragraphStyle: style
                        ]))
                    }
                }
                let measured = lineAttr.boundingRect(
                    with: NSSize(width: measureWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let lineHeight = ceil(measured.height) + 2
                if !renderedSteps.isEmpty && usedHeight + lineHeight > maxStepsHeight {
                    omittedCount = steps.count - renderedSteps.count
                    break
                }
                renderedSteps.append((lineAttr, lineHeight))
                usedHeight += lineHeight
            }
            if omittedCount > 0 {
                out.append(NSAttributedString(string: "… \(omittedCount) earlier step\(omittedCount == 1 ? "" : "s")\n", attributes: [
                    .font: bodySmall,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: style
                ]))
            }
            for (attr, _) in renderedSteps.reversed() {
                out.append(attr)
            }
        }
        guard out.length > 0 else { return nil }
        let full = NSRange(location: 0, length: out.length)
        out.addAttribute(hermesContentBlockAttribute, value: true, range: full)
        if let link = URL(string: "hermesbar-activity://toggle/\(index)") {
            out.addAttribute(hermesContentBlockLinkAttribute, value: link, range: full)
        }
        return out
    }

    private func clarifyChoices(for event: [String: Any]) -> [String] {
        (event["choices"] as? [String]) ?? []
    }

    private func presentClarify(_ event: [String: Any]) {
        if let pid = event["prompt_id"] as? String, !pid.isEmpty {
            pendingClarifies.removeAll { ($0["prompt_id"] as? String) == pid }
        }
        pendingClarifies.append(event)
        if !suppressUI {
            statusLabel.stringValue = "Waiting for your answer…"
            if let idx = activeAssistantIndex { removeCachedMessage(idx) }
            renderTranscript()
            requestTranscriptScrollToEnd()
        }
        refreshTabsSoon()
        updateUnreadBadge()
        if !(NSApp.isActive && panel.isVisible) {
            let question = (event["question"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let content = UNMutableNotificationContent()
            content.title = "Hermes needs your answer"
            content.body = notificationPreview(question.isEmpty ? "Hermes asked a clarifying question." : question)
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            updateUnreadBadge()
        }
    }

    private func respondToInlineClarify(_ answer: String) {
        guard !pendingClarifies.isEmpty else { return }
        let event = pendingClarifies.removeFirst()
        let runID = activeRunID ?? (event["run_id"] as? String ?? "")
        let requestID = (event["request_id"] as? String) ?? (event["prompt_id"] as? String)
        let generation = event["execution_generation"]
        sendClarifyResponse(runID: runID, requestID: requestID, generation: generation, answer: answer)
        if !suppressUI {
            statusLabel.stringValue = "Answer sent"
            if let idx = activeAssistantIndex { removeCachedMessage(idx) }
            renderTranscript()
            updateSessionTabs()
            updateUnreadBadge()
        }
    }

    private func sendClarifyResponse(runID: String, requestID: String?, generation: Any?, answer: String) {
        if nativeBridgeProcess != nil {
            var cmd: [String: Any] = ["cmd": "clarify", "answer": answer]
            if let requestID = requestID { cmd["request_id"] = requestID }
            if let generation = generation { cmd["execution_generation"] = generation }
            writeNativeBridgeCommand(cmd)
            return
        }
        guard !runID.isEmpty else { return }
        var body: [String: Any] = ["answer": answer]
        if let requestID = requestID { body["request_id"] = requestID }
        if let generation = generation { body["execution_generation"] = generation }
        gatewayRequest(path: "/v1/runs/\(runID)/clarify", method: "POST", body: body) { [weak self] result in
            if case .failure(let error) = result {
                self?.statusLabel.stringValue = "Clarify error: \(error.localizedDescription)"
            }
        }
    }

    private func clarifyAttributedString(for item: SessionStore, bodyFont: NSFont,
                                         baseStyle: NSParagraphStyle) -> NSMutableAttributedString? {
        guard let clarify = item.pendingClarifies.first else { return nil }
        let style = (baseStyle.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing = 1
        style.paragraphSpacingBefore = 4
        style.lineSpacing = 1
        let small = max(10, bodyFont.pointSize - 1)
        let headerFont = NSFont.systemFont(ofSize: small, weight: .semibold)
        let bodySmall = NSFont.systemFont(ofSize: small)
        let question = clarify["question"] as? String ?? ""
        let choices = clarifyChoices(for: clarify)
        let out = NSMutableAttributedString()
        var links: [(NSRange, URL)] = []
        out.append(NSAttributedString(string: "❓ Clarification needed\n", attributes: [
            .font: headerFont,
            .foregroundColor: NSColor.systemOrange,
            .paragraphStyle: style
        ]))
        if !question.isEmpty {
            out.append(NSAttributedString(string: question + "\n", attributes: [
                .font: bodySmall,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style
            ]))
        }
        if choices.isEmpty {
            out.append(NSAttributedString(string: "Type your answer below and press Enter.\n", attributes: [
                .font: bodySmall,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]))
        } else {
            for (choiceIndex, choice) in choices.enumerated() {
                let title = " \(choiceIndex + 1) " + compactActivityText(choice, limit: 80) + " "
                let start = out.length
                out.append(NSAttributedString(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: small, weight: .semibold),
                    .foregroundColor: NSColor.labelColor,
                    .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.22),
                    .paragraphStyle: style
                ]))
                let range = NSRange(location: start, length: out.length - start)
                if let url = URL(string: "hermesbar-clarify://choice/\(choiceIndex)") {
                    links.append((range, url))
                }
                if choiceIndex < choices.count - 1 {
                    out.append(NSAttributedString(string: "  ", attributes: [.font: bodySmall, .paragraphStyle: style]))
                }
            }
            out.append(NSAttributedString(string: "\n", attributes: [.font: bodySmall, .paragraphStyle: style]))
        }
        let full = NSRange(location: 0, length: out.length)
        out.addAttribute(hermesContentBlockAttribute, value: true, range: full)
        for (range, url) in links {
            out.addAttribute(hermesContentBlockLinkAttribute, value: url, range: range)
        }
        return out
    }

    private func approvalAttributedString(for item: SessionStore, bodyFont: NSFont,
                                          baseStyle: NSParagraphStyle) -> NSMutableAttributedString? {
        guard let approval = item.pendingApprovals.first else { return nil }
        let style = (baseStyle.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing = 1
        style.paragraphSpacingBefore = 4
        style.lineSpacing = 1
        let small = max(10, bodyFont.pointSize - 1)
        let headerFont = NSFont.systemFont(ofSize: small, weight: .semibold)
        let bodySmall = NSFont.systemFont(ofSize: small)
        let command = approval["command"] as? String ?? ""
        let description = approval["description"] as? String ?? ""
        let choices = approvalChoices(for: approval)
        let out = NSMutableAttributedString()
        var approvalLinks: [(NSRange, URL)] = []
        out.append(NSAttributedString(string: "⚠ Approval required\n", attributes: [
            .font: headerFont,
            .foregroundColor: NSColor.systemOrange,
            .paragraphStyle: style
        ]))
        let monoSmall = NSFont.monospacedSystemFont(ofSize: small, weight: .regular)
        if !command.isEmpty {
            out.append(NSAttributedString(string: compactActivityText(command, limit: 240) + "\n", attributes: [
                .font: monoSmall,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style
            ]))
        }
        if !description.isEmpty {
            out.append(NSAttributedString(string: compactActivityText(description, limit: 240) + "\n", attributes: [
                .font: bodySmall,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]))
        }
        for (choiceIndex, choice) in choices.enumerated() {
            let title = " \(choiceIndex + 1) " + approvalChoiceLabel(choice) + " "
            let start = out.length
            out.append(NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: small, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.22),
                .paragraphStyle: style
            ]))
            let range = NSRange(location: start, length: out.length - start)
            if let url = URL(string: "hermesbar-approval://choice/\(choice)") {
                approvalLinks.append((range, url))
            }
            if choiceIndex < choices.count - 1 {
                out.append(NSAttributedString(string: "  ", attributes: [.font: bodySmall, .paragraphStyle: style]))
            }
        }
        out.append(NSAttributedString(string: "\n", attributes: [.font: bodySmall, .paragraphStyle: style]))
        let full = NSRange(location: 0, length: out.length)
        out.addAttribute(hermesContentBlockAttribute, value: true, range: full)
        for (range, url) in approvalLinks {
            out.addAttribute(hermesContentBlockLinkAttribute, value: url, range: range)
        }
        return out
    }

    private func buildAssistantTailBlock(index: Int, item: SessionStore, text: String,
                                         bodyFont: NSFont, labelFont: NSFont,
                                         style: NSParagraphStyle, maxBubbleWidth: CGFloat,
                                         isPlaceholder: Bool) -> NSMutableAttributedString {
        let block = NSMutableAttributedString()
        let labelColor: NSColor = .secondaryLabelColor
        let labelLine = NSMutableAttributedString(string: "Hermes", attributes: [
            .font: labelFont,
            .foregroundColor: labelColor,
            .paragraphStyle: style
        ])
        if let time = item.messageTimes[index] {
            labelLine.append(NSAttributedString(string: "  ·  " + formatMessageTime(time), attributes: [
                .font: NSFont.systemFont(ofSize: max(10, labelFont.pointSize - 1), weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]))
        }
        if let elapsed = item.responseDurations[index] {
            labelLine.append(NSAttributedString(string: "  ·  Total " + formatElapsed(elapsed), attributes: [
                .font: NSFont.systemFont(ofSize: max(10, labelFont.pointSize - 1), weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]))
        }
        labelLine.append(NSAttributedString(string: "\n", attributes: [
            .font: labelFont,
            .foregroundColor: labelColor,
            .paragraphStyle: style
        ]))
        block.append(labelLine)
        let activity = activityAttributedString(for: index, item: item, bodyFont: bodyFont, baseStyle: style)
        if let activity = activity {
            block.append(activity)
            if !isPlaceholder {
                let spacerStyle = NSMutableParagraphStyle()
                spacerStyle.paragraphSpacing = 2
                block.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 6),
                    .paragraphStyle: spacerStyle
                ]))
            }
        }
        let markdownImageCount = max(0, text.components(separatedBy: "![").count - 1)
        currentMessageCacheImages = shouldCacheLocalImage(messageText: text, attachmentCount: markdownImageCount)
        currentMessageImageBudget = currentImageRenderPlan[index] ?? 0
        if isPlaceholder {
            if activity == nil {
                let italic = NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
                block.append(NSAttributedString(string: "Replying…", attributes: [
                    .font: italic,
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: style
                ]))
            }
        } else {
            block.append(renderAssistantContent(text, bodyFont: bodyFont, style: style,
                                                contentWidth: maxBubbleWidth - 24,
                                                maxImageWidth: maxBubbleWidth - 24))
        }
        if let approvalBlock = approvalAttributedString(for: item, bodyFont: bodyFont, baseStyle: style) {
            block.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: style]))
            block.append(approvalBlock)
        }
        if let clarifyBlock = clarifyAttributedString(for: item, bodyFont: bodyFont, baseStyle: style) {
            block.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: style]))
            block.append(clarifyBlock)
        }
        return block
    }

    private func clearStreamingPrefix() {
        streamPrefixSession = nil
        streamPrefixMessageIndex = -1
        streamPrefixConversationCount = 0
        streamPrefixFontSize = 0
        streamPrefixUsableWidth = 0
        streamPrefixLength = 0
        streamPrefixBubbles = []
        streamPrefixContentBlocks = []
        streamPrefixCodeBlocks = []
    }

    private func storeStreamingPrefixIfPossible(bubbles: [ChatBubbleRange],
                                                contentBlocks: [ContentBlockRange],
                                                codeBlocks: [CodeBlockRange],
                                                usableWidth: CGFloat) {
        guard let idx = activeAssistantIndex, idx == conversation.count - 1,
              idx >= 0, idx < conversation.count,
              conversation[idx].0 == "assistant",
              let lastBubble = bubbles.last, !lastBubble.isUser else {
            clearStreamingPrefix()
            return
        }
        let lastText = conversation[idx].1
        let isPlaceholder = lastText.isEmpty && isRunning && activeAssistantIndex == idx
        if lastText.isEmpty && !isPlaceholder {
            clearStreamingPrefix()
            return
        }
        let prefixLength = lastBubble.range.location
        guard prefixLength >= 0, prefixLength <= (transcript.textStorage?.length ?? 0) else {
            clearStreamingPrefix()
            return
        }
        streamPrefixSession = session
        streamPrefixMessageIndex = idx
        streamPrefixConversationCount = conversation.count
        streamPrefixFontSize = fontSize
        streamPrefixUsableWidth = usableWidth
        streamPrefixLength = prefixLength
        streamPrefixBubbles = Array(bubbles.dropLast())
        streamPrefixContentBlocks = contentBlocks.filter {
            $0.range.location + $0.range.length <= prefixLength
        }
        streamPrefixCodeBlocks = codeBlocks.filter {
            $0.range.location + $0.range.length <= prefixLength
        }
    }

    private func updateStreamingTailIfPossible() -> Bool {
        guard let idx = activeAssistantIndex, idx == conversation.count - 1,
              idx >= 0, idx < conversation.count,
              conversation[idx].0 == "assistant",
              let storage = transcript.textStorage,
              let prefixSession = streamPrefixSession, prefixSession === session,
              streamPrefixMessageIndex == idx,
              streamPrefixConversationCount == conversation.count,
              abs(streamPrefixFontSize - fontSize) < 0.01 else { return false }
        let bodyFont = NSFont.systemFont(ofSize: fontSize)
        let labelFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let scrollWidth = transcriptScroll?.contentSize.width ?? 600
        let containerWidth = transcript.textContainer?.size.width ?? max(200, scrollWidth - transcript.textContainerInset.width * 2)
        let padding = transcript.textContainer?.lineFragmentPadding ?? 4
        let usableWidth = max(220, containerWidth - padding * 2)
        let maxBubbleWidth = max(180, min(usableWidth - 12, usableWidth * 0.78))
        guard abs(streamPrefixUsableWidth - usableWidth) < 0.5,
              streamPrefixLength >= 0, streamPrefixLength <= storage.length else { return false }
        let edge: CGFloat = 6
        let text = conversation[idx].1
        let isPlaceholder = text.isEmpty && isRunning && activeAssistantIndex == idx
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineSpacing = 2
        style.paragraphSpacing = 4
        style.lineBreakMode = .byWordWrapping
        style.headIndent = edge
        style.tailIndent = -max(0, usableWidth - maxBubbleWidth - edge)
        currentImageRenderPlan = buildImageRenderPlan()
        let block = buildAssistantTailBlock(index: idx, item: session, text: text,
                                            bodyFont: bodyFont, labelFont: labelFont,
                                            style: style, maxBubbleWidth: maxBubbleWidth,
                                            isPlaceholder: isPlaceholder)
        block.append(NSAttributedString(string: "\n\n", attributes: [
            .font: bodyFont,
            .paragraphStyle: style
        ]))
        let shouldStickToBottom: Bool = {
            guard let scroll = transcriptScroll else { return true }
            let clip = scroll.contentView
            let maxY = max(0, transcript.frame.height - clip.bounds.height)
            return maxY - clip.bounds.origin.y <= 24
        }()
        var localBlocks: [NSRange] = []
        block.enumerateAttribute(hermesContentBlockAttribute, in: NSRange(location: 0, length: block.length)) { value, range, _ in
            if value != nil { localBlocks.append(range) }
        }
        let localCodeBlocks = extractedCodeBlocks(from: block)
        let replaceRange = NSRange(location: streamPrefixLength, length: storage.length - streamPrefixLength)
        storage.beginEditing()
        storage.replaceCharacters(in: replaceRange, with: block)
        storage.endEditing()
        transcript.invalidateGeometryCaches()
        var newBubbles = streamPrefixBubbles
        let bubbleLength = max(0, block.length - 2)
        if bubbleLength > 0 {
            let wide = text.contains("```") || text.contains("|")
            newBubbles.append(ChatBubbleRange(range: NSRange(location: streamPrefixLength, length: bubbleLength),
                                              isUser: false, isPlaceholder: isPlaceholder,
                                              minWidth: wide ? maxBubbleWidth : 0,
                                              messageIndex: idx))
        }
        var newBlocks = streamPrefixContentBlocks
        for r in localBlocks {
            newBlocks.append(ContentBlockRange(range: NSRange(location: streamPrefixLength + r.location, length: r.length), isUser: false))
        }
        var newCodeBlocks = streamPrefixCodeBlocks
        for cb in localCodeBlocks {
            newCodeBlocks.append(CodeBlockRange(
                range: NSRange(location: streamPrefixLength + cb.range.location, length: cb.range.length),
                source: cb.source))
        }
        transcript.setBubbles(newBubbles)
        transcript.setContentBlocks(newBlocks)
        transcript.setCodeBlocks(newCodeBlocks)
        if pendingScrollRestoreTarget == nil, shouldStickToBottom {
            transcript.scrollToEndOfDocument(nil)
        }
        if let scroll = transcriptScroll {
            scrollTargetY = scroll.contentView.bounds.origin.y
        }
        return true
    }

    private func captureCurrentScrollPosition() {
        // Never write the on-screen scroll view's offset into a background tab: saveState()
        // also runs inside withSession(target) for background events, where `session`
        // temporarily points at that tab while the transcript still shows the visible one.
        guard !suppressUI else { return }
        guard let scroll = transcriptScroll else { return }
        let clip = scroll.contentView
        let y = clip.bounds.origin.y
        let maxY = max(0, transcript.frame.height - clip.bounds.height)
        session.scrollOffset = y
        session.scrollAtBottom = maxY - y <= 24
    }

    private func syncTranscriptFrameHeight() {
        guard let scroll = transcriptScroll, let tc = transcript.textContainer else { return }
        let lm = transcript.layoutManager
        lm?.ensureLayout(for: tc)
        let inset = transcript.textContainerInset.height * 2
        let usedHeight = (lm?.usedRect(for: tc).height ?? 0) + inset
        guard usedHeight > 1 else { return }
        let targetHeight = max(usedHeight, scroll.contentView.bounds.height)
        if abs(transcript.frame.height - targetHeight) > 1 {
            var frame = transcript.frame
            frame.size.height = targetHeight
            transcript.frame = frame
        }
    }

    private func restoreSessionScrollPosition(for target: SessionStore, retries: Int = 3) {
        guard sessions.indices.contains(currentIndex), sessions[currentIndex] === target else {
            if pendingScrollRestoreTarget === target { pendingScrollRestoreTarget = nil }
            return
        }
        guard let scroll = transcriptScroll, let tc = transcript.textContainer else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let lm = transcript.layoutManager
        lm?.ensureLayout(for: tc)
        let inset = transcript.textContainerInset.height * 2
        let usedHeight = (lm?.usedRect(for: tc).height ?? 0) + inset
        if usedHeight > 1 {
            // With non-contiguous layout the text view's frame can still hold the
            // previous tab's height; sync it to the laid-out content before scrolling.
            let targetHeight = max(usedHeight, scroll.contentView.bounds.height)
            if abs(transcript.frame.height - targetHeight) > 1 {
                var frame = transcript.frame
                frame.size.height = targetHeight
                transcript.frame = frame
            }
        } else if retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.restoreSessionScrollPosition(for: target, retries: retries - 1)
            }
            return
        }
        let clip = scroll.contentView
        let maxY = max(0, transcript.frame.height - clip.bounds.height)
        let y: CGFloat
        if target.scrollAtBottom {
            y = maxY
        } else if let offset = target.scrollOffset {
            y = min(max(0, offset), maxY)
        } else {
            y = maxY
        }
        scrollTargetY = y
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
        if pendingScrollRestoreTarget === target { pendingScrollRestoreTarget = nil }
        if retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.sessions.indices.contains(self.currentIndex), self.sessions[self.currentIndex] === target else { return }
                if abs(clip.bounds.origin.y - y) > 1 {
                    self.restoreSessionScrollPosition(for: target, retries: retries - 1)
                }
            }
        }
    }

    private func transcriptWindowStart() -> Int {
        let total = conversation.count
        guard total > 0 else { return 0 }
        var start = total
        var chars = 0
        let maxEntries = 120
        let maxChars = 90_000
        while start > 0, total - start < maxEntries {
            let len = conversation[start - 1].1.utf16.count
            if total - start > 0, chars + len > maxChars { break }
            chars += len
            start -= 1
        }
        if let floor = session.transcriptRenderFloor {
            start = max(0, min(start, floor))
        }
        return start
    }

    private func renderTranscript() {
        guard !suppressUI else { return }
        // Laying out TextKit while the panel has no real width (hidden tab/panel) can
        // degenerate into one glyph per line; defer until showPanel().
        if panel?.isVisible != true {
            transcriptStaleWhileHidden = true
            return
        }
        fontRenderTimer?.invalidate()
        fontRenderTimer = nil
        transcriptStaleWhileHidden = false
        if updateStreamingTailIfPossible() { return }
        clearStreamingPrefix()
        let plan = buildImageRenderPlan()
        if plan != session.lastImageRenderPlan {
            session.messageRenderCache.removeAll()
            session.messageRenderCacheWeights.removeAll()
            session.lastImageRenderPlan = plan
        }
        currentImageRenderPlan = plan
        let bodyFont = NSFont.systemFont(ofSize: fontSize)
        let labelFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let out = NSMutableAttributedString()
        var bubbles: [ChatBubbleRange] = []
        var contentBlocks: [ContentBlockRange] = []
        var codeBlocks: [CodeBlockRange] = []
        let scrollWidth = transcriptScroll?.contentSize.width ?? 600
        let containerWidth = transcript.textContainer?.size.width ?? max(200, scrollWidth - transcript.textContainerInset.width * 2)
        let padding = transcript.textContainer?.lineFragmentPadding ?? 4
        let usableWidth = max(220, containerWidth - padding * 2)
        let maxBubbleWidth = max(180, min(usableWidth - 12, usableWidth * 0.78))
        let edge: CGFloat = 6
        let windowStart = transcriptWindowStart()
        transcriptRenderedStart = windowStart
        if conversation.isEmpty {
            out.append(NSAttributedString(string: "Type a message to start.", attributes: [
                .font: bodyFont,
                .foregroundColor: NSColor.secondaryLabelColor
            ]))
        } else {
            if windowStart > 0 {
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                p.paragraphSpacing = 8
                let link = URL(string: "hermesbar-earlier://show")!
                out.append(NSAttributedString(string: "… \(windowStart) 条更早消息已折叠 · 点击展开\n\n", attributes: [
                    .font: NSFont.systemFont(ofSize: max(11, fontSize - 1)),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .link: link,
                    .paragraphStyle: p
                ]))
            }
            for (index, item) in conversation.enumerated() where index >= windowStart {
                let role = item.0
                let text = item.1
                if role == "event" {
                    let style = NSMutableParagraphStyle()
                    style.alignment = .center
                    style.paragraphSpacing = 6
                    out.append(NSAttributedString(string: text + "\n\n", attributes: [
                        .font: NSFont.systemFont(ofSize: max(10, fontSize - 2)),
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .paragraphStyle: style
                    ]))
                    continue
                }
                let isUser = role == "user"
                let isPlaceholder = !isUser && text.isEmpty && isRunning && activeAssistantIndex == index
                if !isUser && text.isEmpty && !isPlaceholder { continue }
                let files = isUser ? (messageAttachments[index] ?? []) : []
                let attachmentKey = files.joined(separator: "|")
                let cacheMessage = shouldCacheMessageRender(text, attachmentCount: files.count)
                if cacheMessage, let cached = messageRenderCache[index],
                   cached.role == role,
                   cached.text == text,
                   cached.fontSize == fontSize,
                   cached.placeholder == isPlaceholder,
                   cached.attachmentKey == attachmentKey,
                   cached.width == usableWidth {
                    let start = out.length
                    out.append(cached.attributed)
                    for r in cached.contentBlocks {
                        contentBlocks.append(ContentBlockRange(range: NSRange(location: start + r.location, length: r.length), isUser: isUser))
                    }
                    for cb in extractedCodeBlocks(from: cached.attributed) {
                        codeBlocks.append(CodeBlockRange(
                            range: NSRange(location: start + cb.range.location, length: cb.range.length),
                            source: cb.source))
                    }
                    let bubbleLength = max(0, cached.attributed.length - 2)
                    if bubbleLength > 0 {
                        let wide = !isUser && (text.contains("```") || text.contains("|"))
                        bubbles.append(ChatBubbleRange(range: NSRange(location: start, length: bubbleLength),
                                                       isUser: isUser, isPlaceholder: isPlaceholder,
                                                       minWidth: wide ? maxBubbleWidth : 0,
                                                       messageIndex: index))
                    }
                    continue
                }
                let label = isUser ? "You" : "Hermes"
                let labelColor: NSColor = isUser ? NSColor.white.withAlphaComponent(0.82) : .secondaryLabelColor
                let style = NSMutableParagraphStyle()
                style.alignment = .left
                style.lineSpacing = 2
                style.paragraphSpacing = 4
                style.lineBreakMode = .byWordWrapping
                if isUser {
                    // Keep the bubble right-anchored (measured to its content width, capped at
                    // maxBubbleWidth) but lay the text inside it out left-aligned.
                    let bodyWidth: CGFloat = text.isEmpty ? 0 : ceil((text as NSString)
                        .boundingRect(with: NSSize(width: maxBubbleWidth, height: .greatestFiniteMagnitude),
                                      options: [.usesLineFragmentOrigin, .usesFontLeading],
                                      attributes: [.font: bodyFont]).width) + 4
                    var headerWidth: CGFloat = 0
                    let headerProbe = NSMutableAttributedString(string: label, attributes: [.font: labelFont])
                    if let time = session.messageTimes[index] {
                        headerProbe.append(NSAttributedString(string: "  ·  " + formatMessageTime(time), attributes: [
                            .font: NSFont.systemFont(ofSize: max(10, labelFont.pointSize - 1), weight: .regular)
                        ]))
                    }
                    headerWidth = ceil(headerProbe.size().width) + 2
                    let columnWidth = min(maxBubbleWidth, max(headerWidth, bodyWidth))
                    let userIndent = max(0, usableWidth - edge - columnWidth)
                    style.headIndent = userIndent
                    style.firstLineHeadIndent = userIndent
                    style.tailIndent = -edge
                } else {
                    style.headIndent = edge
                    style.tailIndent = -max(0, usableWidth - maxBubbleWidth - edge)
                }
                let block = NSMutableAttributedString()
                var localBlocks: [NSRange] = []
                if isUser {
                    let userHeader = NSMutableAttributedString(string: label, attributes: [
                        .font: labelFont,
                        .foregroundColor: labelColor,
                        .paragraphStyle: style
                    ])
                    if let time = session.messageTimes[index] {
                        userHeader.append(NSAttributedString(string: "  ·  " + formatMessageTime(time), attributes: [
                            .font: NSFont.systemFont(ofSize: max(10, labelFont.pointSize - 1), weight: .regular),
                            .foregroundColor: NSColor.white.withAlphaComponent(0.62),
                            .paragraphStyle: style
                        ]))
                    }
                    userHeader.append(NSAttributedString(string: "\n", attributes: [
                        .font: labelFont,
                        .foregroundColor: labelColor,
                        .paragraphStyle: style
                    ]))
                    block.append(userHeader)
                    if !text.isEmpty {
                        block.append(NSAttributedString(string: text, attributes: [
                            .font: bodyFont,
                            .foregroundColor: NSColor.white,
                            .paragraphStyle: style
                        ]))
                    }
                    let cacheImages = shouldCacheLocalImage(messageText: text, attachmentCount: files.count)
                    var remainingImages = currentImageRenderPlan[index] ?? 0
                    // User attachments are always local files; in a remote tab they are also
                    // uploaded to the host, so tag them with both origins.
                    let uploadSuffix: String = {
                        guard let host = session.remoteHost, !host.isEmpty else { return "" }
                        return " · local → remote [\(host)]"
                    }()
                    for path in files {
                        let url = URL(fileURLWithPath: path)
                        if isImageFile(path) {
                            if remainingImages > 0, let image = loadDisplayImage(path, maxPixelSize: 400, cache: cacheImages) {
                                remainingImages -= 1
                                block.append(NSAttributedString(string: "\n", attributes: [
                                    .font: bodyFont,
                                    .paragraphStyle: style
                                ]))
                                block.append(imageAttachmentString(image, maxWidth: 200, maxHeight: 150,
                                                                    linkURL: url, alignment: .right,
                                                                    toolTip: "Local file" + uploadSuffix))
                            } else {
                                block.append(NSAttributedString(string: "\n🖼 \(url.lastPathComponent)\(uploadSuffix)", attributes: [
                                    .font: bodyFont,
                                    .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                                    .link: url,
                                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                                    .paragraphStyle: style
                                ]))
                            }
                        } else if let preview = textDocumentPreview(path) {
                            let mono = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
                            let headerAttrs: [NSAttributedString.Key: Any] = [
                                .font: labelFont,
                                .foregroundColor: NSColor.white.withAlphaComponent(0.82),
                                .underlineStyle: NSUnderlineStyle.single.rawValue,
                                .paragraphStyle: style,
                                hermesContentBlockLinkAttribute: url
                            ]
                            block.append(NSAttributedString(string: "\n📄 \(url.lastPathComponent)\(uploadSuffix) · text preview\n", attributes: headerAttrs))
                            let previewStyle = (style.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                            previewStyle.alignment = .left
                            previewStyle.firstLineHeadIndent = style.headIndent
                            previewStyle.paragraphSpacingBefore = 6
                            block.append(styledTextPreview(preview, path: path, font: mono,
                                                           color: NSColor.white.withAlphaComponent(0.95),
                                                           paragraphStyle: previewStyle, onDark: true, linkURL: url))
                        } else {
                            block.append(NSAttributedString(string: "\n📎 \(url.lastPathComponent)\(uploadSuffix)", attributes: [
                                .font: bodyFont,
                                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                                .link: url,
                                .underlineStyle: NSUnderlineStyle.single.rawValue,
                                .paragraphStyle: style
                            ]))
                        }
                    }
                } else {
                    block.append(buildAssistantTailBlock(index: index, item: session, text: text,
                                                         bodyFont: bodyFont, labelFont: labelFont,
                                                         style: style, maxBubbleWidth: maxBubbleWidth,
                                                         isPlaceholder: isPlaceholder))
                }
                block.append(NSAttributedString(string: "\n\n", attributes: [
                    .font: bodyFont,
                    .paragraphStyle: style
                ]))
                block.enumerateAttribute(hermesContentBlockAttribute, in: NSRange(location: 0, length: block.length)) { value, range, _ in
                    if value != nil {
                        localBlocks.append(range)
                    }
                }
                let start = out.length
                let bubbleLength = max(0, block.length - 2)
                let localCodeBlocks = extractedCodeBlocks(from: block)
                out.append(block)
                for r in localBlocks {
                    contentBlocks.append(ContentBlockRange(range: NSRange(location: start + r.location, length: r.length), isUser: isUser))
                }
                for cb in localCodeBlocks {
                    codeBlocks.append(CodeBlockRange(
                        range: NSRange(location: start + cb.range.location, length: cb.range.length),
                        source: cb.source))
                }
                if bubbleLength > 0 {
                    let wide = !isUser && (text.contains("```") || text.contains("|"))
                    bubbles.append(ChatBubbleRange(range: NSRange(location: start, length: bubbleLength),
                                                   isUser: isUser, isPlaceholder: isPlaceholder,
                                                   minWidth: wide ? maxBubbleWidth : 0,
                                                   messageIndex: index))
                }
                if cacheMessage {
                    removeCachedMessage(index)
                    messageRenderCache[index] = (role, text, fontSize, isPlaceholder, attachmentKey, usableWidth, block, localBlocks)
                    messageRenderCacheWeights[index] = messageCacheWeight(text: text, attachmentCount: files.count)
                    enforceMessageRenderCacheLimit(keeping: index)
                } else {
                    removeCachedMessage(index)
                }
            }
        }
        let shouldStickToBottom: Bool = {
            guard pendingScrollRestoreTarget == nil else { return false }
            guard let scroll = transcriptScroll else { return true }
            let clip = scroll.contentView
            let maxY = max(0, transcript.frame.height - clip.bounds.height)
            return maxY - clip.bounds.origin.y <= 24
        }()
        transcript.textStorage?.setAttributedString(out)
        transcript.invalidateGeometryCaches()
        transcript.setBubbles(bubbles)
        transcript.setContentBlocks(contentBlocks)
        transcript.setCodeBlocks(codeBlocks)
        syncTranscriptFrameHeight()
        if let scroll = transcriptScroll {
            let clip = scroll.contentView
            let maxY = max(0, transcript.frame.height - clip.bounds.height)
            let y: CGFloat
            if shouldStickToBottom {
                y = maxY
            } else {
                y = min(max(0, clip.bounds.origin.y), maxY)
            }
            if abs(clip.bounds.origin.y - y) > 0.5 || shouldStickToBottom {
                scrollTargetY = y
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                scroll.reflectScrolledClipView(clip)
            }
            scrollTargetY = clip.bounds.origin.y
        }
        storeStreamingPrefixIfPossible(bubbles: bubbles, contentBlocks: contentBlocks,
                                       codeBlocks: codeBlocks, usableWidth: usableWidth)
    }

    @objc private func decreaseFont() { setFontSize(fontSize - 1) }
    @objc private func increaseFont() { setFontSize(fontSize + 1) }

    private func setFontSize(_ value: CGFloat) {
        let clamped = min(max(value, 11), 20)
        guard clamped != fontSize else { return }
        fontSize = clamped
        UserDefaults.standard.set(Double(fontSize), forKey: "HermesBarFontSize")
        applyFonts(renderTranscriptNow: false)
        fontRenderTimer?.invalidate()
        let timer = Timer(timeInterval: 0.06, repeats: false) { [weak self] _ in
            self?.fontRenderTimer = nil
            self?.renderTranscript()
        }
        RunLoop.main.add(timer, forMode: .common)
        fontRenderTimer = timer
    }

    private func applySyntaxHighlighting(to attr: NSMutableAttributedString, range: NSRange, language: String?, onDark: Bool = false) {
        guard range.length > 0, range.location + range.length <= attr.length else { return }
        let full = attr.string
        let lang = (language ?? "").lowercased()
        var masked = [Bool](repeating: false, count: range.length)

        let commentColor = onDark ? NSColor(calibratedWhite: 0.62, alpha: 1) : NSColor.secondaryLabelColor
        let stringColor = onDark ? NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.50, alpha: 1) : NSColor.systemRed
        let keywordColor = onDark ? NSColor(calibratedRed: 0.80, green: 0.62, blue: 1.0, alpha: 1) : NSColor.systemPurple
        let numberColor = onDark ? NSColor(calibratedRed: 0.45, green: 0.72, blue: 1.0, alpha: 1) : NSColor.systemBlue
        let typeColor = onDark ? NSColor(calibratedRed: 0.45, green: 0.85, blue: 0.82, alpha: 1) : NSColor.systemTeal
        let keyColor = onDark ? NSColor(calibratedRed: 0.45, green: 0.72, blue: 1.0, alpha: 1) : NSColor.systemBlue

        func intersectsMask(_ r: NSRange) -> Bool {
            let lo = max(r.location, range.location)
            let hi = min(r.location + r.length, range.location + range.length)
            guard lo < hi else { return true }
            for i in (lo - range.location)..<(hi - range.location) where masked[i] { return true }
            return false
        }
        func mark(_ r: NSRange) {
            let lo = max(r.location, range.location)
            let hi = min(r.location + r.length, range.location + range.length)
            guard lo < hi else { return }
            for i in (lo - range.location)..<(hi - range.location) { masked[i] = true }
        }
        func paint(_ r: NSRange, _ color: NSColor, mask: Bool = true) {
            guard r.location != NSNotFound, r.length > 0, !intersectsMask(r) else { return }
            attr.addAttribute(.foregroundColor, value: color, range: r)
            if mask { mark(r) }
        }
        func regex(_ pattern: String, options: NSRegularExpression.Options = [], color: NSColor, group: Int = 0) {
            guard let re = self.cachedSyntaxRegex(pattern, options: options) else { return }
            for m in re.matches(in: full, options: [], range: range) {
                let r = m.range(at: group)
                if r.location == NSNotFound || r.length == 0 { continue }
                paint(r, color)
            }
        }

        let isJSON = lang == "json" || lang == "jsonc"
        let isHTML = lang == "html" || lang == "xml" || lang == "svg"
        let isPython = ["python", "py", "python3"].contains(lang)
        let isShell = ["bash", "sh", "zsh", "shell", "console"].contains(lang)
        let isSQL = lang == "sql"
        let isMarkdown = lang == "md" || lang == "markdown"
        let isYAML = lang == "yaml" || lang == "yml"
        let isINI = ["ini", "conf", "cfg", "toml", "env"].contains(lang)

        if isMarkdown {
            regex(#"^#{1,6}[^\n]*"#, options: .anchorsMatchLines, color: keywordColor)
            regex(#"`[^`\n]+`"#, color: stringColor)
            regex(#"\[[^\]]+\]\([^)]+\)"#, color: typeColor)
        } else if isYAML {
            regex(#"#[^\n]*"#, color: commentColor)
            regex(#"^[ \t]*(?:- )?[A-Za-z0-9_.-]+(?=\s*:)"#, options: .anchorsMatchLines, color: keyColor)
            regex(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, color: stringColor)
        } else if isINI {
            regex(#"^[ \t]*[#;][^\n]*"#, options: .anchorsMatchLines, color: commentColor)
            regex(#"^[ \t]*\[[^\]\n]+\]"#, options: .anchorsMatchLines, color: keywordColor)
            regex(#"^[ \t]*[A-Za-z0-9_.-]+(?=[ \t]*=)"#, options: .anchorsMatchLines, color: keyColor)
            regex(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, color: stringColor)
        } else if isHTML {
            regex(#"<!--[\s\S]*?-->"#, options: .dotMatchesLineSeparators, color: commentColor)
            regex(#"</?[A-Za-z][^>]*>"#, color: keywordColor)
        } else if isPython {
            regex(#"#[^\n]*"#, color: commentColor)
            regex(#""{3}[\s\S]*?"{3}|'{3}[\s\S]*?'{3}"#, options: .dotMatchesLineSeparators, color: stringColor)
            regex(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, color: stringColor)
            regex(#"@[A-Za-z_][A-Za-z0-9_.]*"#, color: typeColor)
        } else if isShell {
            regex(#"#[^\n]*"#, color: commentColor)
            regex(#""(?:[^"\\]|\\.)*"|'[^']*'"#, color: stringColor)
            regex(#"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"#, color: typeColor)
        } else {
            regex(#"//[^\n]*"#, color: commentColor)
            regex(#"/\*[\s\S]*?\*/"#, options: .dotMatchesLineSeparators, color: commentColor)
            if isSQL { regex(#"--[^\n]*"#, color: commentColor) }
            if isJSON {
                regex(#""(?:[^"\\\n]|\\.)*"(?=\s*:)"#, color: keyColor)
                regex(#""(?:[^"\\\n]|\\.)*""#, color: stringColor)
            } else {
                regex(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, color: stringColor)
            }
        }

        regex(#"\b(?:0x[0-9A-Fa-f]+|\d+(?:\.\d+)?)\b"#, color: numberColor)

        let keywordKey = isSQL ? "sql" : "default"
        let keywordRegex: NSRegularExpression?
        if let cached = syntaxKeywordRegexCache[keywordKey] {
            keywordRegex = cached
        } else {
            var keywords: [String] = [
                "if", "else", "for", "while", "return", "break", "continue", "switch", "case", "default",
                "do", "try", "catch", "throw", "class", "struct", "enum", "func", "function", "var", "let",
                "const", "true", "false", "nil", "null", "import", "from", "in", "as", "is", "public",
                "private", "protected", "static", "void", "int", "float", "double", "bool", "string",
                "new", "delete", "async", "await", "yield", "lambda", "pass", "None", "True", "False",
                "self", "this", "super", "extends", "implements", "interface", "type", "export", "package",
                "def", "elif", "except", "finally", "raise", "with", "assert", "global", "nonlocal",
                "and", "or", "not", "sizeof", "typedef", "include", "define", "namespace", "using",
                "template", "auto", "extern", "inline", "volatile", "goto", "union", "unsigned", "signed",
                "long", "short", "char", "like", "where", "select", "insert", "update", "create", "table",
                "join", "limit", "offset", "protocol", "extension", "guard", "defer", "mutating", "override",
                "weak", "unowned", "some", "any", "actor", "typealias", "associatedtype", "fileprivate",
                "internal", "open", "final", "inout", "throws", "rethrows", "repeat", "fallthrough",
                "subscript", "required", "lazy", "indirect"
            ]
            if isSQL {
                keywords += ["SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "CREATE", "TABLE",
                             "JOIN", "ON", "LIMIT", "OFFSET", "GROUP", "BY", "ORDER", "AND", "OR", "NULL"]
            }
            let unique = Set(keywords)
            let pattern = #"\b(?:"# + unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + #")\b"#
            keywordRegex = cachedSyntaxRegex(pattern)
            if let keywordRegex { syntaxKeywordRegexCache[keywordKey] = keywordRegex }
        }
        if let keywordRegex {
            for m in keywordRegex.matches(in: full, options: [], range: range) {
                let r = m.range(at: 0)
                if r.location == NSNotFound || r.length == 0 { continue }
                paint(r, keywordColor)
            }
        }
    }

    private func extractMarkdownImages(_ text: String) -> (String, [(token: String, alt: String, target: String)]) {
        let pattern = #"!\[([^\]]*)\]\(([^)\s]+)(?:\s+["'][^"']*["'])?\)"#
        guard let regex = cachedSyntaxRegex(pattern) else { return (text, []) }
        var inFence = false
        var outLines: [String] = []
        var images: [(token: String, alt: String, target: String)] = []
        let prefix = "HBIMGTOKEN" + UUID().uuidString.prefix(6) + "-"
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                outLines.append(line)
                continue
            }
            if inFence {
                outLines.append(line)
                continue
            }
            let ns = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty {
                outLines.append(line)
                continue
            }
            let mutable = NSMutableString(string: line)
            for match in matches.reversed() {
                let alt = match.numberOfRanges > 1 ? ns.substring(with: match.range(at: 1)) : ""
                let target = match.numberOfRanges > 2 ? ns.substring(with: match.range(at: 2)) : ""
                guard !target.isEmpty else { continue }
                let token = prefix + String(images.count)
                images.append((token, alt, target))
                mutable.replaceCharacters(in: match.range, with: token)
            }
            outLines.append(mutable as String)
        }
        return (outLines.joined(separator: "\n"), images)
    }

    private func countAssistantImageRefs(in text: String) -> Int {
        var count = max(0, text.components(separatedBy: "![").count - 1)
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("MEDIA:") else { continue }
            let path = String(trimmed.dropFirst("MEDIA:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if isImageFile(path) || path.hasPrefix("http://") || path.hasPrefix("https://") {
                count += 1
            }
        }
        return count
    }

    private func buildImageRenderPlan() -> [Int: Int] {
        if memoryPressureCompactImages { return [:] }
        var plan: [Int: Int] = [:]
        var budget = imageRenderMaxTotal
        let start = max(0, conversation.count - imageRenderWindowMessages)
        guard conversation.count > start else { return plan }
        for idx in stride(from: conversation.count - 1, through: start, by: -1) {
            if budget <= 0 { break }
            let role = conversation[idx].0
            let text = conversation[idx].1
            let count: Int
            if role == "user" {
                count = (messageAttachments[idx] ?? []).filter { isImageFile($0) }.count
            } else {
                count = countAssistantImageRefs(in: text)
            }
            guard count > 0 else { continue }
            let allowed = min(count, imageRenderMaxPerMessage, budget)
            if allowed > 0 {
                plan[idx] = allowed
                budget -= allowed
            }
        }
        return plan
    }

    private func consumeImageRenderBudget() -> Bool {
        if currentMessageImageBudget > 0 {
            currentMessageImageBudget -= 1
            return true
        }
        return false
    }

    private func renderMarkdownImage(alt: String, target: String, bodyFont: NSFont, alignment: NSTextAlignment,
                                     maxWidth: CGFloat = 340, headIndent: CGFloat = 0, tailIndent: CGFloat = 0) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.paragraphSpacing = 4
        style.headIndent = headIndent
        style.tailIndent = tailIndent
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            let label = alt.isEmpty ? target : alt
            if !consumeImageRenderBudget() {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: bodyFont,
                    .foregroundColor: NSColor.linkColor,
                    .paragraphStyle: style
                ]
                if let url = URL(string: target) { attrs[.link] = url }
                return NSAttributedString(string: "🖼 \(label)", attributes: attrs)
            }
            if let image = remoteImageCache.object(forKey: target as NSString), let url = URL(string: target) {
                return imageAttachmentString(image, maxWidth: maxWidth, maxHeight: 260, linkURL: url,
                                             alignment: alignment, headIndent: headIndent, tailIndent: tailIndent)
            }
            if !remoteImageFailed.contains(target) { fetchRemoteImage(target) }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: NSColor.linkColor,
                .paragraphStyle: style
            ]
            if let url = URL(string: target) { attrs[.link] = url }
            return NSAttributedString(string: "🖼 \(label)", attributes: attrs)
        }
        var path = target
        var rawSpec = target
        if let decoded = target.removingPercentEncoding, decoded.hasPrefix("/") || decoded.hasPrefix("~") {
            path = decoded
            rawSpec = decoded
        }
        if path.hasPrefix("file://"), let url = URL(string: path) {
            path = url.path
        }
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        }
        let label = alt.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : alt
        let remoteHost = session.remoteHost.flatMap { $0.isEmpty ? nil : $0 }
        let resolved = resolveMediaPath(rawSpec)
        let remoteSuffix: String
        if let host = remoteHost {
            remoteSuffix = (resolved?.isRemoteCopy == false) ? " · local" : " · remote [\(host)]"
        } else {
            remoteSuffix = ""
        }
        let displayLabel = label + remoteSuffix
        let linkURL: URL
        let tip: String?
        if let resolved = resolved {
            linkURL = URL(fileURLWithPath: resolved.path)
            if let host = remoteHost {
                tip = resolved.isRemoteCopy
                    ? "Copied from remote [\(host)]: \(path)\nLocal copy: \(resolved.path)"
                    : "Local file: \(resolved.path)"
            } else {
                tip = nil
            }
        } else {
            linkURL = URL(fileURLWithPath: path)
            tip = remoteHost.map { "On remote [\($0)]: \(path) — not copied here yet" }
        }
        if !consumeImageRenderBudget() {
            return NSAttributedString(string: "🖼 \(displayLabel)", attributes: [
                .font: bodyFont,
                .foregroundColor: NSColor.linkColor,
                .link: linkURL,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .paragraphStyle: style
            ])
        }
        if let resolved = resolved,
           let image = loadDisplayImage(resolved.path, maxPixelSize: 680, cache: currentMessageCacheImages) {
            return imageAttachmentString(image, maxWidth: maxWidth, maxHeight: 260,
                                         linkURL: linkURL, alignment: alignment,
                                         headIndent: headIndent, tailIndent: tailIndent,
                                         toolTip: tip)
        }
        return NSAttributedString(string: "🖼 \(displayLabel)", attributes: [
            .font: bodyFont,
            .foregroundColor: NSColor.linkColor,
            .link: linkURL,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .paragraphStyle: style
        ])
    }

    private func extractMediaSegments(_ text: String) -> [(isMedia: Bool, content: String)] {
        var segments: [(Bool, String)] = []
        var buffer: [String] = []
        func flush() {
            if !buffer.isEmpty {
                segments.append((false, buffer.joined(separator: "\n")))
                buffer.removeAll()
            }
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("MEDIA:") {
                flush()
                let path = String(trimmed.dropFirst("MEDIA:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty { segments.append((true, path)) }
            } else {
                buffer.append(line)
            }
        }
        flush()
        return segments
    }

    private func renderAssistantContent(_ text: String, bodyFont: NSFont, style: NSParagraphStyle,
                                        contentWidth: CGFloat, maxImageWidth: CGFloat) -> NSAttributedString {
        let segments = extractMediaSegments(text)
        guard segments.contains(where: { $0.isMedia }) else {
            return renderMarkdown(text, bodyFont: bodyFont, alignment: style.alignment,
                                  headIndent: style.headIndent, tailIndent: style.tailIndent,
                                  contentWidth: contentWidth)
        }
        let out = NSMutableAttributedString()
        for segment in segments {
            if segment.isMedia {
                if out.length > 0 && !out.string.hasSuffix("\n") {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: style]))
                }
                if let resolvedMedia = resolveMediaPath(segment.content),
                   let preview = textDocumentPreview(resolvedMedia.path) {
                    let local = resolvedMedia.path
                    let remoteCopy = resolvedMedia.isRemoteCopy
                    let originPath = normalizedLocalPath(segment.content)
                    let url = (remoteCopy ? originPath.map { URL(fileURLWithPath: $0) } : nil) ?? URL(fileURLWithPath: local)
                    let origin = mediaOriginSuffix(isRemoteCopy: remoteCopy)
                    let nameFont = NSFont.systemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .semibold)
                    let mono = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
                    let headerAttrs: [NSAttributedString.Key: Any] = [
                        .font: nameFont,
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .paragraphStyle: style,
                        hermesContentBlockLinkAttribute: url
                    ]
                    out.append(NSAttributedString(string: "📄 \(url.lastPathComponent)\(origin) · text preview\n", attributes: headerAttrs))
                    let previewStyle = (style.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    previewStyle.alignment = .left
                    previewStyle.firstLineHeadIndent = style.headIndent
                    previewStyle.paragraphSpacingBefore = 6
                    out.append(styledTextPreview(preview, path: local, font: mono,
                                                 color: NSColor.labelColor, paragraphStyle: previewStyle,
                                                 onDark: false, linkURL: url))
                } else {
                    out.append(renderMarkdownImage(alt: "", target: segment.content, bodyFont: bodyFont,
                                                   alignment: style.alignment, maxWidth: max(80, maxImageWidth),
                                                   headIndent: style.headIndent, tailIndent: style.tailIndent))
                }
                out.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: style]))
            } else {
                let cleaned = segment.content.trimmingCharacters(in: .newlines)
                if cleaned.isEmpty { continue }
                out.append(renderMarkdown(cleaned, bodyFont: bodyFont, alignment: style.alignment,
                                          headIndent: style.headIndent, tailIndent: style.tailIndent,
                                          contentWidth: contentWidth))
                if !out.string.hasSuffix("\n") {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: style]))
                }
            }
        }
        return out
    }

    private func renderMarkdown(_ text: String, bodyFont: NSFont, alignment: NSTextAlignment = .left,
                                headIndent: CGFloat = 0, tailIndent: CGFloat = 0,
                                contentWidth: CGFloat = 0) -> NSAttributedString {
        guard !text.isEmpty else { return NSAttributedString() }
        let extracted = extractMarkdownImages(text)
        let markdownText = extracted.0
        let imageTokens = extracted.1
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? NSMutableAttributedString(markdown: markdownText, options: options, baseURL: nil) else {
            return NSAttributedString(string: text, attributes: [
                .font: bodyFont,
                .foregroundColor: NSColor.labelColor
            ])
        }
        let full = NSRange(location: 0, length: parsed.length)
        let baseStyle = NSMutableParagraphStyle()
        baseStyle.alignment = alignment
        baseStyle.lineSpacing = 2
        baseStyle.paragraphSpacing = 8
        baseStyle.lineBreakMode = .byWordWrapping
        baseStyle.headIndent = headIndent
        baseStyle.tailIndent = tailIndent
        parsed.addAttributes([
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: baseStyle
        ], range: full)

        let paragraphKey = NSAttributedString.Key("NSPresentationIntent")
        var codeBlocks: [(range: NSRange, language: String?)] = []
        parsed.enumerateAttributes(in: full) { attrs, range, _ in
            if let intent = attrs[paragraphKey] as? PresentationIntent {
                for component in intent.components {
                    let kind = String(describing: component.kind)
                    if kind.hasPrefix("header") {
                        let level = Int(kind.split(separator: " ").last ?? "2") ?? 2
                        let offsets: [CGFloat] = [5, 3, 2, 1, 0, 0]
                        let size = bodyFont.pointSize + offsets[min(max(level - 1, 0), offsets.count - 1)]
                        parsed.addAttributes([
                            .font: NSFont.systemFont(ofSize: size, weight: .bold),
                            .foregroundColor: NSColor.systemBlue
                        ], range: range)
                    } else if kind.hasPrefix("codeBlock") {
                        var language: String?
                        if case .codeBlock(let hint) = component.kind {
                            language = hint?.lowercased()
                        }
                        codeBlocks.append((range, language))
                        let source = parsed.attributedSubstring(from: range).string
                            .trimmingCharacters(in: CharacterSet.newlines)
                        if !source.isEmpty {
                            parsed.addAttribute(hermesCodeBlockAttribute, value: source, range: range)
                        }
                        let mono = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
                        let p = NSMutableParagraphStyle()
                        p.alignment = .left
                        p.lineSpacing = 3
                        p.paragraphSpacing = 0
                        p.paragraphSpacingBefore = 0
                        p.lineBreakMode = .byCharWrapping
                        p.firstLineHeadIndent = 0
                        p.headIndent = 0
                        p.tailIndent = 0
                        let charW = (" " as NSString).size(withAttributes: [.font: mono]).width
                        p.tabStops = (1...10).map { NSTextTab(textAlignment: .left, location: CGFloat($0) * charW * 4) }
                        p.defaultTabInterval = charW * 4
                        let table = NSTextTable()
                        table.numberOfColumns = 1
                        table.layoutAlgorithm = .fixedLayoutAlgorithm
                        let codeSource = parsed.attributedSubstring(from: range).string
                            .trimmingCharacters(in: CharacterSet.newlines)
                        let isSingleLineCode = !codeSource.contains("\n")
                        let longestLine = codeSource.components(separatedBy: "\n")
                            .map { ($0 as NSString).size(withAttributes: [.font: mono]).width }
                            .max() ?? 0
                        if contentWidth > 0 {
                            if isSingleLineCode {
                                // Table content width includes the 8 pt left + 68 pt right
                                // padding (Copy gutter), so hug the code line plus padding.
                                let fit = min(contentWidth, max(80, ceil(longestLine) + 76))
                                table.setContentWidth(fit, type: .absoluteValueType)
                            } else {
                                table.setContentWidth(max(80, contentWidth), type: .absoluteValueType)
                            }
                        } else {
                            table.setContentWidth(100, type: .percentageValueType)
                        }
                        let box = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
                        box.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06)
                        box.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                        // Reserve a right gutter for the Copy button so code never runs under it.
                        box.setWidth(68, type: .absoluteValueType, for: .padding, edge: .maxX)
                        box.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                        box.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)
                        p.textBlocks = [box]
                        parsed.addAttributes([
                            .font: mono,
                            .foregroundColor: NSColor.labelColor,
                            .paragraphStyle: p
                        ], range: range)
                    } else if kind.hasPrefix("listItem") {
                        let depth = intent.components.filter { String(describing: $0.kind).hasPrefix("listItem") }.count
                        let p = (baseStyle.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                        p.headIndent = 18 * CGFloat(max(1, depth))
                        p.firstLineHeadIndent = 6 + 18 * CGFloat(max(0, depth - 1))
                        p.paragraphSpacing = 2
                        parsed.addAttribute(.paragraphStyle, value: p, range: range)
                    } else if kind.hasPrefix("blockQuote") {
                        let p = (baseStyle.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                        p.headIndent = 12
                        p.firstLineHeadIndent = 12
                        p.paragraphSpacing = 2
                        parsed.addAttribute(.paragraphStyle, value: p, range: range)
                        parsed.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range)
                    }
                }
            }
            if let inline = attrs[.inlinePresentationIntent] as? InlinePresentationIntent {
                var font = bodyFont
                if inline.contains(.stronglyEmphasized) {
                    font = NSFont.systemFont(ofSize: bodyFont.pointSize, weight: .semibold)
                }
                if inline.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                if inline.contains(.code) {
                    font = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
                    parsed.addAttribute(hermesInlineCodeAttribute, value: NSColor.labelColor.withAlphaComponent(0.08), range: range)
                    parsed.addAttribute(.foregroundColor, value: NSColor.systemPink, range: range)
                }
                if inline.contains(.strikethrough) {
                    parsed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                }
                parsed.addAttribute(.font, value: font, range: range)
            }
            if attrs[.link] != nil {
                parsed.addAttributes([
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ], range: range)
            }
        }

        for block in codeBlocks {
            applySyntaxHighlighting(to: parsed, range: block.range, language: block.language)
        }

        // AttributedString(markdown:) keeps block structure only in
        // NSPresentationIntent and drops the newlines between blocks, so
        // paragraphs/headings/list items/table cells would all run together.
        // Rebuild the string and re-insert breaks, markers and table cells.
        var runs: [(attrs: [NSAttributedString.Key: Any], range: NSRange)] = []
        parsed.enumerateAttributes(in: full) { attrs, range, _ in
            runs.append((attrs, range))
        }

        func isTableCell(_ attrs: [NSAttributedString.Key: Any]) -> Bool {
            guard let intent = attrs[paragraphKey] as? PresentationIntent else { return false }
            return intent.components.contains { String(describing: $0.kind).hasPrefix("tableCell") }
        }

        func renderTable(_ slice: ArraySlice<(attrs: [NSAttributedString.Key: Any], range: NSRange)>) -> NSAttributedString {
            var rows: [(header: Bool, cells: [Int: String])] = []
            var rowIndex: [Int: Int] = [:]
            for run in slice {
                guard let intent = run.attrs[paragraphKey] as? PresentationIntent else { continue }
                let comps = intent.components
                let rowComp = comps.first { comp in
                    let k = String(describing: comp.kind)
                    return k.hasPrefix("tableRow") || k == "tableHeaderRow"
                }
                let key = rowComp?.identity.hashValue ?? 0
                let header = rowComp.map { String(describing: $0.kind) == "tableHeaderRow" } ?? false
                let cellComp = comps.first { String(describing: $0.kind).hasPrefix("tableCell") }
                let col: Int = {
                    guard let cell = cellComp else { return 0 }
                    let k = String(describing: cell.kind)
                    return Int(k.split(separator: " ").last ?? "0") ?? 0
                }()
                let idx: Int
                if let existing = rowIndex[key] {
                    idx = existing
                } else {
                    rows.append((header, [:]))
                    idx = rows.count - 1
                    rowIndex[key] = idx
                }
                let piece = parsed.attributedSubstring(from: run.range).string
                rows[idx].cells[col, default: ""] += piece
            }
            let colCount = max(1, rows.map { ($0.cells.keys.max() ?? 0) + 1 }.max() ?? 1)
            let cleaned: [[String]] = rows.map { row in
                (0..<colCount).map { c in
                    row.cells[c, default: ""]
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            let headerFont = NSFont.systemFont(ofSize: bodyFont.pointSize, weight: .semibold)
            let padX: CGFloat = 14
            var widths = [CGFloat](repeating: 32, count: colCount)
            for (ri, row) in cleaned.enumerated() {
                let font = rows[ri].header ? headerFont : bodyFont
                for c in 0..<colCount {
                    let w = (row[c] as NSString).size(withAttributes: [.font: font]).width + padX + 4
                    widths[c] = max(widths[c], w)
                }
            }
            let rawTotal = widths.reduce(0, +)
            let maxTableWidth = contentWidth > 80 ? contentWidth - 4 : rawTotal
            if rawTotal > maxTableWidth && rawTotal > 0 {
                // Keep narrow columns at their natural width and share the rest among the
                // long text columns; a flat proportional scale squeezes short columns
                // (e.g. "组"/"结果") down to one or two CJK characters per line.
                var fixed = [Bool](repeating: false, count: colCount)
                var remaining = maxTableWidth
                var flexible = colCount
                var settled = true
                repeat {
                    settled = true
                    let fairShare = remaining / CGFloat(max(1, flexible))
                    for c in 0..<colCount where !fixed[c] && widths[c] <= fairShare {
                        fixed[c] = true
                        remaining -= widths[c]
                        flexible -= 1
                        settled = false
                    }
                } while !settled && flexible > 0
                if flexible > 0 {
                    let flexNatural = (0..<colCount).filter { !fixed[$0] }.reduce(CGFloat(0)) { $0 + widths[$1] }
                    let share = max(0, remaining) / max(1, flexNatural)
                    for c in 0..<colCount where !fixed[c] {
                        widths[c] = max(60, widths[c] * share)
                    }
                }
            }
            let table = NSTextTable()
            table.numberOfColumns = colCount
            table.layoutAlgorithm = .fixedLayoutAlgorithm
            table.setContentWidth(max(60, widths.reduce(0, +)), type: .absoluteValueType)
            table.collapsesBorders = false
            table.hidesEmptyCells = false
            let out = NSMutableAttributedString()
            for (ri, row) in cleaned.enumerated() {
                let isHeader = rows[ri].header
                let font = isHeader ? headerFont : bodyFont
                for c in 0..<colCount {
                    let block = NSTextTableBlock(table: table, startingRow: ri, rowSpan: 1, startingColumn: c, columnSpan: 1)
                    block.setContentWidth(widths[c], type: .absoluteValueType)
                    block.setWidth(5, type: .absoluteValueType, for: .padding)
                    block.setWidth(0.25, type: .absoluteValueType, for: .border)
                    block.setBorderColor(NSColor.separatorColor.withAlphaComponent(0.6))
                    block.verticalAlignment = .middleAlignment
                    if isHeader {
                        block.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08)
                    } else if ri % 2 == 0 {
                        block.backgroundColor = NSColor.labelColor.withAlphaComponent(0.025)
                    }
                    let p = NSMutableParagraphStyle()
                    p.alignment = .left
                    p.lineSpacing = 2
                    p.paragraphSpacing = 0
                    p.paragraphSpacingBefore = 0
                    p.lineBreakMode = .byWordWrapping
                    p.textBlocks = [block]
                    out.append(NSAttributedString(string: row[c] + "\n", attributes: [
                        .font: font,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: p
                    ]))
                }
            }
            return out
        }

        let rebuilt = NSMutableAttributedString()
        var lastBlock: Int?
        var i = 0
        while i < runs.count {
            let attrs = runs[i].attrs
            let range = runs[i].range
            if isTableCell(attrs) {
                var j = i + 1
                while j < runs.count && isTableCell(runs[j].attrs) { j += 1 }
                if rebuilt.length > 0 && !rebuilt.string.hasSuffix("\n") {
                    rebuilt.append(NSAttributedString(string: "\n", attributes: [
                        .font: bodyFont,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: baseStyle
                    ]))
                }
                rebuilt.append(renderTable(runs[i..<j]))
                lastBlock = nil
                i = j
                continue
            }

            let intent = attrs[paragraphKey] as? PresentationIntent
            let comps = intent?.components ?? []
            let block = comps.first?.identity.hashValue
            if let block, block != lastBlock {
                if rebuilt.length > 0 && !rebuilt.string.hasSuffix("\n") {
                    rebuilt.append(NSAttributedString(string: "\n", attributes: [
                        .font: bodyFont,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: baseStyle
                    ]))
                }
                lastBlock = block
                let isListItem = comps.contains {
                    if case .listItem = $0.kind { return true } else { return false }
                }
                if isListItem {
                    let style = (attrs[.paragraphStyle] as? NSParagraphStyle) ?? baseStyle
                    let listDepth = comps.filter { String(describing: $0.kind).hasPrefix("listItem") }.count
                    var marker = listDepth > 1 ? "◦ " : "• "
                    if let item = comps.first(where: {
                        if case .listItem = $0.kind { return true } else { return false }
                    }), case .listItem(let ordinal) = item.kind,
                       comps.contains(where: {
                           if case .orderedList = $0.kind { return true } else { return false }
                       }) {
                        marker = "\(ordinal). "
                    }
                    rebuilt.append(NSAttributedString(string: marker, attributes: [
                        .font: bodyFont,
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .paragraphStyle: style
                    ]))
                }
            }
            rebuilt.append(parsed.attributedSubstring(from: range))
            i += 1
        }
        if !imageTokens.isEmpty {
            for image in imageTokens {
                let tokenRange = (rebuilt.string as NSString).range(of: image.token)
                if tokenRange.location != NSNotFound {
                    let rendered = renderMarkdownImage(alt: image.alt, target: image.target,
                                                       bodyFont: bodyFont, alignment: alignment)
                    rebuilt.replaceCharacters(in: tokenRange, with: rendered)
                }
            }
        }
        // TextKit's NSTextView re-interprets NSPresentationIntent/.inlinePresentationIntent and
        // then fails to draw fallback glyphs (CJK filenames inside inline code came out as blank
        // gaps: "SPS___v1.0.md"). All styling is already applied as fonts/colors/paragraph styles,
        // so strip the presentation intents before handing the string to the text view.
        let fullRebuilt = NSRange(location: 0, length: rebuilt.length)
        rebuilt.removeAttribute(.inlinePresentationIntent, range: fullRebuilt)
        rebuilt.removeAttribute(NSAttributedString.Key("NSPresentationIntent"), range: fullRebuilt)
        rebuilt.removeAttribute(NSAttributedString.Key("NSListItemDelimiter"), range: fullRebuilt)
        linkifyLocalPaths(in: rebuilt, bodyFont: bodyFont)
        linkifyVaultPaths(in: rebuilt, bodyFont: bodyFont)
        return rebuilt
    }

    private func linkifyLocalPaths(in attr: NSMutableAttributedString, bodyFont: NSFont) {
        let text = attr.string as NSString
        let full = NSRange(location: 0, length: text.length)
        guard full.length > 0 else { return }
        // Path characters include CJK (file names like SPS_功能需求清单_v1.0.md), so match a
        // negated class (no whitespace/quotes/brackets/CJK stop punctuation) instead of ASCII-only.
        let pattern = #"(?<![A-Za-z0-9_:/])file://[^\s"'<>()\[\]{}`，。；：、|「」『』（）]+|(?<![A-Za-z0-9_:/])(?:~|/)[^\s"'<>()\[\]{}`，。；：、|「」『』（）]+"#
        guard let re = cachedSyntaxRegex(pattern) else { return }
        let knownRoots = ["/Users/", "/Volumes/", "/tmp/", "/private/", "/Applications/", "/opt/", "/usr/", "/var/", "/etc/", "/Library/", "/dev/"]
        let trailing = CharacterSet(charactersIn: ".,;:!?)]}，。；：！？、）》」』")
        let remoteTabHost = session.remoteHost.flatMap { $0.isEmpty ? nil : $0 }
        var matches: [(range: NSRange, url: URL, tooltip: String)] = []
        re.enumerateMatches(in: text as String, range: full) { match, _, _ in
            guard let match = match else { return }
            var r = match.range
            var raw = text.substring(with: r)
            while let last = raw.unicodeScalars.last, trailing.contains(last) {
                raw.removeLast()
                r.length -= 1
            }
            guard raw.count > 1 else { return }
            var path = raw
            if path.hasPrefix("file://") {
                guard let u = URL(string: path), u.isFileURL else { return }
                path = u.path
            } else if path.hasPrefix("~") {
                if let host = remoteTabHost, let home = remoteHomeCache[host], home.hasPrefix("/") {
                    path = home + String(path.dropFirst())
                } else {
                    path = (path as NSString).expandingTildeInPath
                }
            }
            guard path.hasPrefix("/") else { return }
            let looksKnown = raw.hasPrefix("~/") || knownRoots.contains(where: { raw.hasPrefix($0) })
            if remoteTabHost != nil {
                // Remote tab: the file lives on the SSH host and cannot be statted here, so any
                // multi-segment absolute/~/ path is clickable (a hardcoded root list would make
                // every new remote root a code change). A lone "/x" in prose stays text.
                guard looksKnown || raw.hasPrefix("file://") || path.split(separator: "/").count >= 2 else { return }
            } else {
                let exists = FileManager.default.fileExists(atPath: path)
                guard looksKnown || exists else { return }
            }
            if attr.attribute(.link, at: r.location, effectiveRange: nil) != nil { return }
            if let ps = attr.attribute(.paragraphStyle, at: r.location, effectiveRange: nil) as? NSParagraphStyle,
               !ps.textBlocks.isEmpty { return }
            let tooltip = remoteTabHost.map { "Remote [\($0)]: \(raw)" } ?? path
            matches.append((r, URL(fileURLWithPath: path), tooltip))
        }
        guard !matches.isEmpty else { return }
        let mono = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 0.5), weight: .regular)
        for item in matches.reversed() {
            let r = item.range
            guard r.location + r.length <= attr.length else { continue }
            var attrs: [NSAttributedString.Key: Any] = [
                .link: item.url,
                .font: mono,
                .foregroundColor: NSColor.systemTeal,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .toolTip: item.tooltip
            ]
            if attr.attribute(.backgroundColor, at: r.location, effectiveRange: nil) == nil,
               attr.attribute(hermesInlineCodeAttribute, at: r.location, effectiveRange: nil) == nil {
                attrs[hermesInlineCodeAttribute] = NSColor.labelColor.withAlphaComponent(0.07)
            }
            attr.addAttributes(attrs, range: r)
        }
    }

    /// Relative note paths (e.g. `Arch_Hardware/.../C13_About_SDIO_Timing.md`) are resolved
    /// against the notes vault (`HermesBarVaultDirectory`, default `~/Notes`); when the file
    /// exists the visible text is replaced by the absolute path and made a clickable link.
    private func linkifyVaultPaths(in attr: NSMutableAttributedString, bodyFont: NSFont) {
        // Relative note paths resolve against a local vault we can stat. In a remote tab the
        // vault lives on the SSH host and is unknown here: fabricating <local home>/Notes/...
        // produced phantom paths whose same-named local file then opened on click. Remote
        // replies should print absolute paths instead (linkified by linkifyLocalPaths).
        guard session.remoteHost?.isEmpty != false else { return }
        let full = NSRange(location: 0, length: attr.length)
        guard full.length > 0 else { return }
        let rawVault = UserDefaults.standard.string(forKey: "HermesBarVaultDirectory") ?? "~/Notes"
        let vault = (rawVault as NSString).expandingTildeInPath
        let pattern = #"(?<![A-Za-z0-9_:/\.-])(?:[^\s"'<>()\[\]{}`，。；：、|「」『』（）/]+/)+[^\s"'<>()\[\]{}`，。；：、|「」『』（）/]+\.(?:md|markdown|txt)"#
        guard let re = cachedSyntaxRegex(pattern) else { return }
        var matches: [(range: NSRange, abs: String)] = []
        re.enumerateMatches(in: attr.string, range: full) { match, _, _ in
            guard let match = match else { return }
            let r = match.range
            let rel = (attr.string as NSString).substring(with: r)
            let abs = (vault as NSString).appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: abs) else { return }
            if attr.attribute(.link, at: r.location, effectiveRange: nil) != nil { return }
            if let ps = attr.attribute(.paragraphStyle, at: r.location, effectiveRange: nil) as? NSParagraphStyle,
               !ps.textBlocks.isEmpty { return }
            matches.append((r, abs))
        }
        guard !matches.isEmpty else { return }
        let mono = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 0.5), weight: .regular)
        for item in matches.reversed() {
            let r = item.range
            guard r.location + r.length <= attr.length else { continue }
            let url = URL(fileURLWithPath: item.abs)
            var attrs: [NSAttributedString.Key: Any] = [
                .link: url,
                .font: mono,
                .foregroundColor: NSColor.systemTeal,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .toolTip: item.abs
            ]
            if attr.attribute(.backgroundColor, at: r.location, effectiveRange: nil) == nil,
               attr.attribute(hermesInlineCodeAttribute, at: r.location, effectiveRange: nil) == nil {
                attrs[hermesInlineCodeAttribute] = NSColor.labelColor.withAlphaComponent(0.07)
            }
            attr.replaceCharacters(in: r, with: NSAttributedString(string: item.abs, attributes: attrs))
        }
    }

    private func startWorkingDotsTimer() {
        guard workingDotsTimer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, !self.suppressUI else { return }
            self.workingDotsCount = self.workingDotsCount >= 3 ? 1 : self.workingDotsCount + 1
            if self.statusLabel.stringValue.hasPrefix("Replying") {
                self.statusLabel.stringValue = "Replying" + String(repeating: ".", count: self.workingDotsCount)
            }
            if let idx = self.activeAssistantIndex, (self.session.activities[idx] ?? []).isEmpty {
                self.renderTranscript()
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        workingDotsTimer = timer
    }

    private func stopWorkingDotsTimer() {
        workingDotsTimer?.invalidate()
        workingDotsTimer = nil
    }

    private func setRunning(_ running: Bool) {
        isRunning = running
        if running {
            startWorkingDotsTimer()
        } else {
            stopWorkingDotsTimer()
        }
        updateUnreadBadge()
        if suppressUI { return }
        sendButton.isEnabled = true
        inputField.isEnabled = true
        if !running && panel.isKeyWindow && inputField.currentEditor() == nil {
            panel.makeFirstResponder(inputField)
        }
    }

    private func openImageInSystemViewer(image: NSImage, title: String) {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        let dir = mediaDirectoryURL.appendingPathComponent("viewer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = (title as NSString).deletingPathExtension
        let name = (base.isEmpty ? "image" : base) + ".png"
        let url = dir.appendingPathComponent(name)
        guard (try? png.write(to: url, options: .atomic)) != nil else { return }
        NSWorkspace.shared.open(url)
    }

    private func showImagePreview(image: NSImage, title: String) {
        if let old = imagePreviewPanel { old.close() }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let maxW = min(1100, screen.width * 0.85)
        let maxH = min(800, screen.height * 0.85)
        let size = image.size
        let scale = min(maxW / max(1, size.width), maxH / max(1, size.height), 1.5)
        let width = max(220, size.width * scale)
        let height = max(160, size.height * scale)
        let preview = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        preview.title = title
        preview.isFloatingPanel = true
        preview.level = .floating
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 8
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.autoresizingMask = [.width, .height]
        let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.isEditable = false
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(toggleImagePreviewZoom(_:)))
        doubleClick.numberOfClicksRequired = 2
        imageView.addGestureRecognizer(doubleClick)
        scrollView.documentView = imageView
        preview.contentView = scrollView
        preview.center()
        imagePreviewScrollView = scrollView
        preview.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        imagePreviewPanel = preview
    }

    @objc private func toggleImagePreviewZoom(_ gesture: NSClickGestureRecognizer) {
        guard let scrollView = imagePreviewScrollView else { return }
        let target = scrollView.magnification <= 1.05 ? min(scrollView.maxMagnification, 2.0) : 1.0
        scrollView.animator().magnification = target
    }

    private func zoomImagePreview(by factor: CGFloat) {
        guard let scrollView = imagePreviewScrollView else { return }
        let target = min(scrollView.maxMagnification,
                         max(scrollView.minMagnification, scrollView.magnification * factor))
        scrollView.magnification = target
    }

    /// Directories and plain text / source-code files open in Terminal with nvim;
    /// everything else falls back to the system default app.
    private func shouldOpenInNvim(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        if isDir.boolValue { return true }
        return textLikePath(url.path)
    }

    /// True for extensions HermesBar opens in nvim (text/code/config); extensionless paths (e.g.
    /// a directory or Makefile) count as openable too — needed for remote tabs where `stat`
    /// cannot run locally.
    private func textLikePath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return true }
        let codeExts: Set<String> = ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "swift", "py", "rb", "pl",
                                     "js", "jsx", "ts", "tsx", "go", "rs", "java", "kt", "kts", "scala",
                                     "sh", "bash", "zsh", "fish", "mk", "makefile", "cmake", "gradle",
                                     "json", "yaml", "yml", "toml", "ini", "conf", "cfg", "xml", "html", "htm",
                                     "css", "scss", "less", "sql", "proto", "dts", "dtsi", "gitignore",
                                     "env", "properties", "txt", "md", "markdown", "rst", "tex", "log", "diff", "patch",
                                     "lua", "vim", "el", "clj", "cljs", "ex", "exs", "erl", "hrl", "fs", "fsx",
                                     "cs", "php", "r", "jl", "dart", "groovy", "vue", "svelte", "astro", "tf",
                                     "hcl", "nix", "csproj", "sln", "lock", "service", "desktop", "rules", "bb",
                                     "bbappend", "conf", "cfg", "dts", "pem", "crt", "yaml", "jsonc", "json5"]
        if codeExts.contains(ext) { return true }
        if url.lastPathComponent.lowercased() == "makefile" || url.lastPathComponent.lowercased() == "dockerfile" { return true }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .sourceCode) || type.conforms(to: .text) || type.conforms(to: .plainText) { return true }
        }
        // Unknown extensions (e.g. .lua has no macOS UTType): sniff the content. A readable
        // UTF-8/Latin-1 file with no NUL bytes opens in nvim; binaries fall back to NSWorkspace.
        if FileManager.default.fileExists(atPath: path) {
            if let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) {
                let data = (try? fh.read(upToCount: 4096)) ?? Data()
                try? fh.close()
                if data.isEmpty { return true }
                if !data.contains(0) && (String(data: data, encoding: .utf8) != nil
                    || String(data: data, encoding: .isoLatin1) != nil) { return true }
            }
        }
        return false
    }

    private var savedInputSourceForKitty: TISInputSource?

    private func inputSourceID(_ src: TISInputSource) -> String? {
        guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func inputSourceIsASCIICapable(_ src: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() == kCFBooleanTrue
    }

    private func selectASCIIInputSource() {
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else { return }
        for wanted in ["com.apple.keylayout.ABC", "com.apple.keylayout.US"] {
            if let src = list.first(where: { inputSourceID($0) == wanted }) {
                TISSelectInputSource(src)
                return
            }
        }
    }

    /// Switch the system input source to an ASCII layout (ABC/US) before launching kitty so
    /// the new window starts in English mode; the previous source is restored when HermesBar
    /// becomes active again. macOS remembers an input source per app, so kitty can activate
    /// with its own (Chinese) source — re-select ASCII on kitty's activation notification.
    private func switchInputToEnglishForKitty() {
        if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), savedInputSourceForKitty == nil {
            savedInputSourceForKitty = current
        }
        selectASCIIInputSource()
    }

    private var kittyActivationObserverInstalled = false

    private func installKittyActivationObserver() {
        guard !kittyActivationObserverInstalled else { return }
        kittyActivationObserverInstalled = true
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.savedInputSourceForKitty != nil else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == "net.kovidgoyal.kitty" {
                self.selectASCIIInputSource()
            }
        }
    }

    private func restoreInputSourceAfterKitty() {
        guard let prev = savedInputSourceForKitty else { return }
        savedInputSourceForKitty = nil
        TISSelectInputSource(prev)
    }

    private func openInTerminalWithNvim(_ path: String, host: String? = nil) {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        let targetDir = isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
        // Remote tab: the path lives on the SSH host — run nvim there via `ssh -t`.
        let remoteHost = (host?.isEmpty == false) ? host! : nil
        let remoteCmd: String? = remoteHost.map { _ in
            let dir = targetDir.isEmpty ? "/" : targetDir
            // A non-interactive ssh shell does not source ~/.zprofile, so ~/bin is not on PATH
            // and bare `nvim` died with command-not-found (kitty window flashed and closed).
            return "export PATH=\"$HOME/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; cd "
                + shellQuoted(dir) + " && exec nvim " + shellQuoted(path)
        }
        // Prefer kitty when installed: opening a window with `open -na kitty --args ...`
        // needs no Automation permission and launches `nvim <path>` directly.
        let kittyApps = ["/Applications/kitty.app", NSHomeDirectory() + "/Applications/kitty.app"]
        if let kitty = kittyApps.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            installKittyActivationObserver()
            switchInputToEnglishForKitty()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            if let remoteHost = remoteHost, let remoteCmd = remoteCmd {
                p.arguments = ["-na", kitty, "--args", "--position=286x217", "--directory", NSHomeDirectory(), "-e", "/usr/bin/ssh", "-t"] + sshOptions + [remoteHost, remoteCmd]
            } else {
                // Launch nvim through a login+interactive zsh: `open -na kitty` starts from the
                // LaunchServices GUI environment, which lacks ~/.zprofile PATH entries (homebrew
                // plantuml, ~/bin, pyenv, ...) and ~/.zshrc exports that a normal kitty window has.
                p.arguments = ["-na", kitty, "--args", "--position=286x217", "--directory", targetDir,
                               "-e", "/bin/zsh", "-lic", "exec nvim " + shellQuoted(path)]
            }
            try? p.run()
            return
        }
        // Fallback: Terminal via a `.command` file (zsh -l gets the user's PATH for nvim).
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let scriptsDir = appSupportDirectory.appendingPathComponent("scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        let scriptURL = scriptsDir.appendingPathComponent("open-nvim-\(UUID().uuidString.prefix(8)).command")
        let body: String
        if let remoteHost = remoteHost, let remoteCmd = remoteCmd {
            let opts = sshOptions.joined(separator: " ")
            body = "#!/bin/zsh -l\nexec /usr/bin/ssh -t " + opts + " " + shellQuoted(remoteHost) + " " + shellQuoted(remoteCmd) + "\n"
        } else {
            body = "#!/bin/zsh -l\nexec nvim " + quoted + "\n"
        }
        do {
            try body.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            return
        }
        NSWorkspace.shared.open(scriptURL)
        // Prune old launcher scripts (kept briefly so Terminal can finish reading them).
        if let files = try? FileManager.default.contentsOfDirectory(at: scriptsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let cutoff = Date().addingTimeInterval(-3600)
            for f in files where f.lastPathComponent.hasPrefix("open-nvim-") && f != scriptURL {
                if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < cutoff {
                    try? FileManager.default.removeItem(at: f)
                }
            }
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        var resolved: URL?
        if let url = link as? URL {
            resolved = url
        } else if let text = link as? String {
            if text.hasPrefix("file://") {
                resolved = URL(string: text)
            } else if text.hasPrefix("/") || text.hasPrefix("~") {
                resolved = URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
            } else {
                resolved = URL(string: text)
            }
        }
        guard let url = resolved else { return false }
        if url.scheme?.lowercased() == "hermesbar-activity" {
            if let idx = Int(url.lastPathComponent) {
                toggleActivity(at: idx)
            }
            return true
        }
        if url.scheme?.lowercased() == "hermesbar-approval" {
            respondToInlineApproval(url.lastPathComponent)
            return true
        }
        if url.scheme?.lowercased() == "hermesbar-clarify" {
            if let idx = Int(url.lastPathComponent), let first = pendingClarifies.first {
                let choices = clarifyChoices(for: first)
                if idx >= 0 && idx < choices.count {
                    respondToInlineClarify(choices[idx])
                }
            }
            return true
        }
        if url.scheme?.lowercased() == "hermesbar-retry" {
            retryLastRequest()
            return true
        }
        if url.scheme?.lowercased() == "hermesbar-earlier" {
            guard transcriptRenderedStart > 0 else { return true }
            let oldY = transcriptScroll?.contentView.bounds.origin.y ?? 0
            let oldHeight = transcript.frame.height
            session.transcriptRenderFloor = max(0, transcriptRenderedStart - 80)
            renderTranscript()
            if let scroll = transcriptScroll {
                let clip = scroll.contentView
                let maxY = max(0, transcript.frame.height - clip.bounds.height)
                let y = min(max(0, oldY + (transcript.frame.height - oldHeight)), maxY)
                scrollTargetY = y
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                scroll.reflectScrolledClipView(clip)
            }
            return true
        }
        if url.isFileURL {
            let path = url.path
            if case .remoteHost(let host) = fileLinkOrigin(path) {
                guard let local = normalizedLocalPath(path) else { return false }
                let cacheURL = remoteMediaCacheURL(host: host, path: local)
                let mediaKey = "\(host)|\(cacheURL.lastPathComponent)"
                let name = URL(fileURLWithPath: path).lastPathComponent
                if remoteMediaFailed.contains(mediaKey) {
                    remoteMediaFailed.remove(mediaKey)
                }
                // Images: always fetch a fresh remote copy before opening. The cache is keyed
                // by remote path only, so a rewritten same-path file would otherwise keep
                // opening stale content.
                if isImageFile(path) {
                    logBridgeError("remote click: image \(path) host=\(host) cached=\(FileManager.default.fileExists(atPath: cacheURL.path))")
                    remoteMediaFailed.remove(mediaKey)
                    remoteMediaWanted[mediaKey] = ("preview", name)
                    if !isRunning { statusLabel.stringValue = "Fetching \(name) from \(host)…" }
                    fetchRemoteMedia(host: host, remotePath: path, to: cacheURL)
                    return true
                }
                // Text/dir links open nvim on the SSH host.
                if textLikePath(path) {
                    openInTerminalWithNvim(path, host: host)
                    return true
                }
                // Other remote binaries (pdf, video, …): refresh the cached copy, then open.
                logBridgeError("remote click: binary \(path) host=\(host)")
                remoteMediaFailed.remove(mediaKey)
                remoteMediaWanted[mediaKey] = ("open", name)
                if !isRunning { statusLabel.stringValue = "Fetching \(name) from \(host)…" }
                fetchRemoteMedia(host: host, remotePath: path, to: cacheURL)
                return true
            }
            if isImageFile(path), loadLocalImage(path) != nil {
                NSWorkspace.shared.open(url)
                return true
            }
            if FileManager.default.fileExists(atPath: path) {
                if shouldOpenInNvim(url) {
                    openInTerminalWithNvim(path)
                } else {
                    NSWorkspace.shared.open(url)
                }
                return true
            }
            return false
        }
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            if let image = remoteImageCache.object(forKey: url.absoluteString as NSString) {
                openImageInSystemViewer(image: image, title: url.lastPathComponent)
                return true
            }
            NSWorkspace.shared.open(url)
            return true
        }
        NSWorkspace.shared.open(url)
        return true
    }

    // MARK: - Notifications

    private func notifyReplyIfNeeded(force: Bool = false) {
        guard !interruptedRequest else { return }
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !force && NSApp.isActive && panel.isVisible { return }
        let content = UNMutableNotificationContent()
        content.title = tabBaseTitle(for: session)
        content.body = notificationPreview(text)
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        updateUnreadBadge()
    }

    private func notificationPreview(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "\n", with: " ")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 240 {
            s = String(s.prefix(240)) + "…"
        }
        return s
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.showPanel()
        }
        completionHandler()
    }

    // MARK: - Input

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if suggestionsVisible {
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                moveSuggestion(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                moveSuggestion(-1)
                return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
                completeSuggestion()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                hideSuggestions()
                return true
            default:
                break
            }
        }
        if suggestionsVisible {
            // handled above
        } else if commandSelector == #selector(NSResponder.moveUp(_:)) {
            recallInputHistory(step: -1)
            return true
        } else if commandSelector == #selector(NSResponder.moveDown(_:)) {
            recallInputHistory(step: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if let event = NSApp.currentEvent,
               !event.modifierFlags.intersection([.shift, .option]).isEmpty {
                textView.insertText("\n", replacementRange: textView.selectedRange())
                updateInputHeight()
                session.draft = textView.string
                scheduleStateSave()
                return true
            }
            if isRunning, let event = NSApp.currentEvent,
               event.modifierFlags.contains(.command) {
                injectNextQueued = true
            }
            sendMessage()
            return true
        }
        return false
    }

    /// Sent-input history for the current tab. Up/Down in the composer walk it when slash
    /// suggestions are closed; the unfinished draft is stashed and restored when stepping back
    /// past the newest entry. Transcript scrolling stays on Ctrl+J/K and Ctrl+U/D.
    private func recordInputHistory(_ text: String) {
        guard !text.isEmpty else { return }
        if session.inputHistory.last != text {
            session.inputHistory.append(text)
            if session.inputHistory.count > 200 {
                session.inputHistory.removeFirst(session.inputHistory.count - 200)
            }
        }
        session.inputHistoryIndex = nil
        session.inputHistoryDraft = ""
    }

    private func recallInputHistory(step: Int) {
        let history = session.inputHistory
        guard !history.isEmpty else { return }
        if let current = session.inputHistoryIndex {
            let next = current + step
            if next < 0 { return }
            if next >= history.count {
                session.inputHistoryIndex = nil
                showRecalledInput(session.inputHistoryDraft)
                return
            }
            session.inputHistoryIndex = next
        } else {
            guard step < 0 else { return }
            session.inputHistoryDraft = inputField.stringValue
            session.inputHistoryIndex = history.count - 1
        }
        showRecalledInput(history[session.inputHistoryIndex ?? history.count - 1])
    }

    private func showRecalledInput(_ text: String) {
        inputField.stringValue = text
        session.draft = text
        hideSuggestions()
        updateInputHeight()
        if let editor = inputField.currentEditor(), !isComposingInline {
            editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        scheduleStateSave()
    }

    private func scrollTranscript(by delta: CGFloat) {
        guard let scroll = transcriptScroll else { return }
        let clip = scroll.contentView
        let maxY = max(0, transcript.frame.height - clip.bounds.height)
        if scrollTimer == nil {
            scrollTargetY = clip.bounds.origin.y
        }
        scrollTargetY = min(max(scrollTargetY + delta, 0), maxY)
        guard scrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepScroll()
        }
        RunLoop.main.add(timer, forMode: .common)
        scrollTimer = timer
    }

    private func stepScroll() {
        guard let scroll = transcriptScroll else {
            scrollTimer?.invalidate()
            scrollTimer = nil
            return
        }
        let clip = scroll.contentView
        let maxY = max(0, transcript.frame.height - clip.bounds.height)
        scrollTargetY = min(max(scrollTargetY, 0), maxY)
        let current = clip.bounds.origin.y
        let diff = scrollTargetY - current
        if abs(diff) < 0.4 {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: scrollTargetY))
            scroll.reflectScrolledClipView(clip)
            scrollTimer?.invalidate()
            scrollTimer = nil
            return
        }
        let y = current + diff * 0.35
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
signal(SIGPIPE, SIG_IGN)   // 子进程先退时往管道写会触发 SIGPIPE 直接杀进程；忽略后 write 返回 EPIPE，由 try? 吞掉
app.run()
