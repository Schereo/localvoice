import AVFoundation
import AppKit
@preconcurrency import ApplicationServices
import CoreAudio
import CoreGraphics
import Foundation
import OSLog
import Security
import ServiceManagement

// Native entry point for LocalVoice.app.
//
// macOS attributes TCC permissions to the *responsible process*, which is the
// root of the process tree rather than whichever binary happens to call the
// API. Running ctrlSPEAK straight from a LaunchAgent made that root /bin/bash,
// so Microphone and Accessibility had to be granted to bash or to the Homebrew
// Python symlink — a versioned Cellar path that breaks on every Python upgrade.
//
// This launcher is that root instead. It is a real Mach-O binary inside a
// bundle, so the permission panes show "LocalVoice", and every child it spawns
// inherits it as the responsible process.
//
// Modes:
//   (default)        the app: menu bar, Settings, Models, and dictation
//                    (DictationService, in this process)
//   --setup          the permission window on its own: it requests both
//                    permissions so macOS pre-lists the app in the privacy
//                    panes; the user only confirms, never hunts for a path
//
// Its helpers (the engine, the microphone) are its children and inherit it as the
// responsible process. It holds no configuration of its own: their paths are read
// from Resources/launch.conf, so the binary stays byte-identical across machines and
// keeps its code signature, and with it its permissions, stable between installs.

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("LocalVoice: \(message)\n".utf8))
    exit(code)
}

func loadConfig() -> [String: String] {
    guard let configURL = Bundle.main.url(forResource: "launch", withExtension: "conf"),
          let rawConfig = try? String(contentsOf: configURL, encoding: .utf8) else {
        fail("launch.conf is missing from the app bundle; reinstall LocalVoice", code: 78)
    }

    var config: [String: String] = [:]
    for line in rawConfig.split(separator: "\n") {
        let entry = line.trimmingCharacters(in: .whitespaces)
        guard !entry.isEmpty, !entry.hasPrefix("#"),
              let separator = entry.firstIndex(of: "=") else { continue }
        config[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
    }
    if let resources = Bundle.main.resourceURL {
        for key in ["vad", "engine", "mic"] {
            if let path = config[key], !path.hasPrefix("/") {
                config[key] = resources.appendingPathComponent(path).standardizedFileURL.path
            }
        }
    }
    return config
}

// MARK: - Permission state

enum PermissionState: String {
    case granted
    case denied
    case undetermined
    case restricted
}

func microphoneState() -> PermissionState {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return .granted
    case .notDetermined: return .undetermined
    case .restricted: return .restricted
    default: return .denied
    }
}

func accessibilityState() -> PermissionState {
    // AX has no tri-state API; "not granted" covers both denied and never asked.
    AXIsProcessTrusted() ? .granted : .denied
}

// MARK: - Permission checklist

enum PermissionKind: Int, CaseIterable {
    // No Input Monitoring: the keyboard tap for tap gestures and modifier chords is an
    // active one (src/localvoice-shortcuts.swift), which Accessibility covers.
    case microphone, accessibility

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .accessibility: "Accessibility"
        }
    }

    var explanation: String {
        switch self {
        case .microphone: "Records your voice while you dictate."
        case .accessibility: "Types your words and notices your shortcut."
        }
    }

    var symbol: NSImage? {
        switch self {
        case .microphone:
            NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        case .accessibility:
            // "accessibility" exists from macOS 14, "figure.stand" from macOS 11.
            NSImage(systemSymbolName: "accessibility", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "figure.stand", accessibilityDescription: nil)
        }
    }

    var pane: String {
        switch self {
        case .microphone: "Privacy_Microphone"
        case .accessibility: "Privacy_Accessibility"
        }
    }

    var tccService: String {
        switch self {
        case .microphone: "Microphone"
        case .accessibility: "Accessibility"
        }
    }

    var ledgerKey: String {
        switch self {
        case .microphone: "permissions.grantedBy.microphone"
        case .accessibility: "permissions.grantedBy.accessibility"
        }
    }

    var step: Int { rawValue + 1 }
}

/// The dictation shortcut for sentences: "Control three times", "Option-Space".
@MainActor
func hotkeyDescription() -> String { DictationShortcut.current().spokenName }

/// "Tap" for a tap gesture, "Hold" in hold-to-talk mode, "Press" otherwise.
@MainActor
func hotkeyVerb() -> String {
    if case .taps = DictationShortcut.current() { return "Tap" }
    return DictationShortcut.mode() == .hold ? "Hold" : "Press"
}

/// One sentence on how to dictate with the configured shortcut and mode.
@MainActor
func dictationHowTo() -> String {
    let hotkey = hotkeyDescription()
    switch DictationShortcut.mode() {
    case .toggle: return "\(hotkeyVerb()) \(hotkey) in any app to start, and again to finish."
    case .hold: return "Hold \(hotkey) in any app while you speak; release to finish."
    case .hybrid: return "Press \(hotkey) in any app to start and again to finish, or hold it while you speak."
    }
}

func bundleDisplayName() -> String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "LocalVoice"
}

/// One read of the permissions. Every call here is a check, never a prompt.
struct PermissionSnapshot: Equatable {
    var microphone: PermissionState
    var accessibility: Bool

    func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .microphone: microphone == .granted
        case .accessibility: accessibility
        }
    }

    var allGranted: Bool { PermissionKind.allCases.allSatisfy(isGranted) }
    var grantedCount: Int { PermissionKind.allCases.filter(isGranted).count }
}

@MainActor
protocol PermissionProbe: AnyObject {
    func read() -> PermissionSnapshot
}

@MainActor
final class LivePermissionProbe: PermissionProbe {
    func read() -> PermissionSnapshot {
        PermissionSnapshot(microphone: microphoneState(), accessibility: AXIsProcessTrusted())
    }
}

/// The running build's code identity. Under ad-hoc signing macOS keys permissions to
/// the cdhash, so every rebuild is a new identity and earlier grants stop applying.
struct BuildIdentity: Sendable {
    let cdhash: String?
    let isAdhoc: Bool

    static let current: BuildIdentity = {
        let none = BuildIdentity(cdhash: nil, isAdhoc: false)
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return none }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return none }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data else { return none }
        let flags = (dictionary[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        return BuildIdentity(cdhash: unique.map { String(format: "%02x", $0) }.joined(),
                             isAdhoc: flags & SecCodeSignatureFlags.adhoc.rawValue != 0)
    }()
}

/// What the setup window remembers across launches and rebuilds (UserDefaults of the app).
struct PermissionLedger {
    let store: UserDefaults
    static let resumeWindow: TimeInterval = 600

    static var standard: PermissionLedger { PermissionLedger(store: .standard) }

    func grantedBy(_ kind: PermissionKind) -> String? { store.string(forKey: kind.ledgerKey) }

    func setGrantedBy(_ kind: PermissionKind, _ value: String?) {
        if let value { store.set(value, forKey: kind.ledgerKey) } else { store.removeObject(forKey: kind.ledgerKey) }
    }

    // Set while setup is unfinished, so a copy opened again shortly after can resume.
    var resumeIsFresh: Bool {
        guard let date = store.object(forKey: "setup.resumeAt") as? Date else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= 0 && age < Self.resumeWindow
    }

    func stampResume() { store.set(Date(), forKey: "setup.resumeAt") }
    func clearResume() { store.removeObject(forKey: "setup.resumeAt") }
}

enum SetupServiceState: Equatable {
    case needsModel, starting(String), ready, stopped
}

/// Removes this app's entry for one service. Runs off the main thread, 5 s at most.
func resetPermission(service: String, bundle: String) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
    process.arguments = ["reset", service, bundle]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    let deadline = Date().addingTimeInterval(5)
    while process.isRunning && Date() < deadline { usleep(50_000) }
    if process.isRunning {
        process.terminate()
        return false
    }
    return process.terminationStatus == 0
}

private enum PermissionRowState: Equatable {
    case granted, restricted, clearing, pending, waiting, oldEntry, needsAttention, off, notSetUp

    var showsSpinner: Bool { [.clearing, .pending, .waiting].contains(self) }
    var isDone: Bool { self == .granted }
    var isOpen: Bool { !isDone && self != .restricted }

    func status(for kind: PermissionKind) -> (word: String, note: String) {
        switch self {
        case .granted: ("Allowed", "")
        case .restricted: ("Managed", "By your organization")
        case .clearing: ("Clearing…", "Removing old entry")
        case .pending: ("Waiting…", "Answer the dialog")
        case .waiting: ("Waiting…", "In System Settings")
        case .oldEntry: ("Old entry", "From an earlier build")
        case .needsAttention: ("Not on yet", "Old entries can block it")
        case .off: ("Off", "Switch on in Settings")
        case .notSetUp: ("Not set up", kind == .microphone ? "macOS asks once" : "Touch ID or password")
        }
    }

    var statusColor: NSColor {
        switch self {
        case .oldEntry: .systemOrange
        default: .labelColor
        }
    }

    func button(for kind: PermissionKind) -> (title: String, enabled: Bool)? {
        switch self {
        case .granted, .restricted: nil
        case .clearing: ("Re-add…", false)
        case .pending: ("Allow…", false)
        case .waiting, .off: ("Open Settings…", true)
        case .oldEntry: ("Re-add…", true)
        case .needsAttention: ("Try Again…", true)
        case .notSetUp: (kind == .microphone ? "Allow…" : "Open Settings…", true)
        }
    }
}

private enum PermissionMetrics {
    static let inset: CGFloat = 20
    static let badge: CGFloat = 22
    static let textX: CGFloat = 54
    static let statusWidth: CGFloat = 136
    static let actionWidth: CGFloat = 132
    static let buttonWidth: CGFloat = 124
    static let gap: CGFloat = 16
    static let headerHeight: CGFloat = 38
    static let rowHeight: CGFloat = 58
    static let cardWidth: CGFloat = 644
    static var statusTrailing: CGFloat { inset + actionWidth + gap }
}

/// Remembers when the mouse went down, so an action can be matched to the activation that
/// the same click caused (the action itself only fires on mouse-up).
private final class PressTimedButton: NSButton {
    private(set) var pressedAt: TimeInterval?

    override func mouseDown(with event: NSEvent) {
        pressedAt = event.timestamp
        super.mouseDown(with: event)
    }

    func takePressTime() -> TimeInterval? {
        defer { pressedAt = nil }
        return pressedAt
    }
}

@MainActor
private final class PermissionSetupRow: ModelLibraryLayerView {
    let kind: PermissionKind
    let button = PressTimedButton(title: "", target: nil, action: nil)
    private let badge = ModelLibraryLayerView()
    private let badgeNumber = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let title = modelLibraryLabel(size: 13, weight: .medium)
    private let explanation = modelLibraryLabel(size: 12, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let status = modelLibraryLabel(size: 13)
    private let note = modelLibraryLabel(size: 11, color: .tertiaryLabelColor)
    private let statusColumn = NSStackView()
    private let allowed = NSStackView()
    private var shown: (PermissionRowState, Bool)?
    /// The state the row currently displays; its button acts on this, matching its label.
    var shownState: PermissionRowState? { shown?.0 }

    init(kind: PermissionKind, separator: Bool, target: AnyObject, action: Selector) {
        self.kind = kind
        super.init(frame: .zero)
        let M = PermissionMetrics.self
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        badge.radius = M.badge / 2
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.setAccessibilityElement(false)
        badgeNumber.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        badgeNumber.alignment = .center
        badgeNumber.stringValue = "\(kind.step)"
        badgeNumber.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(badgeNumber)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)

        title.stringValue = kind.title
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        explanation.stringValue = kind.explanation
        explanation.toolTip = kind.explanation
        explanation.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [title, explanation])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        let statusLine = NSStackView(views: [spinner, status])
        statusLine.spacing = 5
        statusLine.alignment = .centerY
        statusLine.detachesHiddenViews = true
        statusColumn.setViews([statusLine, note], in: .leading)
        statusColumn.orientation = .vertical
        statusColumn.alignment = .leading
        statusColumn.spacing = 1
        statusColumn.translatesAutoresizingMaskIntoConstraints = false

        button.bezelStyle = .push
        button.target = target
        button.action = action
        button.tag = kind.rawValue
        button.translatesAutoresizingMaskIntoConstraints = false

        let check = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill",
                                               accessibilityDescription: nil) ?? NSImage())
        check.contentTintColor = .systemGreen
        check.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        let allowedLabel = modelLibraryLabel("Allowed", size: 13, weight: .medium, color: .systemGreen)
        allowed.setViews([check, allowedLabel], in: .leading)
        allowed.spacing = 5
        allowed.alignment = .centerY
        allowed.translatesAutoresizingMaskIntoConstraints = false

        let rule = ModelLibrarySeparator()
        rule.isHidden = !separator
        for view in [rule, badge, icon, text, statusColumn, button, allowed] { addSubview(view) }
        let height = heightAnchor.constraint(equalToConstant: M.rowHeight)
        height.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            height,
            heightAnchor.constraint(greaterThanOrEqualToConstant: M.rowHeight),
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),

            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: M.inset),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: M.badge),
            badge.heightAnchor.constraint(equalToConstant: M.badge),
            badgeNumber.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            badgeNumber.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: M.textX),
            text.trailingAnchor.constraint(lessThanOrEqualTo: statusColumn.leadingAnchor, constant: -M.gap),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),

            statusColumn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -M.statusTrailing),
            statusColumn.widthAnchor.constraint(equalToConstant: M.statusWidth),
            statusColumn.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusColumn.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),

            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -M.inset),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: M.buttonWidth),
            allowed.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            allowed.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(_ state: PermissionRowState, highlighted: Bool, appName: String) {
        let changed = shown.map { $0.0 != state || $0.1 != highlighted } ?? true
        shown = (state, highlighted)
        guard changed else { return }

        fill = highlighted ? .modelLibraryHighlight : nil
        let done = state.isDone
        badge.isHidden = done || state == .restricted
        if highlighted {
            badge.fill = .controlAccentColor
            badge.stroke = nil
            badgeNumber.textColor = .white
            badgeNumber.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        } else {
            badge.fill = nil
            badge.stroke = .tertiaryLabelColor
            badgeNumber.textColor = .tertiaryLabelColor
            badgeNumber.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }
        if done {
            icon.image = kind.symbol
            icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
            icon.contentTintColor = .secondaryLabelColor
        } else if state == .restricted {
            icon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
            icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            icon.contentTintColor = .tertiaryLabelColor
        }
        icon.isHidden = !(done || state == .restricted)

        let (word, detail) = state.status(for: kind)
        statusColumn.isHidden = state == .granted
        status.stringValue = word
        status.textColor = state.statusColor
        note.stringValue = detail
        note.isHidden = detail.isEmpty
        if state.showsSpinner { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !state.showsSpinner

        allowed.isHidden = !done
        if let action = state.button(for: kind) {
            button.isHidden = false
            button.title = action.title
            button.isEnabled = action.enabled
            button.setAccessibilityLabel(accessibilityTitle(action.title, appName: appName))
        } else {
            button.isHidden = true
        }

        setAccessibilityLabel(done
            ? "\(kind.title), allowed, \(kind.explanation)"
            : "\(kind.title), step \(kind.step) of \(PermissionKind.allCases.count), \(word), \(kind.explanation)")
    }

    private func accessibilityTitle(_ title: String, appName: String) -> String {
        switch title {
        case "Allow…": "Allow \(kind.title)…"
        case "Open Settings…": "Open Settings for \(kind.title)…"
        case "Try Again…": "Try Again for \(kind.title)…"
        case "Re-add…": "Re-add \(kind.title)…"
        default: title
        }
    }
}

@MainActor
private final class AppBundleDragView: NSView, NSDraggingSource {
    private let appURL: URL
    private let icon: NSImage

    init(appURL: URL, appName: String) {
        self.appURL = appURL
        icon = Bundle.main.url(forResource: "LocalVoice", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) } ?? NSWorkspace.shared.icon(forFile: appURL.path)
        super.init(frame: .zero)
        let image = NSImageView(image: icon)
        image.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: appName)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.toolTip = appName
        let tile = NSBox()
        tile.boxType = .custom
        tile.cornerRadius = 8
        tile.fillColor = .controlBackgroundColor
        tile.borderColor = .separatorColor
        tile.borderWidth = 1
        tile.contentViewMargins = NSSize(width: 12, height: 8)
        let stack = NSStackView(views: [image, label])
        stack.alignment = .centerY
        tile.contentView = stack
        tile.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tile)
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 36),
            image.heightAnchor.constraint(equalToConstant: 36),
            tile.leadingAnchor.constraint(equalTo: leadingAnchor),
            tile.trailingAnchor.constraint(equalTo: trailingAnchor),
            tile.topAnchor.constraint(equalTo: topAnchor),
            tile.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Drag \(appName) into System Settings")
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation { .copy }
}

/// Floats beside System Settings while a step happens there: says what to do, offers the
/// draggable app, then confirms the grant and offers the next step without leaving Settings.
@MainActor
private final class PermissionGuidePanel: NSPanel {
    enum Content: Equatable {
        case step(PermissionKind, instruction: String, tile: Bool)
        case success(text: String, detail: String?, button: String, enabled: Bool)
    }

    private let headerIcon = NSImageView()
    private let header = modelLibraryLabel(size: 11, color: .secondaryLabelColor)
    private let headerRow = NSStackView()
    private let instruction = NSTextField(wrappingLabelWithString: "")
    private let tile: AppBundleDragView
    private let footnote = NSTextField(wrappingLabelWithString: "")
    private let finder = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let successIcon = NSImageView()
    private let successText = NSTextField(wrappingLabelWithString: "")
    private let successDetail = NSTextField(wrappingLabelWithString: "")
    private let successButton = NSButton(title: "", target: nil, action: nil)
    private let successButtonRow = NSStackView()
    private let successRow = NSStackView()
    private let stack = NSStackView()
    private(set) var content: Content?
    var onReveal: (() -> Void)?
    var onSuccess: (() -> Void)?

    static let width: CGFloat = 320

    init(appName: String) {
        tile = AppBundleDragView(appURL: Bundle.main.bundleURL, appName: appName)
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 160),
                   styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "LocalVoice Setup"
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false

        headerIcon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        headerIcon.contentTintColor = .secondaryLabelColor
        headerRow.setViews([headerIcon, header], in: .leading)
        headerRow.spacing = 5
        headerRow.alignment = .centerY
        instruction.font = .systemFont(ofSize: 13, weight: .medium)
        instruction.maximumNumberOfLines = 2
        for label in [footnote, successDetail] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
        }
        footnote.stringValue = "macOS may ask for Touch ID or your password. Can’t drop it? Click + under the list."
        finder.isBordered = false
        finder.font = .systemFont(ofSize: 11)
        finder.contentTintColor = .linkColor
        finder.attributedTitle = NSAttributedString(string: "Show in Finder", attributes: [
            .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 11),
        ])
        finder.target = self
        finder.action = #selector(reveal)

        successIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        successIcon.symbolConfiguration = .init(pointSize: 20, weight: .regular)
        successIcon.contentTintColor = .systemGreen
        successIcon.setAccessibilityElement(false)
        successText.font = .systemFont(ofSize: 13, weight: .medium)
        successRow.setViews([successIcon, successText], in: .leading)
        successRow.spacing = 8
        successRow.alignment = .centerY
        successButton.bezelStyle = .push
        successButton.keyEquivalent = "\r"
        successButton.target = self
        successButton.action = #selector(performSuccess)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        successButtonRow.setViews([spacer, successButton], in: .leading)

        stack.orientation = .vertical
        stack.setViews([headerRow, instruction, tile, footnote, finder, successRow, successDetail,
                        successButtonRow], in: .top)
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            instruction.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tile.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tile.heightAnchor.constraint(equalToConstant: 54),
            footnote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            successDetail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            successButtonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            successText.widthAnchor.constraint(lessThanOrEqualToConstant: Self.width - 28 - 28),
        ])
        contentView = view
        stack.setCustomSpacing(12, after: successDetail)
        stack.setCustomSpacing(12, after: successRow)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        switch content {
        case let .step(kind, text, showsTile):
            headerIcon.image = kind.symbol
            header.stringValue = "Step \(kind.step) of \(PermissionKind.allCases.count) · \(kind.title)"
            instruction.stringValue = text
            set(step: true, tile: showsTile)
            instruction.setAccessibilityLabel(text)
        case let .success(text, detail, button, enabled):
            successText.stringValue = text
            successDetail.stringValue = detail ?? ""
            successButton.title = button
            successButton.isEnabled = enabled
            set(step: false, tile: false)
            successDetail.isHidden = detail == nil
        }
        refit()
    }

    private func set(step: Bool, tile showsTile: Bool) {
        headerRow.isHidden = !step
        instruction.isHidden = !step
        tile.isHidden = !(step && showsTile)
        footnote.isHidden = !(step && showsTile)
        finder.isHidden = !(step && showsTile)
        successRow.isHidden = step
        successDetail.isHidden = step
        successButtonRow.isHidden = step
    }

    // Keep the top edge where it is when the content changes height.
    private func refit() {
        guard let view = contentView else { return }
        view.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: view.fittingSize.height)
        let top = frame.maxY
        setContentSize(size)
        if isVisible { setFrameTopLeftPoint(NSPoint(x: frame.minX, y: top)) }
        if case .success = content {
            stack.setCustomSpacing(12, after: successDetail.isHidden ? successRow : successDetail)
        }
    }

    @objc private func reveal() { onReveal?() }
    @objc private func performSuccess() { onSuccess?() }

    static let settingsID = "com.apple.systempreferences"

    static func settingsFrame() -> NSRect? {
        // Only read window bounds, never window pixels or titles.
        guard let settings = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first,
              let primary = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == settings.processIdentifier {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 400, rect.height >= 300
            else { continue }
            // WindowServer uses a top-left origin; AppKit uses bottom-left.
            return NSRect(x: primary.frame.minX + rect.minX, y: primary.frame.maxY - rect.maxY,
                          width: rect.width, height: rect.height)
        }
        return nil
    }

    static func origin(beside target: NSRect, visible area: NSRect, size: NSSize) -> NSPoint {
        let gap: CGFloat = 10
        let right = target.maxX + gap
        let left = target.minX - gap - size.width
        let top = max(area.minY, min(target.maxY, area.maxY) - size.height)
        if right + size.width <= area.maxX { return NSPoint(x: right, y: top) }
        if left >= area.minX { return NSPoint(x: left, y: top) }
        let x = max(area.minX, min(target.maxX, area.maxX) - size.width)
        let below = target.minY - gap - size.height
        if below >= area.minY { return NSPoint(x: x, y: below) }
        let above = target.maxY + gap
        if above + size.height <= area.maxY { return NSPoint(x: x, y: above) }
        return NSPoint(x: max(area.minX, area.maxX - size.width), y: top)
    }

    func place(beside target: NSRect) {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let rect = screen.frame.intersection(target)
            return rect.isNull ? 0 : rect.width * rect.height
        }
        guard let screen = NSScreen.screens.max(by: { overlap($0) < overlap($1) }) else { return }
        setFrameOrigin(Self.origin(beside: target, visible: screen.visibleFrame, size: frame.size))
    }
}

