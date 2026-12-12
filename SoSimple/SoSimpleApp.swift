//
//  SoSimpleApp.swift
//  SoSimple
//
//  Created by thameemh on 2-6-26.
//

import SwiftUI
import AppKit

@main
struct SoSimpleApp: App {
    @StateObject private var store = OutlineStore()
    @State private var tabController = NativeTabController()

    init() {
        NSWindow.allowsAutomaticWindowTabbing = true
        WindowBackgroundSetting.migrateLegacyWindowColorIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            WorkspaceView(store: store)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("Copy Selection") {
                    NotificationCenter.default.post(name: .copyWorkspaceSelection, object: nil)
                }
            }

            CommandGroup(after: .newItem) {
                Button("New Tab") {
                    tabController.openTab(store: store)
                }
                .keyboardShortcut("t", modifiers: .command)

                Button("Jump to Note…") {
                    NotificationCenter.default.post(name: .openWorkspaceSearch, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Button("Find in Current Note") {
                    NotificationCenter.default.post(name: .findInWorkspacePane, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Back") {
                    NotificationCenter.default.post(name: .navigateWorkspacePane, object: nil, userInfo: ["forward": false])
                }
                .keyboardShortcut("[", modifiers: .command)

                Button("Forward") {
                    NotificationCenter.default.post(name: .navigateWorkspacePane, object: nil, userInfo: ["forward": true])
                }
                .keyboardShortcut("]", modifiers: .command)

                Button("Toggle Split View") {
                    NotificationCenter.default.post(name: .toggleWorkspaceSplitView, object: nil)
                }
                .keyboardShortcut(.downArrow, modifiers: [.command, .shift])

                Button("Toggle Pins Sidebar") {
                    NotificationCenter.default.post(name: .toggleWorkspacePinnedSidebar, object: nil)
                }
                .keyboardShortcut("p", modifiers: .command)

                Button("Toggle Tasks Sidebar") {
                    NotificationCenter.default.post(name: .toggleWorkspaceTaskSidebar, object: nil)
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("Toggle Drafts") {
                    NotificationCenter.default.post(name: .toggleWorkspaceDrafts, object: nil)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }

        Settings {
            SubnoteSettingsView()
        }
    }
}

@MainActor
final class NativeTabController: NSObject, NSWindowDelegate {
    private var retainedWindows: [NSWindow] = []

    func openTab(store: OutlineStore) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        configure(window)
        window.contentViewController = NSHostingController(rootView: WorkspaceView(store: store))
        window.delegate = self
        retainedWindows.append(window)

        if let activeWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            configure(activeWindow)
            activeWindow.addTabbedWindow(window, ordered: .above)
        } else {
            window.center()
        }

        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }
        retainedWindows.removeAll { $0 === closedWindow }
    }

    private func configure(_ window: NSWindow) {
        window.title = "Subnote"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "SubnoteOutlineWindow"
    }
}
