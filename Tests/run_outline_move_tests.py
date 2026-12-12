#!/usr/bin/env python3
"""Run the production outline model in memory without loading or saving user data.

The app has no test target. Compile its model prefix, replacing only persistence
setup and the window-based undo-manager lookup for this command-line harness.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'SoSimple/ContentView.swift').read_text()
source = source[:source.index('struct ContentView: View {')]
start = source.index('    init() {', source.index('final class OutlineStore:'))
end = source.index('    deinit {', start)
source = source[:start] + '''    init(testItems: [OutlineItem]) {
        storageURL = URL(fileURLWithPath: "/dev/null")
        syncMonitor = SyncStatusMonitor(url: storageURL)
        isLoadingItems = true
        items = testItems
        rebuildIndexes()
        isLoadingItems = false
    }

''' + source[end:]
start = source.index('    private func scheduleSave() {')
end = source.index('    private func flushPendingSave()', start)
source = source[:start] + '    private func scheduleSave() {}\n\n' + source[end:]
source = source.replace(
    'let undoManager = preferredUndoManager\n'
    '            ?? NSApp.keyWindow?.firstResponder?.undoManager\n'
    '            ?? NSApp.keyWindow?.undoManager',
    'let undoManager: UndoManager? = preferredUndoManager ?? testUndoManager')
source += r'''
@MainActor private let testUndoManager = UndoManager()

@main struct OutlineMoveTests {
    @MainActor static func main() {
        let leaf = OutlineItem(title: "Leaf")
        let a = OutlineItem(title: "A", children: [leaf])
        let hidden = OutlineItem(title: "Done", isComplete: true)
        let b = OutlineItem(title: "B")
        let c = OutlineItem(title: "C")
        let original = [a, hidden, b, c]
        let store = OutlineStore(testItems: original)
        testUndoManager.groupsByEvent = false

        func unchanged(_ operation: () -> Void) {
            let before = store.items
            testUndoManager.removeAllActions()
            operation()
            precondition(store.items == before, "Rejected operation changed tree")
            precondition(!testUndoManager.canUndo, "Rejected operation registered undo")
        }
        unchanged { precondition(!store.move(a.id, to: .child, relativeTo: leaf.id)) }
        unchanged { store.indent(a.id, under: leaf.id) }
        unchanged { store.indent(b.id, under: UUID()) }
        unchanged { precondition(!store.move(b.id, to: .before, relativeTo: UUID())) }
        unchanged { precondition(!store.move(b.id, to: .init(parentID: UUID(), index: 0))) }
        unchanged { precondition(!store.outdent(a.id)) }
        unchanged { precondition(!store.canMove(a.id, relativeTo: a.id)) }
        unchanged { precondition(store.indentUnderPreviousSibling(leaf.id) == nil) }

        // A visible predecessor's child must not become the indent parent.
        testUndoManager.beginUndoGrouping()
        precondition(store.indentUnderPreviousSibling(b.id, skippingCompleted: true) == a.id)
        testUndoManager.endUndoGrouping()
        precondition(store.item(for: a.id)?.children.map(\.id) == [leaf.id, b.id])
        precondition(store.parentID(for: b.id) == a.id)
        testUndoManager.undo()
        precondition(store.items == original)
        testUndoManager.redo()
        precondition(store.parentID(for: b.id) == a.id)

        testUndoManager.beginUndoGrouping()
        precondition(store.outdent(b.id))
        testUndoManager.endUndoGrouping()
        precondition(store.items.map(\.id) == [a.id, b.id, hidden.id, c.id])
        testUndoManager.undo()
        precondition(store.parentID(for: b.id) == a.id)
        testUndoManager.redo()

        // Expanded-row drop boundary inserts before its existing first child.
        testUndoManager.beginUndoGrouping()
        precondition(store.move(c.id, to: .init(parentID: a.id, index: 0)))
        testUndoManager.endUndoGrouping()
        precondition(store.item(for: a.id)?.children.map(\.id) == [c.id, leaf.id])
        testUndoManager.undo()
        precondition(store.items.map(\.id) == [a.id, b.id, hidden.id, c.id])

        testUndoManager.beginUndoGrouping()
        precondition(store.move(c.id, to: .before, relativeTo: a.id))
        testUndoManager.endUndoGrouping()
        precondition(store.items.map(\.id) == [c.id, a.id, b.id, hidden.id])
        testUndoManager.beginUndoGrouping()
        precondition(store.move(c.id, to: .after, relativeTo: hidden.id))
        testUndoManager.endUndoGrouping()
        precondition(store.items.map(\.id) == [a.id, b.id, hidden.id, c.id])
        testUndoManager.beginUndoGrouping()
        precondition(store.move(c.id, to: .child, relativeTo: b.id))
        testUndoManager.endUndoGrouping()
        precondition(store.item(for: b.id)?.children.map(\.id) == [c.id])

        // Cut then paste: removed notes come back after the anchor, and an
        // empty anchor with sub-notes keeps them instead of being overwritten.
        let cutParent = OutlineItem(title: "Cut", children: [OutlineItem(title: "Child")])
        let emptyWithChildren = OutlineItem(title: "", children: [OutlineItem(title: "Keep")])
        let anchor = OutlineItem(title: "Anchor")
        let pasteStore = OutlineStore(testItems: [anchor, cutParent, emptyWithChildren])
        testUndoManager.beginUndoGrouping()
        let cutCopies = pasteStore.copyableItems(for: [cutParent.id, cutParent.children[0].id])
        precondition(cutCopies.map(\.id) == [cutParent.id], "Copy must include only selected roots")
        pasteStore.removeItems(with: [cutParent.id, cutParent.children[0].id], actionName: "Cut Notes")
        precondition(pasteStore.items.map(\.id) == [anchor.id, emptyWithChildren.id])
        precondition(pasteStore.pasteOutline(cutCopies, at: anchor.id) == cutParent.id)
        precondition(pasteStore.items.map(\.id) == [anchor.id, cutParent.id, emptyWithChildren.id])
        let pasted = OutlineItem(title: "Pasted")
        precondition(pasteStore.pasteOutline([pasted], at: emptyWithChildren.id) == pasted.id)
        precondition(pasteStore.item(for: emptyWithChildren.id)?.children.map(\.title) == ["Keep"])
        let emptyStore = OutlineStore(testItems: [])
        precondition(emptyStore.pasteOutline([pasted], intoChildrenOf: nil) == pasted.id)
        precondition(emptyStore.items.map(\.id) == [pasted.id])
        testUndoManager.endUndoGrouping()

        // Multi-row indent/outdent keeps order and is one undo step.
        let p = OutlineItem(title: "P")
        let x = OutlineItem(title: "X")
        let y = OutlineItem(title: "Y")
        let z = OutlineItem(title: "Z")
        let multiOriginal = [p, x, y, z]
        let multiStore = OutlineStore(testItems: multiOriginal)
        testUndoManager.removeAllActions()
        testUndoManager.beginUndoGrouping()
        precondition(multiStore.indentItems([x.id, y.id]) == [p.id])
        testUndoManager.endUndoGrouping()
        precondition(multiStore.item(for: p.id)?.children.map(\.id) == [x.id, y.id])
        precondition(multiStore.items.map(\.id) == [p.id, z.id])
        precondition(multiStore.descendantIDs(of: nil) == [p.id, x.id, y.id, z.id])
        precondition(multiStore.descendantIDs(of: p.id) == [x.id, y.id])
        testUndoManager.beginUndoGrouping()
        precondition(multiStore.outdentItems([x.id, y.id]))
        testUndoManager.endUndoGrouping()
        precondition(multiStore.items.map(\.id) == [p.id, x.id, y.id, z.id])
        testUndoManager.undo()
        precondition(multiStore.item(for: p.id)?.children.map(\.id) == [x.id, y.id])
        testUndoManager.undo()
        precondition(multiStore.items == multiOriginal)
        // The first row has no previous sibling, so the next selected row must
        // not be nested under it.
        let firstRowStore = OutlineStore(testItems: multiOriginal)
        precondition(firstRowStore.indentItems([p.id, x.id]).isEmpty)
        precondition(firstRowStore.items.map(\.id) == [p.id, x.id, y.id, z.id])
        // Blocked parents keep their children.
        let blockedStore = OutlineStore(testItems: [OutlineItem(title: "Q", children: [x])])
        precondition(!blockedStore.outdentItems([x.id], blockedParentIDs: [blockedStore.items[0].id]))
        // Bulk completion completes all, then reopens all.
        testUndoManager.beginUndoGrouping()
        multiStore.toggleComplete([x.id, y.id])
        precondition(multiStore.isComplete(x.id) && multiStore.isComplete(y.id))
        multiStore.toggleComplete([x.id, y.id])
        precondition(!multiStore.isComplete(x.id) && !multiStore.isComplete(y.id))
        testUndoManager.endUndoGrouping()

        // AI change markers ignore deletion and index shifts from insertion/removal.
        let aiOriginal = OutlineItem(title: "Page", children: [a, b, c])
        func changes(_ children: [OutlineItem]) -> Set<UUID> {
            var edited = aiOriginal
            edited.children = children
            return AIChangeDiff.changedIDs(from: aiOriginal, to: edited)
        }
        let added = OutlineItem(title: "New")
        precondition(changes([added, a, b, c]) == [added.id])
        precondition(changes([a, c]).isEmpty)
        precondition(changes([c, b, a]) == [a.id, c.id])
        var renamed = a
        renamed.title = "Renamed"
        var completed = b
        completed.isComplete = true
        var tagged = c
        tagged.tags = ["i"]
        precondition(changes([renamed, completed, tagged]) == [a.id, b.id, c.id])
        var movedFrom = a
        movedFrom.children = []
        var movedTo = b
        movedTo.children = [leaf]
        precondition(changes([movedFrom, movedTo, c]) == [leaf.id])
        var expanded = a
        expanded.isExpanded.toggle()
        precondition(changes([expanded, b, c]).isEmpty)

        // Whole-page AI edits and note edits use the supplied window undo manager.
        let aiStore = OutlineStore(testItems: [aiOriginal])
        let aiUndo = UndoManager()
        aiUndo.groupsByEvent = false
        aiUndo.beginUndoGrouping()
        aiStore.replaceRootItems(with: [added], actionName: "AI Edit", undoManager: aiUndo)
        aiUndo.endUndoGrouping()
        precondition(aiStore.items == [added])
        aiUndo.undo()
        precondition(aiStore.items == [aiOriginal])
        aiUndo.redo()
        precondition(aiStore.items == [added])
        var editedNote = added
        editedNote.title = "Edited"
        aiUndo.beginUndoGrouping()
        precondition(aiStore.replaceItem(with: added.id, using: editedNote, undoManager: aiUndo))
        aiUndo.endUndoGrouping()
        aiUndo.undo()
        precondition(aiStore.items == [added])
        aiStore.flashHighlight([added.id])
        precondition(aiStore.highlightedItemIDs == [added.id])

        // Drafts: headers vs notes, path matching, pushing.
        let todos = OutlineItem(title: "Todos", children: [OutlineItem(title: "Fix footer")])
        let otherTodos = OutlineItem(title: "Todos", children: [OutlineItem(title: "Call bank")])
        let project = OutlineItem(title: "Project", children: [todos, OutlineItem(title: "Spec draft")])
        let other = OutlineItem(title: "Other", children: [otherTodos])
        let company = OutlineItem(title: "Company", children: [project, other])
        let ideas = OutlineItem(title: "Ideas", children: [OutlineItem(title: "Dark mode")])
        let draftTree = [company, ideas, OutlineItem(title: "Done thing", isComplete: true)]
        let headers = DraftHeaderIndex.headers(in: draftTree)
        let headerIDs = Set(headers.map(\.id))
        precondition(headerIDs == [company.id, project.id, todos.id, other.id, otherTodos.id, ideas.id],
                     "Only notes with subnotes and open top-level notes are headers")
        precondition(DraftHeaderIndex.rank("project todo", in: headers).first?.header.id == todos.id,
                     "project todo files into Project › Todos")
        precondition(DraftHeaderIndex.rank("other todos", in: headers).first?.header.id == otherTodos.id)
        precondition(DraftHeaderIndex.confidentMatch("todo", in: headers) == nil, "Ambiguous todo isn't auto-filed")
        precondition(DraftHeaderIndex.confidentMatch("project todo", in: headers)?.id == todos.id)
        let colonRoute = DraftHeaderIndex.localRoute("project todo: buy milk", headers: headers)
        precondition(colonRoute == DraftRoute(text: "buy milk", headerID: todos.id))
        let toRoute = DraftHeaderIndex.localRoute("add buy milk to project todos", headers: headers)
        precondition(toRoute == DraftRoute(text: "Buy milk", headerID: todos.id))
        precondition(DraftHeaderIndex.localRoute("random thought", headers: headers).isUnfiled)

        let agentPath = ["Leap Studio*C", "In development", "AgentConductor", "TODO"]
        precondition(DraftHeaderIndex.strippingPlace(
            from: "Agent Conductor to-dos and to-do saying dark mode support", path: agentPath
        ) == "Dark mode support")
        precondition(DraftHeaderIndex.strippingPlace(from: "project todo buy milk", path: ["Company", "Project", "Todos"]) == "Buy milk")
        precondition(DraftHeaderIndex.strippingPlace(from: "Fix the footer", path: ["Company", "Project", "Todos"]) == "Fix the footer",
                     "Text that doesn't open with the place is left alone")
        let emptyTodo = OutlineItem(title: "TODO")
        let agent = OutlineItem(title: "AgentConductor", children: [emptyTodo, OutlineItem(title: "Website")])
        let agentHeaders = DraftHeaderIndex.headers(in: [OutlineItem(title: "Leap Studio", children: [agent])])
        precondition(agentHeaders.contains { $0.id == emptyTodo.id }, "An empty TODO list is a header")
        precondition(DraftHeaderIndex.rank("agent conductor to-dos", in: agentHeaders).first?.header.id == emptyTodo.id)

        let draftStore = OutlineStore(testItems: draftTree)
        func grouped<T>(_ body: () -> T) -> T {
            testUndoManager.beginUndoGrouping()
            defer { testUndoManager.endUndoGrouping() }
            return body()
        }
        let pushed = OutlineItem(title: "Buy milk")
        guard case .success(let landed) = grouped({ draftStore.pushDraft(pushed, under: todos.id, newHeader: nil) }) else {
            preconditionFailure("Push into an existing header")
        }
        precondition(landed == todos.id)
        precondition(draftStore.item(for: todos.id)?.children.last?.id == pushed.id)
        let idea = OutlineItem(title: "Offline mode")
        guard case .success(let newHeaderID) = grouped({ draftStore.pushDraft(idea, under: nil, newHeader: "App ideas") }),
              let newHeaderID else { preconditionFailure("Push with a new header") }
        precondition(draftStore.item(for: newHeaderID)?.children.map(\.id) == [idea.id])
        let second = OutlineItem(title: "Widgets")
        guard case .success(let reusedID) = grouped({ draftStore.pushDraft(second, under: nil, newHeader: "app ideas") }) else {
            preconditionFailure("Push into a reused header")
        }
        precondition(reusedID == newHeaderID, "Same-named new header is reused")
        guard case .failure = grouped({ draftStore.pushDraft(OutlineItem(title: "Lost"), under: UUID(), newHeader: nil) }) else {
            preconditionFailure("Push into a missing parent fails")
        }

        // Draft bullets: brainstorm inside a draft, nested, pushed as subnotes.
        let draftFile = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString).json")
        let bulletDrafts = DraftStore(fileURL: draftFile)
        let ideaDraftID = bulletDrafts.addPlaceholder("Offline mode")
        bulletDrafts.update(ideaDraftID) { $0.isSorting = false; $0.headerID = todos.id }
        let root = DraftFocus(draftID: ideaDraftID)
        let syncID = bulletDrafts.addBullet("Sync later", at: root)!
        bulletDrafts.addBullet("Cache pages", at: root)
        bulletDrafts.addBullet("Use a queue", at: root.opening(syncID))
        let pending = bulletDrafts.addBullet(DraftStore.transcribingText, at: root, isTranscribing: true)!
        precondition(bulletDrafts.bullets(at: root.opening(syncID))?.map(\.text) == ["Use a queue"])
        precondition(bulletDrafts.titles(for: root.opening(syncID)) == ["Offline mode", "Sync later"])
        bulletDrafts.setTitle("Sync when online", at: root.opening(syncID))
        precondition(bulletDrafts.draft(ideaDraftID)?.bulletCount == 4)
        precondition(DraftStore(fileURL: draftFile).draft(ideaDraftID)?.bullets.map(\.text) == ["Sync when online", "Cache pages"],
                     "Bullets persist; unfinished transcriptions don't")
        bulletDrafts.removeBullet(pending, at: root)
        let bulletStore = OutlineStore(testItems: draftTree)
        testUndoManager.beginUndoGrouping()
        let pushedDraft = bulletDrafts.push(bulletDrafts.draft(ideaDraftID)!, using: bulletStore.pushDraft)
        testUndoManager.endUndoGrouping()
        precondition(pushedDraft != nil && bulletDrafts.draft(ideaDraftID) == nil)
        let pushedNote = bulletStore.item(for: pushedDraft!.noteID)!
        precondition(pushedNote.title == "Offline mode")
        precondition(pushedNote.children.map(\.title) == ["Sync when online", "Cache pages"])
        precondition(pushedNote.children[0].children.map(\.title) == ["Use a queue"])
        try? FileManager.default.removeItem(at: draftFile)

        print("Outline move and AI change regression checks passed")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='outline-move-tests-') as directory:
    path = Path(directory)
    swift = path / 'OutlineMoveTests.swift'
    swift.write_text(source)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-default-isolation', 'MainActor',
                    '-module-cache-path',
                    str(path / 'ModuleCache'), str(swift), str(root / 'SoSimple/SyncStatus.swift'),
                    str(root / 'SoSimple/NoteAgent.swift'),
                    str(root / 'SoSimple/NoteNavigator.swift'),
                    str(root / 'SoSimple/InstructionSpellFixer.swift'),
                    str(root / 'SoSimple/DraftRouting.swift'),
                    str(root / 'SoSimple/DraftStore.swift'),
                    '-o', str(path / 'tests')], check=True)
    subprocess.run([str(path / 'tests')], check=True)
