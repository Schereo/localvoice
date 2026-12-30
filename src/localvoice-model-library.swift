import AppKit

struct ModelLibraryEntry {
    enum State {
        // Download progress is a fraction from 0 to 1.
        case notInstalled, downloading(Double), installed, loading, active, unavailable(String)
    }

    let id: String
    let name: String
    let size: String
    let source: String
    var state: State
    var removable = true
    // Total download size, for "71 of 886 MB" while downloading.
    var bytes: Int64? = nil
    var replacesActiveOfflineModel = false
}

enum DictationLanguage: String, CaseIterable {
    case auto, de, en

    var title: String {
        switch self {
        case .auto: "Detect Automatically"
        case .de: "Deutsch"
        case .en: "English"
        }
    }

    static func canSelect(for model: String) -> Bool {
        ["whisper-turbo", "whisper-turbo-q5", "nemotron-unified-0.6b", "nemotron-unified-streaming",
         "qwen3-asr-1.7b"].contains(model)
    }
}

/// The models that read the `vocabulary` list: Whisper as its initial prompt, Qwen3-ASR as
/// its context, Parakeet by favouring its words while decoding. Nemotron ignores it.
enum DictationVocabulary {
    static let models: Set<String> = ["whisper-turbo", "whisper-turbo-q5", "qwen3-asr-1.7b",
                                      "parakeet-ultra", "parakeet-redux"]

    static func isSupported(by model: String) -> Bool { models.contains(model) }
}

// What the library says about a model beyond the store's catalog: who made it, when it
// came out, what sets it apart, and how often it gets words wrong in each language.
//
// Error rates are word error rates in percent from the Hugging Face Open ASR Leaderboard
// (v1.17, November 2026): German is the mean of FLEURS and Common Voice, English the
// leaderboard's English average. Models it does not list are estimated from their
// makers' comparison with a listed model, and say so.
private struct ModelLibraryDetails {
    struct Accuracy {
        let errorRate: Double
        // nil: measured on the leaderboard; otherwise what the estimate is based on.
        let estimate: String?
    }

    let maker: String
    // Month and year the model weights were published.
    let released: String
    let summary: String
    let german: Accuracy?
    let english: Accuracy?

    static func of(_ id: String) -> ModelLibraryDetails {
        switch id {
        case "whisper-turbo":
            ModelLibraryDetails(maker: "OpenAI", released: "Oct 2024",
                                summary: "8-bit, as accurate as full precision. Runs on the GPU.",
                                german: .init(errorRate: 6.12, estimate: "the full-precision model"),
                                english: .init(errorRate: 8.75, estimate: "the full-precision model"))
        case "whisper-turbo-q5":
            ModelLibraryDetails(maker: "OpenAI", released: "Oct 2024",
                                summary: "5-bit version of Whisper Large V3 Turbo. The smallest download.",
                                german: .init(errorRate: 6.12, estimate: "the full-precision model"),
                                english: .init(errorRate: 8.75, estimate: "the full-precision model"))
        case "parakeet-ultra":
            ModelLibraryDetails(maker: "Moondream", released: "Sep 2026",
                                summary: "NVIDIA Parakeet, retrained. Recognizes the language by itself.",
                                german: .init(errorRate: 3.78, estimate: nil),
                                english: .init(errorRate: 6.56, estimate: nil))
        case "parakeet-redux":
            ModelLibraryDetails(maker: "Moondream", released: "Sep 2026",
                                summary: "The smallest Parakeet download. Recognizes the language by itself.",
                                german: .init(errorRate: 5.41, estimate: "Moondream's comparison with Parakeet V3"),
                                english: .init(errorRate: 7.37, estimate: "Moondream's comparison with Parakeet V3"))
        case "nemotron-unified-0.6b":
            ModelLibraryDetails(maker: "NVIDIA", released: "Oct 2026", summary: "Runs on the Neural Engine. Fast.",
                                german: .init(errorRate: 4.06, estimate: "NVIDIA's comparison with Parakeet V3"),
                                english: .init(errorRate: 6.68, estimate: "NVIDIA's comparison with Parakeet V3"))
        case "nemotron-unified-streaming":
            // The same model as nemotron-unified-0.6b with its streaming encoder; NVIDIA
            // publishes one set of error rates for it.
            ModelLibraryDetails(maker: "NVIDIA", released: "Oct 2026",
                                summary: "Native streaming on the Neural Engine. Supports live text in editable fields.",
                                german: .init(errorRate: 4.06, estimate: "NVIDIA's comparison with Parakeet V3"),
                                english: .init(errorRate: 6.68, estimate: "NVIDIA's comparison with Parakeet V3"))
        case "qwen3-asr-1.7b":
            ModelLibraryDetails(maker: "Alibaba", released: "Jan 2026", summary: "Runs on the GPU.",
                                german: .init(errorRate: 3.88, estimate: nil),
                                english: .init(errorRate: 6.15, estimate: nil))
        default:
            ModelLibraryDetails(maker: "", released: "", summary: "", german: nil, english: nil)
        }
    }

    static let ratedIDs = [
        "whisper-turbo", "whisper-turbo-q5", "parakeet-ultra", "parakeet-redux",
        "nemotron-unified-0.6b", "nemotron-unified-streaming", "qwen3-asr-1.7b",
    ]

    /// One to five dots against the most accurate model the library offers for that
    /// language: each dot less is about a fifth more errors. Smaller gaps don't show,
    /// because a leaderboard average can't tell them apart in everyday dictation.
    static func dots(_ accuracy: Accuracy?, best: Double) -> Int? {
        guard let accuracy, accuracy.errorRate > 0, best > 0 else { return nil }
        let steps = (log(accuracy.errorRate / best) / log(1.2)).rounded()
        return Int(min(max(5 - steps, 1), 5))
    }

