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
    'let undoManager = NSApp.keyWindow?.firstResponder?.undoManager ?? NSApp.keyWindow?.undoManager',
    'let undoManager: UndoManager? = testUndoManager')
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
        print("Outline move regression checks passed")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='outline-move-tests-') as directory:
    path = Path(directory)
    swift = path / 'OutlineMoveTests.swift'
    swift.write_text(source)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path',
                    str(path / 'ModuleCache'), str(swift), '-o', str(path / 'tests')], check=True)
    subprocess.run([str(path / 'tests')], check=True)