/// The permission window: one card in the model library's style with a numbered row per
/// permission. The first open row is highlighted and holds the only default button; the
/// status updates live while the user is in System Settings.
@MainActor
private final class PermissionChecklist: NSWindowController, NSWindowDelegate {
    private let probe: any PermissionProbe
    private let identity: BuildIdentity
    private let ledger: PermissionLedger
    private let appName = bundleDisplayName()
    private var snapshot: PermissionSnapshot
    private var rows: [PermissionSetupRow] = []
    private let heading = modelLibraryLabel(size: 17, weight: .semibold)
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let footerTitle = modelLibraryLabel(size: 13, weight: .medium)
    private let footerNote = modelLibraryLabel(size: 12, color: .secondaryLabelColor)
    private let footerButton = NSButton(title: "", target: nil, action: nil)
    private var microphonePending = false
    private var waiting: Set<PermissionKind> = []
    private var visited: Set<PermissionKind> = []
    private var returned: Set<PermissionKind> = []
    private var clearing: Set<PermissionKind> = []
    private var resetFailed: Set<PermissionKind> = []
    private var retrying: Set<PermissionKind> = []
    private var resetCompletions: [PermissionKind: (Bool) -> Void] = [:]
    private var activation: (time: TimeInterval, shown: [PermissionRowState?])?
    private var successKind: PermissionKind?
    private var resumed = false
    private var lastGranted: Set<PermissionKind>?
    private var guide: PermissionGuidePanel?
    private var guideKind: PermissionKind?
    private var guidePlacement: Task<Void, Never>?
    private var timer: Timer?
    private var fastPolling: Bool?
    private var activity: NSObjectProtocol?
    private var lastLogged: String?
    private let log = Logger(subsystem: "com.localvoice", category: "permissions")
    private var wasReady = false
    private(set) var isPresented = false
    var onReady: (() -> Void)?
    var onClose: ((Bool) -> Void)?
    var onChooseModel: (() -> Void)?
    var serviceState: (() -> SetupServiceState)?

    init(probe: (any PermissionProbe)? = nil, identity: BuildIdentity = .current,
         ledger: PermissionLedger = .standard) {
        let probe = probe ?? LivePermissionProbe()
        self.probe = probe
        self.identity = identity
        self.ledger = ledger
        snapshot = probe.read()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 385),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "LocalVoice Permissions"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.delegate = self
        buildContent(in: window)
        window.center()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationActivated),
            name: NSApplication.didBecomeActiveNotification, object: NSApp
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceActivated),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Layout

    private func buildContent(in window: NSWindow) {
        let M = PermissionMetrics.self
        heading.setAccessibilityRole(.staticText)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.maximumNumberOfLines = 2

        let card = ModelLibraryLayerView()
        card.fill = .modelLibraryCard
        card.stroke = .separatorColor
        card.radius = 12
        card.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let permissionHeader = modelLibraryLabel("Permission", size: 12, color: .secondaryLabelColor)
        let statusHeader = modelLibraryLabel("Status", size: 12, color: .secondaryLabelColor)
        header.addSubview(permissionHeader)
        header.addSubview(statusHeader)
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: M.headerHeight),
            permissionHeader.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: M.textX),
            permissionHeader.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            statusHeader.leadingAnchor.constraint(equalTo: header.trailingAnchor,
                                                  constant: -(M.statusTrailing + M.statusWidth)),
            statusHeader.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])

        var cardViews: [NSView] = [header, ModelLibrarySeparator()]
        for kind in PermissionKind.allCases {
            let row = PermissionSetupRow(kind: kind, separator: kind != .microphone,
                                         target: self, action: #selector(rowAction))
            rows.append(row)
            cardViews.append(row)
        }
        cardViews.append(buildFooter())

        let cardStack = NSStackView(views: cardViews)
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)
        for view in cardViews { view.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: M.cardWidth),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        let content = NSStackView(views: [heading, subtitle, card])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.setCustomSpacing(16, after: subtitle)
        content.translatesAutoresizingMaskIntoConstraints = false
        subtitle.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        let view = NSView()
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -24),
        ])
        window.contentView = view
    }

    private func buildFooter() -> NSView {
        let M = PermissionMetrics.self
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let rule = ModelLibrarySeparator()
        footerNote.lineBreakMode = .byWordWrapping
        footerNote.maximumNumberOfLines = 2
        footerNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerButton.bezelStyle = .push
        footerButton.target = self
        footerButton.action = #selector(dismiss)
        footerButton.translatesAutoresizingMaskIntoConstraints = false
        for view in [rule, footerTitle, footerNote, footerButton] { footer.addSubview(view) }
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: footer.topAnchor),
            rule.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: M.inset),
            rule.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -M.inset),
            footerTitle.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 14),
            footerTitle.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: M.inset),
            footerNote.topAnchor.constraint(equalTo: footerTitle.bottomAnchor, constant: 3),
            footerNote.leadingAnchor.constraint(equalTo: footerTitle.leadingAnchor),
            footerNote.trailingAnchor.constraint(lessThanOrEqualTo: footerButton.leadingAnchor, constant: -M.gap),
            footerNote.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            footerButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -M.inset),
            footerButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: 1),
            footerButton.widthAnchor.constraint(equalToConstant: M.buttonWidth),
        ])
        return footer
    }

    // MARK: Presentation

    func present() {
        snapshot = probe.read()
        if !snapshot.allGranted {
            if !resumed && lastGranted == nil {
                resumed = ledger.resumeIsFresh && snapshot.grantedCount > 0
            }
            ledger.stampResume()
        }
        isPresented = true
        NSApp.unhide(nil)
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        refresh()
    }

    /// The service started, became ready, stopped or failed.
    func serviceDidChange() { refresh() }

    @objc private func applicationActivated(_ notification: Notification) {
        // If this activation came from clicking a row's button, that click should act on
        // what the row showed before the activation changed it (see rowAction).
        activation = (ProcessInfo.processInfo.systemUptime, rows.map(\.shownState))
        // Back from System Settings: a step that was visited there now counts as returned.
        for kind in waiting where visited.contains(kind) { returned.insert(kind) }
        waiting.removeAll()
        visited.removeAll()
        closeGuide()
        refresh()
    }

    @objc private func workspaceActivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        else { return }
        if app.bundleIdentifier == PermissionGuidePanel.settingsID {
            visited.formUnion(waiting)
            if let guide, guidePlacement == nil, !guide.isVisible { placeGuideWhenSettingsOpen() }
        } else {
            guide?.orderOut(nil)
        }
        refresh()
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh() }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === guide {
            guidePlacement?.cancel()
            guidePlacement = nil
            guide = nil
            guideKind = nil
            successKind = nil
            return
        }
        closeGuide()
        stopPolling()
        ledger.clearResume()
        resumed = false
        lastGranted = nil
        isPresented = false
        onClose?(probe.read().allGranted)
    }

    @objc private func dismiss() { close() }

    @objc private func chooseModel() {
        guard probe.read().allGranted else { refresh(); return }
        onChooseModel?()
    }

    // MARK: State

    private func isOldEntry(_ kind: PermissionKind) -> Bool {
        guard identity.isAdhoc, let cdhash = identity.cdhash, !snapshot.isGranted(kind),
              let earlier = ledger.grantedBy(kind), earlier != cdhash else { return false }
        return kind != .microphone || snapshot.microphone == .denied
    }

    private func rowState(_ kind: PermissionKind) -> PermissionRowState {
        if snapshot.isGranted(kind) { return .granted }
        if kind == .microphone && snapshot.microphone == .restricted { return .restricted }
        if clearing.contains(kind) { return .clearing }
        if kind == .microphone && microphonePending { return .pending }
        if waiting.contains(kind) { return .waiting }
        if isOldEntry(kind) { return .oldEntry }
        if kind == .accessibility && returned.contains(kind) { return .needsAttention }
        if kind == .microphone && snapshot.microphone == .denied { return .off }
        return .notSetUp
    }

    private func refresh() {
        guard window?.isVisible == true else { return }
        snapshot = probe.read()
        let granted = Set(PermissionKind.allCases.filter(snapshot.isGranted))
        for kind in granted {
            waiting.remove(kind)
            returned.remove(kind)
            retrying.remove(kind)
            resetFailed.remove(kind)
            if let cdhash = identity.cdhash, ledger.grantedBy(kind) != cdhash { ledger.setGrantedBy(kind, cdhash) }
        }
        let logLine = "microphone=\(snapshot.microphone.rawValue) accessibility=\(snapshot.accessibility ? "granted" : "denied")"
        if logLine != lastLogged {
            log.notice("Permission status: \(logLine, privacy: .public)")
            lastLogged = logLine
        }

        let states = PermissionKind.allCases.map(rowState)
        let ready = snapshot.allGranted
        let highlight = PermissionKind.allCases.first { states[$0.rawValue].isOpen }
        for row in rows {
            row.update(states[row.kind.rawValue], highlighted: row.kind == highlight, appName: appName)
        }
        updateText(states: states, ready: ready, highlight: highlight)
        updateDefaultButton(ready: ready, highlight: highlight)

        if let previous = lastGranted {
            for kind in PermissionKind.allCases where granted.contains(kind) && !previous.contains(kind) {
                announce(granted: kind, states: states)
            }
        }
        lastGranted = granted
        if let kind = guideKind, case .step = guide?.content, snapshot.isGranted(kind) {
            showGuideSuccess(after: kind, states: states)
        } else if let kind = successKind, case .success = guide?.content {
            showGuideSuccess(after: kind, states: states)
        }

        let newlyReady = ready && !wasReady
        wasReady = ready
        if newlyReady { onReady?() }
        fitWindow()
        updatePolling()
    }

    private func updateText(states: [PermissionRowState], ready: Bool, highlight: PermissionKind?) {
        let service = serviceState?()
        if ready {
            heading.stringValue = service == .ready ? "You’re All Set" : "Permissions Are On"
        } else {
            heading.stringValue = states.contains(.oldEntry) ? "Set Up LocalVoice Again" : "Set Up LocalVoice"
        }

        if let message = message(states: states) {
            subtitle.stringValue = message
            subtitle.textColor = .labelColor
        } else {
            subtitle.textColor = .secondaryLabelColor
            let done = snapshot.grantedCount
            let next = highlight?.title ?? ""
            if ready {
                subtitle.stringValue = "Both permissions are on."
            } else if states.contains(.oldEntry) {
                subtitle.stringValue = "This copy of \(appName) is new to macOS, so it needs your OK again."
            } else if done == 0 {
                subtitle.stringValue = "Allow two things in macOS, one at a time. Nothing is asked until you click."
            } else {
                subtitle.stringValue = "\(resumed ? "Welcome back. " : "")\(done) of \(PermissionKind.allCases.count) done. Next: \(next)."
            }
        }

        footerButton.action = #selector(dismiss)
        if ready {
            switch service {
            case .needsModel:
                footer("One more step", "Choose a speech model. It runs on this Mac.", "Choose Model…")
                footerButton.action = #selector(chooseModel)
            case let .starting(model):
                footer("Starting dictation", "Loading \(model)…", "Done")
            case .ready:
                let menuBar = ["on", "true", "1", "yes"].contains(readSetting("menubar")?.lowercased() ?? "on")
                footer("Ready to dictate", dictationHowTo()
                       + (menuBar ? " Settings are under the LocalVoice icon in the menu bar." : ""), "Done")
            case .stopped:
                footer("Dictation didn’t start", "Try again or choose another model.", "Choose Model…")
                footerButton.action = #selector(chooseModel)
            case nil:
                footer("Permissions are on", "You can close this window.", "Done")
            }
        } else {
            footer("Dictation stays on this Mac",
                   identity.isAdhoc ? "Test builds of LocalVoice need these again after each rebuild."
                                    : "Change these anytime in System Settings › Privacy & Security.",
                   states[PermissionKind.microphone.rawValue] == .restricted ? "Close" : "Set Up Later")
        }
    }

    private func footer(_ title: String, _ note: String, _ button: String) {
        footerTitle.stringValue = title
        footerNote.stringValue = note
        footerButton.title = button
    }

    private func message(states: [PermissionRowState]) -> String? {
        let ax = states[PermissionKind.accessibility.rawValue]
        if !resetFailed.isEmpty {
            return "Couldn’t remove the old entry. In System Settings, select \(appName), click −, then add it again."
        }
        if states[PermissionKind.microphone.rawValue] == .restricted {
            return "Your organization manages the microphone on this Mac, so \(appName) can’t dictate."
        }
        if states.contains(.clearing) { return "Removing the entry an earlier build left behind…" }
        if states.contains(.pending) { return "Choose Allow in the macOS dialog." }
        if states.contains(.waiting) { return "Waiting for you in System Settings. This window updates by itself." }
        if ax == .needsAttention {
            return identity.isAdhoc
                ? "Accessibility isn’t on yet. Try Again removes an old entry, then add \(appName) once more."
                : "Accessibility isn’t on yet. Add \(appName) to the list and switch it on."
        }
        return nil
    }

    // Exactly one default button: the highlighted row's, or Done once everything is on.
    private func updateDefaultButton(ready: Bool, highlight: PermissionKind?) {
        for row in rows { row.button.keyEquivalent = "" }
        if ready {
            footerButton.keyEquivalent = "\r"
            return
        }
        footerButton.keyEquivalent = "\u{1b}"
        guard !microphonePending, clearing.isEmpty, let highlight else { return }
        let button = rows[highlight.rawValue].button
        if !button.isHidden && button.isEnabled { button.keyEquivalent = "\r" }
    }

    private func announce(granted kind: PermissionKind, states: [PermissionRowState]) {
        let next = PermissionKind.allCases.first { states[$0.rawValue].isOpen }
        let text = next.map { "\(kind.title) allowed. Next: \($0.title)." } ?? "All permissions are on."
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func fitWindow() {
        guard let window, let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let height = view.fittingSize.height
        guard abs(height - view.frame.height) > 0.5 else { return }
        var frame = window.frame
        let target = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 700, height: height))
        frame.origin.y += frame.height - target.height
        frame.size = target.size
        let animate = window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animate)
    }

    // MARK: Live status

    private func updatePolling() {
        guard window?.isVisible == true else { stopPolling(); return }
        let settingsFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == PermissionGuidePanel.settingsID
        let fast = !waiting.isEmpty || microphonePending || !clearing.isEmpty || settingsFront
            || guide?.isVisible == true
        if fast != fastPolling || timer == nil {
            timer?.invalidate()
            let timer = Timer(timeInterval: fast ? 0.5 : 2, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            fastPolling = fast
        }
        // A background app behind System Settings would otherwise be throttled by App Nap.
        if fast && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for permission changes")
        } else if !fast, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        fastPolling = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    // MARK: Actions

    @objc private func rowAction(_ sender: NSButton) {
        guard let kind = PermissionKind(rawValue: sender.tag) else { return }
        let row = rows[kind.rawValue]
        var state = row.shownState
        // The click that brought LocalVoice forward was pressed on the label shown before
        // activation; act on that, not on what the activation refresh turned it into.
        // That click is pressed just before the activation it causes; a click pressed after
        // the activation was made on the refreshed label.
        if let pressed = row.button.takePressTime(), let activation,
           pressed - activation.time < 0.1, activation.time - pressed < 0.5,
           let before = activation.shown[kind.rawValue] {
            state = before
        }
        perform(for: kind, as: state)
    }

    private func perform(for kind: PermissionKind, as shownState: PermissionRowState? = nil) {
        snapshot = probe.read()
        let current = rowState(kind)
        // Act on the label the user saw. If it no longer applies (granted meanwhile), do nothing.
        let state = shownState ?? current
        if current.isDone || current == .restricted { refresh(); return }
        switch state {
        case .notSetUp where kind == .microphone:
            requestMicrophone()
        case .notSetUp, .off, .waiting:
            openSettings(kind)
        case .needsAttention:
            if identity.isAdhoc {
                reset(kind) { [weak self] _ in
                    self?.retrying.insert(kind)
                    self?.openSettings(kind)
                }
            } else {
                openSettings(kind)
            }
        case .oldEntry:
            reset(kind) { [weak self] success in
                guard let self else { return }
                if kind == .microphone {
                    if success && microphoneState() == .undetermined { self.requestMicrophone() }
                    else { self.openSettings(kind) }
                } else {
                    self.retrying.insert(kind)
                    self.openSettings(kind)
                }
            }
        case .granted, .restricted, .clearing, .pending:
            break
        }
        refresh()
    }

    private func requestMicrophone() {
        guard window?.isVisible == true, !microphonePending, microphoneState() == .undetermined else { return }
        microphonePending = true
        Task { @MainActor [weak self] in
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            self?.microphoneRequestFinished()
        }
    }

    private func microphoneRequestFinished() {
        microphonePending = false
        // Don't reopen a dismissed checklist or steal focus from another app.
        guard let window, window.isVisible else { return }
        if NSApp.isActive { window.makeKeyAndOrderFront(nil) }
        refresh()
    }

    private func openSettings(_ kind: PermissionKind) {
        ledger.stampResume()
        waiting.insert(kind)
        returned.remove(kind)
        visited.remove(kind)
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == PermissionGuidePanel.settingsID {
            visited.insert(kind)
        }
        showGuide(for: kind)
        openPrivacyPane(kind.pane)
        placeGuideWhenSettingsOpen()
        refresh()
    }

    private func reset(_ kind: PermissionKind, then completion: @escaping (Bool) -> Void) {
        ledger.stampResume()
        let current = probe.read()
        guard identity.isAdhoc, !current.isGranted(kind), let bundle = Bundle.main.bundleIdentifier,
              resetCompletions[kind] == nil else {
            completion(false)
            return
        }
        clearing.insert(kind)
        resetFailed.remove(kind)
        resetCompletions[kind] = completion
        let service = kind.tccService
        Task.detached {
            let exited = resetPermission(service: service, bundle: bundle)
            await MainActor.run { [weak self] in self?.resetFinished(kind, exited: exited) }
        }
        refresh()
    }

    private func resetFinished(_ kind: PermissionKind, exited: Bool) {
        clearing.remove(kind)
        snapshot = probe.read()
        let cleared: Bool
        switch kind {
        case .microphone: cleared = snapshot.microphone == .undetermined
        case .accessibility: cleared = true
        }
        let success = exited && cleared
        if success { ledger.setGrantedBy(kind, nil) } else { resetFailed.insert(kind) }
        let completion = resetCompletions.removeValue(forKey: kind)
        // Setup was dismissed meanwhile: don't reopen Settings or prompt.
        guard window?.isVisible == true else { return }
        completion?(success)
        refresh()
    }

    // MARK: Guide panel

    private func guideInstruction(for kind: PermissionKind) -> (text: String, tile: Bool) {
        if kind == .microphone { return ("Switch on \(appName) in the list.", false) }
        if resetFailed.contains(kind) { return ("Select the old \(appName), click −, then drag this one in.", true) }
        if retrying.contains(kind) { return ("Drag \(appName) into the list again, then switch it on.", true) }
        return ("Drag \(appName) into the list, then make sure its switch is on.", true)
    }

    private func showGuide(for kind: PermissionKind) {
        let panel: PermissionGuidePanel
        if let guide {
            panel = guide
        } else {
            panel = PermissionGuidePanel(appName: appName)
            panel.delegate = self
            panel.onReveal = { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
            guide = panel
        }
        guideKind = kind
        panel.onSuccess = nil
        successKind = nil
        let (text, tile) = guideInstruction(for: kind)
        panel.show(.step(kind, instruction: text, tile: tile))
    }

    private func showGuideSuccess(after kind: PermissionKind, states: [PermissionRowState]) {
        guard let guide else { return }
        // Switched off again: back to the step's instructions.
        guard snapshot.isGranted(kind) else {
            showGuide(for: kind)
            return
        }
        guideKind = nil
        successKind = kind
        let done = "\(kind.title) is on."
        let open = PermissionKind.allCases.filter { $0 != kind && states[$0.rawValue].isOpen }
        guard let next = open.first else {
            let detail = serviceState?() == .needsModel ? "Choose a speech model in \(appName) to finish setup." : nil
            guide.show(.success(text: "Both permissions are on.", detail: detail, button: "Back to \(appName)", enabled: true))
            guide.onSuccess = { [weak self] in self?.backToApp() }
            return
        }
        if next == .microphone && snapshot.microphone == .undetermined {
            // The microphone dialog is better asked from the window.
            guide.show(.success(text: done, detail: nil, button: "Back to \(appName)", enabled: true))
            guide.onSuccess = { [weak self] in self?.backToApp() }
            return
        }
        let nextState = states[next.rawValue]
        let title: String
        switch nextState {
        case .needsAttention: title = "Try Again for \(next.title)…"
        case .oldEntry: title = "Re-add \(next.title)…"
        default: title = "Next: \(next.title)"
        }
        let enabled = ![.clearing, .pending].contains(nextState)
        guide.show(.success(text: done, detail: nil, button: title, enabled: enabled))
        guide.onSuccess = { [weak self] in
            guard let self else { return }
            switch nextState {
            case .notSetUp, .off, .waiting: self.openSettings(next)
            default: self.perform(for: next, as: nextState)
            }
        }
    }

    private func backToApp() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        closeGuide()
    }

    private func closeGuide() {
        guidePlacement?.cancel()
        guidePlacement = nil
        guide?.close()
    }

    private func placeGuideWhenSettingsOpen() {
        guard let guide else { return }
        guidePlacement?.cancel()
        guidePlacement = Task { @MainActor [weak self, weak guide] in
            // A new Settings window may not exist yet when we open the pane.
            for _ in 0..<16 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, let guide else { return }
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == PermissionGuidePanel.settingsID,
                   let frame = PermissionGuidePanel.settingsFrame() {
                    guide.place(beside: frame)
                    guide.orderFrontRegardless()
                    self.guidePlacement = nil
                    return
                }
            }
            guard let self, let guide else { return }
            self.guidePlacement = nil
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == PermissionGuidePanel.settingsID {
                if let frame = self.window?.frame { guide.place(beside: frame) }
                guide.orderFrontRegardless()
            }
        }
    }

