import AppKit

/// Corner radius for a capsule of the given height. Half the height up to
/// the 56 pt status pill — the classic capsule — but capped beyond that: the
/// recording pill grown around a live transcript reads as a rounded card,
/// not a lozenge.
func capsuleRadius(forHeight height: CGFloat) -> CGFloat {
    min(height / 2, 28)
}

enum OverlayMode: String {
    // On screen the moment the hotkey fires, while the microphone opens: a
    // small circle that grows into the recording pill once capture is live.
    case arming
    case recording
    case processing
    case success
    case empty
    case cancelled
    case clipboard
    case error
    case failed
}

final class RecorderHUDView: NSView {
    // Faded in while the capsule grows from the arming circle into the pill,
    // so dot, waveform and timer never show squeezed into a narrow capsule.
    var contentAlpha: CGFloat = 1 {
        didSet { needsDisplay = true }
    }

    /// The theme this pill draws with; nil follows `PillTheme.active`. Settings ›
    /// Theme pins one per preview.
    var theme: PillTheme? {
        didSet { needsDisplay = true }
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
    }

    private var currentTheme: PillTheme { theme ?? PillTheme.active }

    enum Opacity: Equatable {
        /// `PillTheme.activeOpacity`, or the theme's own when that is unset.
        case active
        /// The theme as designed.
        case design
        /// 0 (see-through) to 1 (solid).
        case value(CGFloat)
    }

    /// How solid the surface is. Settings › Theme sets it on its previews.
    var opacity: Opacity = .active {
        didSet { needsDisplay = true }
    }

    /// Every colour comes from the theme, in the variant for this appearance.
    private var style: PillStyle { currentTheme.style(dark: isDarkAppearance) }
    private var ink: NSColor { style.ink }

    private(set) var mode: OverlayMode = .recording
    private var targetLevel: CGFloat = 0
    private var displayedLevel: CGFloat = 0
    private var phase: CGFloat = 0
    private var recordingStartedAt = Date()
    private nonisolated(unsafe) var animationTimer: Timer?

    private var detailText = ""

    // The live transcript, split into what is settled and what may still
    // change: confirmed text is every phrase the model has finished, the
    // partial is its current guess at the phrase being spoken. Only the
    // recording state draws them; the capsule grows to fit up to two lines.
    private var finalTranscript = ""
    private var partialTranscript = ""
    private var noticeText = ""
    private var transcriptCacheKey = ""
    private var transcriptCache: (text: NSAttributedString, lines: Int)?
    private var rimCacheKey: (width: Int, height: Int, dark: Bool, theme: String)?
    private var rimCacheImage: NSImage?
    private static let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    private var cachedTimerSeconds: Int = -1
    private var cachedTimerText = "00:00"
    private var cachedTimerWidth: CGFloat = 0

    // Recording chrome (dot, waveform, timer) lives in the bottom
    // 44 pt band. With no transcript the capsule *is* that band; with text
    // the capsule grows upward while the band — and so the chrome — stays
    // put on screen.
    private static let controlBandHeight: CGFloat = 44
    private var controlBandMidY: CGFloat { RecorderHUDView.controlBandHeight / 2 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        startAnimating()
    }

