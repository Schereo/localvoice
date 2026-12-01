import AppKit

/// How the recording pill looks: the surface it sits on and the colours drawn on it.
///
/// A theme is independent of the appearance. Each one has a light and a dark style,
/// and Appearance (or macOS) picks between them. Shape, fonts and motion are the
/// pill's own and the same in every theme.
///
/// Settings › Theme lists `PillTheme.all` and draws each entry with the pill's own
/// drawing code, so a theme added here shows up there without anything else to do.
struct PillTheme: Sendable {
    /// Stored under `PillTheme.key`; never rename one that has shipped.
    let id: String
    let name: String
    /// One line VoiceOver reads for the theme in Settings › Theme; not shown.
    let summary: String
    /// The system material behind the fill, or nil for an opaque pill with no blur.
    /// An opaque theme needs opaque fills.
    let material: NSVisualEffectView.Material?
    let light: PillStyle
    let dark: PillStyle

    func style(dark: Bool) -> PillStyle { dark ? self.dark : light }
}

/// One appearance of a theme.
struct PillStyle: Sendable {
    /// Text, waveform, timer, spinner and every neutral mark.
    let ink: NSColor
    /// The result pills that report something the user asked for ("Copied").
    let accent: NSColor
    /// The live recording dot and its halo.
    let recording: NSColor
    /// The check after the text is inserted.
    let success: NSColor
    /// The cross after a recording is discarded.
    let danger: NSColor
    /// Results that need a second look: no speech, a failed transcription, a restart.
    let warning: NSColor
    /// Painted over the material, top to bottom (`fillAcross`: left to right). One
    /// colour is a flat wash.
    let fill: [NSColor]
    var fillAcross = false
    let rim: PillRim
    /// The drop shadow under the capsule.
    let shadowOpacity: Float
}

enum PillRim: Sendable {
    /// A lit glass edge in this colour: bright along the top, almost gone at the sides,
    /// a fainter glint along the bottom.
    case glass(NSColor)
    /// A plain line of this width along the edge.
    case line(NSColor, width: CGFloat)
}

extension PillTheme {
    /// The user defaults key Settings › Theme writes.
    static let key = "theme"

    /// In the order Settings › Theme shows them. The first is the default.
    static let all: [PillTheme] = [.system, .field, .graphite, .ember, .tide, .dusk, .contrast]

    /// The theme stored as `id`; the default for nil or an unknown value.
    static func named(_ id: String?) -> PillTheme {
        let wanted = id?.trimmingCharacters(in: .whitespaces).lowercased()
        return all.first { $0.id == wanted } ?? all[0]
    }

    /// The theme the pill draws with. The app sets it from the stored setting, the
    /// standalone pill (scripts/preview-overlay.sh) from LOCALVOICE_THEME.
    @MainActor static var active: PillTheme = all[0]

    /// The user defaults key of Settings › Theme › Opacity: 0 to 100. Unset, every
    /// theme draws at its own opacity; set, the value holds for every theme.
    static let opacityKey = "pill-opacity"

    /// The stored opacity, 0 (see-through) to 1 (solid); nil for none or junk.
    static func opacity(from stored: String?) -> CGFloat? {
        guard let stored, let value = Double(stored.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            return nil
        }
        return CGFloat(min(max(value, 0), 100) / 100)
    }

    /// The opacity the pill draws every theme with, or nil for each theme's own.
    @MainActor static var activeOpacity: CGFloat?

    /// At the see-through end a theme keeps this much of its surface, so its colour
    /// still shows on the glass.
    static let leastOpacity: CGFloat = 0.12

    /// The system frost's usual colour: what glass themes are designed over, so their
    /// solid surface is their fill laid over it. tests/theme_tests.swift checks every
    /// theme's colours against it.
    static func frost(dark: Bool) -> NSColor {
        dark ? NSColor(srgbRed: 0.19, green: 0.19, blue: 0.20, alpha: 1)
            : NSColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1)
    }

    /// Designed without a material: at its own opacity the theme covers the pill.
    var isOpaque: Bool { material == nil }

    /// The surface this theme draws at full opacity, in `dark` or light: a glass
    /// theme's fill laid over the frost, an opaque theme's fill as it is. Every stop
    /// is opaque; the pill draws them with the opacity's alpha.
    func solidFill(dark: Bool) -> [NSColor] {
        let style = style(dark: dark)
        guard !isOpaque else { return style.fill }
        let frost = PillTheme.frost(dark: dark).usingColorSpace(.sRGB) ?? PillTheme.frost(dark: dark)
        return style.fill.map { stop in
            let color = stop.usingColorSpace(.sRGB) ?? stop
            let a = color.alphaComponent
            return NSColor(
                srgbRed: color.redComponent * a + frost.redComponent * (1 - a),
                green: color.greenComponent * a + frost.greenComponent * (1 - a),
                blue: color.blueComponent * a + frost.blueComponent * (1 - a),
                alpha: 1
            )
        }
    }

    /// The opacity this theme is designed at: 1 for an opaque one, about its fill's
    /// alpha for a tinted glass one, 0 for the system frost's faint lift.
    func designOpacity(dark: Bool) -> CGFloat {
        guard !isOpaque else { return 1 }
        let fill = style(dark: dark).fill
        let alpha = fill.map { ($0.usingColorSpace(.sRGB) ?? $0).alphaComponent }.reduce(0, +)
            / CGFloat(max(fill.count, 1))
        return min(max((alpha - PillTheme.leastOpacity) / (1 - PillTheme.leastOpacity), 0), 1)
    }
}

