//
//  AppearanceSettingsView.swift
//  SoSimple
//
//  Lets the user pick the window background colour shown behind the rounded
//  editor / tasks panels and under the Pinned sidebar.
//

import AppKit
import SwiftUI

enum WindowBackgroundSetting {
    static let storageKey = "subnote.windowBackgroundColor"
    /// Default dark gray (white 0.2).
    static let defaultHex = "#333333"

    static let presets: [(name: String, hex: String)] = [
        ("Graphite", "#333333"),
        ("Charcoal", "#1E1E20"),
        ("Slate", "#2E3440"),
        ("Navy", "#1F2A44"),
        ("Forest", "#23332B"),
        ("Plum", "#352838"),
        ("Mocha", "#3A302A"),
        ("Silver", "#C9CBCF"),
    ]

    static func color(from hex: String) -> Color {
        Color(nsColor: nsColor(from: hex))
    }

    static func nsColor(from hex: String) -> NSColor {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else {
            return NSColor(white: 0.2, alpha: 1)
        }
        return NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }

    static func hex(from color: Color) -> String {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(white: 0.2, alpha: 1)
        return String(
            format: "#%02X%02X%02X",
            Int((ns.redComponent * 255).rounded()),
            Int((ns.greenComponent * 255).rounded()),
            Int((ns.blueComponent * 255).rounded())
        )
    }

    /// Whether content drawn directly on this background should use light (dark-mode) text.
    static func prefersLightContent(_ hex: String) -> Bool {
        let ns = nsColor(from: hex).usingColorSpace(.sRGB) ?? NSColor(white: 0.2, alpha: 1)
        let luminance = 0.2126 * ns.redComponent + 0.7152 * ns.greenComponent + 0.0722 * ns.blueComponent
        return luminance < 0.55
    }
}

struct AppearanceSettingsView: View {
    @AppStorage(WindowBackgroundSetting.storageKey) private var backgroundHex = WindowBackgroundSetting.defaultHex

    var body: some View {
        Form {
            Section {
                ColorPicker(
                    "Background color",
                    selection: Binding(
                        get: { WindowBackgroundSetting.color(from: backgroundHex) },
                        set: { backgroundHex = WindowBackgroundSetting.hex(from: $0) }
                    ),
                    supportsOpacity: false
                )

                LabeledContent("Presets") {
                    HStack(spacing: 8) {
                        ForEach(WindowBackgroundSetting.presets, id: \.hex) { preset in
                            swatch(preset.name, hex: preset.hex)
                        }
                    }
                }

                HStack {
                    Spacer()
                    Button("Reset to Default") {
                        backgroundHex = WindowBackgroundSetting.defaultHex
                    }
                    .disabled(backgroundHex.caseInsensitiveCompare(WindowBackgroundSetting.defaultHex) == .orderedSame)
                }
            } header: {
                Text("Window")
            } footer: {
                Text("Shown behind the editor and Tasks panels and under the Pinned sidebar.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 260)
    }

    private func swatch(_ name: String, hex: String) -> some View {
        let isSelected = backgroundHex.caseInsensitiveCompare(hex) == .orderedSame
        return Button {
            backgroundHex = hex
        } label: {
            Circle()
                .fill(WindowBackgroundSetting.color(from: hex))
                .frame(width: 20, height: 20)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 1))
                .overlay(
                    Circle()
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .padding(-3)
                        .opacity(isSelected ? 1 : 0)
                )
        }
        .buttonStyle(.plain)
        .help(name)
    }
}

struct SubnoteSettingsView: View {
    var body: some View {
        TabView {
            AppearanceSettingsView()
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
            AISettingsView()
                .tabItem { Label("AI", systemImage: "sparkles") }
        }
    }
}