    /// The 30 Hz animation clock. A standby pill waits hidden, possibly for
    /// hours, and must not wake the CPU thirty times a second meanwhile.
    func startAnimating() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        animationTimer?.invalidate()
    }

    private static func isAnimated(_ mode: OverlayMode) -> Bool {
        switch mode {
        case .arming, .recording, .processing, .success:
            return true
        case .empty, .failed, .cancelled, .clipboard, .error:
            return false
        }
    }

    func setMode(_ newMode: OverlayMode) {
        // The check continues the spinner's stroke, so it needs to know where
        // the arc was when the text landed.
        spinnerExit = mode == .processing && newMode == .success
            ? (head: spinnerHead, length: spinnerLength)
            : nil
        mode = newMode
        modeChangedAt = Date()
        stoppedAt = nil
        if newMode == .recording {
            recordingStartedAt = Date()
            cachedTimerSeconds = -1
        }
        if RecorderHUDView.isAnimated(newMode) {
            startAnimating()
        } else {
            stopAnimating()
        }
        needsDisplay = true
    }

    private var modeChangedAt = Date()

    // A still picture of the pill (Settings › Theme): no clock runs, every stroke
    // is drawn in full and the timer shows this many seconds.
    private var stillSeconds: Int?

    /// Freezes the pill in `mode` for a picture of it.
    func showStill(_ mode: OverlayMode, level: CGFloat = 0.62, seconds: Int = 7) {
        setMode(mode)
        stopAnimating()
        modeChangedAt = .distantPast
        displayedLevel = level
        targetLevel = level
        stillSeconds = seconds
        needsDisplay = true
    }

    // Set the moment recording stops, while the pill waits for the result in
    // full size: the dot goes grey and the timer stands still.
    private var stoppedAt: Date?
    func markStopped() {
        stoppedAt = Date()
        needsDisplay = true
    }
    private var spinnerExit: (head: CGFloat, length: CGFloat)?

    // The transcribing arc: about one turn a second, clockwise, its length
    // breathing a little so it never reads as a stuck system spinner.
    private static let spinnerRadius: CGFloat = 12.5
    private var spinnerHead: CGFloat { -phase * 1.6 }
    private var spinnerLength: CGFloat { 1.5 + 0.45 * sin(phase * 0.7) }

    func setLevel(_ newLevel: Double) {
        targetLevel = CGFloat(max(0, min(1, newLevel)))
    }

    /// Update one half of the live transcript; nil leaves that half alone.
    func setTranscript(final: String?, partial: String?) {
        if let final { finalTranscript = final }
        if let partial { partialTranscript = partial }
        transcriptCache = nil
        transcriptCacheKey = ""
        needsDisplay = true
    }

    /// A line about the recording itself (it runs on another microphone than the chosen
    /// one), where the live transcript goes; the first transcribed words replace it.
    func setNotice(_ text: String) {
        noticeText = text
        transcriptCache = nil
        transcriptCacheKey = ""
        needsDisplay = true
    }

    private var hasSpokenText: Bool {
        !finalTranscript.isEmpty || !partialTranscript.isEmpty
    }

    private var hasTranscript: Bool {
        hasSpokenText || !noticeText.isEmpty
    }

    private static let transcriptFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)

    private var transcriptLineHeight: CGFloat {
        let font = RecorderHUDView.transcriptFont
        return ceil(font.ascender - font.descender + font.leading) + 1
    }

    /// The suffix of the transcript that fits `maxLines` at `width`, with the
    /// confirmed part in full ink and the live guess dimmed. Old words fall
    /// off the front (marked by an ellipsis) so the newest are always visible.
    private func fittedTranscript(width: CGFloat, maxLines: Int) -> (text: NSAttributedString, lines: Int)? {
        guard hasTranscript, width > 40 else { return nil }

        let cacheKey = "\(width)|\(isDarkAppearance)|\(currentTheme.id)|\(finalTranscript)\u{1}\(partialTranscript)\u{1}\(noticeText)"
        if cacheKey == transcriptCacheKey, let cached = transcriptCache {
            return cached
        }

        var words: [(text: Substring, isFinal: Bool)] = []
        if hasSpokenText {
            words.append(contentsOf: finalTranscript.split(separator: " ").map { ($0, true) })
            words.append(contentsOf: partialTranscript.split(separator: " ").map { ($0, false) })
        } else {
            words.append(contentsOf: noticeText.split(separator: " ").map { ($0, false) })
        }
        guard !words.isEmpty else { return nil }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping

        func attributed(droppingFirst dropped: Int) -> NSAttributedString {
            let visible = words[dropped...]
            let result = NSMutableAttributedString()
            for (index, word) in visible.enumerated() {
                var piece = index == 0 && dropped > 0 ? "…" + word.text : String(word.text)
                if index < visible.count - 1 { piece += " " }
                result.append(NSAttributedString(string: piece, attributes: [
                    .font: RecorderHUDView.transcriptFont,
                    .foregroundColor: ink.withAlphaComponent(word.isFinal ? 0.90 : 0.42),
                    .paragraphStyle: paragraph,
                ]))
            }
            return result
        }

        func lineCount(_ text: NSAttributedString) -> Int {
            let bounds = text.boundingRect(
                with: NSSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            )
            return max(1, Int((bounds.height / transcriptLineHeight).rounded()))
        }

        // Binary search for the fewest dropped words that still fit: the
        // transcript of a long dictation is measured O(log n) times per
        // update instead of once per word.
        var low = 0
        var high = words.count - 1
        while low < high {
            let middle = (low + high) / 2
            if lineCount(attributed(droppingFirst: middle)) <= maxLines {
                high = middle
            } else {
                low = middle + 1
            }
        }

        let text = attributed(droppingFirst: low)
        let fitted = (text: text, lines: min(maxLines, lineCount(text)))
        transcriptCacheKey = cacheKey
        transcriptCache = fitted
        return fitted
    }

    static func resultTitle(_ mode: OverlayMode) -> String? {
        switch mode {
        case .success: return "Text inserted"
        case .empty: return "No speech detected"
        case .failed: return "Transcription failed"
        case .cancelled: return "Recording discarded"
        case .clipboard: return "Copied"
        case .error: return "LocalVoice is restarting"
        default: return nil
        }
    }

    // The transient pills' shared layout contract, used by desiredSize()
    // (which measures) and the draw functions (which render) — one source,
    // so the capsule can never measure with one font and draw with another.
    static let processingCapsuleWidth: CGFloat = 120
    static let quietTextX: CGFloat = 46
    static let quietRightMargin: CGFloat = 16
    static let quietDetailFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)

    static func quietTitleFont(twoLines: Bool) -> NSFont {
        .systemFont(ofSize: twoLines ? 12 : 12.5, weight: .regular)
    }

    /// The panel size this state wants: single-line states sit in a flatter
    /// capsule, result states shrink to their text instead of trailing a
    /// stretch of empty pill. nil keeps whatever the panel currently has.
    func desiredSize() -> NSSize? {
        switch mode {
        case .recording:
            guard hasTranscript else {
                return NSSize(width: 240, height: 44)
            }
            // With live text the capsule widens for a readable line and grows
            // upward: 44 pt control band + text lines + 10 pt top inset.
            let width: CGFloat = 340
            let lines = fittedTranscript(width: width - 48, maxLines: 2)?.lines ?? 1
            return NSSize(
                width: width,
                height: RecorderHUDView.controlBandHeight + CGFloat(lines) * transcriptLineHeight + 10
            )
        case .arming, .processing, .success, .cancelled:
            // Circles: the controller sizes them itself, centred on the band.
            return nil
        default:
            guard let title = RecorderHUDView.resultTitle(mode) else { return nil }
            let twoLines = !detailText.isEmpty
            let titleFont = RecorderHUDView.quietTitleFont(twoLines: twoLines)
            let titleWidth = (title as NSString).size(withAttributes: [.font: titleFont]).width
            let detailWidth = twoLines
                ? (detailText as NSString).size(
                    withAttributes: [.font: RecorderHUDView.quietDetailFont]
                ).width
                : 0
            // Hug the text: a fixed floor left the leftover width as dead
            // space on the right of short titles. The processing width as the
            // floor keeps the result from dipping below the capsule it
            // morphs out of.
            let width = max(
                RecorderHUDView.processingCapsuleWidth,
                RecorderHUDView.quietTextX
                    + ceil(max(titleWidth, detailWidth))
                    + RecorderHUDView.quietRightMargin
            )
            return NSSize(width: width, height: twoLines ? 56 : 44)
        }
    }

    func setDetail(_ text: String) {
        detailText = text
        needsDisplay = true
    }

    @objc private func tick() {
        phase += 0.13
        displayedLevel += (targetLevel - displayedLevel) * 0.24
        targetLevel *= 0.94
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        drawSurface()
        drawRim()

        let context = NSGraphicsContext.current?.cgContext
        let faded = contentAlpha < 1
        if faded {
            context?.saveGState()
            context?.setAlpha(max(0, contentAlpha))
            context?.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer {
            if faded {
                context?.endTransparencyLayer()
                context?.restoreGState()
            }
        }

        switch mode {
        case .arming:
            drawArming()
        case .recording:
            drawRecording()
        case .processing:
            drawProcessing()
        case .success:
            drawOutcomeMark(.check)
        case .empty, .failed:
            drawResult(title: RecorderHUDView.resultTitle(mode)!, color: style.warning, symbol: "exclamationmark")
        case .cancelled:
            drawOutcomeMark(.cross)
        case .clipboard:
            drawResult(title: RecorderHUDView.resultTitle(mode)!, color: style.accent, symbol: "checkmark")
        case .error:
            drawResult(title: RecorderHUDView.resultTitle(mode)!, color: style.warning, symbol: "exclamationmark")
        }
    }

    // The microphone is not open yet, so this is deliberately not the red
    // recording dot: a quiet breathing point says "heard you, getting ready".
    private func drawArming() {
        let pulse = 0.5 + 0.5 * sin(phase * 0.9)
        let radius: CGFloat = 3.2 + 0.9 * pulse
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        ink.withAlphaComponent(0.32 + 0.30 * pulse).setFill()
        NSBezierPath(ovalIn: NSRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )).fill()
    }

    // The pulsing red dot alone marks the live recording; a "RECORDING"
    // label would say the same thing again and cost 90 pt of pill width.
    // Chrome sits in the bottom control band; the live transcript, when
    // there is one, fills the space the capsule grew above it.
    private func drawRecording() {
        let centerY = controlBandMidY

        if hasTranscript {
            let textRect = NSRect(
                x: 24,
                y: RecorderHUDView.controlBandHeight,
                width: bounds.width - 48,
                height: bounds.height - RecorderHUDView.controlBandHeight - 10
            )
            fittedTranscript(width: textRect.width, maxLines: 2)?.text.draw(in: textRect)
        }

        // Soft pulse plus crisp live dot, anchored on the control band's
        // left edge with the same margin the result icons use.
        if stoppedAt == nil {
            let pulse = (sin(phase * 0.72) + 1) / 2
            let haloRadius = 5.5 + pulse * 2.5
            let haloRect = NSRect(x: 27 - haloRadius, y: centerY - haloRadius, width: haloRadius * 2, height: haloRadius * 2)
            style.recording.withAlphaComponent(0.10 + pulse * 0.10).setFill()
            NSBezierPath(ovalIn: haloRect).fill()
            style.recording.setFill()
        } else {
            // Stopped: no longer recording, so no longer red.
            ink.withAlphaComponent(0.35).setFill()
        }
        NSBezierPath(ovalIn: NSRect(x: 24, y: centerY - 3, width: 6, height: 6)).fill()

        // One shared gap between every neighbour pair — measured to the
        // timer's glyphs, not its layout box, or the right-aligned digits
        // would sit visually farther from the waveform than the dot does.
        let gap: CGFloat = 16
        let dotRightEdge: CGFloat = 30

        let seconds = stillSeconds ?? max(0, Int((stoppedAt ?? Date()).timeIntervalSince(recordingStartedAt)))
        if seconds != cachedTimerSeconds {
            cachedTimerSeconds = seconds
            cachedTimerText = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            cachedTimerWidth = ceil((cachedTimerText as NSString).size(withAttributes: [.font: RecorderHUDView.timerFont]).width)
        }
        let elapsed = cachedTimerText
        let timerFont = RecorderHUDView.timerFont
        let timerWidth = cachedTimerWidth
        // The same 18 pt margin on the right as the recording dot's on the left.
        let timerX = bounds.width - 18 - timerWidth

        drawWaveform(in: NSRect(
            x: dotRightEdge + gap,
            y: 8,
            width: timerX - gap - (dotRightEdge + gap),
            height: RecorderHUDView.controlBandHeight - 16
        ))

        drawCenteredText(
            elapsed,
            centeredIn: NSRect(x: timerX, y: centerY - 8, width: timerWidth, height: 16),
            font: timerFont,
            color: ink.withAlphaComponent(0.58),
            alignment: .right
        )
    }

    /// The theme's fill over the material: a faint lift on the system frost, a
    /// tint or gradient on coloured glass, the whole surface on an opaque theme.
    /// The capsule clips it; the effect view's layer masks to its shape.
    /// The theme's surface over the material, at the opacity in use. At the theme's
    /// own opacity it is exactly the designed fill; above it the solid surface is laid
    /// over that fill, up to a pill nothing shows through; below it the fill fades to
    /// a trace of its colour on the glass.
    private func drawSurface() {
        let dark = isDarkAppearance
        let design = currentTheme.designOpacity(dark: dark)
        let opacity: CGFloat = switch self.opacity {
        case .active: PillTheme.activeOpacity ?? design
        case .design: design
        case let .value(value): value
        }
        let wanted = min(max(opacity, 0), 1)
        if wanted >= design {
            fill(style.fill)
            let toSolid = design < 1 ? (wanted - design) / (1 - design) : 0
            if toSolid > 0 {
                fill(currentTheme.solidFill(dark: dark).map { $0.withAlphaComponent(toSolid) })
            }
        } else {
            let least = PillTheme.leastOpacity
            let scale = (least + (1 - least) * wanted) / (least + (1 - least) * design)
            fill(style.fill.map { $0.withAlphaComponent($0.alphaComponent * scale) })
        }
    }

    private func fill(_ colors: [NSColor]) {
        guard let first = colors.first else { return }
        if colors.count == 1 {
            first.setFill()
            bounds.fill(using: .sourceOver)
        } else {
            NSGradient(colors: colors)?.draw(in: bounds, angle: style.fillAcross ? 0 : -90)
        }
    }

    private func drawRim() {
        switch style.rim {
        case .glass(let color):
            drawGlassRim(color)
        case .line(let color, let width):
            let radius = capsuleRadius(forHeight: bounds.height)
            let inset = width / 2
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: inset, dy: inset),
                xRadius: max(0, radius - inset),
                yRadius: max(0, radius - inset)
            )
            path.lineWidth = width
            color.setStroke()
            path.stroke()
        }
    }

    // Apple's glass edge is not a uniform outline. The rim reads as the edge
    // of a curved lens: bright where it catches the light along the top,
    // nearly vanishing at the sides, with a fainter counter-glint along the
    // bottom. Layered here as a wide soft glow for thickness, a crisp
    // hairline carrying that dual-glint gradient, and a faint sheen across
    // the upper face of the capsule. White on the system frost; a theme can
    // light it in its own colour.
    private func drawGlassRim(_ light: NSColor) {
        let key = (
            width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()),
            dark: isDarkAppearance, theme: currentTheme.id
        )
        guard key.width > 0, key.height > 0 else { return }

        if rimCacheKey == nil || rimCacheKey! != key || rimCacheImage == nil {
            let size = bounds.size
            let radius = capsuleRadius(forHeight: size.height)
            let image = NSImage(size: size, flipped: false) { rect in
                func ring(_ outerInset: CGFloat, _ innerInset: CGFloat) -> NSBezierPath {
                    let outerRect = rect.insetBy(dx: outerInset, dy: outerInset)
                    let innerRect = rect.insetBy(dx: innerInset, dy: innerInset)
                    let path = NSBezierPath(
                        roundedRect: outerRect,
                        xRadius: radius - outerInset,
                        yRadius: radius - outerInset
                    )
                    path.append(NSBezierPath(
                        roundedRect: innerRect,
                        xRadius: radius - innerInset,
                        yRadius: radius - innerInset
                    ))
                    path.windingRule = .evenOdd
                    return path
                }

                // Wide, soft glow: the apparent thickness of the glass edge.
                NSGraphicsContext.saveGraphicsState()
                ring(0.5, 4.0).addClip()
                NSGradient(colorsAndLocations:
                    (light.withAlphaComponent(0.15), 0.0),
                    (light.withAlphaComponent(0.02), 0.45),
                    (light.withAlphaComponent(0.08), 1.0)
                )?.draw(in: rect, angle: -90)
                NSGraphicsContext.restoreGraphicsState()

                // Crisp hairline: bright top arc, near-invisible sides, faint
                // counter-glint at the bottom.
                NSGraphicsContext.saveGraphicsState()
                ring(0.5, 1.8).addClip()
                NSGradient(colorsAndLocations:
                    (light.withAlphaComponent(0.62), 0.0),
                    (light.withAlphaComponent(0.11), 0.38),
                    (light.withAlphaComponent(0.05), 0.66),
                    (light.withAlphaComponent(0.30), 1.0)
                )?.draw(in: rect, angle: -90)
                NSGraphicsContext.restoreGraphicsState()

                // Faint sheen on the upper half sells the convex surface.
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(
                    roundedRect: rect.insetBy(dx: 1.5, dy: 1.5),
                    xRadius: radius - 1.5,
                    yRadius: radius - 1.5
                ).addClip()
                NSGradient(colorsAndLocations:
                    (light.withAlphaComponent(0.08), 0.0),
                    (light.withAlphaComponent(0.02), 0.35),
                    (light.withAlphaComponent(0.0), 0.55)
                )?.draw(in: rect, angle: -90)
                NSGraphicsContext.restoreGraphicsState()
                return true
            }
            rimCacheKey = key
            rimCacheImage = image
        }

        rimCacheImage?.draw(in: bounds)
    }

    private func drawWaveform(in rect: NSRect) {
        let barCount = 19
        let barWidth: CGFloat = 3
        let gap = (rect.width - CGFloat(barCount) * barWidth) / CGFloat(barCount - 1)
        let energy = max(0.07, min(1, displayedLevel))

        let bars = NSBezierPath()
        for index in 0..<barCount {
            let normalizedIndex = CGFloat(index) / CGFloat(barCount - 1)
            let centerEnvelope = 0.52 + 0.48 * sin(normalizedIndex * .pi)
            let motion = 0.44 + 0.56 * abs(sin(phase * 1.28 + CGFloat(index) * 0.71))
            let secondaryMotion = 0.72 + 0.28 * abs(cos(phase * 0.83 - CGFloat(index) * 0.39))
            let height = max(3, 3 + (rect.height - 3) * energy * centerEnvelope * motion * secondaryMotion)
            let x = rect.minX + CGFloat(index) * (barWidth + gap)
            let y = rect.midY - height / 2

            bars.appendRoundedRect(
                NSRect(x: x, y: y, width: barWidth, height: height),
                xRadius: barWidth / 2,
                yRadius: barWidth / 2
            )
        }
        ink.withAlphaComponent(0.30 + 0.55 * energy).setFill()
        bars.fill()
    }

    // One animation, nothing else: the pulsing dot row, centred. A spinner
    // plus a label plus the dots said "loading" three times over, for a state
    // that lasts about a second.
    // Transcribing: the pill has folded into a circle and a neutral arc runs
    // round it. Waiting is neither good nor bad news, so it has no colour.
    private func drawProcessing() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        strokeArc(center: center, radius: RecorderHUDView.spinnerRadius,
                  head: spinnerHead, length: spinnerLength,
                  color: ink.withAlphaComponent(0.55), width: 2.2)
    }

    /// An arc whose leading end is `head` (radians, travelling clockwise)
    /// and which trails `length` radians behind it.
    private func strokeArc(center: NSPoint, radius: CGFloat, head: CGFloat, length: CGFloat,
                           color: NSColor, width: CGFloat) {
        guard length > 0.01 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius,
                      startAngle: head * 180 / .pi, endAngle: (head + length) * 180 / .pi,
                      clockwise: false)
        arc.lineWidth = width
        arc.lineCapStyle = .round
        color.setStroke()
        arc.stroke()
    }

    enum OutcomeMark { case check, cross }

    // Outcomes the user expected need no words: the pill folds into a circle
    // and a mark draws itself in, straight on the glass like the dots and the
    // waveform: inserted is a green check, discarded (Esc) a red cross.
    // Outcomes that differ from what the user expected keep their label.
    private func drawOutcomeMark(_ kind: OutcomeMark) {
        let color = kind == .check ? style.success : style.danger
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let elapsed = Date().timeIntervalSince(modeChangedAt)

        // Coming from the spinner, the arc spirals inward, turns green and
        // lands where the check starts; the check then carries on from that
        // point, so the two read as one stroke.
        // Straight from the pill, the mark waits until the fold has mostly
        // become a circle.
        var markDelay = 0.2
        if kind == .check, let exit = spinnerExit {
            let handoff = 0.26
            markDelay = handoff * 0.8
            let u = CGFloat(min(1, elapsed / handoff))
            if u < 1 {
                let e = u * u * (3 - 2 * u)
                // Clockwise to the check's start at 180°, at least a third of a turn on.
                var travel = (exit.head - .pi).truncatingRemainder(dividingBy: 2 * .pi)
                if travel < 0 { travel += 2 * .pi }
                if travel < 2.1 { travel += 2 * .pi }
                let start = ink.withAlphaComponent(0.55)
                strokeArc(center: center,
                          radius: RecorderHUDView.spinnerRadius + (6.6 - RecorderHUDView.spinnerRadius) * e,
                          head: exit.head - travel * e,
                          length: exit.length * (1 - e),
                          color: start.blended(withFraction: e, of: color) ?? color,
                          width: 2.2 + 0.4 * e)
            }
        }

        // Stroke the mark progressively over 0.28 s.
        let t = CGFloat(max(0, min(1, (elapsed - markDelay) / 0.28)))
        let progress = 1 - pow(1 - t, 3)
        // The check is about 15 x 11 pt, optically centred (the long stroke
        // pulls right). The cross is two 10 pt strokes, drawn one after the other.
        let points: [NSPoint]
        let segments: [(Int, Int)]
        switch kind {
        case .check:
            points = [
                NSPoint(x: center.x - 6.6, y: center.y),
                NSPoint(x: center.x - 1.9, y: center.y - 4.6),
                NSPoint(x: center.x + 7.0, y: center.y + 5.6),
            ]
            segments = [(0, 1), (1, 2)]
        case .cross:
            points = [
                NSPoint(x: center.x - 5, y: center.y + 5),
                NSPoint(x: center.x + 5, y: center.y - 5),
                NSPoint(x: center.x + 5, y: center.y + 5),
                NSPoint(x: center.x - 5, y: center.y - 5),
            ]
            segments = [(0, 1), (2, 3)]
        }
        let lengths = segments.map { hypot(points[$0.1].x - points[$0.0].x, points[$0.1].y - points[$0.0].y) }
        var remaining = lengths.reduce(0, +) * progress
        guard remaining > 0 else { return }

        let mark = NSBezierPath()
        mark.lineWidth = kind == .check ? 2.6 : 2.2
        mark.lineCapStyle = .round
        mark.lineJoinStyle = .round
        for (index, segment) in segments.enumerated() {
            let from = points[segment.0], to = points[segment.1]
            let step = min(remaining, lengths[index])
            let fraction = step / lengths[index]
            // A polyline continues from where it is; a new stroke starts fresh.
            if index == 0 || segment.0 != segments[index - 1].1 {
                mark.move(to: from)
            }
            mark.line(to: NSPoint(x: from.x + (to.x - from.x) * fraction,
                                  y: from.y + (to.y - from.y) * fraction))
            remaining -= step
            if remaining <= 0 { break }
        }
        color.setStroke()
        mark.stroke()
    }

    private func drawResult(title: String, color: NSColor, symbol: String) {
        let centerY = bounds.midY
        color.withAlphaComponent(0.20).setFill()
        NSBezierPath(ovalIn: NSRect(x: 17, y: centerY - 9, width: 18, height: 18)).fill()

        color.setStroke()
        let mark = NSBezierPath()
        mark.lineWidth = 1.7
        mark.lineCapStyle = .round
        mark.lineJoinStyle = .round

        if symbol == "checkmark" {
            mark.move(to: NSPoint(x: 22, y: centerY))
            mark.line(to: NSPoint(x: 25.2, y: centerY - 3.2))
            mark.line(to: NSPoint(x: 30.8, y: centerY + 4))
        } else if symbol == "xmark" {
            mark.move(to: NSPoint(x: 22.8, y: centerY - 3.2))
            mark.line(to: NSPoint(x: 29.2, y: centerY + 3.2))
            mark.move(to: NSPoint(x: 29.2, y: centerY - 3.2))
            mark.line(to: NSPoint(x: 22.8, y: centerY + 3.2))
        } else {
            mark.move(to: NSPoint(x: 26, y: centerY + 4))
            mark.line(to: NSPoint(x: 26, y: centerY - 1.5))
            mark.move(to: NSPoint(x: 26, y: centerY - 4.6))
            mark.line(to: NSPoint(x: 26, y: centerY - 4.8))
        }
        mark.stroke()

        // Automatic mode reports the language it picked, which needs a second
        // line; without it the title stays vertically centred as before.
        let textX = RecorderHUDView.quietTextX
        let textWidth = bounds.width - textX - RecorderHUDView.quietRightMargin

        guard !detailText.isEmpty else {
            drawCenteredText(
                title,
                centeredIn: NSRect(x: textX, y: centerY - 10, width: textWidth, height: 20),
                font: RecorderHUDView.quietTitleFont(twoLines: false),
                color: ink.withAlphaComponent(0.90),
                alignment: .left
            )
            return
        }

        drawText(
            title,
            in: NSRect(x: textX, y: 30, width: textWidth, height: 17),
            font: RecorderHUDView.quietTitleFont(twoLines: true),
            color: ink.withAlphaComponent(0.90),
            alignment: .left
        )

        drawText(
            detailText,
            in: NSRect(x: textX, y: 11, width: textWidth, height: 15),
            font: RecorderHUDView.quietDetailFont,
            color: color,
            alignment: .left
        )
    }

    /// Draw one line with its cap-height block optically centred on the
    /// rect's vertical middle. draw(in:) lays text out from the box top, so
    /// naive boxes leave caps-only labels (DE, AUTO, digits) sitting high.
    private func drawCenteredText(
        _ text: String,
        centeredIn rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .center,
        kern: CGFloat = 0
    ) {
        let baseline = rect.midY - font.capHeight / 2
        let boxTop = baseline + font.ascender
        let boxHeight = ceil(font.ascender - font.descender) + 2
        drawText(
            text,
            in: NSRect(x: rect.minX, y: boxTop - boxHeight, width: rect.width, height: boxHeight),
            font: font,
            color: color,
            alignment: alignment,
            kern: kern
        )
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment,
        kern: CGFloat = 0
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
            .kern: kern,
        ]
        NSAttributedString(string: text, attributes: attributes).draw(in: rect)
    }
}