    static let bestGerman = ratedIDs.compactMap { of($0).german?.errorRate }.min() ?? 0
    static let bestEnglish = ratedIDs.compactMap { of($0).english?.errorRate }.min() ?? 0

    var germanDots: Int? { Self.dots(german, best: Self.bestGerman) }
    var englishDots: Int? { Self.dots(english, best: Self.bestEnglish) }

    var byline: String {
        [maker, released].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func describe(_ accuracy: Accuracy?, language: String) -> String? {
        guard let accuracy else { return nil }
        let rate = accuracy.errorRate.formatted(.number.precision(.fractionLength(1)))
        if let estimate = accuracy.estimate {
            return "\(language): about \(rate) % of words wrong, estimated from \(estimate)."
        }
        return "\(language): \(rate) % of words wrong on the Open ASR Leaderboard (November 2026)."
    }
}

private final class ModelLibraryDocument: NSView {
    override var isFlipped: Bool { true }
}

enum ModelLibraryAction {
    case download, cancel, use, remove
}

@MainActor
protocol ModelLibraryBackend: AnyObject {
    var models: [ModelLibraryEntry] { get }
    var message: String? { get }
    // Publish the new snapshot before calling this on the main actor.
    var onChange: (() -> Void)? { get set }
    func allows(_ action: ModelLibraryAction, modelID: String) -> Bool
    func perform(_ action: ModelLibraryAction, modelID: String)
}

extension ModelLibraryBackend {
    var message: String? { nil }
    func allows(_ action: ModelLibraryAction, modelID: String) -> Bool { true }
}

// Layout shared by the header and every row, so the columns line up.
private enum ModelLibraryMetrics {
    static let inset: CGFloat = 20
    static let ratingWidth: CGFloat = 56
    static let ratingGap: CGFloat = 12
    static let sizeWidth: CGFloat = 72
    static let actionWidth: CGFloat = 132
    static let buttonWidth: CGFloat = 104
    static let gap: CGFloat = 16
    static let headerHeight: CGFloat = 38
    static let rowHeight: CGFloat = 58
    static let cornerRadius: CGFloat = 12
}

// Layer-backed views that pick their colours up again when the appearance changes.
// Shared with the permission window in the launcher.
class ModelLibraryLayerView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.backgroundColor = fill?.cgColor
        layer.borderColor = stroke?.cgColor
        layer.borderWidth = stroke == nil ? 0 : 1
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.masksToBounds = radius > 0
    }
}

final class ModelLibrarySeparator: ModelLibraryLayerView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = .separatorColor
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
}

/// Five dots, the filled ones counting from the left. Draws in the current appearance.
final class ModelLibraryRating: NSView {
    static let count = 5
    private static let diameter: CGFloat = 7
    private static let spacing: CGFloat = 4

    var value: Int? {
        didSet {
            isHidden = value == nil
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let count = CGFloat(Self.count)
        return NSSize(width: count * Self.diameter + (count - 1) * Self.spacing, height: Self.diameter)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let value else { return }
        let d = Self.diameter
        let y = ((bounds.height - d) / 2).rounded()
        for index in 0..<Self.count {
            let dot = NSRect(x: CGFloat(index) * (d + Self.spacing), y: y, width: d, height: d)
            (index < value ? NSColor.labelColor : NSColor.quaternaryLabelColor).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }
}

extension NSColor {
    static let modelLibraryCard = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 1, alpha: 1)
    }
    static let modelLibraryReady = NSColor(name: nil) { appearance in
        NSColor.systemGreen.withAlphaComponent(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.16 : 0.10)
    }
    static let modelLibraryReadyStroke = NSColor(name: nil) { appearance in
        NSColor.systemGreen.withAlphaComponent(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.35 : 0.30)
    }
    static let modelLibraryHighlight = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.035)
    }
}

@MainActor
func modelLibraryLabel(_ text: String = "", size: CGFloat, weight: NSFont.Weight = .regular,
                               color: NSColor = .labelColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.translatesAutoresizingMaskIntoConstraints = false
    return label
}

@MainActor
final class ModelLibraryViewController: NSViewController {
    private let backend: any ModelLibraryBackend
    private let notice: String?
    private let readLanguage: ((String) -> DictationLanguage)?
    private let saveLanguage: ((String, DictationLanguage) -> Bool)?
    private let rows = NSStackView()
    private let content = NSStackView()
    private let heading = modelLibraryLabel("Speech Recognition Model", size: 17, weight: .semibold)
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let languageFooter = NSView()
    private let languageNote = modelLibraryLabel(size: 12, color: .secondaryLabelColor)
    private let languagePopUp = NSPopUpButton()
    private var languageModel: String?
    private var modelIDs: [String] = []
    private let readyDetail: (() -> String?)?
    private let readyBanner = ModelLibraryLayerView()
    private let readyText = NSTextField(wrappingLabelWithString: "")
    // The active model as of the last refresh with a loaded catalog; nil until then.
    private var lastActive: String??
    // A page of another window (Settings): that window owns its size, and the margins match its pages.
    private let embedded: Bool
    private let top: CGFloat
    /// Called after every refresh, for views elsewhere that depend on the models.
    var onRefresh: (() -> Void)?