// MARK: - The themes

private func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// The original pill's semantic colours on light frost: darkened, because the pastel
/// variants lose almost all contrast there.
private func onLightFrost(_ color: NSColor) -> NSColor {
    color.blended(withFraction: 0.38, of: .black) ?? color
}

extension PillTheme {
    /// The pill as it has always looked: the adaptive system frost, macOS blue.
    static let system = PillTheme(
        id: "system",
        name: "System",
        summary: "Frosted glass that follows macOS.",
        material: .popover,
        light: PillStyle(
            ink: NSColor(calibratedWhite: 0.16, alpha: 1),
            accent: onLightFrost(NSColor(calibratedRed: 0.09, green: 0.36, blue: 0.87, alpha: 1)),
            // A touch darker than the dark variant's red, so the dot keeps 3:1 on light frost.
            recording: NSColor(calibratedRed: 1, green: 0.27, blue: 0.31, alpha: 1)
                .blended(withFraction: 0.12, of: .black) ?? .systemRed,
            success: onLightFrost(NSColor(calibratedRed: 0.24, green: 0.78, blue: 0.50, alpha: 1)),
            danger: onLightFrost(NSColor(calibratedRed: 0.94, green: 0.42, blue: 0.30, alpha: 1)),
            warning: onLightFrost(NSColor(calibratedRed: 0.95, green: 0.62, blue: 0.15, alpha: 1)),
            fill: [NSColor(calibratedWhite: 1.0, alpha: 0.07)],
            rim: .glass(.white),
            shadowOpacity: 0.32
        ),
        dark: PillStyle(
            ink: .white,
            accent: NSColor(calibratedRed: 0.46, green: 0.70, blue: 1, alpha: 1),
            recording: NSColor(calibratedRed: 1, green: 0.27, blue: 0.31, alpha: 1),
            success: NSColor(calibratedRed: 0.24, green: 0.78, blue: 0.50, alpha: 1),
            danger: NSColor(calibratedRed: 0.94, green: 0.42, blue: 0.30, alpha: 1),
            warning: NSColor(calibratedRed: 0.95, green: 0.62, blue: 0.15, alpha: 1),
            fill: [NSColor(calibratedWhite: 1.0, alpha: 0.07)],
            rim: .glass(.white),
            shadowOpacity: 0.32
        )
    )

    /// The LocalVoice brand: the website's Field Recorder paper and Studio Dark body.
    static let field = PillTheme(
        id: "field",
        name: "Field",
        summary: "Matte paper and sage, from the LocalVoice brand.",
        material: nil,
        light: PillStyle(
            ink: rgb(0x222721), accent: rgb(0x33594A), recording: rgb(0xB8432F),
            success: rgb(0x3B7A55), danger: rgb(0xA8462E), warning: rgb(0x8A6418),
            fill: [rgb(0xECE9DD), rgb(0xE2DFD1)],
            rim: .line(rgb(0xA6AD9C), width: 1),
            shadowOpacity: 0.20
        ),
        dark: PillStyle(
            ink: rgb(0xF0ECE1), accent: rgb(0x9BCDB0), recording: rgb(0xFF7B66),
            success: rgb(0x8FD6A8), danger: rgb(0xF08C6E), warning: rgb(0xE3B661),
            fill: [rgb(0x2B302B), rgb(0x222622)],
            rim: .line(rgb(0x596256), width: 1),
            shadowOpacity: 0.40
        )
    )

    /// Flat and monochrome: only the recording keeps a colour.
    static let graphite = PillTheme(
        id: "graphite",
        name: "Graphite",
        summary: "Flat and monochrome. Only recording is red.",
        material: nil,
        light: PillStyle(
            ink: rgb(0x1A1A1A), accent: rgb(0x1A1A1A), recording: rgb(0xD12E2E),
            success: rgb(0x1A1A1A), danger: rgb(0x5E5E5E), warning: rgb(0x4A4A4A),
            fill: [rgb(0xFBFBFB)],
            rim: .line(rgb(0x000000, 0.12), width: 1),
            shadowOpacity: 0.16
        ),
        dark: PillStyle(
            ink: rgb(0xF5F5F5), accent: rgb(0xF5F5F5), recording: rgb(0xFF5A52),
            success: rgb(0xF5F5F5), danger: rgb(0xB5B5B5), warning: rgb(0xD0D0D0),
            fill: [rgb(0x0C0C0D)],
            rim: .line(rgb(0xFFFFFF, 0.14), width: 1),
            shadowOpacity: 0.45
        )
    )

