//
//  AppearanceSettingsView.swift
//  SoSimple
//
//  Lets the user pick background colours, separately for light and dark mode, for the
//  window (behind the rounded panels and under the Pinned sidebar), the main editor
//  panel and the Tasks sidebar.
//

import AppKit
import SwiftUI

/// A part of the workspace whose background colour can be customised.
enum BackgroundSurface: String, CaseIterable, Identifiable {
    case window
    case editor
    case tasks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .window: return "Window & Pinned Sidebar"
        case .editor: return "Main View"
        case .tasks: return "Tasks Sidebar"
        }
    }

    var footer: String {
        switch self {
        case .window: return "Shown behind the editor and Tasks panels and under the Pinned sidebar."
        case .editor: return "Background of the main notes panel."
        case .tasks: return "Background of the Tasks sidebar on the right."
        }
    }

    func storageKey(for scheme: ColorScheme) -> String {
        switch (self, scheme) {
        // The original single window colour setting now serves as the dark-mode value.
        case (.window, .dark): return WindowBackgroundSetting.storageKey
        case (.window, _): return WindowBackgroundSetting.storageKey + ".light"
        case (.editor, .dark): return "subnote.editorBackgroundColor.dark"
        case (.editor, _): return "subnote.editorBackgroundColor.light"
        case (.tasks, .dark): return "subnote.tasksBackgroundColor.dark"
        case (.tasks, _): return "subnote.tasksBackgroundColor.light"
        }
    }

    func defaultHex(for scheme: ColorScheme) -> String {
        switch (self, scheme) {
        case (.window, _): return WindowBackgroundSetting.defaultHex
        case (.editor, .dark): return "#141417"
        case (.tasks, .dark): return "#131316"
        case (.editor, _), (.tasks, _): return "#FFFFFF"
        }
    }

    func presets(for scheme: ColorScheme) -> [(name: String, hex: String)] {
        switch (self, scheme) {
        case (.window, .dark):
            return [
                ("Graphite", "#333333"),
                ("Charcoal", "#1E1E20"),
                ("Slate", "#2E3440"),
                ("Navy", "#1F2A44"),
                ("Forest", "#23332B"),
                ("Plum", "#352838"),
                ("Mocha", "#3A302A"),
            ]
        case (.window, _):
            return [
                ("Graphite", "#333333"),
                ("Silver", "#C9CBCF"),
                ("Mist", "#E4E5E8"),
                ("Sky", "#DCE4EE"),
                ("Sage", "#DDE5DD"),
                ("Sand", "#E8E2D6"),
                ("Blush", "#EEDFE0"),
            ]
        case (.editor, .dark), (.tasks, .dark):
            return [
                ("Default", defaultHex(for: .dark)),
                ("Black", "#000000"),
                ("Charcoal", "#1E1E20"),
                ("Slate", "#232833"),
                ("Navy", "#18202F"),
                ("Forest", "#18221D"),
                ("Mocha", "#241E1A"),
            ]
        case (.editor, _), (.tasks, _):
            return [
                ("White", "#FFFFFF"),
                ("Paper", "#FAFAF7"),
                ("Snow", "#F5F5F7"),
                ("Cream", "#FBF7EE"),
                ("Mint", "#F2F7F3"),
                ("Ice", "#F1F5FA"),
                ("Rose", "#FBF3F3"),
            ]
        }
    }

    /// The stored colour for this surface in the given appearance.
    func hex(for scheme: ColorScheme, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: storageKey(for: scheme)) ?? defaultHex(for: scheme)
    }
}

enum WindowBackgroundSetting {
    static let storageKey = "subnote.windowBackgroundColor"
    /// Default dark gray (white 0.2).
    static let defaultHex = "#333333"