    init(backend: any ModelLibraryBackend, notice: String? = nil,
         readLanguage: ((String) -> DictationLanguage)? = nil,
         saveLanguage: ((String, DictationLanguage) -> Bool)? = nil,
         readyDetail: (() -> String?)? = nil, embedded: Bool = false, top: CGFloat = 24) {
        self.backend = backend
        self.notice = notice
        self.readLanguage = readLanguage
        self.saveLanguage = saveLanguage
        self.readyDetail = readyDetail
        self.embedded = embedded
        self.top = top
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let M = ModelLibraryMetrics.self
        heading.setAccessibilityRole(.staticText)

        // The subtitle shows the notice, or the library's current message in its
        // place, so progress and errors stay in view above the table.
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.addArrangedSubview(heading)
        subtitle.font = .systemFont(ofSize: 12)
        content.addArrangedSubview(subtitle)
        subtitle.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        let card = ModelLibraryLayerView()
        card.fill = .modelLibraryCard
        card.stroke = .separatorColor
        card.radius = M.cornerRadius
        card.translatesAutoresizingMaskIntoConstraints = false

        let header = makeHeader()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        buildLanguageFooter()

        let cardStack = NSStackView(views: [header, ModelLibrarySeparator(), rows, languageFooter])
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)
        for view in cardStack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        buildReadyBanner()
        content.addArrangedSubview(readyBanner)
        readyBanner.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        content.addArrangedSubview(card)
        content.setCustomSpacing(16, after: subtitle)
        content.setCustomSpacing(12, after: readyBanner)
        card.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        content.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let container = ModelLibraryDocument()
        scroll.documentView = container
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        let margin: CGFloat = embedded ? 24 : 28
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            container.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: top),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: margin),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -margin),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
        ])
        view = scroll
        refresh()
        backend.onChange = { [weak self] in self?.refresh() }
    }

    // Window content size that shows every row without scrolling. The store lists
    // every catalog model, available or not, so pass the count it returns.
    static func preferredSize(modelCount: Int, top: CGFloat = 24) -> NSSize {
        let M = ModelLibraryMetrics.self
        let card = M.headerHeight + 1 + CGFloat(modelCount) * M.rowHeight + 66
        return NSSize(width: 760, height: (top + 22 + 4 + 16 + 16 + card + 24).rounded())
    }

    // Shown once a model has finished loading: how to dictate, and where Settings are.
    private func buildReadyBanner() {
        readyBanner.fill = .modelLibraryReady
        readyBanner.stroke = .modelLibraryReadyStroke
        readyBanner.radius = 10
        readyBanner.translatesAutoresizingMaskIntoConstraints = false
        readyBanner.isHidden = true
        let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill",
                                              accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        icon.contentTintColor = .systemGreen
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = modelLibraryLabel("Ready to dictate", size: 13, weight: .semibold)
        readyText.font = .systemFont(ofSize: 12)
        readyText.textColor = .secondaryLabelColor
        readyText.maximumNumberOfLines = 3
        let text = NSStackView(views: [title, readyText])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false
        let dismiss = NSButton(title: "Got It", target: self, action: #selector(dismissReady))
        dismiss.bezelStyle = .push
        dismiss.controlSize = .small
        dismiss.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        for view in [icon, text, dismiss] { readyBanner.addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: readyBanner.leadingAnchor, constant: 16),
            icon.topAnchor.constraint(equalTo: text.topAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            text.topAnchor.constraint(equalTo: readyBanner.topAnchor, constant: 12),
            text.bottomAnchor.constraint(equalTo: readyBanner.bottomAnchor, constant: -12),
            text.trailingAnchor.constraint(lessThanOrEqualTo: dismiss.leadingAnchor, constant: -16),
            readyText.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            dismiss.trailingAnchor.constraint(equalTo: readyBanner.trailingAnchor, constant: -16),
            dismiss.centerYAnchor.constraint(equalTo: readyBanner.centerYAnchor),
        ])
        readyBanner.setAccessibilityElement(true)
        readyBanner.setAccessibilityRole(.group)
    }

    private func showReady(_ model: ModelLibraryEntry) {
        guard let provider = readyDetail, let detail = provider() else { return }
        readyText.stringValue = detail
        readyBanner.setAccessibilityLabel("Ready to dictate with \(model.name). \(detail)")
        let wasHidden = readyBanner.isHidden
        readyBanner.isHidden = false
        if wasHidden { fitWindow(modelCount: modelIDs.count) }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(model.name) is ready. \(detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func hideReady() {
        guard !readyBanner.isHidden else { return }
        readyBanner.isHidden = true
        fitWindow(modelCount: modelIDs.count)
    }

    @objc private func dismissReady() { hideReady() }

    private func makeHeader() -> NSView {
        let M = ModelLibraryMetrics.self
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let model = modelLibraryLabel("Model", size: 12, color: .secondaryLabelColor)
        let german = modelLibraryLabel("German", size: 12, color: .secondaryLabelColor)
        let english = modelLibraryLabel("English", size: 12, color: .secondaryLabelColor)
        let size = modelLibraryLabel("Size", size: 12, color: .secondaryLabelColor)
        size.alignment = .right
        let scale = "How accurately the model transcribes %@ speech: more dots, fewer wrong words. "
            + "Each dot less is about a fifth more errors than the best model here. "
            + "Point at a rating for its error rate and source."
        german.toolTip = String(format: scale, "German")
        english.toolTip = String(format: scale, "English")
        for label in [model, german, english, size] { header.addSubview(label) }
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: M.headerHeight),
            model.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: M.inset),
            model.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            size.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -(M.inset + M.actionWidth + M.gap)),
            size.widthAnchor.constraint(equalToConstant: M.sizeWidth),
            size.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            english.trailingAnchor.constraint(equalTo: size.leadingAnchor, constant: -M.gap),
            english.widthAnchor.constraint(equalToConstant: M.ratingWidth),
            english.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            german.trailingAnchor.constraint(equalTo: english.leadingAnchor, constant: -M.ratingGap),
            german.widthAnchor.constraint(equalToConstant: M.ratingWidth),
            german.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        return header
    }

    private func buildLanguageFooter() {
        let M = ModelLibraryMetrics.self
        languageFooter.translatesAutoresizingMaskIntoConstraints = false
        let rule = ModelLibrarySeparator()
        let title = modelLibraryLabel("Language", size: 13, weight: .medium)
        languageNote.lineBreakMode = .byWordWrapping
        languageNote.maximumNumberOfLines = 2
        languageNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        languagePopUp.addItems(withTitles: DictationLanguage.allCases.map(\.title))
        languagePopUp.target = self
        languagePopUp.action = #selector(selectLanguage)
        languagePopUp.translatesAutoresizingMaskIntoConstraints = false
        for view in [rule, title, languageNote, languagePopUp] { languageFooter.addSubview(view) }
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: languageFooter.topAnchor),
            rule.leadingAnchor.constraint(equalTo: languageFooter.leadingAnchor, constant: M.inset),
            rule.trailingAnchor.constraint(equalTo: languageFooter.trailingAnchor, constant: -M.inset),
            title.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: languageFooter.leadingAnchor, constant: M.inset),
            languageNote.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            languageNote.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            languageNote.trailingAnchor.constraint(lessThanOrEqualTo: languagePopUp.leadingAnchor, constant: -M.gap),
            languageNote.bottomAnchor.constraint(equalTo: languageFooter.bottomAnchor, constant: -16),
            languagePopUp.trailingAnchor.constraint(equalTo: languageFooter.trailingAnchor, constant: -M.inset),
            languagePopUp.centerYAnchor.constraint(equalTo: languageFooter.centerYAnchor, constant: 1),
            languagePopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    private func refresh() {
        let text = backend.message ?? notice
        subtitle.stringValue = text ?? ""
        subtitle.textColor = backend.message == nil ? .secondaryLabelColor : .labelColor
        subtitle.isHidden = text == nil
        content.setCustomSpacing(subtitle.isHidden ? 16 : 4, after: heading)
        let models = backend.models
        let ids = models.map(\.id)
        if ids.count != modelIDs.count { fitWindow(modelCount: ids.count) }
        if ids != modelIDs {
            for row in rows.arrangedSubviews {
                rows.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
            for (index, model) in models.enumerated() {
                let row = ModelLibraryRow(separator: index > 0) { [weak self] action in
                    self?.backend.perform(action, modelID: model.id)
                }
                rows.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            }
            modelIDs = ids
        }
        for (view, model) in zip(rows.arrangedSubviews, models) {
            (view as? ModelLibraryRow)?.update(model) { action in
                backend.allows(action, modelID: model.id)
            }
        }
        updateLanguageFooter(models)

        // A model just finished loading (not one that was already running when the window opened).
        if !models.isEmpty {
            let active = models.first { if case .active = $0.state { true } else { false } }
            if let lastActive, let active, active.id != lastActive {
                showReady(active)
            } else if active == nil {
                hideReady()
            }
            lastActive = .some(active?.id)
        }
        onRefresh?()
    }

    // Grow or shrink the open window so every row stays visible; keep its width and top edge.
    private func fitWindow(modelCount: Int) {
        guard !embedded, let window = view.window, modelCount > 0 else { return }
        var size = Self.preferredSize(modelCount: modelCount)
        if !readyBanner.isHidden {
            readyBanner.layoutSubtreeIfNeeded()
            size.height += readyBanner.fittingSize.height + 12
        }
        let content = NSRect(origin: .zero, size: size)
        var frame = window.frame
        let height = window.frameRect(forContentRect: content).height
        frame.origin.y += frame.height - height
        frame.size.height = height
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    // The language belongs to the model in use, like the dictation it shapes.
    private func updateLanguageFooter(_ models: [ModelLibraryEntry]) {
        let active = models.first { if case .active = $0.state { true } else { false } }
        languageModel = active?.id
        languageFooter.isHidden = readLanguage == nil || active == nil
        guard let active, let readLanguage else { return }
        if DictationLanguage.canSelect(for: active.id) {
            languagePopUp.isEnabled = true
            languagePopUp.selectItem(withTitle: readLanguage(active.id).title)
            languageNote.stringValue = "The language you speak with \(active.name)."
        } else {
            languagePopUp.isEnabled = false
            languagePopUp.selectItem(withTitle: DictationLanguage.auto.title)
            languageNote.stringValue = "\(active.name) recognizes the language by itself."
        }
        languagePopUp.setAccessibilityLabel("Dictation language for \(active.name)")
    }

    @objc private func selectLanguage() {
        let index = languagePopUp.indexOfSelectedItem
        guard let model = languageModel, DictationLanguage.allCases.indices.contains(index) else { return }
        if saveLanguage?(model, DictationLanguage.allCases[index]) != true {
            refresh()
            if let window = view.window {
                let alert = NSAlert()
                alert.messageText = "Could not save the language preference."
                alert.beginSheetModal(for: window)
            }
        }
    }
}

@MainActor
private final class ModelLibraryRow: ModelLibraryLayerView {
    private let name = modelLibraryLabel(size: 13, weight: .medium)
    private let streamingBadge = ModelLibraryLayerView()
    // Maker and release month; download progress or why the model is unavailable in their place.
    private let byline = modelLibraryLabel(size: 12, color: .secondaryLabelColor)
    private let german = ModelLibraryRating()
    private let english = ModelLibraryRating()
    // Wider than the dots, so their tooltip shows without aiming at a 7 pt circle.
    private let germanCell = NSView()
    private let englishCell = NSView()
    private let size = modelLibraryLabel(size: 13, color: .secondaryLabelColor)
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let remove = NSButton()
    private let inUse = NSStackView()
    // Shown from "Use" until the service reports the model ready.
    private let loading = NSStackView()
    private let spinner = NSProgressIndicator()
    private let perform: (ModelLibraryAction) -> Void
    private var primaryAction: ModelLibraryAction?
    private var modelName = ""

    init(separator: Bool, perform: @escaping (ModelLibraryAction) -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        let M = ModelLibraryMetrics.self
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        byline.lineBreakMode = .byWordWrapping
        byline.maximumNumberOfLines = 2
        byline.cell?.truncatesLastVisibleLine = true
        for (cell, rating) in [(germanCell, german), (englishCell, english)] {
            cell.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(rating)
            NSLayoutConstraint.activate([
                rating.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                rating.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        size.alignment = .right
        size.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let sizeStack = NSStackView(views: [size])
        sizeStack.orientation = .vertical
        sizeStack.alignment = .trailing
        sizeStack.spacing = 1
        sizeStack.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        byline.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        primary.bezelStyle = .push
        primary.target = self
        primary.action = #selector(performPrimary)
        primary.translatesAutoresizingMaskIntoConstraints = false

        remove.bezelStyle = .accessoryBarAction
        remove.isBordered = false
        remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Remove")
        remove.contentTintColor = .tertiaryLabelColor
        remove.toolTip = "Remove the downloaded model"
        remove.target = self
        remove.action = #selector(performRemove)
        remove.translatesAutoresizingMaskIntoConstraints = false

        let check = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill",
                                               accessibilityDescription: nil) ?? NSImage())
        check.contentTintColor = .controlAccentColor
        check.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        let inUseLabel = modelLibraryLabel("In Use", size: 13, weight: .medium, color: .controlAccentColor)
        inUse.setViews([check, inUseLabel], in: .leading)
        inUse.spacing = 5
        inUse.alignment = .centerY
        inUse.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let loadingLabel = modelLibraryLabel("Loading…", size: 13, color: .secondaryLabelColor)
        loading.setViews([spinner, loadingLabel], in: .leading)
        loading.spacing = 6
        loading.alignment = .centerY
        loading.isHidden = true
        loading.translatesAutoresizingMaskIntoConstraints = false

        // A quiet grey tag: a capability, not a call to action.
        let badgeText = modelLibraryLabel("Streaming", size: 10, weight: .medium, color: .secondaryLabelColor)
        streamingBadge.fill = .quaternaryLabelColor
        streamingBadge.radius = 5
        streamingBadge.setAccessibilityElement(false)
        streamingBadge.addSubview(badgeText)
        NSLayoutConstraint.activate([
            badgeText.leadingAnchor.constraint(equalTo: streamingBadge.leadingAnchor, constant: 5),
            badgeText.trailingAnchor.constraint(equalTo: streamingBadge.trailingAnchor, constant: -5),
            badgeText.topAnchor.constraint(equalTo: streamingBadge.topAnchor, constant: 2),
            badgeText.bottomAnchor.constraint(equalTo: streamingBadge.bottomAnchor, constant: -2),
        ])
        let title = NSStackView(views: [name, streamingBadge])
        title.spacing = 6
        title.alignment = .centerY
        title.detachesHiddenViews = true
        let text = NSStackView(views: [title, byline])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false

        let rule = ModelLibrarySeparator()
        rule.isHidden = !separator
        for view in [rule, text, germanCell, englishCell, sizeStack, remove, primary, inUse, loading] { addSubview(view) }
        // Rows are rowHeight tall unless their text needs more.
        let height = heightAnchor.constraint(equalToConstant: M.rowHeight)
        height.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            height,
            heightAnchor.constraint(greaterThanOrEqualToConstant: M.rowHeight),
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),

            primary.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -M.inset),
            primary.centerYAnchor.constraint(equalTo: centerYAnchor),
            primary.widthAnchor.constraint(equalToConstant: M.buttonWidth),
            inUse.centerXAnchor.constraint(equalTo: primary.centerXAnchor),
            inUse.centerYAnchor.constraint(equalTo: centerYAnchor),
            loading.centerXAnchor.constraint(equalTo: primary.centerXAnchor),
            loading.centerYAnchor.constraint(equalTo: centerYAnchor),
            remove.trailingAnchor.constraint(equalTo: primary.leadingAnchor, constant: -6),
            remove.centerYAnchor.constraint(equalTo: centerYAnchor),

            sizeStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(M.inset + M.actionWidth + M.gap)),
            sizeStack.widthAnchor.constraint(equalToConstant: M.sizeWidth),
            sizeStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            size.widthAnchor.constraint(equalTo: sizeStack.widthAnchor),
            englishCell.trailingAnchor.constraint(equalTo: sizeStack.leadingAnchor, constant: -M.gap),
            englishCell.widthAnchor.constraint(equalToConstant: M.ratingWidth),
            englishCell.topAnchor.constraint(equalTo: topAnchor),
            englishCell.bottomAnchor.constraint(equalTo: bottomAnchor),
            germanCell.trailingAnchor.constraint(equalTo: englishCell.leadingAnchor, constant: -M.ratingGap),
            germanCell.widthAnchor.constraint(equalToConstant: M.ratingWidth),
            germanCell.topAnchor.constraint(equalTo: topAnchor),
            germanCell.bottomAnchor.constraint(equalTo: bottomAnchor),

            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: M.inset),
            text.trailingAnchor.constraint(lessThanOrEqualTo: germanCell.leadingAnchor, constant: -M.gap),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !remove.isHidden, remove.isEnabled else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Remove Download", action: #selector(performRemove), keyEquivalent: "").target = self
        return menu
    }

    func update(_ model: ModelLibraryEntry, allows: (ModelLibraryAction) -> Bool) {
        let details = ModelLibraryDetails.of(model.id)
        modelName = model.name
        name.stringValue = model.name
        streamingBadge.isHidden = model.id != "nemotron-unified-streaming"
        name.toolTip = [details.summary, model.source].filter { !$0.isEmpty }.joined(separator: "\n")
        byline.stringValue = details.byline.isEmpty ? model.source : details.byline
        byline.toolTip = model.source
        let germanText = ModelLibraryDetails.describe(details.german, language: "German")
        let englishText = ModelLibraryDetails.describe(details.english, language: "English")
        german.value = details.germanDots
        english.value = details.englishDots
        germanCell.toolTip = germanText
        englishCell.toolTip = englishText
        size.stringValue = model.size
        fill = nil
        alphaValue = 1
        let state: String

        switch model.state {
        case .notInstalled:
            show(.download, title: model.replacesActiveOfflineModel ? "Upgrade" : "Download")
            state = "Not downloaded"
        case let .downloading(fraction):
            let progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0
            byline.stringValue = downloadText(progress, bytes: model.bytes)
            fill = .modelLibraryHighlight
            show(.cancel, title: "Cancel")
            state = byline.stringValue
        case .installed:
            show(.use, title: "Use")
            state = "Downloaded"
        case .loading:
            show(nil, loading: true)
            state = "Loading"
        case .active:
            show(nil, inUse: true)
            state = "In use"
        case let .unavailable(reason):
            // The store may report this for an installed model too; offer no action.
            show(nil)
            // "Parakeet Redux requires macOS 15 …" sits right under the name: drop the repeat.
            let prefix = model.name + " requires "
            byline.stringValue = reason.hasPrefix(prefix) ? "Requires " + reason.dropFirst(prefix.count) : reason
            byline.toolTip = reason
            alphaValue = 0.45
            state = "Unavailable: \(reason)"
        }
        if model.replacesActiveOfflineModel {
            switch model.state {
            case .notInstalled, .installed: byline.stringValue = "Previous version in use"
            default: break
            }
        }
        primary.isEnabled = primaryAction.map(allows) ?? false
        remove.isHidden = primaryAction != .use || !model.removable
        remove.isEnabled = allows(.remove)
        remove.setAccessibilityLabel("Remove \(model.name)")
        var parts = [model.name, state]
        if !streamingBadge.isHidden { parts.append("Supports streaming") }
        if !details.byline.isEmpty { parts.append("\(details.maker), released \(details.released)") }
        if !details.summary.isEmpty { parts.append(details.summary) }
        for (language, dots) in [("German", details.germanDots), ("English", details.englishDots)] {
            if let dots { parts.append("\(language) accuracy \(dots) of \(ModelLibraryRating.count)") }
        }
        parts.append(model.size)
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    private func downloadText(_ fraction: Double, bytes: Int64?) -> String {
        let percent = Int((fraction * 100).rounded(.down))
        guard let bytes, bytes > 0 else { return "Downloading, \(percent) %" }
        let total = Double(bytes) / 1e6
        let done = (total * fraction).rounded(.down)
        if total >= 1000 {
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(2))
            return "Downloading, \((done / 1000).formatted(format)) of \((total / 1000).formatted(format)) GB (\(percent) %)"
        }
        return "Downloading, \(Int(done)) of \(Int(total.rounded())) MB (\(percent) %)"
    }

    private func show(_ action: ModelLibraryAction?, title: String = "", inUse showsInUse: Bool = false,
                      loading showsLoading: Bool = false) {
        primaryAction = action
        primary.title = title
        primary.setAccessibilityLabel("\(title) \(modelName)")
        primary.isHidden = action == nil
        inUse.isHidden = !showsInUse
        loading.isHidden = !showsLoading
        if showsLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    @objc private func performPrimary() {
        if let primaryAction { perform(primaryAction) }
    }

    @objc private func performRemove() {
        perform(.remove)
    }
}