/// Full-window container that leaves room for the drop shadow but only
/// accepts clicks on the capsule itself, so the transparent margin never
/// swallows clicks meant for windows beneath.
final class ShadowContainerView: NSView {
    var interactiveFrame = NSRect.zero

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return interactiveFrame.contains(local) ? super.hitTest(point) : nil
    }
}

@MainActor
final class OverlayController: NSObject {
    // Transparent margin around the capsule reserved for the shadow blur.
    private static let shadowMargin: CGFloat = 28

    private let application: NSApplication?
    private let embedded: Bool
    private let panel: NSPanel
    private let hudView: RecorderHUDView
    private let effectView: NSVisualEffectView
    private let containerView: ShadowContainerView
    private var inputBuffer = Data()
    // The size the capsule is at or animating to. Mid-morph the frame reports
    // an in-between size, so it cannot tell whether a new request differs from
    // where the capsule is already heading, nor whether the mask still fits.
    private var capsuleTarget: NSSize
    // The content size the window is at or animating to. The window clips
    // whatever reaches past it, capsule and shadow alike, so every path that
    // sizes the capsule checks it against this, never against the capsule.
    private var panelTarget: NSSize
    private static let standbySize = NSSize(width: 240, height: 44)
    private let reusable: Bool
    private var isClosing = false
    private var isStandby = false
    private var isArmed = false
    private var dismissWorkItem: DispatchWorkItem?
    private var dismissGeneration = 0
    private var previewTimer: Timer?