#if PERMISSIONS_PREVIEW
    func previewPressChooseModel() {
        precondition(footerButton.action == #selector(chooseModel))
        footerButton.performClick(nil)
    }

    /// Puts the window into one of the states the preview renders.
    func previewConfigure(_ scenario: String) {
        switch scenario {
        case "waiting": waiting = [.accessibility]
        case "attention": returned = [.accessibility]
        case "resumed": resumed = true
        default: break
        }
    }

    func previewGuide(_ scenario: String) -> NSWindow? {
        switch scenario {
        case "panel":
            showGuide(for: .accessibility)
        case "panel-success":
            showGuide(for: .accessibility)
            showGuideSuccess(after: .accessibility, states: PermissionKind.allCases.map(rowState))
        default:
            return nil
        }
        if let guide, let frame = window?.frame { guide.place(beside: frame) }
        guide?.orderFrontRegardless()
        return guide
    }
#endif
}

// MARK: - Setup wizard

func openPrivacyPane(_ anchor: String) {
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["x-apple.systempreferences:com.apple.preference.security?\(anchor)"]
    try? open.run()
}

@MainActor
private func runManagedSetup() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let checklist = PermissionChecklist()
    checklist.onClose = { granted in
        exit(granted ? 0 : 1)
    }
    checklist.present()
    withExtendedLifetime(checklist) { app.run() }
    exit(1)
}

// MARK: - Settings

// Every user setting lives in the app's user defaults (com.localvoice.app), as a
// string under its key: "dictate", "vocabulary", "language.<model>" and so on
// (docs/configuration.md lists them). Dictation reads them where it uses them
// (DictationSettings); a change to the microphone, standby or idle unload is applied
// to the running dictation at once.

/// Where settings are kept. The Settings preview points it at a scratch suite so
/// it never touches the user's own.
nonisolated(unsafe) var settingsStore = UserDefaults.standard

extension Notification.Name {
    /// Posted with the changed keys (`[String]`) as the object.
    static let localVoiceSettingsChanged = Notification.Name("LocalVoiceSettingsChanged")
}

func readSetting(_ key: String) -> String? {
    // `defaults write … -bool` stores a number; read it as "1" or "0" like a string.
    let raw = settingsStore.object(forKey: key).map { "\($0)" }
    let value = raw?.trimmingCharacters(in: .whitespaces)
    return (value?.isEmpty ?? true) ? nil : value
}

@discardableResult
func writeSetting(_ key: String, _ value: String) -> Bool {
    writeSettings([(key, value)])
}

/// Stores several keys at once and tells the app. An empty value removes the key,
/// so the default applies again.
@discardableResult
func writeSettings(_ values: [(String, String)]) -> Bool {
    for (key, value) in values {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { settingsStore.removeObject(forKey: key) } else { settingsStore.set(trimmed, forKey: key) }
    }
    NotificationCenter.default.post(name: .localVoiceSettingsChanged, object: values.map(\.0))
    return true
}

/// The settings the running dictation applies at once; the rest it reads per recording.
let liveDictationSettings: Set = ["microphone", "mic-standby", "idle-unload"]

/// Light, dark or the system's appearance for every window of the app, the
/// recording pill included (it runs in this process).
enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let key = "appearance"

    static var current: AppAppearance { AppAppearance(rawValue: readSetting(key)?.lowercased() ?? "") ?? .system }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
func applyAppearance() {
    NSApp.appearance = AppAppearance.current.appearance
}

/// The recording pill's theme from the stored setting (Settings › Theme). The pill
/// takes it up the next time it comes on screen.
@MainActor
func applyTheme() {
    PillTheme.active = PillTheme.named(readSetting(PillTheme.key))
    PillTheme.activeOpacity = PillTheme.opacity(from: readSetting(PillTheme.opacityKey))
}

// MARK: - Menu bar

/// The names of every device CoreAudio will record from, in system order.
func audioInputDeviceNames() -> [String] { InputDevices.names() }

// MARK: - Ready screen

/// The dictation shortcut as one keycap: symbol, key name and tap count (default Control ×3).
/// A key combination is one press of a keycap showing all of it.
@MainActor
func hotkeyKeycap() -> (symbol: String, name: String, taps: Int) {
    switch DictationShortcut.current() {
    case let .taps(taps):
        let keys: [ModifierTapHotkey.Modifier: (String, String)] = [
            .ctrl: ("⌃", "control"), .cmd: ("⌘", "command"), .alt: ("⌥", "option"), .shift: ("⇧", "shift"),
            .fn: ("Fn", "fn"),
        ]
        let key = keys[taps.modifier] ?? ("⌃", "control")
        return (key.0, key.1, taps.taps)
    case let .combo(combo):
        let short: [Int64: String] = [49: "␣", 36: "↩", 76: "⌤", 53: "⎋", 48: "⇥", 51: "⌫"]
        let label = KeyboardLayout.label(for: combo.keyCode).label
        return (combo.modifiers.glyphs + (short[combo.keyCode] ?? label), label.lowercased(), 1)
    case let .chord(modifiers):
        return (modifiers.glyphs, "", 1)
    case let .doubleTap(key):
        let label = KeyboardLayout.label(for: key).label
        return (label, label.lowercased(), 2)
    }
}

/// A keycap drawn with layers: face, accent glow for presses, label, optional key name, ripple.
@MainActor
private final class KeycapLayers {
    let base = CALayer()
    let glow = CALayer()
    let symbol = CATextLayer()
    let name = CATextLayer()
    let ripple = CALayer()
    private let hasName: Bool

    init(symbol text: String, name keyName: String?, symbolSize: CGFloat) {
        hasName = keyName != nil
        for layer in [base, glow] {
            layer.cornerRadius = 14
            layer.cornerCurve = .continuous
        }
        base.borderWidth = 1
        base.shadowOpacity = 0.18
        base.shadowRadius = 5
        base.shadowOffset = CGSize(width: 0, height: -2)
        glow.opacity = 0
        for label in [symbol, name] {
            label.alignmentMode = .center
            label.contentsScale = 2
        }
        symbol.string = text
        symbol.font = NSFont.systemFont(ofSize: symbolSize, weight: .regular)
        symbol.fontSize = symbolSize
        name.string = keyName ?? ""
        name.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        name.fontSize = 10
        ripple.cornerRadius = 18
        ripple.cornerCurve = .continuous
        ripple.borderWidth = 2
        ripple.opacity = 0
        base.addSublayer(glow)
        base.addSublayer(symbol)
        if hasName { base.addSublayer(name) }
    }

    func layout(center: CGPoint, size: CGFloat) {
        base.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        base.position = center
        glow.frame = base.bounds
        let symbolHeight = (symbol.fontSize * 1.25).rounded()
        if hasName {
            symbol.frame = CGRect(x: 0, y: size / 2 - 8, width: size, height: symbolHeight)
            name.frame = CGRect(x: 0, y: 9, width: size, height: 14)
        } else {
            symbol.frame = CGRect(x: 0, y: (size - symbolHeight) / 2 + 1, width: size, height: symbolHeight)
        }
        ripple.bounds = CGRect(x: 0, y: 0, width: size + 8, height: size + 8)
        ripple.position = center
    }

    func applyColors(dark: Bool) {
        base.backgroundColor = (dark ? NSColor(white: 0.24, alpha: 1) : NSColor.white).cgColor
        base.borderColor = NSColor.separatorColor.cgColor
        base.shadowColor = NSColor.black.cgColor
        glow.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.35 : 0.18).cgColor
        symbol.foregroundColor = NSColor.labelColor.cgColor
        name.foregroundColor = NSColor.secondaryLabelColor.cgColor
        ripple.borderColor = NSColor.controlAccentColor.cgColor
    }

    func setScale(_ scale: CGFloat) {
        for layer in [symbol, name] { layer.contentsScale = scale }
    }
}

/// A looping scene of the whole cycle. Insert: tap the hotkey, speak (the pill shows a
/// waveform), tap it again, and the text types itself into a field. Discard: tap, speak,
/// press Esc, and the pill shakes and goes away. Captions name each step. Under Reduce
/// Motion it is a single still that shows everything at once.
@MainActor
private final class ReadyIllustrationView: NSView {
    private let keycap = hotkeyKeycap()
    private let hotkey = hotkeyDescription()
    private let verb = hotkeyVerb()
    private let discardKey = "Esc"
    private let still: Bool
    private let modifier: KeycapLayers
    private let escape = KeycapLayers(symbol: "esc", name: nil, symbolSize: 13)
    private let badge = CALayer()
    private let badgeText = CATextLayer()
    private let arrow = CAShapeLayer()
    private let pill = CALayer()
    private let dot = CALayer()
    private var bars: [CALayer] = []
    private let field = CALayer()
    private let fieldText = CATextLayer()
    private let fieldMask = CALayer()
    private let caret = CALayer()
    private var captions: [CATextLayer] = []
    private var animating = false

    static let size = NSSize(width: 464, height: 196)
    private static let insertedText = "See you on Friday at ten."
    private static let fieldFont = NSFont.systemFont(ofSize: 12)

    init(still: Bool) {
        let live = SelectedModel.supportsStreaming(SelectedModel.current(in: settingsStore))
            && DictationSettings(read: readSetting).flag("live-text")
        let still = still || live || DictationShortcut.mode() == .hold
        self.still = still
        modifier = KeycapLayers(symbol: keycap.symbol, name: keycap.name, symbolSize: 30)
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(dictationHowTo())
        guard let root = layer else { return }

        badge.cornerRadius = 11
        badgeText.string = "\(keycap.taps)×"
        badgeText.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        badgeText.fontSize = 12
        badgeText.alignmentMode = .center
        badge.addSublayer(badgeText)
        badge.isHidden = !still || keycap.taps < 2

        arrow.fillColor = nil
        arrow.lineWidth = 2
        arrow.lineCap = .round
        arrow.lineJoin = .round

        pill.cornerRadius = 20
        pill.borderWidth = 1
        pill.shadowOpacity = 0.25
        pill.shadowRadius = 8
        pill.shadowOffset = CGSize(width: 0, height: -3)
        dot.cornerRadius = 4
        pill.addSublayer(dot)
        for _ in 0..<9 {
            let bar = CALayer()
            bar.cornerRadius = 1.5
            bars.append(bar)
            pill.addSublayer(bar)
        }

        field.cornerRadius = 7
        field.cornerCurve = .continuous
        field.borderWidth = 1
        fieldText.string = Self.insertedText
        fieldText.font = Self.fieldFont
        fieldText.fontSize = 12
        fieldText.alignmentMode = .left
        fieldMask.backgroundColor = NSColor.black.cgColor
        fieldMask.anchorPoint = CGPoint(x: 0, y: 0.5)
        fieldText.mask = fieldMask
        field.addSublayer(fieldText)
        caret.cornerRadius = 0.75
        field.addSublayer(caret)

        let captionTexts = still
            ? [dictationHowTo()]
            : ["\(verb) \(hotkey) to start", "Speak…", "\(verb) \(hotkey) again to insert",
               "The text appears where you type", "\(discardKey) discards the recording"]
        for text in captionTexts {
            let caption = CATextLayer()
            caption.string = text
            caption.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            caption.fontSize = 12
            caption.alignmentMode = .center
            caption.opacity = still ? 1 : 0
            captions.append(caption)
        }

        escape.base.isHidden = live
        escape.ripple.isHidden = live
        for sublayer in [modifier.ripple, escape.ripple, modifier.base, escape.base, badge, arrow, field, pill]
            + captions { root.addSublayer(sublayer) }
        if still {
            pill.opacity = 1
            caret.opacity = 0
        } else {
            pill.opacity = 0
            fieldText.opacity = 0
            caret.opacity = 0
        }
        applyColors()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { Self.size }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        modifier.setScale(scale)
        escape.setScale(scale)
        for text in [badgeText, fieldText] + captions { text.contentsScale = scale }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            modifier.applyColors(dark: dark)
            escape.applyColors(dark: dark)
            badge.backgroundColor = NSColor.controlAccentColor.cgColor
            badgeText.foregroundColor = NSColor.white.cgColor
            arrow.strokeColor = NSColor.tertiaryLabelColor.cgColor
            pill.backgroundColor = NSColor(white: 0.1, alpha: 0.92).cgColor
            pill.borderColor = NSColor(white: 1, alpha: dark ? 0.16 : 0.08).cgColor
            pill.shadowColor = NSColor.black.cgColor
            dot.backgroundColor = NSColor.systemRed.cgColor
            for bar in bars { bar.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor }
            field.backgroundColor = (dark ? NSColor(white: 0.16, alpha: 1) : NSColor.white).cgColor
            field.borderColor = NSColor.separatorColor.cgColor
            fieldText.foregroundColor = NSColor.labelColor.cgColor
            caret.backgroundColor = NSColor.controlAccentColor.cgColor
            for caption in captions { caption.foregroundColor = NSColor.secondaryLabelColor.cgColor }
        }
    }

    // Layer geometry is bottom-up (the view is not flipped).
    private struct Geometry {
        let keysLeft: CGFloat, rowY: CGFloat, columnX: CGFloat, fieldY: CGFloat
        let modifierSize: CGFloat = 70, escapeSize: CGFloat = 46, pill = CGSize(width: 136, height: 40)
        let field = CGSize(width: 204, height: 30)
    }

    private var geometry: Geometry {
        let keysWidth: CGFloat = 46 + 10 + 70, gap: CGFloat = 42, column: CGFloat = 204
        let left = (bounds.width - keysWidth - gap - column) / 2
        return Geometry(keysLeft: left, rowY: 130, columnX: left + keysWidth + gap + column / 2, fieldY: 80)
    }

    private var textWidth: CGFloat {
        ceil((Self.insertedText as NSString).size(withAttributes: [.font: Self.fieldFont]).width)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let g = geometry
        escape.layout(center: CGPoint(x: g.keysLeft + g.escapeSize / 2, y: g.rowY), size: g.escapeSize)
        let modifierCenter = CGPoint(x: g.keysLeft + g.escapeSize + 10 + g.modifierSize / 2, y: g.rowY)
        modifier.layout(center: modifierCenter, size: g.modifierSize)
        badge.bounds = CGRect(x: 0, y: 0, width: 30, height: 22)
        badge.position = CGPoint(x: modifierCenter.x + g.modifierSize / 2 - 4, y: g.rowY + g.modifierSize / 2 - 4)
        badgeText.frame = CGRect(x: 0, y: 3, width: 30, height: 16)

        let arrowStart = modifierCenter.x + g.modifierSize / 2 + 10
        let arrowEnd = g.columnX - g.pill.width / 2 - 10
        let path = CGMutablePath()
        path.move(to: CGPoint(x: arrowStart, y: g.rowY))
        path.addLine(to: CGPoint(x: arrowEnd, y: g.rowY))
        path.move(to: CGPoint(x: arrowEnd - 5, y: g.rowY + 5))
        path.addLine(to: CGPoint(x: arrowEnd, y: g.rowY))
        path.addLine(to: CGPoint(x: arrowEnd - 5, y: g.rowY - 5))
        arrow.path = path

        pill.bounds = CGRect(origin: .zero, size: g.pill)
        pill.position = CGPoint(x: g.columnX, y: g.rowY)
        dot.frame = CGRect(x: 16, y: g.pill.height / 2 - 4, width: 8, height: 8)
        for (index, bar) in bars.enumerated() {
            let height = still ? [10, 18, 26, 16, 22, 12, 20, 14, 8][index] : 22
            bar.bounds = CGRect(x: 0, y: 0, width: 3, height: CGFloat(height))
            bar.position = CGPoint(x: 38 + CGFloat(index) * 9.5, y: g.pill.height / 2)
        }

        field.bounds = CGRect(origin: .zero, size: g.field)
        field.position = CGPoint(x: g.columnX, y: g.fieldY)
        fieldText.frame = CGRect(x: 10, y: (g.field.height - 16) / 2, width: g.field.width - 20, height: 16)
        fieldMask.bounds = CGRect(x: 0, y: 0, width: still ? textWidth : 0, height: 16)
        fieldMask.position = CGPoint(x: 0, y: 8)
        caret.frame = CGRect(x: 10 + textWidth + 1, y: (g.field.height - 16) / 2, width: 1.5, height: 16)

        for caption in captions { caption.frame = CGRect(x: 0, y: 14, width: bounds.width, height: 16) }
        CATransaction.commit()
        if !still && !animating && window != nil { startAnimating() }
    }

    // Loop length, set from the timeline (it grows with the hotkey's tap count).
    private var loop = 11.4

    /// A keyframe track in seconds; holds its first and last value to the loop's ends.
    private func track(_ path: String, _ points: [(Double, Any)]) -> CAKeyframeAnimation {
        let d = loop
        var points = points
        if let first = points.first, first.0 > 0 { points.insert((0, first.1), at: 0) }
        if let last = points.last, last.0 < d { points.append((d, last.1)) }
        let animation = CAKeyframeAnimation(keyPath: path)
        animation.keyTimes = points.map { NSNumber(value: min(max($0.0 / d, 0), 1)) }
        animation.values = points.map(\.1)
        animation.duration = d
        animation.repeatCount = .infinity
        animation.calculationMode = .linear
        return animation
    }

    private func press(_ key: KeycapLayers, at times: [Double]) {
        var scale: [(Double, Any)] = [(0, 1.0)], glow: [(Double, Any)] = [(0, 0.0)]
        var rippleScale: [(Double, Any)] = [(0, 1.0)], rippleOpacity: [(Double, Any)] = [(0, 0.0)]
        for t in times {
            scale += [(t, 1.0), (t + 0.08, 0.9), (t + 0.2, 1.0)]
            glow += [(t, 0.0), (t + 0.06, 1.0), (t + 0.26, 0.0)]
            rippleScale += [(t + 0.05, 1.0), (t + 0.06, 1.0), (t + 0.34, 1.35)]
            rippleOpacity += [(t + 0.05, 0.0), (t + 0.06, 0.7), (t + 0.34, 0.0)]
        }
        key.base.add(track("transform.scale", scale), forKey: "press")
        key.glow.add(track("opacity", glow), forKey: "glow")
        let ripple = CAAnimationGroup()
        ripple.animations = [track("transform.scale", rippleScale), track("opacity", rippleOpacity)]
        ripple.duration = loop
        ripple.repeatCount = .infinity
        key.ripple.add(ripple, forKey: "ripple")
    }

    private func fade(_ layer: CALayer, visible spans: [(Double, Double)], key: String) {
        var points: [(Double, Any)] = [(0, 0.0)]
        for (start, end) in spans {
            points += [(start, 0.0), (start + 0.15, 1.0), (end - 0.15, 1.0), (end, 0.0)]
        }
        layer.add(track("opacity", points), forKey: key)
    }

    // Timeline: insert (tap, speak, tap, text types in), then discard (tap, speak, Esc), rest.
    private func startAnimating() {
        animating = true
        let taps = keycap.taps, step = 0.34
        func tapTimes(_ start: Double) -> [Double] { (0..<taps).map { start + Double($0) * step } }
        let startA = 0.5
        let pillInA = startA + Double(taps) * step + 0.1
        let stopA = pillInA + 0.3 + 1.7
        let pillOutA = stopA + Double(taps) * step + 0.05
        let typeStart = pillOutA + 0.25, typeEnd = typeStart + 0.8, textOut = typeEnd + 1.05
        let startB = textOut + 0.35
        let pillInB = startB + Double(taps) * step + 0.1
        let escapeAt = pillInB + 0.3 + 1.5
        let pillOutB = escapeAt + 0.45
        loop = pillOutB + 1.4

        press(modifier, at: tapTimes(startA) + tapTimes(stopA) + tapTimes(startB))
        press(escape, at: [escapeAt])

        let pillGroup = CAAnimationGroup()
        pillGroup.animations = [
            track("opacity", [(pillInA, 0.0), (pillInA + 0.3, 1.0), (pillOutA, 1.0), (pillOutA + 0.25, 0.0),
                              (pillInB, 0.0), (pillInB + 0.3, 1.0), (pillOutB, 1.0), (pillOutB + 0.3, 0.0)]),
            track("transform.scale", [(pillInA, 0.85), (pillInA + 0.3, 1.0), (pillOutA, 1.0), (pillOutA + 0.25, 0.9),
                                      (pillInB, 0.85), (pillInB + 0.3, 1.0), (pillOutB, 1.0), (pillOutB + 0.3, 0.8)]),
            // Esc: a short shake before the discarded pill leaves.
            track("transform.translation.x", [(escapeAt + 0.05, 0.0), (escapeAt + 0.12, -8.0), (escapeAt + 0.19, 8.0),
                                              (escapeAt + 0.26, -6.0), (escapeAt + 0.33, 5.0), (escapeAt + 0.4, 0.0)]),
        ]
        pillGroup.duration = loop
        pillGroup.repeatCount = .infinity
        pill.add(pillGroup, forKey: "pill")
        arrow.opacity = 0
        arrow.add(track("opacity", [(pillInA - 0.1, 0.0), (pillInA + 0.2, 1.0), (pillOutA, 1.0), (pillOutA + 0.25, 0.0),
                                    (pillInB - 0.1, 0.0), (pillInB + 0.2, 1.0), (pillOutB, 1.0), (pillOutB + 0.3, 0.0)]),
                  forKey: "arrow")

        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0.35
        blink.duration = 0.6
        blink.autoreverses = true
        blink.repeatCount = .infinity
        dot.add(blink, forKey: "blink")
        // Each bar moves on its own short cycle, so the waveform never visibly repeats.
        for (index, bar) in bars.enumerated() {
            let wave = CAKeyframeAnimation(keyPath: "transform.scale.y")
            let pattern: [CGFloat] = [0.35, 1, 0.55, 0.85, 0.4, 0.95, 0.5]
            wave.values = (0..<pattern.count).map { pattern[($0 + index * 3) % pattern.count] }
            wave.duration = 0.9 + Double(index % 4) * 0.13
            wave.repeatCount = .infinity
            wave.autoreverses = true
            wave.calculationMode = .cubic
            bar.add(wave, forKey: "wave")
        }

        // The text types itself into the field after the second tap, then clears for the next round.
        let width = textWidth
        fieldText.add(track("opacity", [(typeStart - 0.05, 0.0), (typeStart, 1.0), (textOut - 0.3, 1.0), (textOut, 0.0)]),
                      forKey: "text")
        fieldMask.add(track("bounds.size.width", [(typeStart, 0.0), (typeEnd, Double(width)), (textOut, Double(width)),
                                                  (textOut + 0.01, 0.0)]), forKey: "type")
        let caretX = caret.position.x
        caret.add(track("opacity", [(typeStart - 0.05, 0.0), (typeStart, 1.0), (textOut - 0.3, 1.0), (textOut, 0.0)]),
                  forKey: "caret")
        caret.add(track("position.x", [(typeStart, Double(caretX - width - 1)), (typeEnd, Double(caretX)),
                                       (textOut, Double(caretX)), (textOut + 0.01, Double(caretX - width - 1))]),
                  forKey: "caretMove")

        // Captions, in order: start, speak, insert, result, discard.
        guard captions.count == 5 else { return }
        fade(captions[0], visible: [(startA - 0.25, pillInA + 0.1), (startB - 0.25, pillInB + 0.1)], key: "c0")
        fade(captions[1], visible: [(pillInA + 0.2, stopA - 0.05), (pillInB + 0.2, escapeAt - 0.05)], key: "c1")
        fade(captions[2], visible: [(stopA - 0.05, pillOutA + 0.15)], key: "c2")
        fade(captions[3], visible: [(typeStart - 0.05, textOut + 0.1)], key: "c3")
        fade(captions[4], visible: [(escapeAt - 0.05, pillOutB + 0.6)], key: "c4")
    }
}