/// What the Model Library needs from the model store (a fake in tests). Calls block;
/// the library makes them off the main thread, one at a time.
protocol ModelLibraryStore: Sendable {
    func status() -> [ModelStatus]
    func download(_ id: String, cancellation: ModelStoreCancellation,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) throws -> URL
    func remove(_ id: String) throws -> Bool
}

extension ModelStore: ModelLibraryStore {}

@MainActor
final class StoreModelLibraryBackend: ModelLibraryBackend {
    private enum Operation {
        case status(previousError: String?)
        case download(String)
        case cancel
        case remove
        case activate(UUID, String)
    }

    private enum Event: Sendable {
        case progress(Double)
        case finished(Bool, [ModelStatus]?)
    }

    private let store: any ModelLibraryStore
    // Store calls run here in order, so a status never overlaps the download it follows.
    private let work = DispatchQueue(label: "LocalVoice.ModelStore", qos: .userInitiated)
    private let activate: (String, @escaping (Bool) -> Void) -> Void
    private var selectedModel: String?
    private var loadingModel: String?
    private var selectionRevision = 0
    private var catalog: [ModelStatus] = []
    private var statusIsCurrent = false
    private var operation: Operation?
    private var cancellation: ModelStoreCancellation?
    private var fraction = 0.0
    private(set) var message: String?
    var onChange: (() -> Void)?