    // The grow animation is stepped by hand: the blur is clipped by the
    // window server through maskImage, which cannot follow an animator or a
    // layer transform, so every frame sets frame, mask and shadow together.
    private var growTimer: Timer?
    private var growTargetSize = NSSize.zero
    private var growCompletion: (() -> Void)?
    // "processing" waits a moment before folding the pill into the circle:
    // a quick result (no speech, copied) then goes straight from the
    // recording pill to its own size instead of shrinking first.
    private var pendingProcessing: DispatchWorkItem?
    private static let processingDelay: TimeInterval = 0.45
    // Once the pill does fold into the transcribing circle, the fold finishes
    // and the arc turns at least this long before a result may replace it.
    private static let minimumSpin: TimeInterval = 0.3
    private var spinnerReadyAt: Date?
    private var pendingOutcome: DispatchWorkItem?

    private static let seedDiameter: CGFloat = 12
    // The pill's own height: circle and pill are one shape, only the
    // width changes between them.
    private static let armDiameter: CGFloat = 44
    private static let controlBandHeight: CGFloat = 44

    var isVisible: Bool { !isStandby }
    /// The window's size and the capsule's frame inside it, for tests/overlay_smoke.swift.
    var layout: (panel: NSSize, capsule: NSRect) { (panel.frame.size, effectView.frame) }
    private let readsCommands: Bool
    /// Called once a pill that is not reusable has closed.
    var onClosed: (() -> Void)?