@MainActor
/// The three bars; `badge` adds a dot above the right one (an update is waiting).
private func localVoiceTemplateIcon(badge: Bool = false) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: false) { rect in
        let unit = min(rect.width, rect.height) / 22
        let width = 4 * unit
        NSColor.black.setFill()
        for (index, height) in ([6, 18, 10] as [CGFloat]).enumerated() {
            let centerX = rect.midX + CGFloat(index - 1) * 6 * unit
            let bar = NSRect(x: centerX - width / 2, y: rect.midY - height * unit / 2,
                             width: width, height: height * unit)
            NSBezierPath(roundedRect: bar, xRadius: width / 2, yRadius: width / 2).fill()
        }
        if badge {
            let radius = 2.6 * unit
            let center = NSPoint(x: rect.maxX - radius - 0.5, y: rect.maxY - radius - 0.5)
            NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                        width: 2 * radius, height: 2 * radius)).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

/// Shown once, when the first model is ready after setup: shows the gesture, says how to
/// insert or discard, and where Settings live.
@MainActor
private final class ReadyWindowController: NSWindowController, NSWindowDelegate {
    var onSettings: (() -> Void)?
    var onClose: (() -> Void)?
    // Offered once, pre-checked and visible, applied when the window closes.
    private let loginToggle = NSButton(checkboxWithTitle: "Open LocalVoice when I log in", target: nil, action: nil)

    init(modelName: String?, menuBar: Bool, still: Bool? = nil) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "LocalVoice"
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self

        let reduceMotion = still ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scene = ModelLibraryLayerView()
        scene.fill = .modelLibraryCard
        scene.stroke = .separatorColor
        scene.radius = 14
        scene.translatesAutoresizingMaskIntoConstraints = false
        let illustration = ReadyIllustrationView(still: reduceMotion)
        scene.addSubview(illustration)

        let title = modelLibraryLabel("You’re Ready to Dictate", size: 22, weight: .semibold)
        title.alignment = .center
        let subtitle = modelLibraryLabel(
            modelName.map { "\($0) is loaded and runs entirely on this Mac." } ?? "Your speech model runs entirely on this Mac.",
            size: 13, color: .secondaryLabelColor)
        subtitle.alignment = .center

        let hotkey = hotkeyDescription()
        let gesture: String = switch DictationShortcut.mode() {
        case .toggle: "\(hotkeyVerb()) **\(hotkey)** to start. Repeat to finish."
        case .hold: "Hold **\(hotkey)** while you speak. Release to finish."
        case .hybrid: "Tap **\(hotkey)** to start or stop, or hold it while you speak."
        }
        let steps = NSStackView(views: [
            Self.step("keyboard", gesture),
            Self.step(menuBar ? localVoiceTemplateIcon() : Self.stepSymbol("gearshape"),
                      menuBar ? "Models and **Settings** are under this icon in the menu bar."
                              : "Open LocalVoice again to change models or **Settings**."),
        ])
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 12
        steps.translatesAutoresizingMaskIntoConstraints = false

        let settings = NSButton(title: "Open Settings…", target: self, action: #selector(openSettings))
        settings.bezelStyle = .push
        let start = NSButton(title: "Start Dictating", target: self, action: #selector(finish))
        start.bezelStyle = .push
        start.keyEquivalent = "\r"
        let buttons = NSStackView(views: [settings, start])
        buttons.spacing = 10
        for button in [settings, start] { button.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true }

        loginToggle.state = .on
        loginToggle.isHidden = SMAppService.mainApp.status == .enabled
        let column = NSStackView(views: [scene, title, subtitle, steps, loginToggle, buttons])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 6
        column.setCustomSpacing(24, after: scene)
        column.setCustomSpacing(22, after: subtitle)
        column.setCustomSpacing(loginToggle.isHidden ? 26 : 18, after: steps)
        column.setCustomSpacing(22, after: loginToggle)
        column.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(column)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 520),
            scene.widthAnchor.constraint(equalToConstant: 464),
            scene.heightAnchor.constraint(equalToConstant: ReadyIllustrationView.size.height),
            illustration.leadingAnchor.constraint(equalTo: scene.leadingAnchor),
            illustration.trailingAnchor.constraint(equalTo: scene.trailingAnchor),
            illustration.topAnchor.constraint(equalTo: scene.topAnchor),
            illustration.bottomAnchor.constraint(equalTo: scene.bottomAnchor),
            steps.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            column.topAnchor.constraint(equalTo: content.topAnchor, constant: 44),
            column.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -28),
            column.centerXAnchor.constraint(equalTo: content.centerXAnchor),
        ])
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: 520, height: content.fittingSize.height))
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    private static func step(_ symbol: String, _ markdown: String) -> NSView {
        step(stepSymbol(symbol), markdown)
    }

    private static func stepSymbol(_ symbol: String) -> NSImage {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: nil) ?? NSImage()
    }

    private static func step(_ image: NSImage, _ markdown: String) -> NSView {
        let icon = NSImageView(image: image)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        let text = NSTextField(labelWithString: "")
        let styled = (try? NSAttributedString(markdown: markdown)) ?? NSAttributedString(string: markdown)
        let line = NSMutableAttributedString(attributedString: styled)
        let range = NSRange(location: 0, length: line.length)
        line.addAttributes([.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor], range: range)
        styled.enumerateAttribute(.inlinePresentationIntent, in: range) { value, span, _ in
            if let raw = value as? UInt, InlinePresentationIntent(rawValue: raw).contains(.stronglyEmphasized) {
                line.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .semibold), range: span)
            }
        }
        text.attributedStringValue = line
        let row = NSStackView(views: [icon, text])
        row.spacing = 12
        row.alignment = .centerY
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return row
    }

    func present(activate: Bool) {
        if activate {
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if activate || NSApp.isActive {
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFront(nil)
        }
    }

    @objc private func openSettings() {
        onSettings?()
        close()
    }

    @objc private func finish() { close() }

#if PERMISSIONS_PREVIEW
    func previewPressStartDictating() {
        loginToggle.state = .off
        finish()
    }

    func previewPressOpenSettings() {
        loginToggle.state = .off
        openSettings()
    }
#endif

    func windowWillClose(_ notification: Notification) {
        if !loginToggle.isHidden, loginToggle.state == .on {
            let service = SMAppService.mainApp
            do {
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } catch {
                // The menu's Launch at Login item reports errors; nothing to block here.
            }
        }
        onClose?()
    }
}

// MARK: - Media pause permission

/// The scriptable players utils/media_pause.py pauses; keep the two lists in sync.
let mediaPlayers = [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")]

enum MediaPlayerAccess: Sendable {
    case allowed, denied, undetermined, notRunning, failed
}

/// The Automation permission to control one player. Sends no Apple Event. With `ask`,
/// macOS shows its consent dialog and the call blocks until the user answers, so never
/// call it on the main thread.
func mediaPlayerAccess(bundleID: String, ask: Bool) -> MediaPlayerAccess {
    let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
    let status = withExtendedLifetime(target) {
        Int(AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask))
    }
    if status == Int(noErr) { return .allowed }
    if status == Int(errAEEventNotPermitted) { return .denied }
    if status == Int(errAEEventWouldRequireUserConsent) { return .undetermined }
    if status == Int(procNotFound) { return .notRunning }
    return .failed
}

func runningMediaPlayers() -> [(name: String, bundleID: String)] {
    mediaPlayers.filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.1).isEmpty }
        .map { (name: $0.0, bundleID: $0.1) }
}

// MARK: - Settings window

/// What the Settings header says dictation is doing right now.
struct SettingsStatus {
    enum Level { case ready, busy, attention, off }
    let text: String
    let level: Level
}

/// The Updates row in Settings, for builds with an updater.
struct SettingsUpdates {
    /// Whether the updater runs yet; it starts once setup is done.
    var started: () -> Bool
    /// The version of a found update that waits to be installed.
    var available: () -> String?
    /// Whether LocalVoice looks for updates on its own, once a day.
    var automatic: () -> Bool
    var setAutomatic: (Bool) -> Void
    /// Opens Sparkle's window: looks now, or shows the update already found.
    var check: () -> Void
}

/// Launch at Login, for the menu bar item and the Settings switch. Only ever runs from a
/// click: LocalVoice never enables login launch on its own.
@MainActor
func toggleLaunchAtLogin() {
    let service = SMAppService.mainApp
    do {
        if service.status == .enabled {
            try service.unregister()
        } else if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            try service.register()
            if service.status == .requiresApproval {
                // Registered, but macOS wants the user to allow it.
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    } catch {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Could not change Launch at Login"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}

// Layout shared by every Settings row, so tiles, text and controls line up across cards.
private enum SettingsMetrics {
    static let sidebarWidth: CGFloat = 210
    /// The section beside the sidebar; wide enough for the Models table.
    static let width: CGFloat = 700
    /// From the toolbar to the first card, in every section and in the sidebar.
    static let top: CGFloat = 12
    static let margin: CGFloat = 24
    static let cardWidth = width - margin * 2
    static let inset: CGFloat = 14
    static let tile: CGFloat = 28
    static let gap: CGFloat = 12
    static let textLeading = inset + tile + gap
    static let rowHeight: CGFloat = 52
}

/// The coloured rounded square with a white symbol that leads a row, as in System Settings.
private final class SettingsTile: NSView {
    private let tint: NSColor

    init(symbol: String, fallback: String, tint: NSColor, size: CGFloat = SettingsMetrics.tile,
         pointSize: CGFloat = 13) {
        self.tint = tint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil) ?? NSImage()
        let glyph = NSImageView(image: image)
        glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        glyph.contentTintColor = .white
        glyph.imageScaling = .scaleNone
        glyph.translatesAutoresizingMaskIntoConstraints = false
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let base = tint.usingColorSpace(.sRGB) ?? tint
        let top = base.blended(withFraction: 0.24, of: .white) ?? base
        let radius = bounds.width / 4
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSGradient(starting: top, ending: base)?.draw(in: path, angle: -90)
    }
}

/// One Settings row: coloured tile, title over a one-line explanation, the control on the
/// right, and optionally a full-width field underneath.
@MainActor
private final class SettingsRow: NSView {
    let detail = NSTextField(wrappingLabelWithString: "")
    private let tile: SettingsTile
    private let titleLabel: NSTextField

    /// `reserve` is the widest the control can get, when that is more than it needs now.
    init(symbol: String, fallback: String = "circle.fill", tint: NSColor, title: String, detail text: String,
         accessory: NSView? = nil, reserve: CGFloat = 0, below: NSView? = nil, separator: Bool = true) {
        tile = SettingsTile(symbol: symbol, fallback: fallback, tint: tint)
        titleLabel = modelLibraryLabel(title, size: 13, weight: .medium)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        detail.stringValue = text
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 2
        var textWidth = SettingsMetrics.cardWidth - SettingsMetrics.textLeading - SettingsMetrics.inset
        if let accessory {
            textWidth -= max(accessory.fittingSize.width, reserve) + SettingsMetrics.gap
        }
        detail.preferredMaxLayoutWidth = textWidth
        let labels = NSStackView(views: [titleLabel, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false
        // Inset like System Settings: the rule starts where the text does.
        let rule = ModelLibrarySeparator()
        rule.isHidden = !separator
        for view in [rule, tile, labels] { addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsMetrics.rowHeight),
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.textLeading),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            tile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.inset),
            tile.centerYAnchor.constraint(equalTo: labels.centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.textLeading),
            labels.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 9),
            labels.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth),
        ])
        if let accessory {
            // VoiceOver reads the explanation with the control, not as a stray line of text.
            if !text.isEmpty { (accessory as? NSControl)?.setAccessibilityHelp(text) }
            accessory.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accessory)
            NSLayoutConstraint.activate([
                accessory.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsMetrics.inset),
                accessory.centerYAnchor.constraint(equalTo: labels.centerYAnchor),
            ])
        }
        if let below {
            below.translatesAutoresizingMaskIntoConstraints = false
            addSubview(below)
            NSLayoutConstraint.activate([
                labels.topAnchor.constraint(equalTo: topAnchor, constant: 9),
                below.topAnchor.constraint(equalTo: labels.bottomAnchor, constant: 9),
                below.leadingAnchor.constraint(equalTo: labels.leadingAnchor),
                below.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsMetrics.inset),
                below.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),
            ])
        } else {
            NSLayoutConstraint.activate([
                labels.centerYAnchor.constraint(equalTo: centerYAnchor),
                labels.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -9),
            ])
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Replaces the explanation, optionally led by a small coloured status symbol.
    func setDetail(_ text: String, symbol: String? = nil, tint: NSColor = .secondaryLabelColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let line = NSMutableAttributedString()
        let configuration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white, tint]))
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: -2, width: image.size.width, height: image.size.height)
            line.append(NSAttributedString(attachment: attachment))
            line.append(NSAttributedString(string: " ", attributes: attributes))
        }
        line.append(NSAttributedString(string: text, attributes: attributes))
        detail.attributedStringValue = line
        detail.setAccessibilityValue(text)
    }

    /// Greys the row out for a setting that does not apply right now. Its control is
    /// disabled separately, and keeps its value for when the setting applies again.
    func setDimmed(_ dimmed: Bool) {
        tile.alphaValue = dimmed ? 0.4 : 1
        titleLabel.textColor = dimmed ? .tertiaryLabelColor : .labelColor
    }
}

/// One theme in Settings › Theme: its name and a few words on the left, the pill drawn
/// in that theme on the right. Clicking anywhere on the row chooses it.
@MainActor
private final class SettingsThemeRow: NSView {
    let theme: PillTheme
    var onChoose: ((PillTheme) -> Void)?
    private let stage: PillStageView
    private let check = NSImageView()

    var isChosen = false {
        didSet {
            stage.isSelected = isChosen
            check.isHidden = !isChosen
            setAccessibilityValue(isChosen)
        }
    }

    var opacity: RecorderHUDView.Opacity {
        get { stage.opacity }
        set { stage.opacity = newValue }
    }

    init(theme: PillTheme, separator: Bool) {
        self.theme = theme
        stage = PillStageView(theme: theme)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stage.translatesAutoresizingMaskIntoConstraints = false

        let name = modelLibraryLabel(theme.name, size: 13, weight: .medium)
        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        check.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        check.contentTintColor = .controlAccentColor
        check.isHidden = true
        check.setAccessibilityElement(false)
        let title = NSStackView(views: [name, check])
        title.spacing = 5
        title.detachesHiddenViews = true
        let summary = modelLibraryLabel(theme.summary, size: 11.5, color: .secondaryLabelColor)
        let textWidth = SettingsMetrics.cardWidth - SettingsMetrics.inset * 2 - SettingsMetrics.gap
            - stage.intrinsicContentSize.width
        let labels = NSStackView(views: [title, summary])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false

        let rule = ModelLibrarySeparator()
        rule.isHidden = !separator
        for view in [rule, labels, stage] { addSubview(view) }
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.inset),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.inset),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsMetrics.inset),
            stage.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stage.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(theme.name)
        setAccessibilityHelp(theme.summary)
        setAccessibilityValue(false)
    }

    required init?(coder: NSCoder) { nil }

    // The pills inside are pictures; a click anywhere on the row is the row's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onChoose?(theme)
    }

    override func accessibilityPerformPress() -> Bool {
        onChoose?(theme)
        return true
    }
}

private final class SettingsDocument: NSView {
    override var isFlipped: Bool { true }
}