    init(store: any ModelLibraryStore, selectedModel: String?,
         activate: @escaping (String, @escaping (Bool) -> Void) -> Void) {
        self.store = store
        self.selectedModel = selectedModel
        self.activate = activate
    }

    var models: [ModelLibraryEntry] {
        // Keep resolving installations from the previous release, but offer
        // only the variant that can do both normal dictation and live output.
        catalog.filter { $0.id != "nemotron-unified-0.6b" }.map { record in
            let state: ModelLibraryEntry.State
            if let reason = record.availabilityReason {
                state = .unavailable(reason)
            } else if case let .download(id) = operation, id == record.id {
                state = .downloading(fraction)
            } else if record.state != .installed {
                state = .notInstalled
            } else if isLoading(record.id) {
                state = .loading
            } else {
                state = selectedModel == record.id ? .active : .installed
            }
            let capability = record.id.hasPrefix("parakeet-") ? " · Auto language" : ""
            return ModelLibraryEntry(id: record.id, name: record.name, size: Self.displaySize(record.bytes),
                                     source: "\(record.source)\(capability)", state: state,
                                     removable: record.removable, bytes: record.bytes,
                                     replacesActiveOfflineModel: record.id == "nemotron-unified-streaming"
                                        && selectedModel == "nemotron-unified-0.6b")
        }
    }