    /// Before light/dark colours were separate, one window colour applied to both modes.
    /// Carry that choice over to light mode so existing users see no change.
    static func migrateLegacyWindowColorIfNeeded(defaults: UserDefaults = .standard) {
        let lightKey = BackgroundSurface.window.storageKey(for: .light)
        guard defaults.object(forKey: lightKey) == nil,
              let legacy = defaults.string(forKey: storageKey) else { return }
        defaults.set(legacy, forKey: lightKey)
    }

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

/// Paints a surface's user-chosen background for the current light/dark appearance.
private struct SurfaceBackgroundModifier: ViewModifier {
    let surface: BackgroundSurface
    let ignoresSafeArea: Bool
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage private var lightHex: String
    @AppStorage private var darkHex: String

    init(surface: BackgroundSurface, ignoresSafeArea: Bool) {
        self.surface = surface
        self.ignoresSafeArea = ignoresSafeArea
        _lightHex = AppStorage(wrappedValue: surface.defaultHex(for: .light), surface.storageKey(for: .light))
        _darkHex = AppStorage(wrappedValue: surface.defaultHex(for: .dark), surface.storageKey(for: .dark))
    }

    func body(content: Content) -> some View {
        let color = WindowBackgroundSetting.color(from: colorScheme == .dark ? darkHex : lightHex)
        content.background {
            if ignoresSafeArea {
                color.ignoresSafeArea()
            } else {
                color
            }
        }
    }
}

extension View {
    func surfaceBackground(_ surface: BackgroundSurface, ignoresSafeArea: Bool = false) -> some View {
        modifier(SurfaceBackgroundModifier(surface: surface, ignoresSafeArea: ignoresSafeArea))
    }
}

struct AppearanceSettingsView: View {
    var body: some View {
        Form {
            ForEach(BackgroundSurface.allCases) { surface in
                SurfaceColorSection(surface: surface)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .frame(minHeight: 520)
    }
}

private struct SurfaceColorSection: View {
    let surface: BackgroundSurface
    @AppStorage private var lightHex: String
    @AppStorage private var darkHex: String

    init(surface: BackgroundSurface) {
        self.surface = surface
        _lightHex = AppStorage(wrappedValue: surface.defaultHex(for: .light), surface.storageKey(for: .light))
        _darkHex = AppStorage(wrappedValue: surface.defaultHex(for: .dark), surface.storageKey(for: .dark))
    }

    var body: some View {
        Section {
            colorRow("Light Mode", scheme: .light, hex: $lightHex)
            colorRow("Dark Mode", scheme: .dark, hex: $darkHex)

            HStack {
                Spacer()
                Button("Reset to Default") {
                    lightHex = surface.defaultHex(for: .light)
                    darkHex = surface.defaultHex(for: .dark)
                }
                .disabled(isDefault)
            }
        } header: {
            Text(surface.title)
        } footer: {
            Text(surface.footer)
                .foregroundStyle(.secondary)
        }
    }

    private var isDefault: Bool {
        lightHex.caseInsensitiveCompare(surface.defaultHex(for: .light)) == .orderedSame
            && darkHex.caseInsensitiveCompare(surface.defaultHex(for: .dark)) == .orderedSame
    }

    private func colorRow(_ title: String, scheme: ColorScheme, hex: Binding<String>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                ForEach(surface.presets(for: scheme), id: \.hex) { preset in
                    swatch(preset.name, hex: preset.hex, selection: hex)
                }
                ColorPicker(
                    title,
                    selection: Binding(
                        get: { WindowBackgroundSetting.color(from: hex.wrappedValue) },
                        set: { hex.wrappedValue = WindowBackgroundSetting.hex(from: $0) }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
            }
        }
    }

    private func swatch(_ name: String, hex: String, selection: Binding<String>) -> some View {
        let isSelected = selection.wrappedValue.caseInsensitiveCompare(hex) == .orderedSame
        return Button {
            selection.wrappedValue = hex
        } label: {
            Circle()
                .fill(WindowBackgroundSetting.color(from: hex))
                .frame(width: 18, height: 18)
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
            DraftsSettingsView()
                .tabItem { Label("Drafts", systemImage: "tray.and.arrow.down") }
        }
    }
}