    convenience init(embedded: Bool) {
        self.init(application: nil, launchMode: "standby", embedded: embedded)
    }

    /// `readsCommands: false`: a status pill shown from inside the app, which reads no
    /// stdin and only runs its course.
    init(application: NSApplication?, launchMode: String, embedded: Bool = false, readsCommands: Bool = true) {
        self.application = application
        self.readsCommands = readsCommands
        self.embedded = embedded
        self.reusable = embedded || launchMode == "standby"

        // Recording sessions carry only dot, waveform and timer and sit in
        // the flatter capsule; status modes keep the taller panel their two
        // text lines need.
        // A standby pill becomes a recording pill when it is shown.
        let recordingCapsule = launchMode == "recording" || launchMode == "preview" || launchMode == "standby"
        let capsuleSize: NSSize
        if recordingCapsule {
            capsuleSize = NSSize(width: 240, height: 44)
        } else {
            capsuleSize = NSSize(width: 358, height: 56)
        }
        capsuleTarget = capsuleSize
        let margin = OverlayController.shadowMargin
        let panelSize = OverlayController.panelSize(holding: capsuleSize)
        panelTarget = panelSize
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        containerView = ShadowContainerView(frame: NSRect(origin: .zero, size: panelSize))
        containerView.wantsLayer = true

        let visualEffect = NSVisualEffectView(
            frame: NSRect(x: margin, y: margin, width: capsuleSize.width, height: capsuleSize.height)
        )
        // The theme picks the material (applyTheme). The system theme's
        // .popover adapts to the appearance (light frost in light mode, dark
        // in dark mode) and is opaque enough that text contrast no longer
        // depends on whatever happens to sit behind the pill — .hudWindow is
        // dark-only and washed out over bright windows.
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active

        // With .behindWindow blending the material is composited by the window
        // server, outside this view's Core Animation layer. A layer mask
        // therefore does not clip it: the blur bleeds into the four corners
        // and reads as white over light backgrounds. maskImage is the shape
        // the window server itself honours.
        visualEffect.maskImage = OverlayController.capsuleMask(size: capsuleSize)

        // The frosted look comes from the material itself. The HUD view paints
        // the theme's fill over it (a faint white lift on the system frost, so
        // the backdrop shows through the blur the way the native dictation HUD
        // lets it) and draws the rim, clipped to this layer's capsule.
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = capsuleRadius(forHeight: capsuleSize.height)
        visualEffect.layer?.masksToBounds = true
        effectView = visualEffect

        hudView = RecorderHUDView(frame: visualEffect.bounds)
        hudView.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hudView)

        super.init()

        containerView.addSubview(visualEffect)
        containerView.interactiveFrame = visualEffect.frame

        // The separation the old outline used to provide now comes from a
        // soft drop shadow. The system window shadow is disabled in favour
        // of this one, whose path always matches the capsule.
        containerView.layer?.masksToBounds = false
        containerView.layer?.shadowColor = NSColor.black.cgColor
        containerView.layer?.shadowOpacity = PillTheme.active.style(dark: false).shadowOpacity
        containerView.layer?.shadowRadius = 15
        containerView.layer?.shadowOffset = CGSize(width: 0, height: -5)
        containerView.layer?.shadowPath = CGPath(
            roundedRect: visualEffect.frame,
            cornerWidth: capsuleRadius(forHeight: capsuleSize.height),
            cornerHeight: capsuleRadius(forHeight: capsuleSize.height),
            transform: nil
        )

        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = containerView

        positionPanel(panelSize: panelSize)
        applyTheme()

        if embedded || launchMode == "standby" {
            // Started ahead of the hotkey: AppKit, the window and the blur
            // are ready, so "show" puts the pill on screen within a frame
            // instead of after a process launch (~0.15-0.25 s).
            isStandby = true
            hudView.stopAnimating()
            if !embedded && readsCommands {
                startReadingCommands()
            }
            return
        }
        showPanel()