    private static func displaySize(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 {
            let size = (Double(bytes) / 1e9).formatted(.number.precision(.fractionLength(0...2)))
            return "\(size) GB"
        }
        if bytes >= 1_000_000 {
            let size = (Double(bytes) / 1e6).formatted(.number.precision(.fractionLength(0)))
            return "\(size) MB"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func isLoading(_ id: String) -> Bool {
        if loadingModel == id { return true }
        if case let .activate(_, target) = operation { return target == id }
        return false
    }

    /// Re-read the catalog. `error` stays visible after the refresh finishes.
    func refresh(error: String? = nil) {
        guard operation == nil else {
            if let error { message = error; onChange?() }
            return
        }
        if let error {
            checkStatus(previousError: error, notice: error)
        } else {
            checkStatus(notice: catalog.isEmpty ? "Checking models…" : nil)
        }
    }

    func setActiveModel(_ id: String?) {
        selectionRevision += 1
        guard selectedModel != id else { return }
        selectedModel = id
        onChange?()
    }

    func setLoadingModel(_ id: String?) {
        guard loadingModel != id else { return }
        loadingModel = id
        onChange?()
    }

    /// How long quitting waits for the store to let go of a download or a removal.
    static let stopWait: TimeInterval = 5
    private var settled: (() -> Void)?

    /// The app is quitting: cancels a running download and calls `done` (on the main
    /// thread) once the store has cleaned up after it, or after `stopWait`. The download
    /// runs in this process; exiting under it would leave its staging directory, up to
    /// a few GB, on disk. With nothing running, `done` is called at once.
    func stop(then done: @escaping () -> Void = {}) {
        switch operation {
        case .download, .cancel, .remove:
            cancellation?.cancel()
            settled = done
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopWait) { [weak self] in self?.settle() }
        case .status, .activate, nil:
            done()
        }
    }

    private func settle() {
        let done = settled
        settled = nil
        done?()
    }

    func allows(_ action: ModelLibraryAction, modelID: String) -> Bool {
        if action == .cancel {
            if case let .download(id) = operation { return id == modelID }
            return false
        }
        guard operation == nil, statusIsCurrent,
              let record = catalog.first(where: { $0.id == modelID }),
              record.availabilityReason == nil else { return false }
        switch action {
        case .download:
            // A partial copy is repaired by downloading it again.
            return record.state != .installed
        case .use:
            return record.state == .installed && selectedModel != modelID && loadingModel == nil
        case .remove:
            return record.state == .installed && selectedModel != modelID &&
                loadingModel != modelID && record.removable
        case .cancel:
            return false
        }
    }

    func perform(_ action: ModelLibraryAction, modelID: String) {
        guard allows(action, modelID: modelID) else { return }
        switch action {
        case .download:
            fraction = 0
            operation = .download(modelID)
            message = nil
            download(modelID)
        case .cancel:
            operation = .cancel
            message = "Cancelling download…"
            cancellation?.cancel()
        case .remove:
            operation = .remove
            message = "Removing model…"
            remove(modelID)
        case .use:
            let token = UUID()
            let revision = selectionRevision
            operation = .activate(token, modelID)
            message = "Switching model…"
            let completion: @Sendable (Bool) -> Void = { [weak self] success in
                DispatchQueue.main.async {
                    guard let self, case let .activate(current, _) = self.operation, current == token else { return }
                    if success, self.selectionRevision == revision { self.selectedModel = modelID }
                    self.operation = nil
                    self.message = success ? nil : "Could not switch models. Try again."
                    self.onChange?()
                }
            }
            activate(modelID, completion)
        }
        onChange?()
    }

    private func checkStatus(previousError: String? = nil, notice: String? = nil) {
        statusIsCurrent = false
        operation = .status(previousError: previousError)
        message = notice
        let store = store
        work.async { [weak self] in
            let rows = store.status()
            DispatchQueue.main.async { self?.receive(.finished(true, rows)) }
        }
        onChange?()
    }

    private func download(_ id: String) {
        let cancellation = ModelStoreCancellation()
        self.cancellation = cancellation
        let store = store
        work.async { [weak self] in
            var success = true
            do {
                _ = try store.download(id, cancellation: cancellation) { downloaded, total in
                    guard total > 0 else { return }
                    let value = Double(downloaded) / Double(total)
                    DispatchQueue.main.async { self?.receive(.progress(min(max(value, 0), 1))) }
                }
            } catch {
                success = false
                if error as? ModelStoreError != .cancelled { logStoreError("download \(id)", error) }
            }
            DispatchQueue.main.async { self?.receive(.finished(success, nil)) }
        }
    }

    private func remove(_ id: String) {
        let store = store
        work.async { [weak self] in
            var success = true
            do {
                _ = try store.remove(id)
            } catch {
                success = false
                logStoreError("remove \(id)", error)
            }
            DispatchQueue.main.async { self?.receive(.finished(success, nil)) }
        }
    }

    private func receive(_ event: Event) {
        switch event {
        case let .progress(value):
            guard case .download = operation, value > fraction else { return }
            fraction = value
            onChange?()
        case let .finished(success, models):
            cancellation = nil
            if settled != nil {
                // Quitting: the store is done, and nobody will read another status.
                operation = nil
                settle()
                return
            }
            switch operation {
            case let .status(previousError):
                if let models {
                    catalog = models
                    statusIsCurrent = true
                    message = previousError
                } else {
                    message = previousError.map { "\($0) The library could not refresh." }
                        ?? "Could not read the model library. Reopen it to retry."
                }
                operation = nil
                onChange?()
            case .download:
                checkStatus(previousError: success ? nil : "Could not download the model. Try again.",
                            notice: "Checking models…")
            case .cancel:
                checkStatus(notice: "Checking models…")
            case .remove:
                checkStatus(previousError: success ? nil : "Could not remove the model. Try again.",
                            notice: "Checking models…")
            case .activate, nil:
                break
            }
        }
    }
}

// The library shows a short message; the reason goes to the app's log (stderr).
private func logStoreError(_ operation: String, _ error: Error) {
    FileHandle.standardError.write(Data("LocalVoice: model store: \(operation) failed: \(error.localizedDescription)\n".utf8))
}

#if MODEL_LIBRARY_PREVIEW || SETTINGS_PREVIEW
@MainActor
final class DemoModelLibraryBackend: NSObject, ModelLibraryBackend {
    private(set) var models = [
        ModelLibraryEntry(id: "whisper-turbo", name: "Whisper Large V3 Turbo", size: "874 MB",
                          source: "Hugging Face · ggerganov/whisper.cpp", state: .active,
                          removable: false, bytes: 874_188_075),
        ModelLibraryEntry(id: "whisper-turbo-q5", name: "Whisper Large V3 Turbo (Q5)", size: "574 MB",
                          source: "Hugging Face · ggerganov/whisper.cpp", state: .installed,
                          bytes: 574_041_195),
        ModelLibraryEntry(id: "parakeet-ultra", name: "Parakeet Ultra", size: "632 MB",
                          source: "FluidInference · parakeet-ultra-coreml", state: .notInstalled,
                          bytes: 632_000_000),
        ModelLibraryEntry(id: "parakeet-redux", name: "Parakeet Redux", size: "220 MB",
                          source: "FluidInference · parakeet-redux-coreml", state: .unavailable("Parakeet Redux requires macOS 15 or later."),
                          bytes: 220_000_000),
        ModelLibraryEntry(id: "nemotron-unified-streaming", name: "Nemotron Unified 0.6B", size: "621 MB",
                          source: "FluidInference · nemotron-labs-unified-asr-0.6b-coreml", state: .downloading(0.08),
                           bytes: 620_878_103),
        ModelLibraryEntry(id: "qwen3-asr-1.7b", name: "Qwen3-ASR 1.7B", size: "2.46 GB",
                          source: "Hugging Face · mlx-community/Qwen3-ASR-1.7B-8bit", state: .notInstalled,
                          bytes: 2_463_000_000),
    ]
    var onChange: (() -> Void)?
    private var timer: Timer?
    private var downloadIndex: Int?
    private var step = 0