/// The sections of the Settings window, in sidebar order.
private enum SettingsPage: Int, CaseIterable {
    case general, dictation, recording, theme, models

    var title: String {
        switch self {
        case .dictation: "Dictation"
        case .recording: "Recording"
        case .theme: "Theme"
        case .models: "Models"
        case .general: "General"
        }
    }

    @MainActor
    var tile: (symbol: String, fallback: String, tint: NSColor) {
        switch self {
        case .dictation: ("waveform", "waveform", .systemBlue)
        case .recording: ("record.circle.fill", "record.circle", .systemRed)
        case .theme: ("paintpalette.fill", "paintbrush.fill", .systemPink)
        case .models: ("square.stack.3d.up.fill", "square.stack.3d.up", .systemPurple)
        case .general: ("gearshape.fill", "gearshape", .systemGray)
        }
    }
}

/// The Settings sidebar: the app and what dictation is doing, then the sections.
@MainActor
private final class SettingsSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((SettingsPage) -> Void)?
    private let table = NSTableView()
    private let statusDot = ModelLibraryLayerView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var selecting = false

    override func loadView() {
        let icon = NSImageView(image: Bundle.main.url(forResource: "LocalVoice", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) } ?? NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        let name = modelLibraryLabel(bundleDisplayName(), size: 13, weight: .semibold)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusDot.radius = 3.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.setAccessibilityElement(false)
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        for view in [icon, name, statusDot, statusLabel] { header.addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            icon.topAnchor.constraint(equalTo: header.topAnchor),
            icon.widthAnchor.constraint(equalToConstant: 34),
            icon.heightAnchor.constraint(equalToConstant: 34),
            header.bottomAnchor.constraint(greaterThanOrEqualTo: icon.bottomAnchor),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
            name.bottomAnchor.constraint(equalTo: icon.centerYAnchor, constant: 1),
            statusDot.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
            statusDot.centerYAnchor.constraint(equalTo: statusLabel.firstBaselineAnchor, constant: -3.5),
            statusLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 5),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
            statusLabel.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            header.bottomAnchor.constraint(greaterThanOrEqualTo: statusLabel.bottomAnchor),
        ])
        // Only as tall as its content; the sections get the rest.
        let hug = header.heightAnchor.constraint(equalToConstant: 0)
        hug.priority = .defaultLow
        hug.isActive = true
        statusLabel.preferredMaxLayoutWidth = SettingsMetrics.sidebarWidth - 18 - 12 - 34 - 8 - 12

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .custom
        // A little larger than System Settings: four sections should not look lost in the column.
        table.rowHeight = 38
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = false
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Settings Sections")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(header)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: SettingsMetrics.top),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root
    }

    func numberOfRows(in tableView: NSTableView) -> Int { SettingsPage.allCases.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page = SettingsPage.allCases[row]
        let cell = NSTableCellView()
        let tile = SettingsTile(symbol: page.tile.symbol, fallback: page.tile.fallback, tint: page.tile.tint,
                                size: 26, pointSize: 13)
        let label = NSTextField(labelWithString: page.title)
        label.font = .systemFont(ofSize: 14)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tile)
        cell.addSubview(label)
        // As the cell's text field, the label turns white on the selection.
        cell.textField = label
        NSLayoutConstraint.activate([
            tile.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            tile.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, SettingsPage.allCases.indices.contains(table.selectedRow) else { return }
        onSelect?(SettingsPage.allCases[table.selectedRow])
    }

    /// Shows `page` as selected without reporting it back.
    func select(_ page: SettingsPage) {
        _ = view
        selecting = true
        table.selectRowIndexes(IndexSet(integer: page.rawValue), byExtendingSelection: false)
        selecting = false
    }

    func focus() { view.window?.makeFirstResponder(table) }


    func show(status: SettingsStatus) {
        _ = view
        // "Whisper Large V3 Turbo · Ready" wraps before the model's last word, not before the dot.
        statusLabel.stringValue = status.text.replacingOccurrences(of: " · ", with: "\u{00A0}·\u{00A0}")
        statusLabel.setAccessibilityValue(status.text)
        switch status.level {
        case .ready: statusDot.fill = .systemGreen
        case .busy: statusDot.fill = .systemOrange
        case .attention: statusDot.fill = .systemOrange
        case .off: statusDot.fill = .tertiaryLabelColor
        }
    }
}

/// The Settings window's content: the sections in a sidebar, the chosen one beside it.
@MainActor
private final class SettingsSplitViewController: NSSplitViewController, NSToolbarDelegate {
    let settings: SettingsViewController
    private let sidebar = SettingsSidebarViewController()

    init(settings: SettingsViewController) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        sidebar.onSelect = { [weak self] page in self?.settings.show(page) }
        settings.onPageChange = { [weak self] page in
            guard let self else { return }
            sidebar.select(page)
            view.window?.title = page.title
            // "Choose Model…" was focused and is now out of sight; carry on from the sidebar.
            if (view.window?.firstResponder as? NSView)?.isHiddenOrHasHiddenAncestor == true { sidebar.focus() }
        }
        settings.onStatus = { [weak self] status in self?.sidebar.show(status: status) }
        settings.onContentChange = { [weak self] in self?.fitWindow() }
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.canCollapse = false
        side.minimumThickness = SettingsMetrics.sidebarWidth
        side.maximumThickness = SettingsMetrics.sidebarWidth
        let detail = NSSplitViewItem(viewController: settings)
        detail.minimumThickness = SettingsMetrics.width
        addSplitViewItem(side)
        addSplitViewItem(detail)
        sidebar.select(settings.page)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Arrow keys move between sections; Tab goes on into the section.
        sidebar.focus()
    }

    /// A unified toolbar whose title names the section, at a size that fits the tallest one.
    func configure(_ window: NSWindow) {
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        let toolbar = NSToolbar(identifier: "LocalVoiceSettings")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.title = settings.page.title
        fitWindow()
    }

    func show(_ page: SettingsPage) { settings.show(page) }

    /// Fits the window to the tallest section, so switching sections never resizes it,
    /// or to the screen if that is less. Keeps the top edge where it is.
    func fitWindow() {
        guard isViewLoaded, let window = view.window else { return }
        let chrome = window.frame.height - window.contentLayoutRect.height
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let height = min((settings.fittedHeight + chrome).rounded(), max(360, screen - 40))
        let width = SettingsMetrics.sidebarWidth + splitView.dividerThickness + SettingsMetrics.width
        guard abs(window.frame.height - height) > 0.5 || abs(window.frame.width - width) > 0.5 else { return }
        var frame = window.frame
        frame.origin.y += frame.height - height
        frame.size = NSSize(width: width, height: height)
        window.setFrame(frame, display: true)
    }

    // The tracking separator puts the title over the section rather than over the sidebar.
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? { nil }
}

@MainActor
private final class SettingsViewController: NSViewController, NSTokenFieldDelegate {
    /// The sidebar's state line; the app supplies the running model.
    var status: (() -> SettingsStatus)?
    /// The Models section. Set before the view loads.
    var models: ModelLibraryViewController?
    /// Every model the library lists, to name them in explanations.
    var modelEntries: (() -> [ModelLibraryEntry])?
    /// The model dictation uses or is loading; nil when there is none.
    var selectedModel: (() -> String?)?
    var onStatus: ((SettingsStatus) -> Void)?
    var onPageChange: ((SettingsPage) -> Void)?
    /// Something changed height; the window may need to grow.
    var onContentChange: (() -> Void)?
    /// The Updates row under General. Without it (no updater in this build) the row is left out.
    var updates: SettingsUpdates?
    private(set) var page: SettingsPage = .dictation