        if launchMode == "preview" {
            startPreview()
        } else if launchMode == "error" {
            // Shown by the watchdog just before it hard-exits, so this mode
            // never reads stdin: the writer is gone a moment later, and EOF
            // would dismiss the pill before it could be read.
            hudView.setMode(.error)
            hudView.setDetail("Audio stopped responding — back in a moment")
            syncPanelSize()
            close(after: 4.5)
        } else {
            // Status modes must paint immediately; waiting for the first
            // command would flash the recording UI for a frame.
            if let initialMode = OverlayMode(rawValue: launchMode) {
                hudView.setMode(initialMode)
            }
            if readsCommands { startReadingCommands() }
        }
    }

    /// The surface of `PillTheme.active`: its material, or none for an opaque
    /// theme, and its shadow. The HUD view draws the fill, rim and colours itself.
    /// Applied whenever the pill comes on screen, so a theme chosen meanwhile is
    /// the one it shows.
    private func applyTheme() {
        let theme = PillTheme.active
        theme.apply(to: effectView)
        let dark = effectView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        containerView.layer?.shadowOpacity = theme.style(dark: dark).shadowOpacity
        hudView.needsDisplay = true
    }

    /// Capsule the window server can use to clip the blur material.
    ///
    /// The cap insets preserve the rounded ends while the straight middle
    /// stretches, so the same mask stays clean while the panel animates to a
    /// different width. Height changes need a fresh mask (the radius is tied
    /// to it), which resizePanel takes care of.
    private static func capsuleMask(size: NSSize) -> NSImage {
        let radius = capsuleRadius(forHeight: size.height)
        let mask = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(
                roundedRect: rect,
                xRadius: radius,
                yRadius: radius
            ).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(
            top: 0,
            left: radius + 1,
            bottom: 0,
            right: radius + 1
        )
        mask.resizingMode = .stretch
        return mask
    }

    private static let morphDuration: TimeInterval = 0.22

    /// A capsule mask drawn at exactly `size`, for the frames of the grow
    /// animation. Below twice the cap insets a stretchable mask would break.
    private static func exactMask(size: NSSize) -> NSImage {
        let radius = capsuleRadius(forHeight: size.height)
        return NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }

    /// Where a capsule of `size` sits in the panel: centred horizontally,
    /// and a circle smaller than the control band centred on that band, so
    /// it grows out from the spot the pill's middle will occupy.
    private func capsuleRect(size: NSSize) -> NSRect {
        let margin = OverlayController.shadowMargin
        let width = containerView.bounds.width
        let lift = max(0, (OverlayController.controlBandHeight - size.height) / 2)
        return NSRect(
            x: (width - size.width) / 2,
            y: margin + lift,
            width: size.width,
            height: size.height
        )
    }

    /// The window a capsule of `size` needs: the capsule plus the shadow
    /// margin on every side.
    private static func panelSize(holding size: NSSize) -> NSSize {
        NSSize(width: size.width + shadowMargin * 2, height: size.height + shadowMargin * 2)
    }

    /// Size the window at once, centred where it is and on its bottom edge,
    /// ending any morph still running.
    private func setPanelSize(_ size: NSSize) {
        panelTarget = size
        var frame = panel.frame
        frame.origin.x += (frame.width - size.width) / 2
        frame.size = size
        // A window animator still in flight would carry on to its own target.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().setFrame(frame, display: false)
        }
        panel.setFrame(frame, display: true)
    }

    /// Make room for a capsule of `size` before it is drawn. The window only
    /// ever grows here: a capsule on its way down still has to fit until it
    /// gets there. A window left small by an earlier result would otherwise
    /// cut the next pill off square, shadow and all.
    private func makeRoom(for size: NSSize) {
        let needed = OverlayController.panelSize(holding: size)
        let room = NSSize(
            width: max(panelTarget.width, needed.width),
            height: max(panelTarget.height, needed.height)
        )
        guard room != panelTarget else { return }
        setPanelSize(room)
        // The capsule on screen stays centred in the wider window.
        applyCapsule(capsuleRect(size: effectView.frame.size), settled: false)
    }

    /// Back to the hidden standby pill: window and capsule at the recording
    /// size, whatever the last result left behind.
    private func resetToStandbySize() {
        capsuleTarget = OverlayController.standbySize
        setPanelSize(OverlayController.panelSize(holding: capsuleTarget))
        applyCapsule(capsuleRect(size: capsuleTarget), settled: true)
    }

    private func applyCapsule(_ rect: NSRect, settled: Bool) {
        let radius = capsuleRadius(forHeight: rect.height)
        effectView.frame = rect
        // The stretchable mask needs room for both end caps; circles get an
        // exact one.
        let stretchable = settled && rect.width >= rect.height + 4
        effectView.maskImage = stretchable
            ? OverlayController.capsuleMask(size: rect.size)
            : OverlayController.exactMask(size: rect.size)
        effectView.layer?.cornerRadius = radius
        containerView.interactiveFrame = rect

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerView.layer?.removeAnimation(forKey: "shadowPath")
        containerView.layer?.shadowPath = CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        CATransaction.commit()
    }

    /// Grow (or shrink) the capsule from where it is to `size` on a spring:
    /// a fast start and one small overshoot in width, so the pill reads as
    /// expanding out of the circle rather than fading in.
    private func grow(
        to size: NSSize,
        duration: CFTimeInterval,
        fadeInContent: Bool = false,
        collapse: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        growTimer?.invalidate()
        makeRoom(for: size)
        let start = effectView.frame.size
        let startedAt = CACurrentMediaTime()
        growTargetSize = size
        growCompletion = completion
        if fadeInContent {
            hudView.contentAlpha = 0
        }

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = min(1, (CACurrentMediaTime() - startedAt) / duration)
                guard t < 1 else {
                    self.finishGrow()
                    return
                }
                // Underdamped spring: about 4 % overshoot, settled by t = 1. A
                // collapse instead accelerates into nothing (ease-in cubic).
                let spring = collapse ? CGFloat(t * t * t) : CGFloat(1 - exp(-6 * t) * cos(6 * t))
                let width = start.width + (size.width - start.width) * spring
                // The height must not overshoot: the chrome sits on a fixed band.
                let height = start.height + (size.height - start.height) * min(spring, 1)
                self.applyCapsule(self.capsuleRect(size: NSSize(width: width, height: height)), settled: false)
                if fadeInContent {
                    let x = max(0, min(1, (t - 0.28) / 0.45))
                    self.hudView.contentAlpha = CGFloat(x * x * (3 - 2 * x))
                }
                if collapse {
                    // Content leaves first, so nothing shows squeezed; the
                    // capsule itself goes transparent only at the very end.
                    self.hudView.contentAlpha = CGFloat(max(0, 1 - t / 0.35))
                    self.panel.alphaValue = CGFloat(max(0, min(1, (1 - t) / 0.3)))
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        growTimer = timer
    }

    /// Stop a running grow where it is, so the next resize starts from the
    /// size on screen instead of jumping to where the grow was heading.
    private func stopGrow() {
        growTimer?.invalidate()
        growTimer = nil
        growCompletion = nil
        if !isClosing {
            hudView.contentAlpha = 1
        }
    }

    /// Jump a running grow to its end.
    private func finishGrow() {
        guard let timer = growTimer else { return }
        timer.invalidate()
        growTimer = nil
        applyCapsule(capsuleRect(size: growTargetSize), settled: true)
        if !isClosing {
            hudView.contentAlpha = 1
        }
        let completion = growCompletion
        growCompletion = nil
        completion?()
    }

    /// Resize for the mode just set: the transcribing and outcome circles
    /// grow (or shrink) into place on the spring, everything else morphs as
    /// before.
    private func fitToMode() {
        guard [.processing, .success, .cancelled].contains(hudView.mode) else {
            // A one-line message that fits the window springs from whatever
            // size is on screen (recording pill, a half-folded circle) with a
            // mask redrawn every frame; the stretchable mask of the animator
            // morph pinches into a lens below twice its cap width.
            let margin = OverlayController.shadowMargin
            if let wanted = hudView.desiredSize(),
               abs(wanted.height - effectView.frame.height) < 1,
               wanted.width <= containerView.bounds.width - margin * 2 {
                capsuleTarget = wanted
                // The label fades in as the capsule opens, never clipped mid-word.
                grow(to: wanted, duration: 0.42, fadeInContent: true)
                return
            }
            syncPanelSize()
            return
        }
        let circle = NSSize(width: OverlayController.armDiameter, height: OverlayController.armDiameter)
        capsuleTarget = circle
        grow(to: circle, duration: 0.42)
    }

    private var seedSize: NSSize {
        NSSize(width: OverlayController.seedDiameter, height: OverlayController.seedDiameter)
    }

    /// Put the hidden standby pill on screen as a small circle.
    private func revealSeed() {
        positionPanel(panelSize: panel.frame.size)
        applyTheme()
        applyCapsule(capsuleRect(size: seedSize), settled: false)
        showPanel()
    }

    /// Morph the panel to the capsule size the current state wants, keeping
    /// it horizontally centred and anchored to the bottom edge.
    ///
    /// Capsule, window and shadow move as one motion. The capsule used to be
    /// set to its final size synchronously while only the window animated —
    /// on every stop that read as a snap, a sideways slide, then another
    /// jump into the result size.
    ///
    /// A request can land mid-morph — typically live text growing the
    /// capsule just as the stop turns it into the processing dots. Every
    /// comparison is therefore made against the target, and the shadow
    /// starts from where it is on screen, not where it was headed.
    private func syncPanelSize() {
        stopGrow()
        guard let wanted = hudView.desiredSize() else { return }

        let previous = capsuleTarget
        let wantedPanel = OverlayController.panelSize(holding: wanted)
        // The window counts as much as the capsule: a capsule already at this
        // size in a window sized for something else is not done.
        guard abs(previous.width - wanted.width) > 1 || abs(previous.height - wanted.height) > 1
            || abs(panelTarget.width - wantedPanel.width) > 1 || abs(panelTarget.height - wantedPanel.height) > 1
        else {
            return
        }
        capsuleTarget = wanted
        panelTarget = wantedPanel

        let radius = capsuleRadius(forHeight: wanted.height)
        // Always a fresh stretchable mask: coming out of a circle, the exact
        // circle mask would otherwise stretch into an ellipse.
        effectView.maskImage = OverlayController.capsuleMask(size: wanted)
        effectView.layer?.cornerRadius = radius

        let margin = OverlayController.shadowMargin
        var frame = panel.frame
        frame.origin.x += (frame.width - wantedPanel.width) / 2
        frame.size = wantedPanel

        let effectFrame = NSRect(x: margin, y: margin, width: wanted.width, height: wanted.height)
        containerView.interactiveFrame = effectFrame

        // shadowPath does not follow the animator; give it its own matching
        // animation, then commit the final value. It starts from the shadow
        // on screen: the model value is the previous morph's target, so an
        // interrupted grow left a shadow far larger than the capsule, cut off
        // square by the window edge — a grey box around the shrinking pill.
        let shadowPath = CGPath(
            roundedRect: effectFrame,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )

        if let layer = containerView.layer {
            let shadowAnimation = CABasicAnimation(keyPath: "shadowPath")
            shadowAnimation.fromValue = layer.presentation()?.shadowPath ?? layer.shadowPath
            shadowAnimation.toValue = shadowPath
            shadowAnimation.duration = OverlayController.morphDuration
            shadowAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(shadowAnimation, forKey: "shadowPath")
            layer.shadowPath = shadowPath
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = OverlayController.morphDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            effectView.animator().frame = effectFrame
            panel.animator().setFrame(frame, display: true)
        }
    }

    private func positionPanel(panelSize: NSSize) {
        guard let screen = NSScreen.main else { return }
        let visibleFrame = screen.visibleFrame
        // The window carries a transparent shadow margin; subtract it so the
        // visible capsule, not the window, floats 24 pt above the bottom.
        panel.setFrameOrigin(
            NSPoint(
                x: visibleFrame.midX - panelSize.width / 2,
                y: visibleFrame.minY + 24 - OverlayController.shadowMargin
            )
        )
    }

    private func showPanel() {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            // Short: the pill is the answer to the hotkey and should read as
            // instant; a longer fade made the start feel sluggish.
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func applyState(_ newMode: OverlayMode) {
        hudView.setMode(newMode)
        fitToMode()

        switch newMode {
        case .success:
            dismiss(after: 1.0)
        case .empty, .failed:
            dismiss(after: 1.8)
        case .cancelled:
            dismiss(after: 0.9)
        case .clipboard:
            dismiss(after: 1.8)
        default:
            break
        }
    }

    private func startReadingCommands() {
        let input = FileHandle.standardInput
        input.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                DispatchQueue.main.async {
                    self?.close()
                }
                return
            }

            DispatchQueue.main.async {
                self?.consume(data)
            }
        }
    }

    private func consume(_ data: Data) {
        inputBuffer.append(data)

        while let newline = inputBuffer.firstIndex(of: 0x0A) {
            let lineData = inputBuffer[..<newline]
            inputBuffer.removeSubrange(...newline)

            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            handle(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func handleCommand(_ command: String) {
        handle(command.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func hideNow() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        dismissGeneration += 1
        pendingProcessing?.cancel()
        pendingProcessing = nil
        pendingOutcome?.cancel()
        pendingOutcome = nil
        growTimer?.invalidate()
        growTimer = nil
        isArmed = false
        panel.orderOut(nil)
        hudView.stopAnimating()
        isStandby = true
        isClosing = false
        resetToStandbySize()
    }

    private func handle(_ command: String) {
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        guard let action = parts.first else { return }

        switch action {
        case "arm":
            // The hotkey fired; the microphone is still opening. Answer at
            // once with a circle that becomes the pill when "show" arrives.
            guard isStandby, !isArmed else { return }
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
            dismissGeneration += 1
            pendingProcessing?.cancel()
            pendingProcessing = nil
            pendingOutcome?.cancel()
            pendingOutcome = nil
            isArmed = true
            hudView.setDetail("")
            hudView.setNotice("")
            hudView.setTranscript(final: "", partial: "")
            hudView.setLevel(0)
            hudView.setMode(.arming)
            hudView.startAnimating()
            // The active screen may have changed while the pill waited.
            revealSeed()
            let arm = OverlayController.armDiameter
            grow(to: NSSize(width: arm, height: arm), duration: 0.34)
        case "disarm":
            // The start failed after all: fold the circle away and wait again.
            guard isStandby, isArmed else { return }
            isArmed = false
            grow(to: seedSize, duration: 0.16) { [weak self] in
                guard let self else { return }
                self.panel.orderOut(nil)
                self.hudView.stopAnimating()
                self.resetToStandbySize()
            }
        case "show":
            guard isStandby || reusable else { return }
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
            dismissGeneration += 1
            pendingProcessing?.cancel()
            pendingProcessing = nil
            pendingOutcome?.cancel()
            pendingOutcome = nil
            isStandby = false
            let wasArmed = isArmed
            isArmed = false
            hudView.setDetail("")
            // "show <text>": a line the recording opens with, in the place of the
            // live transcript until there is one.
            hudView.setNotice(parts.count == 2 ? parts[1] : "")
            hudView.setTranscript(final: "", partial: "")
            hudView.setLevel(0)
            hudView.setMode(.recording)
            hudView.startAnimating()
            capsuleTarget = hudView.desiredSize() ?? OverlayController.standbySize
            if !wasArmed {
                revealSeed()
            }
            grow(to: capsuleTarget, duration: 0.46, fadeInContent: true)
        case "level" where parts.count == 2:
            if let value = Double(parts[1]) {
                hudView.setLevel(value)
            }
        case "state" where parts.count == 2:
            guard let newMode = OverlayMode(rawValue: parts[1]) else { return }
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
            dismissGeneration += 1
            pendingProcessing?.cancel()
            pendingProcessing = nil
            pendingOutcome?.cancel()
            pendingOutcome = nil
            // A result while the circle is still folding or has only just
            // started turning waits its turn, so the motion never breaks off.
            if hudView.mode == .processing, let ready = spinnerReadyAt, ready > Date() {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        self?.pendingOutcome = nil
                        self?.applyState(newMode)
                    }
                }
                pendingOutcome = work
                DispatchQueue.main.asyncAfter(deadline: .now() + ready.timeIntervalSinceNow, execute: work)
                return
            }
            if newMode == .processing && hudView.mode == .recording {
                // Usually the result is here within this pause and the pill
                // goes straight to it; only a slow one brings the circle.
                hudView.markStopped()
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        self?.pendingProcessing = nil
                        self?.spinnerReadyAt = Date().addingTimeInterval(0.42 + OverlayController.minimumSpin)
                        self?.applyState(.processing)
                    }
                }
                pendingProcessing = work
                DispatchQueue.main.asyncAfter(deadline: .now() + OverlayController.processingDelay, execute: work)
                return
            }
            applyState(newMode)
        case "detail":
            hudView.setDetail(parts.count == 2 ? parts[1] : "")
        case "final":
            hudView.setTranscript(final: parts.count == 2 ? parts[1] : "", partial: nil)
            syncPanelSize()
        case "partial":
            hudView.setTranscript(final: nil, partial: parts.count == 2 ? parts[1] : "")
            syncPanelSize()
        case "quit":
            close()
        default:
            break
        }
    }

    private func startPreview() {
        let startedAt = Date()
        previewTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }

                let elapsed = Date().timeIntervalSince(startedAt)
                let simulated = 0.18 + 0.68 * abs(sin(elapsed * 3.1)) * (0.65 + 0.35 * abs(cos(elapsed * 1.7)))
                self.hudView.setLevel(simulated)

                if elapsed > 3.5 {
                    self.previewTimer?.invalidate()
                    self.previewTimer = nil
                    self.hudView.setMode(.processing)
                    self.syncPanelSize()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        MainActor.assumeIsolated {
                            self.hudView.setMode(.success)
                            self.fitToMode()
                            self.close(after: 1.0)
                        }
                    }
                }
            }
        }
    }

    private func dismiss(after delay: TimeInterval) {
        guard reusable else {
            close(after: delay)
            return
        }
        dismissWorkItem?.cancel()
        let generation = dismissGeneration
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.dismissToStandby(generation: generation)
            }
        }
        dismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func dismissToStandby(generation: Int) {
        guard reusable, !isClosing, generation == dismissGeneration else { return }
        pendingProcessing?.cancel()
        pendingProcessing = nil
        pendingOutcome?.cancel()
        pendingOutcome = nil
        growTimer?.invalidate()
        growTimer = nil
        grow(to: seedSize, duration: 0.26, collapse: true) { [weak self] in
            guard let self, !self.isClosing, generation == self.dismissGeneration else { return }
            self.panel.alphaValue = 0
            self.panel.orderOut(nil)
            self.hudView.stopAnimating()
            self.isStandby = true
            self.resetToStandbySize()
        }
    }

    private func close(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
    }

    private func close() {
        if embedded {
            hideNow()
            return
        }
        guard !isClosing else { return }
        isClosing = true
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        FileHandle.standardInput.readabilityHandler = nil
        previewTimer?.invalidate()
        pendingProcessing?.cancel()
        pendingProcessing = nil
        pendingOutcome?.cancel()
        pendingOutcome = nil
        // The way it came: the capsule folds back into a point and is gone,
        // starting from wherever a running grow has got to.
        growTimer?.invalidate()
        growTimer = nil
        grow(to: seedSize, duration: 0.26, collapse: true) { [weak self] in
            self?.panel.alphaValue = 0
            self?.panel.orderOut(nil)
            self?.onClosed?()
            self?.application?.terminate(nil)
        }
    }

    /// Status pills shown from inside the app, kept until they have closed.
    private static var statusPills: [ObjectIdentifier: OverlayController] = [:]

    /// A short-lived pill beside the recording one: "empty" with a detail when a start
    /// failed, "error" when the watchdog found dictation wedged. It closes by itself.
    static func showStatus(_ mode: String, detail: String?) {
        let pill = OverlayController(application: nil, launchMode: mode, readsCommands: false)
        let key = ObjectIdentifier(pill)
        statusPills[key] = pill
        pill.onClosed = { statusPills[key] = nil }
        if let detail { pill.handleCommand("detail \(detail)") }
        if mode != "error" { pill.handleCommand("state \(mode)") }
    }
}