    /// `active` puts another downloaded model in use, as after a switch.
    init(active: String? = nil) {
        super.init()
        if let active, let index = models.firstIndex(where: { $0.id == active }) {
            for other in models.indices {
                if case .active = models[other].state { models[other].state = .installed }
            }
            models[index].state = .active
        }
        // The demo opens mid-download (Nemotron Unified at 8 %), so keep it moving.
        downloadIndex = 4
        step = 2
        startTimer()
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 0.25, target: self, selector: #selector(advance(_:)),
                          userInfo: nil, repeats: true)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func perform(_ action: ModelLibraryAction, modelID: String) {
        guard let index = models.firstIndex(where: { $0.id == modelID }) else { return }
        switch (action, models[index].state) {
        case (.download, .notInstalled) where downloadIndex == nil:
            downloadIndex = index
            step = 0
            models[index].state = .downloading(0)
            startTimer()
        case (.cancel, .downloading):
            finish(at: index, state: .notInstalled)
        case (.use, .installed):
            for other in models.indices {
                if case .active = models[other].state { models[other].state = .installed }
            }
            models[index].state = .active
        case (.remove, .installed):
            models[index].state = .notInstalled
        default:
            return
        }
        onChange?()
    }

    @objc private func advance(_ timer: Timer) {
        guard let index = downloadIndex else { return }
        step += 1
        if step == 24 {
            finish(at: index, state: .installed)
        } else {
            models[index].state = .downloading(Double(step) / 24)
        }
        onChange?()
    }