    /// Warm tinted glass: peach by day, smoked brown with a glowing edge at night.
    static let ember = PillTheme(
        id: "ember",
        name: "Ember",
        summary: "Warm tinted glass with a glowing edge.",
        material: .popover,
        light: PillStyle(
            ink: rgb(0x2B211C), accent: rgb(0xC2410C), recording: rgb(0xBE123C),
            success: rgb(0x4D7C0F), danger: rgb(0xB91C1C), warning: rgb(0xA14A07),
            fill: [rgb(0xFFEEE0, 0.72), rgb(0xFCDCC4, 0.72)],
            rim: .glass(.white),
            shadowOpacity: 0.26
        ),
        dark: PillStyle(
            ink: rgb(0xF6EDE6), accent: rgb(0xFB923C), recording: rgb(0xFB7185),
            success: rgb(0xA3E635), danger: rgb(0xF87171), warning: rgb(0xFBBF24),
            fill: [rgb(0x46261A, 0.80), rgb(0x24140F, 0.86)],
            rim: .glass(rgb(0xFB923C)),
            shadowOpacity: 0.40
        )
    )

    /// Cool deep glass: icy by day, a deep-sea gradient with a teal edge at night.
    static let tide = PillTheme(
        id: "tide",
        name: "Tide",
        summary: "Cool deep-sea glass, teal and coral.",
        material: .popover,
        light: PillStyle(
            ink: rgb(0x10262B), accent: rgb(0x0F766E), recording: rgb(0xE0475B),
            success: rgb(0x15803D), danger: rgb(0xC2410C), warning: rgb(0x946005),
            fill: [rgb(0xECFAF9, 0.72), rgb(0xD4F0EE, 0.72)],
            rim: .glass(.white),
            shadowOpacity: 0.26
        ),
        dark: PillStyle(
            ink: rgb(0xE6F4F4), accent: rgb(0x5EEAD4), recording: rgb(0xFF7A8A),
            success: rgb(0x4ADE80), danger: rgb(0xFB923C), warning: rgb(0xFACC15),
            fill: [rgb(0x123A40, 0.82), rgb(0x071C21, 0.88)],
            rim: .glass(rgb(0x5EEAD4)),
            shadowOpacity: 0.40
        )
    )

    /// A gradient across the pill: lavender to rose, indigo to plum.
    static let dusk = PillTheme(
        id: "dusk",
        name: "Dusk",
        summary: "Violet to plum, a gradient across the pill.",
        material: .popover,
        light: PillStyle(
            ink: rgb(0x241B33), accent: rgb(0x6D28D9), recording: rgb(0xDB2777),
            success: rgb(0x0F766E), danger: rgb(0xBE123C), warning: rgb(0xA14A07),
            fill: [rgb(0xECE4FF, 0.75), rgb(0xFFE2F0, 0.75)],
            fillAcross: true,
            rim: .glass(.white),
            shadowOpacity: 0.26
        ),
        dark: PillStyle(
            ink: rgb(0xF1ECFA), accent: rgb(0xC4B5FD), recording: rgb(0xF472B6),
            success: rgb(0x5EEAD4), danger: rgb(0xFB7185), warning: rgb(0xFCD34D),
            fill: [rgb(0x2C1E58, 0.85), rgb(0x4A1840, 0.85)],
            fillAcross: true,
            rim: .glass(rgb(0xC4B5FD)),
            shadowOpacity: 0.40
        )
    )

    /// For legibility first: solid black or white, a strong edge, saturated signals.
    static let contrast = PillTheme(
        id: "contrast",
        name: "High Contrast",
        summary: "Solid black and white with a strong edge.",
        material: nil,
        light: PillStyle(
            ink: rgb(0x000000), accent: rgb(0x0040DD), recording: rgb(0xD70015),
            success: rgb(0x007A1F), danger: rgb(0xC20000), warning: rgb(0x7A4200),
            fill: [rgb(0xFFFFFF)],
            rim: .line(rgb(0x000000), width: 2),
            shadowOpacity: 0.30
        ),
        dark: PillStyle(
            ink: rgb(0xFFFFFF), accent: rgb(0x6AB0FF), recording: rgb(0xFF4D5E),
            success: rgb(0x3DFF6E), danger: rgb(0xFF6B6B), warning: rgb(0xFFC400),
            fill: [rgb(0x000000)],
            rim: .line(rgb(0xFFFFFF), width: 2),
            shadowOpacity: 0.45
        )
    )
}

extension PillTheme {
    /// Puts this theme's material behind a pill. An opaque theme gets the system
    /// frost too: below full opacity it shows through.
    @MainActor
    func apply(to effectView: NSVisualEffectView) {
        effectView.material = material ?? .popover
        effectView.state = .active
    }
}