/// Still pictures of the pill in one theme on a backdrop like a desktop, for Settings ›
/// Theme. They are the pill's own views and drawing code, frozen, so a theme looks here
/// as it does on screen; a theme added to `PillTheme.all` gets its pictures for free.
@MainActor
final class PillStageView: NSView {
    /// A few states, not all of them: the recording with its waveform, the check
    /// after inserting, and a result pill in the accent colour.
    static let modes: [OverlayMode] = [.recording, .success, .clipboard]
    static let padding: CGFloat = 8
    private static let gap: CGFloat = 8
    private static let pillHeight: CGFloat = 44

    let theme: PillTheme
    private var pills: [(container: NSView, hud: RecorderHUDView)] = []
    private let contentSize: NSSize

    /// Rings the stage in the accent colour.
    var isSelected = false {
        didSet { updateBorder() }
    }

    /// The opacity the pictures show: each theme's own, or the slider's value.
    var opacity: RecorderHUDView.Opacity = .design {
        didSet { for pill in pills { pill.hud.opacity = opacity } }
    }

    init(theme: PillTheme) {
        self.theme = theme
        var x = PillStageView.padding
        var frames: [(OverlayMode, NSRect)] = []
        for mode in PillStageView.modes {
            let probe = RecorderHUDView(frame: .zero)
            probe.stopAnimating()
            probe.theme = theme
            probe.showStill(mode)
            let size = probe.desiredSize()
                ?? NSSize(width: PillStageView.pillHeight, height: PillStageView.pillHeight)
            frames.append((mode, NSRect(x: x, y: PillStageView.padding, width: size.width, height: size.height)))
            x += size.width + PillStageView.gap
        }
        contentSize = NSSize(
            width: x - PillStageView.gap + PillStageView.padding,
            height: PillStageView.pillHeight + PillStageView.padding * 2
        )
        super.init(frame: NSRect(origin: .zero, size: contentSize))
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        setAccessibilityElement(false)

        for (mode, frame) in frames {
            let container = NSView(frame: frame)
            container.wantsLayer = true
            container.layer?.masksToBounds = false
            container.layer?.shadowColor = NSColor.black.cgColor
            container.layer?.shadowRadius = 6
            container.layer?.shadowOffset = CGSize(width: 0, height: -2)
            let radius = capsuleRadius(forHeight: frame.height)
            container.layer?.shadowPath = CGPath(
                roundedRect: container.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil
            )

            // Within the window: the blur takes the stage's backdrop, as the real
            // pill's takes the desktop.
            let effect = NSVisualEffectView(frame: container.bounds)
            effect.blendingMode = .withinWindow
            theme.apply(to: effect)
            effect.wantsLayer = true
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = true
            effect.autoresizingMask = [.width, .height]

            let hud = RecorderHUDView(frame: effect.bounds)
            hud.theme = theme
            hud.opacity = .design
            hud.showStill(mode)
            hud.autoresizingMask = [.width, .height]
            effect.addSubview(hud)
            container.addSubview(effect)
            addSubview(container)
            pills.append((container, hud))
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { contentSize }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func updateAppearance() {
        let opacity = theme.style(dark: isDark).shadowOpacity
        for pill in pills {
            pill.container.layer?.shadowOpacity = opacity * 0.8
            pill.hud.needsDisplay = true
        }
        updateBorder()
        needsDisplay = true
    }

    private func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = isSelected ? 2 : 1
            layer?.borderColor = (isSelected ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
        }
    }

    /// Soft blobs of colour on a pale or dark wash, so glass themes have something
    /// to blur and tint.
    override func draw(_ dirtyRect: NSRect) {
        let dark = isDark
        let (top, bottom) = dark
            ? (NSColor(srgbRed: 0.098, green: 0.110, blue: 0.133, alpha: 1),
               NSColor(srgbRed: 0.141, green: 0.129, blue: 0.118, alpha: 1))
            : (NSColor(srgbRed: 0.914, green: 0.929, blue: 0.949, alpha: 1),
               NSColor(srgbRed: 0.957, green: 0.945, blue: 0.918, alpha: 1))
        NSGradient(starting: top, ending: bottom)?.draw(in: bounds, angle: -45)

        let blobs: [(x: CGFloat, y: CGFloat, radius: CGFloat, color: NSColor)] = [
            (0.12, 0.70, 0.30, NSColor(srgbRed: 1.00, green: dark ? 0.47 : 0.67, blue: dark ? 0.24 : 0.35,
                                       alpha: dark ? 0.30 : 0.55)),
            (0.55, 0.20, 0.32, NSColor(srgbRed: dark ? 0.31 : 0.35, green: dark ? 0.47 : 0.59, blue: 1.00,
                                       alpha: dark ? 0.30 : 0.45)),
            (0.88, 0.80, 0.28, NSColor(srgbRed: dark ? 0.31 : 0.47, green: dark ? 0.71 : 0.78, blue: dark ? 0.47 : 0.55,
                                       alpha: dark ? 0.28 : 0.45)),
        ]
        for blob in blobs {
            let center = NSPoint(x: bounds.width * blob.x, y: bounds.height * blob.y)
            let radius = bounds.width * blob.radius
            NSGradient(starting: blob.color, ending: blob.color.withAlphaComponent(0))?
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
        }
    }
}

#if !OVERLAY_EMBEDDED
@main
struct StandaloneOverlay {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        let environment = ProcessInfo.processInfo.environment
        PillTheme.active = PillTheme.named(environment["LOCALVOICE_THEME"])
        PillTheme.activeOpacity = PillTheme.opacity(from: environment["LOCALVOICE_OPACITY"])
        if let appearance = environment["LOCALVOICE_APPEARANCE"] {
            application.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }

        let arguments = Array(CommandLine.arguments.dropFirst())
        // Callers still pass a language as the second argument (and after "show");
        // the pill no longer shows one, so it is ignored.
        let launchMode = arguments.first ?? "recording"
        let controller = OverlayController(application: application, launchMode: launchMode)
        withExtendedLifetime(controller) {
            application.run()
        }
    }
}
#endif