    private func finish(at index: Int, state: ModelLibraryEntry.State) {
        timer?.invalidate()
        timer = nil
        downloadIndex = nil
        models[index].state = state
    }
}

#endif

#if MODEL_LIBRARY_PREVIEW
@MainActor
private final class ModelLibraryPreview: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        var languages: [String: DictationLanguage] = [:]
        let backend = DemoModelLibraryBackend()
        let controller = ModelLibraryViewController(
            backend: backend,
            notice: "Models run on this Mac. Demo only: actions are simulated.",
            readLanguage: { languages[$0] ?? .auto },
            saveLanguage: { languages[$0] = $1; return true },
            readyDetail: { "Tap Command twice in any app to start, and again to insert the text. Esc discards. "
                + "Settings are under the LocalVoice icon in the menu bar." }
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 340),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "LocalVoice"
        window.contentViewController = controller
        window.setContentSize(ModelLibraryViewController.preferredSize(modelCount: 6))
        window.center()
        self.window = window
        // MODEL_LIBRARY_READY=1 switches models once, as a user would, to show the ready banner.
        if ProcessInfo.processInfo.environment["MODEL_LIBRARY_READY"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { backend.perform(.use, modelID: "whisper-turbo-q5") }
        }
        if let path = ProcessInfo.processInfo.environment["MODEL_LIBRARY_SNAPSHOT"] {
            snapshot(window, to: path)
            return
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // Renders the window offscreen to <path>.png in the appearance from
    // MODEL_LIBRARY_APPEARANCE (light or dark), then quits.
    private func snapshot(_ window: NSWindow, to path: String) {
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

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if let appearance = ProcessInfo.processInfo.environment["MODEL_LIBRARY_APPEARANCE"] {
            app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Model Library", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        app.mainMenu = mainMenu

        let delegate = ModelLibraryPreview()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@main
private struct ModelLibraryPreviewMain {
    static func main() {
        ModelLibraryPreview.run()
    }
}
#endif
