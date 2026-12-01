import AppKit

// Compiled with src/localvoice-theme.swift by scripts/check.sh. Holds every pill theme,
// including ones added later, to what Settings › Theme and the pill rely on: a unique ID
// it can be found by, opaque fills where there is no blur, and colours that stay legible
// on the theme's own surface in light and in dark.

@main
struct ThemeTests {
    nonisolated(unsafe) static var failures = 0

    static func expect(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition {
            failures += 1
            FileHandle.standardError.write(Data("theme_tests.swift:\(line): \(message)\n".utf8))
        }
    }

    static func main() {
        lookup()
        opacity()
        for theme in PillTheme.all {
            for dark in [false, true] {
                check(theme, dark: dark)
            }
        }
        if failures > 0 { exit(1) }
        print("Pill themes: \(PillTheme.all.count) checked")
    }

    static func opacity() {
        expect(PillTheme.opacity(from: nil) == 0, "no opacity setting must draw the theme as it is")
        expect(PillTheme.opacity(from: "junk") == 0, "an unreadable opacity must draw the theme as it is")
        expect(PillTheme.opacity(from: "nan") == 0, "a non-number must draw the theme as it is")
        expect(PillTheme.opacity(from: " 60 ") == 0.6, "60 must be 0.6")
        expect(PillTheme.opacity(from: "100") == 1, "100 must be solid")
        expect(PillTheme.opacity(from: "250") == 1, "above 100 must stay solid")
        expect(PillTheme.opacity(from: "-5") == 0, "below 0 must stay as the theme draws it")
        for dark in [false, true] {
            expect(rgba(PillTheme.frost(dark: dark)).a > 0.999, "the frost the glass is filled in with must be opaque")
        }
    }

    static func lookup() {
        let ids = PillTheme.all.map(\.id)
        expect(Set(ids).count == ids.count, "theme IDs repeat: \(ids)")
        expect(PillTheme.all.first?.id == "system", "the default must stay first")
        expect(PillTheme.named(nil).id == "system", "no setting must give the default")
        expect(PillTheme.named("no-such-theme").id == "system", "an unknown ID must give the default")
        for theme in PillTheme.all {
            expect(PillTheme.named(theme.id).id == theme.id, "\(theme.id) is not found by its ID")
            expect(PillTheme.named(" \(theme.id.uppercased()) ").id == theme.id,
                   "\(theme.id) must be found whatever its case and spacing")
            expect(theme.id == theme.id.lowercased() && !theme.id.contains(" "),
                   "\(theme.id): IDs are stored in user defaults; keep them lowercase, without spaces")
            expect(!theme.name.isEmpty && !theme.summary.isEmpty, "\(theme.id) needs a name and a summary")
        }
    }

    static func check(_ theme: PillTheme, dark: Bool) {
        let style = theme.style(dark: dark)
        let label = "\(theme.id) (\(dark ? "dark" : "light"))"
        expect(!style.fill.isEmpty, "\(label) has no fill")
        if theme.material == nil {
            for color in style.fill {
                expect(rgba(color).a > 0.999, "\(label): an opaque theme needs opaque fills")
            }
        }

        // The surface each fill stop makes. Glass sits on the system frost, whose real
        // colour depends on the desktop behind it; these greys are its usual look.
        // The same colour Settings › Theme › Opacity fills the glass in with, so these
        // checks hold at every opacity.
        let frost = rgba(PillTheme.frost(dark: dark))
        let surfaces = style.fill.map { stop -> RGBA in
            theme.material == nil ? rgba(stop) : rgba(stop).over(frost)
        }
        for surface in surfaces {
            // Text and the waveform: body text contrast.
            expect(contrast(rgba(style.ink), surface) >= 4.5,
                   "\(label): ink contrast \(contrast(rgba(style.ink), surface)) is below 4.5")
            // Marks and icons: graphical object contrast.
            let marks: [(String, NSColor)] = [
                ("accent", style.accent), ("recording", style.recording), ("success", style.success),
                ("danger", style.danger), ("warning", style.warning),
            ]
            for (name, color) in marks {
                let ratio = contrast(rgba(color), surface)
                expect(ratio >= 3, "\(label): \(name) contrast \(ratio) is below 3")
            }
        }
    }

    struct RGBA {
        var r, g, b, a: CGFloat

        func over(_ base: RGBA) -> RGBA {
            RGBA(r: r * a + base.r * (1 - a), g: g * a + base.g * (1 - a), b: b * a + base.b * (1 - a), a: 1)
        }

        /// WCAG relative luminance.
        var luminance: CGFloat {
            func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
    }

    static func rgba(_ color: NSColor) -> RGBA {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return RGBA(r: srgb.redComponent, g: srgb.greenComponent, b: srgb.blueComponent, a: srgb.alphaComponent)
    }

    static func contrast(_ foreground: RGBA, _ background: RGBA) -> CGFloat {
        let lighter = max(foreground.luminance, background.luminance)
        let darker = min(foreground.luminance, background.luminance)
        let ratio = (lighter + 0.05) / (darker + 0.05)
        return (ratio * 100).rounded() / 100
    }
}