    private let shortcutField = ShortcutRecorderField()
    private let liveText = NSSwitch()
    private var liveTextRow: SettingsRow?
    private let dictationMode = NSPopUpButton()
    private var hotkeyRow: SettingsRow?
    private let microphone = NSPopUpButton()
    private let vocabulary = NSTokenField()
    private var vocabularyHeight: NSLayoutConstraint?
    private var vocabularySave: DispatchWorkItem?
    private let preview = NSSwitch()
    private let standby = NSSwitch()
    private let pauseMedia = NSSwitch()
    private let sounds = NSSwitch()
    private let menuBar = NSSwitch()
    private let idleUnload = NSPopUpButton()
    private let appearance = NSPopUpButton()
    private var themeRows: [SettingsThemeRow] = []
    private let opacitySlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private var opacityRow: SettingsRow?
    private let opacityReset = NSButton(
        image: NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil) ?? NSImage(),
        target: nil, action: nil)
    private static let opacityHelp = "How much shows through, in every theme."
    private let login = NSSwitch()
    private let autoUpdate = NSSwitch()
    private let updateAction = NSButton(title: "", target: nil, action: nil)
    private var pauseRow: SettingsRow?
    private var loginRow: SettingsRow?
    private var updatesRow: SettingsRow?
    private var vocabularyRow: SettingsRow?
    private let vocabularyAction = NSButton(title: "Choose Model…", target: nil, action: nil)
    private var vocabularySupported = true
    private let pauseAction = NSButton(title: "", target: nil, action: nil)
    private var pauseActionOpensSettings = false
    private var askingPlayers: [String] = []
    private var pauseNoteRevision = 0
    // Only a failed save says anything; saving as you go needs no explanation. It sits
    // under the card of whichever section is showing.
    private let message = modelLibraryLabel(size: 11.5, color: .systemRed)
    private var pageViews: [SettingsPage: NSView] = [:]
    private var pageStacks: [SettingsPage: NSStackView] = [:]
    private var liveTimer: Timer?

    private static let vocabularyWidth = SettingsMetrics.cardWidth - SettingsMetrics.textLeading - SettingsMetrics.inset
    private static let vocabularyHelp = "Names and jargon to spell correctly, separated by commas."

    override func loadView() {
        configure(microphone, label: "Microphone", action: #selector(changeMicrophone))
        configure(idleUnload, label: "Unload Model When Idle", action: #selector(changeIdleUnload))
        configure(appearance, label: "Appearance", action: #selector(changeAppearance))
        setItems(AppAppearance.allCases.map { ($0.title, $0.rawValue) }, on: appearance)
        setItems([("Built-in Microphone", "built-in"), ("System Default", "system")], on: microphone)
        setItems([
            ("Never", "off"),
            ("After 5 min", "5"),
            ("After 15 min", "15"),
            ("After 30 min", "30"),
            ("After 60 min", "60"),
        ], on: idleUnload)
        microphone.widthAnchor.constraint(equalToConstant: 220).isActive = true

        let toggles: [(NSSwitch, String, String)] = [
            (preview, "live-preview", "Live Preview"), (standby, "mic-standby", "Microphone Standby"),
            (liveText, "live-text", "Show Text as I Speak"),
            (pauseMedia, "pause-media", "Pause Media"), (sounds, "sounds", "Sounds"),
            (menuBar, "menubar", "Show in Menu Bar"),
            (login, "", "Launch at Login"),
        ]
        for (control, key, label) in toggles {
            control.identifier = NSUserInterfaceItemIdentifier(key)
            control.controlSize = .small
            control.target = self
            control.action = control === login ? #selector(changeLogin) : #selector(changeToggle)
            control.setAccessibilityLabel(label)
        }

        shortcutField.onChange = { [weak self] shortcut in self?.saveShortcut(shortcut) }
        shortcutField.shortcutProblem = DictationShortcut.problem(with:)
        configure(dictationMode, label: "How to Dictate", action: #selector(changeDictationMode))
        setItems(DictationMode.allCases.map { ($0.title, $0.rawValue) }, on: dictationMode)
        dictationMode.widthAnchor.constraint(equalToConstant: dictationMode.fittingSize.width).isActive = true
        vocabulary.delegate = self
        vocabulary.tokenStyle = .rounded
        vocabulary.tokenizingCharacterSet = CharacterSet(charactersIn: ",\n")
        vocabulary.placeholderString = "Ada, MLX, LocalVoice"
        vocabulary.font = .systemFont(ofSize: 12)
        vocabulary.cell?.wraps = true
        vocabulary.cell?.isScrollable = false
        vocabulary.setAccessibilityLabel("Vocabulary")
        vocabulary.setAccessibilityHelp(Self.vocabularyHelp)
        vocabularyHeight = vocabulary.heightAnchor.constraint(equalToConstant: 24)
        vocabularyHeight?.isActive = true

        // Pausing Spotify or Music needs macOS's Automation permission. The row's own
        // explanation says where that stands, and the button beside the switch settles it.
        pauseAction.bezelStyle = .push
        pauseAction.controlSize = .small
        pauseAction.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pauseAction.target = self
        pauseAction.action = #selector(performPauseAction)
        pauseAction.isHidden = true
        let pauseControls = NSStackView(views: [pauseAction, pauseMedia])
        pauseControls.spacing = 10
        pauseControls.detachesHiddenViews = true

        // Only some models read the vocabulary; with another one, this leads to the Models section.
        vocabularyAction.bezelStyle = .push
        vocabularyAction.controlSize = .small
        vocabularyAction.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        vocabularyAction.target = self
        vocabularyAction.action = #selector(chooseModel)
        vocabularyAction.isHidden = true

        let microphoneRow = SettingsRow(
            symbol: "mic.fill", tint: .systemRed, title: "Microphone",
            detail: "Built-in keeps AirPods in high-quality playback.", accessory: microphone)
        let vocabularyRow = SettingsRow(
            symbol: "character.book.closed.fill", fallback: "text.book.closed.fill", tint: .systemIndigo,
            title: "Vocabulary", detail: Self.vocabularyHelp, accessory: vocabularyAction, below: vocabulary)
        self.vocabularyRow = vocabularyRow
        let pause = SettingsRow(
            symbol: "playpause.fill", tint: .systemPink, title: "Pause Media", detail: "",
            accessory: pauseControls, reserve: 150)
        pauseRow = pause
        let loginItem = SettingsRow(
            symbol: "power", tint: .systemGreen, title: "Launch at Login", detail: "", accessory: login,
            reserve: 40)
        loginRow = loginItem

        let shortcutRow = SettingsRow(symbol: "keyboard.fill", tint: .systemGray, title: "Dictation Shortcut",
                                      detail: "Use this shortcut in any app.", accessory: shortcutField, separator: false)
        hotkeyRow = SettingsRow(symbol: "mic", tint: .systemBlue, title: "How to Dictate",
                                detail: Self.modeHelp(.hybrid), accessory: dictationMode)
        let liveRow = SettingsRow(symbol: "text.cursor", tint: .systemBlue, title: "Show Text as I Speak",
                                  detail: "Type into the text field while you speak instead of inserting at the end.",
                                  accessory: liveText, reserve: 40)
        liveTextRow = liveRow
        let dictation = card("Dictation", [
            shortcutRow,
            hotkeyRow!,
            liveRow,
            microphoneRow,
            vocabularyRow,
        ])
        let recording = card("Recording", [
            SettingsRow(symbol: "captions.bubble.fill", fallback: "text.bubble.fill", tint: .systemBlue,
                        title: "Live Preview", detail: "Shows your words in the pill as you speak.",
                        accessory: preview, separator: false),
            SettingsRow(symbol: "bolt.fill", tint: .systemOrange, title: "Microphone Standby",
                        detail: "Recording starts instantly. The microphone indicator stays on.",
                        accessory: standby),
            pause,
            SettingsRow(symbol: "speaker.wave.2.fill", tint: .systemPurple, title: "Sounds",
                        detail: "Plays a short sound when a recording starts and stops.", accessory: sounds),
        ])
        var generalRows = [
            SettingsRow(symbol: "circle.lefthalf.filled", tint: .systemGray, title: "Appearance",
                        detail: "Light, dark, or the same as macOS.", accessory: appearance, separator: false),
            SettingsRow(symbol: "menubar.rectangle", tint: .systemTeal, title: "Show in Menu Bar",
                        detail: "When hidden, open LocalVoice again to come back here.",
                        accessory: menuBar),
            loginItem,
            SettingsRow(symbol: "memorychip", fallback: "cpu", tint: .systemPurple,
                        title: "Unload Model When Idle",
                        detail: "Frees ~1 GB of memory when unused. Reloads in the background when you dictate.",
                        accessory: idleUnload),
        ]
        if updates != nil {
            autoUpdate.controlSize = .small
            autoUpdate.target = self
            autoUpdate.action = #selector(changeAutoUpdate)
            autoUpdate.setAccessibilityLabel("Check for Updates Automatically")
            updateAction.bezelStyle = .push
            updateAction.controlSize = .small
            updateAction.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            updateAction.target = self
            updateAction.action = #selector(performUpdateAction)
            let controls = NSStackView(views: [updateAction, autoUpdate])
            controls.spacing = 10
            // Room for the longer title ("Update to 1.4.0 (312)…"), so the switch stays put.
            let row = SettingsRow(symbol: "arrow.down.circle.fill", tint: .systemBlue, title: "Updates",
                                  detail: "", accessory: controls, reserve: 200)
            updatesRow = row
            generalRows.append(row)
        }
        let general = card("General", generalRows)

        themeRows = PillTheme.all.map { theme in
            let row = SettingsThemeRow(theme: theme, separator: true)
            row.onChoose = { [weak self] theme in self?.chooseTheme(theme) }
            return row
        }
        opacitySlider.controlSize = .small
        opacitySlider.isContinuous = true
        opacitySlider.target = self
        opacitySlider.action = #selector(changeOpacity)
        opacitySlider.setAccessibilityLabel("Opacity")
        opacitySlider.widthAnchor.constraint(equalToConstant: 160).isActive = true
        let glass = modelLibraryLabel("Glass", size: 11, color: .secondaryLabelColor)
        let solid = modelLibraryLabel("Solid", size: 11, color: .secondaryLabelColor)
        // A small round arrow beside the slider: back to each theme's own opacity.
        // Greyed out while that is what the pill uses.
        opacityReset.isBordered = false
        opacityReset.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        opacityReset.contentTintColor = .secondaryLabelColor
        opacityReset.target = self
        opacityReset.action = #selector(resetOpacity)
        opacityReset.toolTip = "Back to each theme's own opacity"
        opacityReset.setAccessibilityLabel("Reset Opacity")
        opacityReset.setAccessibilityHelp("Back to each theme's own opacity.")
        opacityReset.isEnabled = false
        let opacityControl = NSStackView(views: [glass, opacitySlider, solid, opacityReset])
        opacityControl.spacing = 8
        let opacityRow = SettingsRow(
            symbol: "drop.halffull", fallback: "circle.lefthalf.filled", tint: .systemTeal, title: "Opacity",
            detail: Self.opacityHelp, accessory: opacityControl, separator: false)
        self.opacityRow = opacityRow
        let themes = card("Theme", [opacityRow] + themeRows)

        message.isHidden = true
        message.setAccessibilityRole(.staticText)

        pageViews[.dictation] = makePage(.dictation, dictation)
        pageViews[.recording] = makePage(.recording, recording)
        pageViews[.general] = makePage(.general, general)
        pageViews[.theme] = makePage(.theme, themes)
        if let models {
            addChild(models)
            pageViews[.models] = models.view
            var modelCount = 0
            models.onRefresh = { [weak self] in
                guard let self else { return }
                updateVocabularyAvailability()
                // The catalog arrives after the window opens; the Models section may need more room.
                let count = modelEntries?().count ?? 0
                if count != modelCount {
                    modelCount = count
                    onContentChange?()
                }
            }
        }
        // Below the toolbar, so nothing scrolls under it.
        let root = NSView()
        for pageView in pageViews.values {
            pageView.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(pageView)
            NSLayoutConstraint.activate([
                pageView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
                pageView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                pageView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                pageView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        view = root
        show(page)
        refresh()
    }

    /// A scrolling section: its card, then the error line while it is showing.
    private func makePage(_ page: SettingsPage, _ card: NSView) -> NSView {
        let stack = NSStackView(views: [card])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        pageStacks[page] = stack
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalToConstant: SettingsMetrics.width),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: SettingsMetrics.top),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: SettingsMetrics.margin),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -Self.pageInset),
        ])
        return scroll
    }

    private static let pageInset: CGFloat = 20

    func show(_ page: SettingsPage) {
        self.page = page
        guard isViewLoaded else { return }
        for (key, pageView) in pageViews { pageView.isHidden = key != page }
        if let stack = pageStacks[page], message.superview !== stack {
            (message.superview as? NSStackView)?.removeArrangedSubview(message)
            message.removeFromSuperview()
            stack.addArrangedSubview(message)
        }
        onPageChange?(page)
    }

    /// The height that shows the tallest section whole.
    var fittedHeight: CGFloat {
        guard isViewLoaded else { return 480 }
        view.layoutSubtreeIfNeeded()
        var height: CGFloat = 0
        for stack in pageStacks.values {
            height = max(height, stack.fittingSize.height + SettingsMetrics.top + Self.pageInset)
        }
        if models != nil {
            // Six until the catalog has loaded: every model the store lists, available or not.
            let count = modelEntries?().count ?? 0
            height = max(height, ModelLibraryViewController.preferredSize(
                modelCount: count == 0 ? 6 : count, top: SettingsMetrics.top).height)
        }
        return height
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // The model and the login item change outside this window; keep those lines true.
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshLive() }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        liveTimer?.invalidate()
        liveTimer = nil
        saveVocabulary()
    }

    /// The inset card holding a section's rows. The toolbar names the section.
    private func card(_ title: String, _ rows: [NSView]) -> NSView {
        let card = ModelLibraryLayerView()
        card.fill = .modelLibraryCard
        card.stroke = .separatorColor
        card.radius = 12
        card.translatesAutoresizingMaskIntoConstraints = false
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(title)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        for row in rows { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: SettingsMetrics.cardWidth),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        return card
    }

    private static func isOn(_ key: String, default fallback: Bool = false) -> Bool {
        // An unrecognised value keeps the default, as dictation reads it.
        switch readSetting(key)?.lowercased() {
        case "1", "on", "true", "yes": return true
        case "0", "off", "false", "no": return false
        default: return fallback
        }
    }

    private static func words(_ raw: String) -> [String] {
        var seen = Set<String>()
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    func refresh() {
        guard isViewLoaded else { return }
        shortcutField.shortcut = DictationShortcut.current()
        showDictationMode()

        let current = readSetting("microphone") ?? "built-in"
        var devices = [("Built-in Microphone", "built-in"), ("System Default", "system")]
        for device in audioInputDeviceNames()
            where !devices.contains(where: { $0.1.caseInsensitiveCompare(device) == .orderedSame }) {
            devices.append((device, device))
        }
        if !devices.contains(where: { $0.1.caseInsensitiveCompare(current) == .orderedSame }) {
            // A part of a name still records on the device it matches.
            let connected = devices.dropFirst(2).contains { $0.1.lowercased().contains(current.lowercased()) }
            devices.append((connected ? current : "\(current) (Not Connected)", current))
        }
        setItems(devices, on: microphone)
        select(current, fallback: "built-in", on: microphone)
        // Leave a list that is being typed alone.
        if vocabulary.currentEditor() == nil {
            vocabulary.objectValue = Self.words(readSetting("vocabulary") ?? "")
            fitVocabulary()
        }
        for button in [preview, standby, pauseMedia] { button.state = Self.isOn(button.identifier!.rawValue) ? .on : .off }
        // The menu bar icon is on unless the config says otherwise.
        menuBar.state = Self.isOn("menubar", default: true) ? .on : .off
        sounds.state = Self.isOn("sounds", default: true) ? .on : .off
        select(readSetting("idle-unload") ?? "off", fallback: "off", on: idleUnload)
        select(AppAppearance.current.rawValue, fallback: AppAppearance.system.rawValue, on: appearance)
        showTheme()
        refreshLive()
        updatePauseNote()
    }

    private func refreshLive() {
        guard isViewLoaded else { return }
        onStatus?(status?() ?? SettingsStatus(text: "Dictation is off", level: .off))
        let showsStreamingSettings = liveTextRow?.isHidden == false
        if showsStreamingSettings != SelectedModel.supportsStreaming(selectedModel?()) { showDictationMode() }
        updateVocabularyAvailability()
        refreshUpdates()
        let service = SMAppService.mainApp.status
        login.state = service == .enabled ? .on : .off
        if service == .requiresApproval {
            loginRow?.setDetail("Waiting for your approval in System Settings › Login Items.",
                                symbol: "exclamationmark.triangle.fill", tint: .systemOrange)
        } else {
            loginRow?.setDetail("Starts LocalVoice when you log in to your Mac.")
        }
        login.setAccessibilityHelp(loginRow?.detail.stringValue)
    }

    // MARK: Vocabulary

    private func fitVocabulary() {
        let bounds = NSRect(x: 0, y: 0, width: Self.vocabularyWidth, height: 10_000)
        let height = vocabulary.cell?.cellSize(forBounds: bounds).height ?? 24
        let fitted = min(max(height.rounded(.up), 24), 112)
        guard fitted != vocabularyHeight?.constant else { return }
        vocabularyHeight?.constant = fitted
        onContentChange?()
    }

    /// Greys the vocabulary out while the model in use ignores it, and says which ones read it.
    /// The words stay saved for when such a model is in use again.
    private func updateVocabularyAvailability() {
        guard isViewLoaded else { return }
        let entries = modelEntries?() ?? []
        let model = selectedModel?()
        let supported = model.map(DictationVocabulary.isSupported(by:)) ?? true
        if !supported, vocabulary.currentEditor() != nil {
            saveVocabulary()
            view.window?.makeFirstResponder(nil)
        }
        let text = supported ? Self.vocabularyHelp : Self.vocabularyUnsupported(model: model ?? "", entries: entries)
        guard supported != vocabularySupported || vocabularyRow?.detail.stringValue != text else { return }
        vocabularySupported = supported
        vocabulary.isEnabled = supported
        vocabularyRow?.setDimmed(!supported)
        vocabularyAction.isHidden = supported
        if supported {
            vocabularyRow?.setDetail(text)
        } else {
            vocabularyRow?.setDetail(text, symbol: "info.circle.fill", tint: .systemOrange)
        }
        vocabulary.setAccessibilityHelp(text)
        vocabularyAction.setAccessibilityHelp(text)
        onContentChange?()
    }

    /// "Nemotron Unified 0.6B doesn't support custom vocabulary." and one model to choose instead:
    /// a downloaded one if there is one, otherwise one that can be downloaded.
    static func vocabularyUnsupported(model: String, entries: [ModelLibraryEntry]) -> String {
        let name = entries.first { $0.id == model }?.name ?? "The selected model"
        let candidates = entries.filter { DictationVocabulary.isSupported(by: $0.id) }
        let installed = candidates.first { if case .installed = $0.state { true } else { false } }
        let offered = candidates.first { if case .unavailable = $0.state { false } else { true } }
        let example = (installed ?? offered)?.name ?? "Whisper Large V3 Turbo"
        return "\(name) doesn't support custom vocabulary. Select a model that does, for example \(example)."
    }

    @objc private func chooseModel() { show(.models) }

    // MARK: Updates

    func refreshUpdates() {
        guard isViewLoaded, let updates, let row = updatesRow else { return }
        let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .map { " You have \($0)." } ?? ""
        autoUpdate.state = updates.automatic() ? .on : .off
        let started = updates.started()
        updateAction.isEnabled = started
        autoUpdate.isEnabled = started
        if !started {
            updateAction.title = "Check Now"
            row.setDetail("Available once setup is done.\(current)")
        } else if let version = updates.available() {
            updateAction.title = "Update to \(version)…"
            row.setDetail("\(bundleDisplayName()) \(version) is ready.\(current)",
                          symbol: "arrow.down.circle.fill", tint: .systemBlue)
        } else {
            updateAction.title = "Check Now"
            row.setDetail("Looks for a new version on GitHub once a day.\(current)")
        }
        autoUpdate.setAccessibilityHelp(row.detail.stringValue)
    }

    @objc private func changeAutoUpdate() {
        updates?.setAutomatic(autoUpdate.state == .on)
        refreshUpdates()
    }

    @objc private func performUpdateAction() { updates?.check() }

    private func saveVocabulary() {
        vocabularySave?.cancel()
        vocabularySave = nil
        guard isViewLoaded else { return }
        let tokens = (vocabulary.objectValue as? [Any] ?? []).compactMap { $0 as? String }
        let value = Self.words(tokens.joined(separator: ",")).joined(separator: ", ")
        // An untouched, empty list should not add a line to the config.
        if value != Self.words(readSetting("vocabulary") ?? "").joined(separator: ", ") {
            save("vocabulary", value)
        }
        fitVocabulary()
    }

    func controlTextDidChange(_ notification: Notification) {
        // Typing saves after a short pause, so a half-typed word is not written on every key.
        vocabularySave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveVocabulary() }
        vocabularySave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        saveVocabulary()
    }

    func tokenField(_ tokenField: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
        tokens.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    // MARK: Pause Media

    private func showPauseNote(_ text: String, symbol: String? = nil, tint: NSColor = .secondaryLabelColor,
                               action: String? = nil, opensSettings: Bool = false) {
        pauseRow?.setDetail(text, symbol: symbol, tint: tint)
        pauseMedia.setAccessibilityHelp(text)
        pauseAction.isHidden = action == nil
        pauseAction.title = action ?? ""
        pauseActionOpensSettings = opensSettings
        onContentChange?()
    }

    // Reads the Automation state of the running players without asking, then explains it.
    private func updatePauseNote() {
        pauseNoteRevision += 1
        let revision = pauseNoteRevision
        guard pauseMedia.state == .on else {
            showPauseNote("Pauses Spotify and Music while you dictate. macOS asks once.")
            return
        }
        if !askingPlayers.isEmpty {
            showPauseNote("Answer the macOS dialog to let LocalVoice pause \(askingPlayers.joined(separator: " and ")).")
            return
        }
        let players = runningMediaPlayers()
        guard !players.isEmpty else {
            showPauseNote("Pauses Spotify and Music. macOS asks once, when one is open.")
            return
        }
        Task.detached {
            var results: [(String, MediaPlayerAccess)] = []
            for player in players { results.append((player.name, mediaPlayerAccess(bundleID: player.bundleID, ask: false))) }
            let answers = results
            await MainActor.run { [weak self] in
                guard let self, revision == self.pauseNoteRevision else { return }
                self.explain(answers)
            }
        }
    }

    private func explain(_ answers: [(String, MediaPlayerAccess)]) {
        let denied = answers.filter { $0.1 == .denied }.map(\.0)
        let pending = answers.filter { $0.1 == .undetermined }.map(\.0)
        let allowed = answers.filter { $0.1 == .allowed }.map(\.0)
        if !denied.isEmpty {
            showPauseNote("Not allowed for \(denied.joined(separator: " and ")). Turn on LocalVoice under "
                          + "Privacy & Security › Automation.", symbol: "exclamationmark.triangle.fill",
                          tint: .systemOrange, action: "Open Settings…", opensSettings: true)
        } else if !pending.isEmpty {
            showPauseNote("LocalVoice needs your OK to pause \(pending.joined(separator: " and ")).",
                          symbol: "exclamationmark.circle.fill", tint: .systemOrange, action: "Allow…")
        } else if !allowed.isEmpty {
            showPauseNote("Pauses media while you dictate. Allowed for \(allowed.joined(separator: " and ")).",
                          symbol: "checkmark.circle.fill", tint: .systemGreen)
        } else {
            showPauseNote("Pauses Spotify and Music while you dictate. macOS asks once.")
        }
    }

    // Shows macOS's consent dialog now, while the user is looking at this option.
    private func askRunningPlayers() {
        let players = runningMediaPlayers()
        guard !players.isEmpty, askingPlayers.isEmpty else { updatePauseNote(); return }
        askingPlayers = players.map(\.name)
        updatePauseNote()
        let wasKey = view.window?.isKeyWindow == true
        Task.detached {
            var asked = false
            for player in players {
                if mediaPlayerAccess(bundleID: player.bundleID, ask: false) == .undetermined { asked = true }
                _ = mediaPlayerAccess(bundleID: player.bundleID, ask: true)
            }
            let dialogShown = asked
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.askingPlayers = []
                self.updatePauseNote()
                // macOS's dialog took the focus, and an accessory app does not get it back
                // by itself: Settings would stay behind whatever was in front before.
                if dialogShown, wasKey, let window = self.view.window, window.isVisible {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

#if SETTINGS_PREVIEW
    func previewPauseNote(_ scenario: String) {
        pauseNoteRevision += 1
        switch scenario {
        case "denied":
            pauseMedia.state = .on
            explain([("Spotify", .denied)])
        case "allowed":
            pauseMedia.state = .on
            explain([("Spotify", .allowed)])
        case "pending":
            pauseMedia.state = .on
            explain([("Spotify", .undetermined)])
        default:
            pauseMedia.state = .off
            showPauseNote("Pauses Spotify and Music while you dictate. macOS asks once.")
        }
    }
#endif

    @objc private func performPauseAction() {
        if pauseActionOpensSettings {
            openPrivacyPane("Privacy_Automation")
        } else {
            askRunningPlayers()
        }
    }

    // MARK: Controls

    private func configure(_ button: NSPopUpButton, label: String, action: Selector) {
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
    }

    private func setItems(_ values: [(String, String)], on button: NSPopUpButton) {
        button.removeAllItems()
        for (title, value) in values {
            button.addItem(withTitle: title)
            button.lastItem?.representedObject = value
        }
    }

    private func select(_ value: String, fallback: String, on button: NSPopUpButton) {
        let item = button.itemArray.first {
            ($0.representedObject as? String)?.caseInsensitiveCompare(value) == .orderedSame
        } ?? button.itemArray.first { $0.representedObject as? String == fallback }
        button.select(item)
    }

    private func save(_ key: String, _ value: String) {
        let written = writeSetting(key, value)
        if !written { refresh() }
        message.stringValue = written ? "" : "Could not save the setting."
        message.isHidden = written
        onContentChange?()
    }

    /// The mode menu follows the shortcut: a tap gesture has nothing to hold.
    private func showDictationMode() {
        let shortcut = shortcutField.shortcut
        let supported = SelectedModel.supportsStreaming(selectedModel?())
        let mode = DictationShortcut.mode(for: shortcut)
        select(mode.rawValue, fallback: DictationMode.toggle.rawValue, on: dictationMode)
        dictationMode.isEnabled = !shortcut.repeated
        dictationMode.toolTip = shortcut.repeated ? "Tap gestures always toggle." : nil
        hotkeyRow?.setDetail(shortcut.repeated ? "Tap sequences can only start and stop dictation." : Self.modeHelp(mode))
        liveText.state = Self.isOn("live-text", default: false) ? .on : .off
        let changed = liveTextRow?.isHidden != !supported
        liveTextRow?.isHidden = !supported
        if changed { onContentChange?() }
    }

    private static func modeHelp(_ mode: DictationMode) -> String {
        switch mode {
        case .toggle: "Starts and stops dictation in any app."
        case .hold: "Hold while you speak; release to finish."
        case .hybrid: "Tap to start or stop. Hold to dictate until release."
        }
    }

    @objc private func changeDictationMode() {
        guard let value = dictationMode.selectedItem?.representedObject as? String else { return }
        save(DictationShortcut.modeKey, value)
        NotificationCenter.default.post(name: .localVoiceShortcutsChanged, object: nil)
        showDictationMode()
    }

    private func saveShortcut(_ shortcut: Shortcut) {
        if let problem = shortcutField.shortcutProblem(shortcut) {
            refresh()
            message.stringValue = problem
            message.isHidden = false
            onContentChange?()
            return
        }
        let written = DictationShortcut.save(shortcut)
        if !written { refresh() }
        showDictationMode()
        message.stringValue = written ? "" : "Could not save the shortcut."
        message.isHidden = written
        onContentChange?()
    }

    @objc private func changeMicrophone() {
        if let device = microphone.selectedItem?.representedObject as? String { save("microphone", device) }
    }

    @objc private func changeIdleUnload() {
        if let timeout = idleUnload.selectedItem?.representedObject as? String { save("idle-unload", timeout) }
    }

    @objc private func changeAppearance() {
        if let value = appearance.selectedItem?.representedObject as? String { save(AppAppearance.key, value) }
    }

    private func chooseTheme(_ theme: PillTheme) {
        save(PillTheme.key, theme.id)
        showTheme()
    }

    @objc private func changeOpacity() {
        let value = opacitySlider.doubleValue.rounded()
        // The pictures follow the slider at once; the pill takes it up when it next shows.
        for row in themeRows { row.opacity = .value(CGFloat(value / 100)) }
        opacityReset.isEnabled = true
        save(PillTheme.opacityKey, String(Int(value)))
    }

    @objc private func resetOpacity() {
        save(PillTheme.opacityKey, "")
        showTheme()
    }

    private func showTheme() {
        let chosen = PillTheme.named(readSetting(PillTheme.key))
        let stored = PillTheme.opacity(from: readSetting(PillTheme.opacityKey))
        for row in themeRows {
            row.isChosen = row.theme.id == chosen.id
            row.opacity = stored.map { .value($0) } ?? .design
        }
        // Unset, the slider shows where the chosen theme sits on its own.
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        opacitySlider.doubleValue = Double((stored ?? chosen.designOpacity(dark: dark)) * 100)
        opacityReset.isEnabled = stored != nil
    }

    @objc private func changeToggle(_ sender: NSSwitch) {
        if let key = sender.identifier?.rawValue { save(key, sender.state == .on ? "on" : "off") }
        if sender === pauseMedia {
            if pauseMedia.state == .on { askRunningPlayers() } else { updatePauseNote() }
        }
    }

    @objc private func changeLogin() {
        toggleLaunchAtLogin()
        // The switch shows what macOS registered, not what was clicked.
        refreshLive()
    }

}

/// The status item: microphone picker, language, pill options, and service
/// controls. Every selection is a write to the config file; the menu is
/// rebuilt on each open so it always shows the file's current truth and the
/// devices currently attached.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    var showModels: (() -> Void)?
    var showSettings: (() -> Void)?
    var setupPermissions: (() -> Void)?
    var restart: (() -> Void)?
    var quit: (() -> Void)?
    /// A read-only line at the top of the menu, e.g. "Whisper … · Ready".
    var status: (() -> String?)?
    /// The version of a found update that waits to be installed.
    var availableUpdate: (() -> String?)?
    /// Opens Sparkle's window: looks for an update, or shows the one found. Without it
    /// (no updater in this build) the update items are left out.
    var checkForUpdates: (() -> Void)?
    private var badged = false

    var isVisible: Bool { statusItem != nil }

    /// Puts a dot on the menu bar icon while an update waits.
    func setBadge(_ badge: Bool) {
        badged = badge
        statusItem?.button?.image = localVoiceTemplateIcon(badge: badge)
        statusItem?.button?.setAccessibilityLabel(badge ? "LocalVoice, update available" : "LocalVoice")
    }

    func installApplicationMenu() {
        let main = NSMenu()
        let app = NSMenuItem()
        let submenu = NSMenu(title: "LocalVoice")
        submenu.addItem(actionItem(title: "Settings…", selector: #selector(openSettings), key: ","))
        submenu.addItem(.separator())
        submenu.addItem(actionItem(title: "Quit LocalVoice", selector: #selector(quitService), key: "q"))
        app.submenu = submenu
        main.addItem(app)
        NSApp.mainMenu = main
    }

    func setVisible(_ visible: Bool) {
        if visible && statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = localVoiceTemplateIcon(badge: badged)
                button.toolTip = "LocalVoice"
                button.setAccessibilityLabel(badged ? "LocalVoice, update available" : "LocalVoice")
            }
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            statusItem = item
        } else if !visible, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if let line = status?() {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(.separator())
        }
        if checkForUpdates != nil, let version = availableUpdate?() {
            let item = actionItem(title: "Update to \(bundleDisplayName()) \(version)…",
                                  selector: #selector(openUpdate))
            item.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
            menu.addItem(item)
            menu.addItem(.separator())
        }

        menu.addItem(actionItem(title: "Settings…", selector: #selector(openSettings), key: ","))
        menu.addItem(.separator())
        if showModels != nil {
            menu.addItem(actionItem(title: "Models…", selector: #selector(openModels)))
        }
        if setupPermissions != nil {
            let granted = microphoneState() == .granted && accessibilityState() == .granted
            menu.addItem(actionItem(title: granted ? "Permissions…" : "Finish Setup…",
                                    selector: #selector(openPermissions)))
            let login = actionItem(title: "Launch at Login", selector: #selector(toggleLogin))
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            menu.addItem(login)
        }
        if checkForUpdates != nil && availableUpdate?() == nil {
            menu.addItem(actionItem(title: "Check for Updates…", selector: #selector(openUpdate)))
        }
        menu.addItem(actionItem(title: "Restart Service", selector: #selector(restartService)))
        menu.addItem(.separator())
        menu.addItem(actionItem(title: "Quit LocalVoice", selector: #selector(quitService), key: "q"))
    }

    private func actionItem(title: String, selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func openSettings() { showSettings?() }

    @objc private func restartService() { restart?() }

    @objc private func quitService() { quit?() }

    @objc private func openModels() { showModels?() }
    @objc private func openPermissions() { setupPermissions?() }
    @objc private func openUpdate() { checkForUpdates?() }

    @objc private func toggleLogin() { toggleLaunchAtLogin() }
}

/// Runs `body` on the main thread, after what was queued there before.
func onMainThread(_ body: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
}

// MARK: - The recording pill

/// The recording pill for DictationService: one embedded OverlayController, driven by
/// its line protocol on the main thread, in the order the commands were sent.
final class AppOverlay: OverlaySink, @unchecked Sendable {
    @MainActor private var controller: OverlayController?

    func send(_ command: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.pill().handleCommand(command) }
        }
    }

    func showStatus(_ mode: String, detail: String?) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { OverlayController.showStatus(mode, detail: detail) }
        }
    }

    @MainActor
    private func pill() -> OverlayController {
        if let controller { return controller }
        let created = OverlayController(embedded: true)
        controller = created
        return created
    }

    @MainActor
    func hide() { controller?.hideNow() }

    /// Builds the hidden pill ahead of the first hotkey, so it answers within a frame.
    @MainActor
    func prepare() { _ = pill() }
}

// MARK: - Managed service

@MainActor
private final class ManagedService: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private struct Switch {
        let model: String
        let fallback: String?
        let complete: (Bool) -> Void
        var recovering = false
    }

    private static let defaultModel = "whisper-turbo"
    private let config: [String: String]
    private let arguments: [String]
    private let instanceLock: Int32
    private let menuBar = MenuBarController()
    private var library: StoreModelLibraryBackend?
    // One store for the library and service starts, so a model the library verified is
    // not hashed again when dictation starts with it.
    private let modelStore: ModelStore
    private let permissionProbe: any PermissionProbe
    // The start whose model is being verified; a newer start or a stop supersedes it.
    private var resolving: UUID?
    private var updater: AppUpdater?
    private var settingsWindow: NSWindow?
    private var settingsObserver: NSObjectProtocol?
    // Dictation for the model being loaded or running, and that model.
    private var service: DictationService?
    private var childModel: String?
    private var runningModel: String?
    private var readyTimeout: DispatchWorkItem?
    // Held by a recording until its text is inserted, and by a model switch.
    private let gate = SessionGate()
    private var gateToken: SessionGate.Token?
    private let overlay = AppOverlay()
    private var pending: Switch?
    private var nextModel: String?
    private var stopping = false
    private var libraryStopped = false
    private var permissionChecklist: PermissionChecklist?
    private var readyWindow: ReadyWindowController?
    // A minimized or hidden Settings window still belongs in the app switcher.
    private var settingsOpen = false
    // Set when the permissions were completed in this run; the first ready model then
    // gets the ready screen (as does the very first ready model of an install).
    private var setupCompletedThisRun = false
    private var presentingReady = false
    private static let readyShownKey = "onboarding.readyShown"
    private var waitingForPermissions = false
    private var mayRetry = true
    // When the running dictation became ready, to re-arm recovery from a wedge.
    private var readySince: TimeInterval?
    // ⌥Esc stopped dictation: no error, just "Dictation is off" until Restart.
    private var stoppedByUser = false
    // Global shortcuts; they hand their commands to `service`.
    private let shortcuts = ShortcutController()

    init(config: [String: String], arguments: [String], permissionProbe: (any PermissionProbe)? = nil) throws {
        self.config = config
        self.arguments = arguments
        self.permissionProbe = permissionProbe ?? LivePermissionProbe()
        modelStore = ModelStore(engine: config["engine"].map { URL(fileURLWithPath: $0) })
        let files = FileManager.default
        var data = files.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalVoice", isDirectory: true)
#if LOCALVOICE_DEV_BUILD
        // Dev builds only: another data directory (lock, service log),
        // so a test build runs beside the installed app.
        if let override = ProcessInfo.processInfo.environment["LOCALVOICE_DATA_DIR"], !override.isEmpty {
            data = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
#endif
        try files.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(data.appendingPathComponent("app.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw POSIXError(.EWOULDBLOCK)
        }
        instanceLock = descriptor
        // With the lock held: no other copy reads or writes the choice meanwhile.
        SelectedModel.migrate(from: data.appendingPathComponent("selected-model"), into: settingsStore)
        DictationShortcut.migrateLiveText(in: settingsStore)
        shortcuts.reloadConfig()
        // Dictation's log (never transcripts), where the Python service kept its own.
        DictationLog.shared = DictationLog(file: data.appendingPathComponent("service.log"))
        super.init()
    }

    private var savedModel: String? { SelectedModel.current(in: settingsStore) }

    private static func allowedModel(_ id: String) -> Bool { SelectedModel.allowed.contains(id) }

    func begin() {
        library = StoreModelLibraryBackend(store: modelStore, selectedModel: nil) { [weak self] model, complete in
            guard let self else { complete(false); return }
            self.switchTo(model, complete: complete)
        }
        menuBar.showModels = { [weak self] in self?.showModels() }
        menuBar.showSettings = { [weak self] in self?.showSettings() }
        menuBar.setupPermissions = { [weak self] in self?.setupPermissions() }
        menuBar.restart = { [weak self] in self?.restart() }
        menuBar.quit = { [weak self] in self?.quit() }
        menuBar.status = { [weak self] in self?.statusLine }
        if let updater = AppUpdater.make() {
            self.updater = updater
            updater.menuBarVisible = { [weak self] in self?.menuBar.isVisible ?? false }
            updater.onChange = { [weak self] in self?.updatesChanged() }
            menuBar.availableUpdate = { [weak self] in
                self?.updater?.isStarted == true ? self?.updater?.availableVersion : nil
            }
        }
        menuBar.installApplicationMenu()
        applyMenuVisibility()
        applyAppearance()
        applyTheme()
        observeSettings()
        shortcuts.perform = { [weak self] command in self?.service?.handle(command) }
        if permissionsGranted {
            startUpdater()
#if LOCALVOICE_DEV_BUILD
            let initialModel = savedModel ?? (DevPipelineTest.recording != nil ? Self.defaultModel : nil)
#else
            let initialModel = savedModel
#endif
            if let initialModel { start(initialModel) }
            // Opened again mid-setup: show the checklist and let its user continue to Models.
            if PermissionLedger.standard.resumeIsFresh {
                setupPermissions()
            } else if savedModel == nil {
                showModels()
            }
        } else {
            setupPermissions()
        }
    }

    // A quit through AppKit (logout, an updater, another app): stop dictation first so
    // no engine helper is left behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quit()
        return .terminateLater
    }

    private var setupServiceState: SetupServiceState {
        if savedModel == nil { return .needsModel }
        if runningModel != nil { return .ready }
        if let childModel {
            return .starting(library?.models.first { $0.id == childModel }?.name ?? "the speech model")
        }
        return .stopped
    }

    private func modelName(_ id: String) -> String {
        library?.models.first(where: { $0.id == id })?.name ?? id
    }

    /// One line for the top of the menu: what dictation will use right now.
    private var statusLine: String { settingsStatus.text }

    /// The same line with how it should be coloured, for the Settings header.
    private var settingsStatus: SettingsStatus {
        if let runningModel { return SettingsStatus(text: "\(modelName(runningModel)) · Ready", level: .ready) }
        if let childModel { return SettingsStatus(text: "Loading \(modelName(childModel))…", level: .busy) }
        if !permissionsGranted { return SettingsStatus(text: "Waiting for permissions", level: .attention) }
        return SettingsStatus(text: "Dictation is off", level: .off)
    }

    private var permissionsGranted: Bool {
#if LOCALVOICE_DEV_BUILD
        // The file test needs neither the microphone nor the keyboard. Only a file that
        // was read and checked gets here; an unusable one has ended the app.
        if DevPipelineTest.recording != nil { return true }
#endif
        return permissionProbe.read().allGranted
    }

    /// Settings written in this app apply at once (dictation reads most of them per
    /// recording anyway). A `defaults write` of the microphone, standby or idle unload
    /// from outside applies at the next launch.
    private func observeSettings() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .localVoiceSettingsChanged, object: nil, queue: .main
        ) { [weak self] note in
            let keys = note.object as? [String] ?? []
            MainActor.assumeIsolated {
                if keys.contains("menubar") { self?.applyMenuVisibility() }
                if keys.contains(AppAppearance.key) { applyAppearance() }
                if keys.contains(PillTheme.key) || keys.contains(PillTheme.opacityKey) { applyTheme() }
                if keys.contains(where: liveDictationSettings.contains) { self?.service?.settingsChanged() }
            }
        }
    }

    private func applyMenuVisibility() {
        let value = readSetting("menubar")?.lowercased() ?? "on"
        menuBar.setVisible(["on", "true", "1", "yes"].contains(value))
    }

    /// Starts in-app updates once setup is done (permissions granted, a model chosen); the
    /// daily check runs and the menu and Settings show updates from then on. During setup
    /// nothing about updates competes with the setup windows.
    private func startUpdater() {
        guard let updater, !updater.isStarted, permissionsGranted, savedModel != nil else { return }
        menuBar.checkForUpdates = { [weak self] in self?.updater?.checkForUpdates() }
        updater.start()
    }

    private func updatesChanged() {
        menuBar.setBadge(updater?.availableVersion != nil)
        (settingsWindow?.contentViewController as? SettingsSplitViewController)?.settings.refreshUpdates()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if permissionChecklist?.isPresented == true || !permissionsGranted {
            setupPermissions()
        } else if let readyWindow, !settingsOpen || readyWindow.window?.isMainWindow == true {
            readyWindow.present(activate: true)
        } else {
            // The section last shown, or Models while no model is chosen.
            showSettings(!settingsOpen && savedModel == nil ? .models : nil)
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if waitingForPermissions && permissionChecklist?.isPresented != true && permissionsGranted {
            permissionsBecameReady()
        }
    }

    private func showModels() { showSettings(.models) }

    /// Opens Settings at `page`, or at the section it showed last.
    private func showSettings(_ page: SettingsPage? = nil, continuingSetup: Bool = false) {
        settingsOpen = true
        setWindowActivationPolicy(.regular)
        library?.refresh()
        if settingsWindow == nil {
            let controller = SettingsViewController()
            controller.status = { [weak self] in
                self?.settingsStatus ?? SettingsStatus(text: "Dictation is off", level: .off)
            }
            if let library {
                controller.models = ModelLibraryViewController(
                    backend: library,
                    notice: "Models run locally. Language changes apply to the next dictation.",
                    readLanguage: { id in
                        DictationLanguage(rawValue: DictationSettings(read: readSetting).language(for: id)) ?? .auto
                    },
                    saveLanguage: { id, language in
                        DictationLanguage.canSelect(for: id) && writeSetting("language.\(id)", language.rawValue)
                    },
                    readyDetail: { [weak self] in
                        // The ready screen says all this when it is up.
                        if self?.presentingReady == true { return nil }
                        let menuBar = ["on", "true", "1", "yes"].contains(readSetting("menubar")?.lowercased() ?? "on")
                        return dictationHowTo()
                            + (menuBar ? " Settings stay under the LocalVoice icon in the menu bar." : "")
                    },
                    embedded: true, top: SettingsMetrics.top
                )
                controller.modelEntries = { [weak library] in library?.models ?? [] }
            }
            // What the next dictation will run: the model starting or running, else the saved choice.
            controller.selectedModel = { [weak self] in self?.childModel ?? self?.savedModel }
            if updater != nil {
                controller.updates = SettingsUpdates(
                    started: { [weak self] in self?.updater?.isStarted ?? false },
                    available: { [weak self] in self?.updater?.availableVersion },
                    automatic: { [weak self] in self?.updater?.automaticallyChecks ?? false },
                    setAutomatic: { [weak self] value in self?.updater?.automaticallyChecks = value },
                    check: { [weak self] in self?.updater?.checkForUpdates() }
                )
            }
            let split = SettingsSplitViewController(settings: controller)
            let window = NSWindow(contentViewController: split)
            window.isReleasedWhenClosed = false
            window.delegate = self
            split.configure(window)
            window.center()
            // Buttons come and go; keep Tab order in step with them.
            window.autorecalculatesKeyViewLoop = true
            settingsWindow = window
        }
        let split = settingsWindow?.contentViewController as? SettingsSplitViewController
        if let page { split?.show(page) }
        split?.settings.refresh()
        split?.fitWindow()
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        settingsWindow?.makeKeyAndOrderFront(nil)
        if continuingSetup { settingsWindow?.orderFrontRegardless() }
        if let window = settingsWindow, let previous = settingsStore.string(forKey: DictationShortcut.noticeKey) {
            let notice = NSAlert()
            notice.messageText = "One shortcut for dictation"
            notice.informativeText = "Your separate streaming shortcut (\(previous)) is no longer active. Use your dictation shortcut for both kinds of output. You can change Show Text as I Speak in Dictation settings."
            notice.beginSheetModal(for: window)
            settingsStore.removeObject(forKey: DictationShortcut.noticeKey)
        }
    }

    private func setupPermissions() {
        if permissionChecklist == nil {
            let checklist = PermissionChecklist(probe: permissionProbe, ledger: PermissionLedger(store: settingsStore))
            checklist.onReady = { [weak self] in self?.permissionsBecameReady() }
            checklist.onClose = { [weak self] _ in self?.updateWindowActivationPolicy() }
            checklist.onChooseModel = { [weak self] in self?.continueToModels() }
            checklist.serviceState = { [weak self] in self?.setupServiceState ?? .stopped }
            permissionChecklist = checklist
        }
        waitingForPermissions = !permissionsGranted
        setWindowActivationPolicy(.regular)
        permissionChecklist?.present()
    }

    private func continueToModels() {
        showSettings(.models, continuingSetup: true)
        // Keep the checklist available until the next window is actually on screen.
        guard settingsWindow?.isVisible == true else { return }
        permissionChecklist?.close()
    }

    private func updateWindowActivationPolicy() {
        let hasOpenWindow = settingsOpen || readyWindow != nil || permissionChecklist?.isPresented == true
        setWindowActivationPolicy(hasOpenWindow ? .regular : .accessory)
    }

    private func setWindowActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != policy, !NSApp.setActivationPolicy(policy) {
            dictationLog.error("Could not update LocalVoice’s Dock visibility.")
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        settingsOpen = false
        updateWindowActivationPolicy()
    }

    private func permissionsBecameReady() {
        waitingForPermissions = false
        setupCompletedThisRun = true
        startUpdater()
        if service == nil, resolving == nil, let savedModel {
            start(savedModel)
        }
    }

    // A recording holds the gate until its text is inserted; a model switch waits for
    // that, and a recording during a switch is refused.
    private func takeGate() -> Bool {
        guard gateToken == nil, let token = gate.tryAcquire() else { return false }
        gateToken = token
        return true
    }

    private func releaseGate() {
        if let token = gateToken {
            gateToken = nil
            gate.release(token)
        }
    }

    private func switchTo(_ id: String, complete: @escaping (Bool) -> Void) {
        guard permissionsGranted else {
            setupPermissions()
            complete(false)
            return
        }
        guard Self.allowedModel(id), takeGate() else {
            complete(false)
            return
        }
        pending = Switch(model: id, fallback: runningModel, complete: complete)
        mayRetry = true
        replace(with: id)
    }

    private func restart() {
        guard permissionsGranted, takeGate() else { return }
        mayRetry = true
        replace(with: savedModel ?? Self.defaultModel)
    }

    private func replace(with id: String) {
        stoppedByUser = false
        if service != nil {
            nextModel = id
            stopService()
        } else {
            start(id)
        }
    }

    /// Ends the current dictation (off the main thread: it waits for the helpers to
    /// go), then continues in `ended`.
    private func stopService(wedged: Bool = false) {
        // One stop per dictation: a second request (a failure or quit while it stops) must
        // not continue before the first has let go of the helpers.
        guard let current = service, let model = childModel, !current.isRetired else { return }
        // From here on it calls nobody (its callbacks are read on its own threads and
        // stay as they are); what is already on its way to the main thread is dropped
        // there (`isLive`).
        current.retire()
        shortcuts.dictation(.stopped)
        DispatchQueue.global(qos: .userInitiated).async {
            current.stop()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.ended(current, model: model, wedged: wedged) }
            }
        }
    }

    private func start(_ model: String) {
        guard !stopping else { return }
        guard permissionsGranted else {
            setupPermissions()
            failedStart(model)
            return
        }
        library?.setLoadingModel(model)
        // The app verifies the model and finds its engine helper before anything loads.
        let token = UUID()
        resolving = token
        let store = modelStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resolved = Result { (try store.resolve(model), try store.engineHelper(for: model)) }
            DispatchQueue.main.async {
                guard let self, self.resolving == token else { return }
                self.resolving = nil
                switch resolved {
                case let .success((directory, engine)):
                    self.launch(model, directory: directory, engine: engine)
                case let .failure(error):
                    dictationLog.error("Cannot start \(model): \(error.localizedDescription)")
                    self.failedStart(model)
                }
            }
        }
    }

    private func launch(_ model: String, directory: URL, engine: URL) {
        guard !stopping else { return }
        let settings = DictationSettings(read: readSetting)
        // The helper is started more than once (after an idle unload, after a crash), and
        // the model may have changed on disk since it was verified above: every start
        // verifies it again (unchanged files are not hashed twice), and Whisper is told
        // which file to open instead of taking whatever ggml file it finds.
        let store = modelStore
        var pinned: [String] = []
        if SpeechBackends.variant(for: model) == "whisper" {
            guard let assets = try? store.model(model).assets, assets.count == 1 else {
                failedStart(model)
                return
            }
            pinned = [assets[0].name, "\(assets[0].size)"]
        }
        guard let backend = SpeechBackends.make(model: model, directory: directory, helper: engine,
                                                arguments: pinned, verify: { _ = try store.resolve(model) },
                                                language: { settings.language(for: model) },
                                                vocabulary: { settings.vocabulary }),
              let mic = config["mic"] else {
            failedStart(model)
            return
        }
        // Without the pinned weights the level fallback detects speech, as before.
        let vad = config["vad"].flatMap { path -> SileroVAD? in
            do { return try SileroVAD.load(contentsOf: URL(fileURLWithPath: path)) } catch {
                dictationLog.warning("Could not load the Silero VAD (\(error)).")
                return nil
            }
        }
        dictationLog.info("Verified managed model \(model); starting dictation.")
        var input: AudioInput = MicCapture(helper: URL(fileURLWithPath: mic))
        var insertion: InsertionSystem = SystemInsertion()
#if LOCALVOICE_DEV_BUILD
        let testInput: WavInput? = DevPipelineTest.recording.map { WavInput(samples: $0) }
        if let file = testInput {
            input = file
            insertion = FileInsertion(url: DevPipelineTest.result)
        }
#endif
        let dictation = DictationService(environment: DictationEnvironment(
            model: model, backend: backend, input: input, vad: vad,
            overlay: overlay, sounds: SystemSounds(directory: Bundle.main.resourceURL), media: AppleScriptMedia(),
            insertion: insertion, settings: settings, gate: gate))
        let shortcuts = self.shortcuts
        let onMain = onMainThread
        // The app delegate lives as long as the app; only the current dictation counts,
        // and only until the app gives it up.
        let token = ObjectIdentifier(dictation)
        dictation.onRecordingChanged = { [self] value in
            onMain {
                guard self.isLive(token) else { return }
                shortcuts.dictation(.recording(value))
            }
        }
        dictation.onStreamingOutputChanged = { [self] active in
            onMain {
                guard self.isLive(token) else { return }
                shortcuts.dictation(.streamingOutput(active))
            }
        }
#if LOCALVOICE_DEV_BUILD
        // The file test must not take Return and Esc from the apps in front.
        if testInput != nil { dictation.onRecordingChanged = nil }
#endif
        dictation.onIdle = { [self] in
            onMain {
                guard self.isLive(token) else { return }
                shortcuts.dictation(.idle)
            }
        }
        dictation.onReady = { [self] in
            onMain {
                guard self.isLive(token) else { return }
                shortcuts.dictation(.ready)
                self.becameReady(model)
#if LOCALVOICE_DEV_BUILD
                if let testInput, let current = self.service {
                    DevPipelineTest.run(current, input: testInput) { succeeded in
                        if !succeeded { DevPipelineTest.exitStatus.value = 1 }
                        if DevPipelineTest.quitsAfterwards { onMainThread { [self] in self.quit() } }
                    }
                }
#endif
            }
        }
        dictation.onFailed = { [self] in
            onMain {
                guard self.isLive(token) else { return }
                self.stopService()
            }
        }
        dictation.onWedged = { [self] in
            onMain {
                guard self.isLive(token) else { return }
                self.stopService(wedged: true)
            }
        }
        dictation.onQuit = { [self] in
            onMain {
                guard self.isLive(token) else { return }
                // ⌥Esc stops dictation, as it stopped the service; Restart brings it back.
                self.stoppedByUser = true
                self.stopService()
            }
        }
        // At every start, as Accessibility may have been granted since the last one.
        shortcuts.startWatching()
        service = dictation
        childModel = model
        permissionChecklist?.serviceDidChange()
        dictation.start()
        // A model that has not loaded after 150 s will not.
        let timeout = DispatchWorkItem { [self] in
            MainActor.assumeIsolated {
                guard self.service.map(ObjectIdentifier.init) == token, self.runningModel == nil else { return }
                dictationLog.error("\(model) did not become ready in time.")
                self.stopService()
            }
        }
        readyTimeout?.cancel()
        readyTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 150, execute: timeout)
    }

    /// Whether `token` names the dictation that runs now and has not been given up.
    private func isLive(_ token: ObjectIdentifier) -> Bool {
        guard let service, ObjectIdentifier(service) == token else { return false }
        return !service.isRetired
    }

    private func becameReady(_ model: String) {
        readyTimeout?.cancel()
        readyTimeout = nil
        // The choice is kept once the model it names has loaded, never before.
        if let operation = pending, !operation.recovering { SelectedModel.save(model, in: settingsStore) }
        runningModel = model
        readySince = ProcessInfo.processInfo.systemUptime
        overlay.prepare()
        startUpdater()
        // Decide before the library updates, so its own "ready" note stays quiet.
        let showReady = setupCompletedThisRun || !settingsStore.bool(forKey: Self.readyShownKey)
        if showReady { presentingReady = true }
        library?.setActiveModel(model)
        library?.setLoadingModel(nil)
        if let operation = pending {
            pending = nil
            operation.complete(!operation.recovering)
        }
        releaseGate()
        permissionChecklist?.serviceDidChange()
        if showReady { presentReady(model) }
    }

    private func presentReady(_ model: String) {
        setupCompletedThisRun = false
        settingsStore.set(true, forKey: Self.readyShownKey)
        let menuBar = ["on", "true", "1", "yes"].contains(readSetting("menubar")?.lowercased() ?? "on")
        let name = library?.models.first { $0.id == model }?.name
        let ready = ReadyWindowController(modelName: name, menuBar: menuBar)
        ready.onSettings = { [weak self] in self?.showSettings() }
        ready.onClose = { [weak self, weak ready] in
            guard let self, self.readyWindow === ready else { return }
            presentingReady = false
            readyWindow = nil
            updateWindowActivationPolicy()
        }
        let previous = readyWindow
        readyWindow = ready
        setWindowActivationPolicy(.regular)
        ready.present(activate: false)
        previous?.close()
        if ready.window?.isVisible == true, permissionChecklist?.isPresented == true {
            permissionChecklist?.close()
        }
    }

    /// Dictation for `model` has stopped: a switch continues, a wedge gets one fresh
    /// start, ⌥Esc leaves dictation off, anything else is a failed start.
    private func ended(_ stopped: DictationService, model: String, wedged: Bool) {
        guard service === stopped else { return }
        let wasReady = runningModel == model
        // Dictation that ran for a while before wedging earns a fresh retry; only
        // back-to-back wedges give up.
        if let readySince, ProcessInfo.processInfo.systemUptime - readySince > 300 { mayRetry = true }
        readySince = nil
        service = nil
        childModel = nil
        readyTimeout?.cancel()
        readyTimeout = nil
        runningModel = nil
        overlay.hide()
        library?.setActiveModel(nil)
        if stopping {
            exitIfDone()
        } else if let replacement = nextModel {
            nextModel = nil
            start(replacement)
        } else if stoppedByUser {
            library?.setLoadingModel(nil)
            releaseGate()
        } else if wasReady, wedged, mayRetry {
            mayRetry = false
            start(model)
        } else {
            failedStart(model)
        }
        permissionChecklist?.serviceDidChange()
    }

    private func failedStart(_ model: String) {
        if var operation = pending {
            if !operation.recovering, let fallback = operation.fallback, fallback != model {
                operation.recovering = true
                pending = operation
                start(fallback)
                return
            }
            pending = nil
            operation.complete(false)
        }
        releaseGate()
        library?.setLoadingModel(nil)
        library?.refresh(error: "LocalVoice could not start \(modelName(model)). Click Use to try again.")
        if permissionChecklist?.isPresented != true { showModels() }
        permissionChecklist?.serviceDidChange()
    }

    func quit() {
        guard !stopping else { return }
        stopping = true
        settingsObserver.map(NotificationCenter.default.removeObserver)
        settingsObserver = nil
        // Two things must have let go before the app exits: dictation (its helpers) and
        // the model store (a download's staging directory). Neither waits on the other.
        libraryStopped = library == nil
        library?.stop { [weak self] in
            self?.libraryStopped = true
            self?.exitIfDone()
        }
        if service != nil { stopService() }
        exitIfDone()
    }

    private func exitIfDone() {
        guard stopping, libraryStopped, service == nil else { return }
        exitCleanly()
    }

    private func exitCleanly() -> Never {
        releaseGate()
        close(instanceLock)
#if LOCALVOICE_DEV_BUILD
        exit(DevPipelineTest.exitStatus.value)
#else
        exit(0)
#endif
    }
}

@MainActor
private func runManagedService(config: [String: String], arguments: [String]) -> Never {
    // Check in with LaunchServices first: the old copy's openApplication completion (and
    // with it the old copy's exit, which frees the lock) waits for this.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    var instance: ManagedService?
    // Opened again right after a quit mid-setup, the old copy may still be
    // stopping its service; wait for its lock instead of exiting (setup stamp only).
    let deadline = Date().addingTimeInterval(12)
    while instance == nil {
        do {
            instance = try ManagedService(config: config, arguments: arguments)
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            guard PermissionLedger.standard.resumeIsFresh, Date() < deadline else { exit(0) }
            usleep(100_000)
        } catch {
            fail("Could not create service state: \(error.localizedDescription)", code: 74)
        }
    }
    guard let managed = instance else { exit(0) }
    app.delegate = managed
    let signals = [SIGTERM, SIGINT, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { managed.quit() }
        source.resume()
        return source
    }
    managed.begin()
    withExtendedLifetime(signals) { app.run() }
    exit(0)
}

// MARK: - Entry

enum LocalVoiceLauncher {
    @MainActor
    static func run() {
        let config = loadConfig()
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--setup") {
            runManagedSetup()
        } else {
            runManagedService(config: config, arguments: arguments)
        }
    }
}

#if PERMISSIONS_PREVIEW
// Renders the permission window offscreen. Nothing here reads or changes real permissions:
//   PERMISSIONS_PREVIEW_SCENARIO = fresh | resumed | waiting | attention | oldentry | restricted |
//                                  complete | complete-model | panel | panel-success | handoff
//   PERMISSIONS_PREVIEW_SNAPSHOT = <path without .png>   (omit to keep the window open)
//   PERMISSIONS_PREVIEW_APPEARANCE = light | dark
@MainActor
private final class PreviewPermissionProbe: PermissionProbe {
    var snapshot: PermissionSnapshot
    init(_ snapshot: PermissionSnapshot) { self.snapshot = snapshot }
    func read() -> PermissionSnapshot { snapshot }
}

@MainActor
private extension ManagedService {
    func checkPermissionHandoff(using probe: PreviewPermissionProbe) {
        let app = NSApplication.shared
        begin()
        guard let checklist = permissionChecklist, let permissionWindow = checklist.window else {
            preconditionFailure("Expected the Permissions window")
        }
        probe.snapshot.accessibility = true
        checklist.serviceDidChange()
        precondition(permissionWindow.isVisible && settingsWindow == nil,
                     "Granting permissions should leave the checklist open until the user continues")
        failedStart(Self.defaultModel)
        precondition(permissionWindow.isVisible && settingsWindow == nil,
                     "A model failure must not take over the Permissions window")
        permissionWindow.close()
        precondition(settingsWindow == nil && app.activationPolicy() == .accessory,
                     "Closing the checklist is not the same as continuing setup")

        setupPermissions()
        checklist.previewPressChooseModel()
        guard let models = settingsWindow, let split = models.contentViewController as? SettingsSplitViewController else {
            preconditionFailure("Choose Model should open Settings")
        }
        precondition(!permissionWindow.isVisible && models.isVisible && split.settings.page == .models,
                     "Choose Model should take the user from Permissions to Models")
        precondition(app.activationPolicy() == .regular,
                     "LocalVoice should stay in the Dock and app switcher during the handoff")
        setupPermissions()
        models.close()
        precondition(permissionWindow.isVisible && app.activationPolicy() == .regular,
                     "Closing Models must not hide an open Permissions window")
        permissionWindow.close()
        precondition(app.activationPolicy() == .accessory,
                     "LocalVoice should go back to the menu bar when setup windows are closed")

        SelectedModel.save(Self.defaultModel, in: settingsStore)
        showSettings(.general)
        precondition(app.activationPolicy() == .regular && models.isVisible,
                     "Opening ordinary Settings should put LocalVoice in the Dock")

        presentReady(Self.defaultModel)
        guard let ready = readyWindow else { preconditionFailure("Expected the Ready window") }
        ready.previewPressStartDictating()
        precondition(readyWindow == nil && models.isVisible && app.activationPolicy() == .regular,
                     "Start Dictating should leave the Settings window and Dock entry available")

        // A hidden window still counts as open. Reopening from the Dock restores its page.
        models.orderOut(nil)
        precondition(app.activationPolicy() == .regular, "Hiding Settings should not remove the Dock entry")
        _ = applicationShouldHandleReopen(app, hasVisibleWindows: false)
        precondition(models.isVisible && split.settings.page == .general,
                     "Reopening should return to the same Settings page")
        models.close()
        precondition(app.activationPolicy() == .accessory,
                     "Closing the last window should return LocalVoice to the menu bar")

        presentReady(Self.defaultModel)
        guard let ready = readyWindow else { preconditionFailure("Expected the Ready window") }
        precondition(ready.window?.isVisible == true && app.activationPolicy() == .regular,
                     "The Ready window should be reachable even without Settings")
        ready.previewPressOpenSettings()
        precondition(readyWindow == nil && models.isVisible && app.activationPolicy() == .regular,
                     "Open Settings should preserve the Dock entry across the handoff")
        models.close()
        precondition(app.activationPolicy() == .accessory)
    }
}

@MainActor
private enum PermissionPreview {
    static func run() {
        let environment = ProcessInfo.processInfo.environment
        let scenario = environment["PERMISSIONS_PREVIEW_SCENARIO"] ?? "fresh"
        let app = NSApplication.shared
        if scenario == "handoff" {
            precondition(environment["LOCALVOICE_DATA_DIR"]?.isEmpty == false &&
                         environment["LOCALVOICE_MODELS_DIR"]?.isEmpty == false, "Use scratch data and model directories")
            let suite = "localvoice.permissions.handoff.\(UUID().uuidString)"
            guard let store = UserDefaults(suiteName: suite) else { exit(1) }
            settingsStore = store
            app.setActivationPolicy(.accessory)
            let probe = PreviewPermissionProbe(PermissionSnapshot(microphone: .granted, accessibility: false))
            guard let service = try? ManagedService(config: [:], arguments: [], permissionProbe: probe) else { exit(1) }
            app.delegate = service
            service.checkPermissionHandoff(using: probe)
            store.removePersistentDomain(forName: suite)
            print("Permissions handoff smoke: ok")
            return
        }
        app.setActivationPolicy(.regular)
        if let appearance = environment["PERMISSIONS_PREVIEW_APPEARANCE"] {
            app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        let none = PermissionSnapshot(microphone: .undetermined, accessibility: false)
        var snapshot = none
        switch scenario {
        case "resumed", "waiting", "attention", "panel":
            snapshot.microphone = .granted
        case "panel-success":
            snapshot.microphone = .granted
            snapshot.accessibility = true
        case "oldentry":
            snapshot.microphone = .denied
        case "restricted":
            snapshot.microphone = .restricted
        case "complete", "complete-model":
            snapshot = PermissionSnapshot(microphone: .granted, accessibility: true)
        default:
            break
        }
        if scenario.hasPrefix("ready") {
            let ready = ReadyWindowController(modelName: "Whisper Large V3 Turbo", menuBar: true,
                                              still: scenario == "ready-still")
            ready.present(activate: true)
            if let path = environment["PERMISSIONS_PREVIEW_SNAPSHOT"] {
                let delay = Double(environment["PERMISSIONS_PREVIEW_DELAY"] ?? "") ?? 1.0
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    // Render the layer tree as it is on screen right now (mid-animation).
                    guard let view = ready.window?.contentView, let layer = view.layer else { exit(1) }
                    let scale = ready.window?.backingScaleFactor ?? 2
                    let size = view.bounds.size
                    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                                     pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                          let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
                    rep.size = size
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    ready.window?.effectiveAppearance.performAsCurrentDrawingAppearance {
                        NSColor.windowBackgroundColor.setFill()
                        NSRect(origin: .zero, size: size).fill()
                    }
                    context.cgContext.scaleBy(x: scale, y: scale)
                    (layer.presentation() ?? layer).render(in: context.cgContext)
                    NSGraphicsContext.restoreGraphicsState()
                    let data = rep.representation(using: .png, properties: [:])
                    exit((try? data?.write(to: URL(fileURLWithPath: "\(path).png"))) == nil ? 1 : 0)
                }
            }
            withExtendedLifetime(ready) { app.run() }
            return
        }
        let ledger = PermissionLedger(store: UserDefaults(suiteName: "localvoice.permissions.preview") ?? .standard)
        ledger.store.removePersistentDomain(forName: "localvoice.permissions.preview")
        if scenario == "oldentry" {
            for kind in PermissionKind.allCases { ledger.setGrantedBy(kind, "earlier-build") }
        }
        let checklist = PermissionChecklist(probe: PreviewPermissionProbe(snapshot),
                                            identity: BuildIdentity(cdhash: "preview", isAdhoc: true),
                                            ledger: ledger)
        if scenario == "complete" { checklist.serviceState = { .ready } }
        if scenario == "complete-model" { checklist.serviceState = { .needsModel } }
        checklist.previewConfigure(scenario)
        checklist.present()
        let panel = checklist.previewGuide(scenario)
        if let path = environment["PERMISSIONS_PREVIEW_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard let window = panel ?? checklist.window, let frameView = window.contentView?.superview
                else { exit(1) }
                frameView.layoutSubtreeIfNeeded()
                let bounds = frameView.bounds
                guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { exit(1) }
                frameView.cacheDisplay(in: bounds, to: rep)
                let data = rep.representation(using: .png, properties: [:])
                exit((try? data?.write(to: URL(fileURLWithPath: "\(path).png"))) == nil ? 1 : 0)
            }
        }
        withExtendedLifetime(checklist) { app.run() }
    }
}
#endif

#if SETTINGS_PREVIEW
// Renders the Settings window without launching LocalVoice or opening the microphone:
//   SETTINGS_PREVIEW_SNAPSHOT = <path without .png>   (omit to keep the window open)
//   SETTINGS_PREVIEW_APPEARANCE = light | dark   (overrides the stored Appearance setting)
//   SETTINGS_PREVIEW_SCENARIO = off | pending | denied | allowed   (the Pause Media line)
//   SETTINGS_PREVIEW_STATUS = ready | loading | permissions | off  (the sidebar's state line)
//   SETTINGS_PREVIEW_PAGE = general | dictation | recording | models
//   SETTINGS_PREVIEW_MODEL = <model id in use>   (e.g. parakeet-ultra; the demo library's models)
//   SETTINGS_PREVIEW_UPDATES = auto | off | available | none   (the Updates row; none hides it)
//   SETTINGS_PREVIEW_ICON = <image for the header>    (the preview has no app bundle)
//   SETTINGS_PREVIEW_RECORDER = 1   (renders the shortcut recorder popover instead of the window)
//   SETTINGS_PREVIEW_PRESS = <shortcut, e.g. shift+d>  (what the recorder shows after that press)
//   SETTINGS_PREVIEW_SETTINGS = <JSON object of settings to start from, e.g. {"sounds":"off"}>
// The preview keeps its settings in a scratch defaults suite, emptied at every start, so
// it never reads or writes the app's own.
// Controls draw their inactive look in a window that is not key, and the snapshot never
// shows its window. Claiming key status gives the picture the colours a user sees.
private final class SettingsPreviewWindow: NSWindow {
    var claimsKey = false
    override var isKeyWindow: Bool { claimsKey || super.isKeyWindow }
    override var isMainWindow: Bool { claimsKey || super.isMainWindow }
    // AppKit asks the window this, not isKeyWindow, when it picks a control's colours.
    @objc(hasKeyAppearance) var previewKeyAppearance: Bool { claimsKey }
}

@MainActor
private enum SettingsPreview {
    static func run() {
        let suite = "com.localvoice.settings-preview"
        guard let store = UserDefaults(suiteName: suite) else {
            FileHandle.standardError.write(Data("Settings preview: could not open its defaults suite.\n".utf8))
            exit(2)
        }
        store.removePersistentDomain(forName: suite)
        settingsStore = store
        let environment = ProcessInfo.processInfo.environment
        if let raw = environment["SETTINGS_PREVIEW_SETTINGS"] {
            guard let seed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: String] else {
                FileHandle.standardError.write(Data("Settings preview: SETTINGS_PREVIEW_SETTINGS is not a JSON object of strings.\n".utf8))
                exit(2)
            }
            writeSettings(seed.map { ($0.key, $0.value) })
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        // The stored Appearance decides, as in the app, also when it is changed in the
        // open window; SETTINGS_PREVIEW_APPEARANCE overrides it for a snapshot.
        applyTheme()
        _ = NotificationCenter.default.addObserver(
            forName: .localVoiceSettingsChanged, object: nil, queue: .main
        ) { note in
            let keys = note.object as? [String] ?? []
            MainActor.assumeIsolated {
                if keys.contains(PillTheme.key) || keys.contains(PillTheme.opacityKey) { applyTheme() }
            }
        }
        if let appearance = environment["SETTINGS_PREVIEW_APPEARANCE"] {
            app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        } else {
            applyAppearance()
            // Never removed: the preview lives until its process ends.
            _ = NotificationCenter.default.addObserver(
                forName: .localVoiceSettingsChanged, object: nil, queue: .main
            ) { note in
                let keys = note.object as? [String] ?? []
                MainActor.assumeIsolated {
                    if keys.contains(AppAppearance.key) { applyAppearance() }
                }
            }
        }
        if let icon = environment["SETTINGS_PREVIEW_ICON"].flatMap({ NSImage(contentsOfFile: $0) }) {
            app.applicationIconImage = icon
        }
        let backend = DemoModelLibraryBackend(active: environment["SETTINGS_PREVIEW_MODEL"])
        let active = backend.models.first { if case .active = $0.state { true } else { false } }
        let status: SettingsStatus
        switch environment["SETTINGS_PREVIEW_STATUS"] ?? "ready" {
        case "loading": status = SettingsStatus(text: "Loading \(active?.name ?? "Whisper")…", level: .busy)
        case "permissions": status = SettingsStatus(text: "Waiting for permissions", level: .attention)
        case "off": status = SettingsStatus(text: "Dictation is off", level: .off)
        default: status = SettingsStatus(text: "\(active?.name ?? "Whisper") · Ready", level: .ready)
        }
        let controller = SettingsViewController()
        controller.status = { status }
        controller.models = ModelLibraryViewController(
            backend: backend, notice: "Models run locally. Demo only: actions are simulated.",
            readLanguage: { _ in .auto }, saveLanguage: { _, _ in true }, embedded: true,
            top: SettingsMetrics.top)
        controller.modelEntries = { backend.models }
        controller.selectedModel = {
            backend.models.first { if case .active = $0.state { true } else { false } }?.id
        }
        let updates = environment["SETTINGS_PREVIEW_UPDATES"] ?? "auto"
        if updates != "none" {
            controller.updates = SettingsUpdates(
                started: { true }, available: { updates == "available" ? "1.4.1" : nil },
                automatic: { updates != "off" }, setAutomatic: { _ in }, check: {})
        }
        if environment["SETTINGS_PREVIEW_RECORDER"] != nil {
            let recorder = ShortcutRecorderViewController(current: DictationShortcut.current())
            if let press = Shortcut(config: environment["SETTINGS_PREVIEW_PRESS"]) { recorder.previewPress(press) }
            let window = SettingsPreviewWindow(contentViewController: recorder)
            window.claimsKey = true
            snapshot(window, to: environment["SETTINGS_PREVIEW_SNAPSHOT"] ?? "recorder")
            withExtendedLifetime((recorder, window)) { app.run() }
            return
        }
        let split = SettingsSplitViewController(settings: controller)
        let window = SettingsPreviewWindow(contentViewController: split)
        window.claimsKey = environment["SETTINGS_PREVIEW_SNAPSHOT"] != nil
        split.configure(window)
        if let name = environment["SETTINGS_PREVIEW_PAGE"],
           let page = SettingsPage.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) {
            split.show(page)
        }
        controller.previewPauseNote(environment["SETTINGS_PREVIEW_SCENARIO"] ?? "off")
        split.fitWindow()
        window.center()
        if let path = environment["SETTINGS_PREVIEW_SNAPSHOT"] {
            snapshot(window, to: path)
        } else {
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
        }
        withExtendedLifetime((backend, split, window)) { app.run() }
    }

    /// Offscreen: the window is never ordered in.
    private static func snapshot(_ window: NSWindow, to path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let frameView = window.contentView?.superview else { exit(1) }
            frameView.layoutSubtreeIfNeeded()
            let bounds = frameView.bounds
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { exit(1) }
            frameView.cacheDisplay(in: bounds, to: rep)
            let data = rep.representation(using: .png, properties: [:])
            exit((try? data?.write(to: URL(fileURLWithPath: "\(path).png"))) == nil ? 1 : 0)
        }
    }
}
#endif

#if SETTINGS_PREVIEW
@main
struct SettingsPreviewMain {
    @MainActor
    static func main() { SettingsPreview.run() }
}
#elseif PERMISSIONS_PREVIEW
@main
struct PermissionPreviewMain {
    @MainActor
    static func main() { PermissionPreview.run() }
}
#else
@main
struct LocalVoiceMain {
    @MainActor
    static func main() { LocalVoiceLauncher.run() }
}
#endif
