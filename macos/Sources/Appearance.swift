import AppKit
import CoreText
import SwiftUI

// Native equivalents of dawn & dusk's semantic tokens (ds/tokens.css).
enum Appearance {
    private static func pair(_ dawn: UInt32, _ dusk: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dusk : dawn
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static let background = pair(0xf4efe7, 0x1c1916)
    static let surface = pair(0xe8e3db, 0x24211e)
    static let border = pair(0xdcd2c3, 0x3f3832)
    static let text = pair(0x1f1e1c, 0xece7df)
    static let muted = pair(0x5e574e, 0xa59e94)
    static let quiet = pair(0x70695f, 0x948d84)
    static let track = pair(0xd2cec7, 0x3f3832)
    static let awake = pair(0xe48f63, 0xf2a57f)
    static let warning = pair(0xc8962c, 0xf1c36c)
    static let warningSurface = pair(0xede1cc, 0x393023)
    static let danger = pair(0xb5523a, 0xe58770)
    static let terracotta = pair(0xc8694a, 0xd58064)
    static let honey = pair(0xe0b04f, 0xe8bd6c)
    static let rose = pair(0x9c4f5f, 0xdd959b)
}

/// Usage levels that change how a meter reads.
enum Threshold {
    /// Matches ai-usage.sh, which marks an account `bad` at 90% and above.
    static let danger: UInt8 = 90
}

enum Typography {
    static func registerBundledFonts() {
        for name in ["Outfit", "Figtree", "DMMono-Regular"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts") else {
                continue
            }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    static func display(_ size: CGFloat) -> Font {
        .custom("Outfit-ExtraBold", size: size)
    }

    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom("Figtree-Regular", size: size).weight(weight)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom("DMMono-Regular", size: size).weight(weight)
    }
}

extension View {
    func caption() -> some View {
        font(Typography.sans(11))
            .foregroundStyle(Appearance.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    func panel() -> some View {
        padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Appearance.surface, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The 1px divider between dashboard sections.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Appearance.border).frame(height: 1)
    }
}

enum StatusIcon {
    static let warningAwake = badge(awake: true)
    static let warning = badge(awake: false)

    private static func badge(awake: Bool) -> NSImage {
        let moon = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: nil)!
        let tint: NSColor = awake ? .systemOrange : .labelColor
        let symbol = moon.withSymbolConfiguration(.init(paletteColors: [tint]))!
        return NSImage(size: NSSize(width: 25, height: 22), flipped: false) { _ in
            symbol.draw(in: NSRect(x: 1, y: 2, width: 18, height: 18))
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: 17, y: 14, width: 7, height: 7)).fill()
            return true
        }
    }

    static let awake: NSImage = {
        let tint = NSColor(calibratedRed: 1, green: 0.7, blue: 0.14, alpha: 1)
        let symbol = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
            )!
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { _ in
            let glow = NSShadow()
            glow.shadowColor = tint.withAlphaComponent(0.75)
            glow.shadowBlurRadius = 6
            glow.set()
            symbol.draw(in: NSRect(x: 3, y: 3, width: 16, height: 16))
            return true
        }
        image.isTemplate = false
        return image
    }()
}

@MainActor
enum ProviderIcon {
    private static func image(bundleID: String, resource: String) -> NSImage? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        return NSImage(contentsOf: app.appendingPathComponent("Contents/Resources/\(resource)"))
    }

    private static func bundledImage(_ name: String, extension ext: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Icons") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    /// Borrowed from the Claude desktop app's tray icon rather than bundled.
    /// Without that app installed (or if it renames the resource) this is nil
    /// and `ProviderMark` falls back to a dot in the provider's color.
    static let claude = image(
        bundleID: "com.anthropic.claudefordesktop",
        resource: "TrayIconTemplate@3x.png"
    ) ?? image(
        bundleID: "com.anthropic.claudefordesktop",
        resource: "TrayIconTemplate-Dark@3x.png"
    )
    static let codex = bundledImage("codex", extension: "png")
    static let copilot: NSImage? = {
        let image = bundledImage("copilot", extension: "svg")
        image?.isTemplate = true
        return image
    }()
}

struct InsomniaWordmark: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "moon.stars.fill")
                .font(.system(size: 19))
                .foregroundStyle(Appearance.awake)
            Text("insomnia").font(Typography.display(26.56)).tracking(-1.33)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("insomnia")
    }
}
