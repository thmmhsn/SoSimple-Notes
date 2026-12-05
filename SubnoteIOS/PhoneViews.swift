import SwiftUI
import UIKit

private struct ContainedPhoneListRow: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(minHeight: 58)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color(white: 0.10))
            )
            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

private extension View {
    func containedListRow(isSelected: Bool = false) -> some View {
        modifier(ContainedPhoneListRow(isSelected: isSelected))
    }
}

enum PhoneNotesRoute: Hashable {
    case note(UUID)

    var noteID: UUID {
        switch self {
        case .note(let id):
            id
        }
    }
}

private struct ReturnSubmittingTextView: UIViewRepresentable {
    @Binding var text: String
    let isFocused: Bool
    var isEditable = true
    let isComplete: Bool
    let onFocus: () -> Void
    let onBlur: () -> Void
    let onSubmit: () -> Void

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.returnKeyType = .next
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self

        if textView.text != text {
            let selection = textView.selectedRange
            textView.text = text
            textView.selectedRange = NSRange(
                location: min(selection.location, (text as NSString).length),
                length: 0
            )
        }
        textView.isEditable = isEditable
        textView.textColor = isComplete ? .secondaryLabel : .label

        if isFocused, isEditable, !textView.isFirstResponder {
            let coordinator = context.coordinator
            DispatchQueue.main.async {
                guard coordinator.parent.isFocused,
                      coordinator.parent.isEditable,
                      textView.window != nil else { return }
                _ = textView.becomeFirstResponder()
            }
        } else if (!isFocused || !isEditable), textView.isFirstResponder {
            DispatchQueue.main.async {
                _ = textView.resignFirstResponder()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ReturnSubmittingTextView

        init(parent: ReturnSubmittingTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onFocus()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onBlur()
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard parent.isEditable else { return false }
            guard text.contains("\n") else { return true }
            parent.onSubmit()
            return false
        }
    }
}

struct PhoneOutlineView: View {
    @ObservedObject var store: OutlineStore
    @Binding var navigationPath: [PhoneNotesRoute]
    let hidesCompletedItems: Bool
    @Binding var globalHideDone: Bool
    @Binding var isSearchPresented: Bool

    @State private var selectedItemIDs = Set<UUID>()
    @State private var isSelecting = false
    @State private var pendingMoveID: UUID?
    @State private var pendingNavigationEditingItemID: UUID?
    @State private var editingItemID: UUID?
    @FocusState private var focusedTitleItemID: UUID?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            outlineScreen(focusedItemID: nil)
                .navigationDestination(for: PhoneNotesRoute.self) { route in
                    if store.containsItem(route.noteID) {
                        outlineScreen(focusedItemID: route.noteID)
                    } else {
                        ContentUnavailableView(
                            "Note Not Found",
                            systemImage: "doc.questionmark",
                            description: Text("This note may have been moved or deleted.")
                        )
                    }
                }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                selectionBar
            }
        }
        .sheet(isPresented: Binding(get: {
            pendingMoveID != nil
        }, set: { isPresented in
            if !isPresented {
                pendingMoveID = nil
            }
        })) {
            if let pendingMoveID {
                MoveNoteSheet(store: store, movingID: pendingMoveID) {
                    self.pendingMoveID = nil
                }
            }
        }
        .onChange(of: store.items) { _, _ in
            reconcileUIState()
        }
        .onChange(of: focusedTitleItemID) { oldValue, newValue in
            if let oldValue {
                store.endTitleEditing(oldValue)
            }
            if let newValue {
                store.beginTitleEditing(newValue)
            }
        }
        .onChange(of: navigationPath) { _, _ in
            editingItemID = pendingNavigationEditingItemID
            pendingNavigationEditingItemID = nil
            focusedTitleItemID = nil
            selectedItemIDs = []
            isSelecting = false
        }
    }

    private func outlineScreen(focusedItemID: UUID?) -> some View {
        let visibleItems = store.visibleItems(
            focusedItemID: focusedItemID,
            hidesCompletedItems: hidesCompletedItems
        )
        let pinnedItems: [TaggedOutlineItem] = {
            guard focusedItemID == nil else { return [] }
            let items = store.pinnedItems()
            guard hidesCompletedItems else { return items }
            return items.filter { !store.isComplete($0.id) }
        }()

        return List {
            if let focused = store.focusedItem(focusedItemID: focusedItemID) {
                Section {
                    focusedTitleRow(focused)
                }
            }

            if !pinnedItems.isEmpty {
                Section {
                    ForEach(pinnedItems) { item in
                        pinnedRow(item)
                    }
                } header: {
                    Text("Pinned")
                }
            }

            Section {
                ForEach(visibleItems) { item in
                    outlineRow(item, focusedItemID: focusedItemID)
                }
            } header: {
                if focusedItemID == nil {
                    Text("All Notes")
                }
            }

            Section {
                addNoteRow(focusedItemID: focusedItemID)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .navigationTitle(navigationTitle(focusedItemID: focusedItemID))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                outlineMenu(focusedItemID: focusedItemID)
                Button {
                    undoLastChange()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(!store.canUndo)
                .accessibilityLabel("Undo")

                Button {
                    redoLastChange()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .disabled(!store.canRedo)
                .accessibilityLabel("Redo")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search notes")
            }
        }
    }

    private func addNoteRow(focusedItemID: UUID?) -> some View {
        Button {
            addItemForCurrentView(focusedItemID: focusedItemID)
        } label: {
            Label(
                focusedItemID == nil ? "Add Note" : "Add Subnote",
                systemImage: "plus.circle.fill"
            )
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.plain)
        .disabled(isSelecting)
        .containedListRow()
    }

    private func navigationTitle(focusedItemID: UUID?) -> String {
        if let focused = store.focusedItem(focusedItemID: focusedItemID) {
            let title = taskSidebarDisplayTitle(focused.title)
            return title.isEmpty ? "Untitled" : title
        }
        return "Home"
    }

    private func outlineMenu(focusedItemID: UUID?) -> some View {
        Menu {
            Button {
                isSelecting.toggle()
                editingItemID = nil
                focusedTitleItemID = nil
                selectedItemIDs = []
            } label: {
                Label(isSelecting ? "Done Selecting" : "Select Notes", systemImage: "checkmark.circle")
            }

            Toggle(isOn: $globalHideDone) {
                Label("Hide Done Globally", systemImage: "checkmark.circle")
            }

            Button {
                store.loadExternalChanges()
            } label: {
                Label("Reload iCloud Data", systemImage: "arrow.clockwise")
            }

            if let focusedItemID {
                Button {
                    copyItems([focusedItemID])
                } label: {
                    Label("Copy Focused Note", systemImage: "doc.on.doc")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private func undoLastChange() {
        store.undo()
        editingItemID = nil
        focusedTitleItemID = nil
        selectedItemIDs = []
    }

    private func redoLastChange() {
        store.redo()
        editingItemID = nil
        focusedTitleItemID = nil
        selectedItemIDs = []
    }

    private var selectionBar: some View {
        HStack(spacing: 18) {
            Button {
                copyItems(selectedItemIDs)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(selectedItemIDs.isEmpty)

            Spacer()

            Text("\(selectedItemIDs.count) selected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            Spacer()

            Button(role: .destructive) {
                store.removeItems(with: selectedItemIDs)
                selectedItemIDs = []
                isSelecting = false
                editingItemID = nil
                focusedTitleItemID = nil
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(selectedItemIDs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func focusedTitleRow(_ focused: OutlineItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(
                "Title",
                text: Binding(
                    get: { store.title(for: focused.id) },
                    set: { store.setTitle($0, for: focused.id) }
                ),
                axis: .vertical
            )
            .font(.title3.weight(.semibold))
            .textFieldStyle(.plain)
            .focused($focusedTitleItemID, equals: focused.id)
            .submitLabel(.next)
            .onSubmit {
                addItemForCurrentView(focusedItemID: focused.id)
            }
        }
        .padding(.vertical, 4)
        .containedListRow()
    }

    private func pinnedRow(_ item: TaggedOutlineItem) -> some View {
        NavigationLink(value: PhoneNotesRoute.note(item.id)) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(taskSidebarDisplayTitle(store.title(for: item.id)))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(store.isComplete(item.id) ? .secondary : .primary)
                        .strikethrough(store.isComplete(item.id))

                    if !item.path.isEmpty {
                        Text(item.path.map(titleHidingSidebarMarkers).joined(separator: " / "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 12)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("Open pinned note")
        .containedListRow()
    }

    private func outlineRow(_ item: VisibleOutlineItem, focusedItemID: UUID?) -> some View {
        let title = Binding(
            get: { store.title(for: item.id) },
            set: { store.setTitle($0, for: item.id) }
        )
        let isComplete = store.isComplete(item.id)

        return HStack(alignment: .top, spacing: 8) {
            if isSelecting {
                Button {
                    toggleSelection(item.id)
                } label: {
                    Image(systemName: selectedItemIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(selectedItemIDs.contains(item.id) ? .accentColor : .secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selectedItemIDs.contains(item.id) ? "Deselect note" : "Select note")

                Button {
                    toggleSelection(item.id)
                } label: {
                    Text(title.wrappedValue.isEmpty ? "Untitled" : title.wrappedValue)
                        .foregroundStyle(isComplete ? .secondary : .primary)
                        .strikethrough(isComplete)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
            } else {
                ReturnSubmittingTextView(
                    text: title,
                    isFocused: editingItemID == item.id,
                    isComplete: isComplete,
                    onFocus: {
                        editingItemID = item.id
                        focusedTitleItemID = nil
                        store.beginTitleEditing(item.id)
                    },
                    onBlur: {
                        store.endTitleEditing(item.id)
                    },
                    onSubmit: {
                        submitOutlineRow(item.id)
                    }
                )
                .frame(minHeight: 44)
                .strikethrough(isComplete)

                NavigationLink(value: PhoneNotesRoute.note(item.id)) {
                    Color.clear
                        .frame(width: 1, height: 44)
                        .accessibilityHidden(true)
                }
                .frame(minWidth: 44, minHeight: 44)
                .buttonStyle(.plain)
                .accessibilityLabel("Open note")
            }
        }
        .contentShape(Rectangle())
        .containedListRow(isSelected: isSelecting && selectedItemIDs.contains(item.id))
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if !isSelecting {
                Button {
                    store.toggleComplete(item.id)
                } label: {
                    Label(isComplete ? "Mark Open" : "Complete", systemImage: isComplete ? "circle" : "checkmark.circle")
                }
                .tint(.green)

                Button {
                    let childID = store.addChild(to: item.id)
                    navigate(to: item.id, editingItemID: childID)
                    focusedTitleItemID = nil
                } label: {
                    Label("Child", systemImage: "plus.square.on.square")
                }
                .tint(.blue)

                Button {
                    if let previousID = previousVisibleItem(before: item.id, focusedItemID: focusedItemID) {
                        store.indent(item.id, under: previousID)
                        navigate(to: previousID, editingItemID: item.id)
                        focusedTitleItemID = nil
                    }
                } label: {
                    Label("Indent", systemImage: "increase.indent")
                }
                .tint(.indigo)
                .disabled(previousVisibleItem(before: item.id, focusedItemID: focusedItemID) == nil)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isSelecting {
                Button(role: .destructive) {
                    _ = store.removeItem(with: item.id)
                    if editingItemID == item.id {
                        editingItemID = nil
                    }
                } label: {
                    Label("Delete", systemImage: "trash")
                }

                Button {
                    pendingMoveID = item.id
                } label: {
                    Label("Move", systemImage: "arrow.up.arrow.down")
                }
                .tint(.orange)

                Button {
                    copyItems([item.id])
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .tint(.gray)
            }
        }
        .contextMenu {
            if !isSelecting {
                Button("Focus") {
                    navigate(to: item.id)
                    focusedTitleItemID = nil
                    editingItemID = nil
                }
                Button("Add Child") {
                    let childID = store.addChild(to: item.id)
                    navigate(to: item.id, editingItemID: childID)
                    focusedTitleItemID = nil
                }
                Button("Outdent") {
                    store.outdent(item.id)
                    editingItemID = item.id
                }
                Button("Move") {
                    pendingMoveID = item.id
                }
                Button("Copy With Subnotes") {
                    copyItems([item.id])
                }
                Button("Paste Outline After") {
                    pasteOutline(at: item.id)
                }
                Button("Toggle Done") {
                    store.toggleComplete(item.id)
                }
                Button("Delete", role: .destructive) {
                    _ = store.removeItem(with: item.id)
                    if editingItemID == item.id {
                        editingItemID = nil
                    }
                }
            }
        }
    }

    private func addItemForCurrentView(focusedItemID: UUID?) {
        focusedTitleItemID = nil
        if let focusedItemID {
            let newID = store.addChild(to: focusedItemID)
            editingItemID = newID
        } else {
            let newID = store.addRoot()
            editingItemID = newID
        }
    }

    private func navigate(to id: UUID, editingItemID: UUID? = nil) {
        let route = PhoneNotesRoute.note(id)
        if navigationPath.last == route {
            self.editingItemID = editingItemID
            return
        }
        pendingNavigationEditingItemID = editingItemID
        navigationPath.append(route)
    }

    private func createRow(afterOrInside id: UUID) {
        let newID = store.addSibling(after: id)
        editingItemID = newID
    }

    private func submitOutlineRow(_ id: UUID) {
        if store.title(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editingItemID = nil
            return
        }
        createRow(afterOrInside: id)
    }

    private func toggleSelection(_ id: UUID) {
        editingItemID = nil
        focusedTitleItemID = nil
        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
        } else {
            selectedItemIDs.insert(id)
        }
    }

    private func copyItems(_ ids: Set<UUID>) {
        let items = store.copyableItems(for: ids)
        guard !items.isEmpty else { return }
        UIPasteboard.general.string = outlinePlainText(from: items)
    }

    private func copyItems(_ ids: [UUID]) {
        copyItems(Set(ids))
    }

    private func pasteOutline(at id: UUID) {
        guard let text = UIPasteboard.general.string else { return }
        let pastedItems = outlineItemsFromPlainText(text)
        guard !pastedItems.isEmpty else { return }
        if let pastedID = store.pasteOutline(pastedItems, at: id) {
            editingItemID = pastedID
        }
    }

    private func reconcileUIState() {
        while let route = navigationPath.last, !store.containsItem(route.noteID) {
            navigationPath.removeLast()
        }
        if let editingItemID, !store.containsItem(editingItemID) {
            self.editingItemID = nil
        }
        if let pendingMoveID, !store.containsItem(pendingMoveID) {
            self.pendingMoveID = nil
        }
        if let pendingNavigationEditingItemID,
           !store.containsItem(pendingNavigationEditingItemID) {
            self.pendingNavigationEditingItemID = nil
        }

        let focusedItemID = navigationPath.last?.noteID
        let visibleIDs = Set(
            store.visibleItems(
                focusedItemID: focusedItemID,
                hidesCompletedItems: hidesCompletedItems
            )
            .map(\.id)
        )
        selectedItemIDs.formIntersection(visibleIDs)
    }

    private func previousVisibleItem(before id: UUID, focusedItemID: UUID?) -> UUID? {
        let ids = store.visibleItems(
            focusedItemID: focusedItemID,
            hidesCompletedItems: hidesCompletedItems
        )
        .map(\.id)
        guard let index = ids.firstIndex(of: id), index > ids.startIndex else {
            return nil
        }
        return ids[ids.index(before: index)]
    }
}

struct PhoneTasksView: View {
    @ObservedObject var store: OutlineStore
    let onOpenItem: (UUID) -> Void

    private enum ProjectFilter: Hashable {
        case all
        case noProject
        case project(String)
    }

    private let noProjectSectionID = "no-project"

    private struct ProjectSection: Identifiable {
        let id: String
        let title: String
        let projectID: UUID?
        let items: [TaggedOutlineItem]
    }

    @AppStorage("subnote.hideDone.tasks") private var hidesCompletedItems = false
    @AppStorage("subnote.groupByProject.tasks") private var groupsByProject = true
    @State private var selectedProjectFilter = ProjectFilter.all
    @State private var editingItemID: UUID?
    @State private var projectPath: [String] = []

    /// Inbox and Later tasks combined into one list.
    private var allTaskItems: [TaggedOutlineItem] {
        var seenIDs = Set<UUID>()
        return (store.taskItems(filteredBy: "i") + store.taskItems(filteredBy: "l")).filter { item in
            seenIDs.insert(item.id).inserted
        }
    }

    private var items: [TaggedOutlineItem] {
        allTaskItems.filter { item in
            // Only a TODO node's direct children are listed; deeper items are reached by opening the row.
            if item.isFromTodoNode, item.depth > 0 {
                return false
            }
            if hidesCompletedItems, store.isComplete(item.id) {
                return false
            }
            switch selectedProjectFilter {
            case .all:
                return true
            case .noProject:
                return item.projectTitle == nil
            case .project(let selectedProjectTitle):
                return item.projectTitle == selectedProjectTitle
            }
        }
    }

    private var projectSections: [ProjectSection] {
        var grouped: [String?: [TaggedOutlineItem]] = [:]
        for item in items {
            grouped[item.projectTitle, default: []].append(item)
        }
        let projects = grouped.keys.compactMap { $0 }
            .sorted { titleHidingSidebarMarkers($0).localizedCaseInsensitiveCompare(titleHidingSidebarMarkers($1)) == .orderedAscending }
        var sections = projects.map { project in
            let projectItems = grouped[project] ?? []
            return ProjectSection(
                id: "project:" + project,
                title: titleHidingSidebarMarkers(project),
                projectID: projectItems.lazy.filter(\.isFromTodoNode).compactMap(\.projectID).first
                    ?? projectItems.lazy.compactMap(\.projectID).first,
                items: projectItems
            )
        }
        if let unassigned = grouped[nil], !unassigned.isEmpty {
            sections.append(ProjectSection(id: noProjectSectionID, title: "No Project", projectID: nil, items: unassigned))
        }
        return sections
    }

    private var projectOptions: [String] {
        Array(Set(allTaskItems.compactMap(\.projectTitle)))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationStack(path: $projectPath) {
            List {
                Section {
                    if items.isEmpty {
                        ContentUnavailableView(
                            "No Tasks",
                            systemImage: "checklist",
                            description: Text("Tap + to add a task.")
                        )
                        .listRowBackground(Color.clear)
                    } else if groupsByProject {
                        ForEach(projectSections) { section in
                            projectRow(section)
                        }
                    } else {
                        ForEach(items) { item in
                            taskRow(item, showsProjectTitle: true)
                        }
                    }

                    addTaskRow(for: nil)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Tasks")
            .navigationDestination(for: String.self) { sectionID in
                projectDetail(sectionID)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        store.undo()
                        editingItemID = nil
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(!store.canUndo)
                    .accessibilityLabel("Undo")

                    Button {
                        store.redo()
                        editingItemID = nil
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                    }
                    .disabled(!store.canRedo)
                    .accessibilityLabel("Redo")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("Hide Done", isOn: $hidesCompletedItems)
                        Toggle("Group by Project", isOn: $groupsByProject)

                        Picker("Project", selection: $selectedProjectFilter) {
                            Text("All Projects").tag(ProjectFilter.all)
                            Text("No Project").tag(ProjectFilter.noProject)
                            ForEach(projectOptions, id: \.self) { project in
                                Text(titleHidingSidebarMarkers(project)).tag(ProjectFilter.project(project))
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Filter tasks")
                }
            }
            .onChange(of: store.items) { _, _ in
                reconcileTaskUIState()
            }
        }
    }

    /// Adds a task. Inside a TODO project it goes into that TODO node; inside a `~` project it becomes
    /// an Inbox-tagged child of the project note; otherwise it goes into the Inbox bucket.
    private func addTaskRow(for section: ProjectSection?) -> some View {
        Button {
            addTask(in: section)
        } label: {
            Label("Add Task", systemImage: "plus.circle.fill")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.plain)
        .containedListRow()
    }

    private func addTask(in section: ProjectSection?) {
        let newID: UUID
        if let section, let projectID = section.projectID {
            newID = store.addChild(to: projectID)
            if !section.items.contains(where: \.isFromTodoNode) {
                store.addTag("i", to: newID)
            }
        } else {
            guard let bucketID = store.taskBucketID(filteredBy: "i") else { return }
            newID = store.addChild(to: bucketID)
            selectedProjectFilter = .all
            if section == nil, groupsByProject {
                projectPath.append(noProjectSectionID)
            }
        }
        editingItemID = newID
    }

    private func reconcileTaskUIState() {
        if let editingItemID, !store.containsItem(editingItemID) {
            self.editingItemID = nil
        }

        if case .project(let selectedProject) = selectedProjectFilter,
           !projectOptions.contains(selectedProject) {
            selectedProjectFilter = .all
        }
    }

    private func projectRow(_ section: ProjectSection) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(section.title)
                .font(.body)
                .foregroundStyle(section.projectID == nil ? .secondary : .primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Text("\(section.items.count)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .frame(minWidth: 32, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingItemID = nil
            projectPath.append(section.id)
        }
        .containedListRow()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            if let projectID = section.projectID {
                Button("Open Project") {
                    editingItemID = nil
                    onOpenItem(projectID)
                }
            }
        }
    }

    @ViewBuilder
    private func projectDetail(_ sectionID: String) -> some View {
        let section = projectSections.first { $0.id == sectionID }
        List {
            if let section {
                ForEach(section.items) { item in
                    taskRow(item, showsProjectTitle: false)
                }
            }
            addTaskRow(for: section)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .navigationTitle(section?.title ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let projectID = section?.projectID {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editingItemID = nil
                        onOpenItem(projectID)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .accessibilityLabel("Open project")
                }
            }
        }
    }

    private func taskRow(_ item: TaggedOutlineItem, showsProjectTitle: Bool) -> some View {
        let title = Binding(
            get: { store.title(for: item.id) },
            set: { store.setTitle($0, for: item.id) }
        )
        let isComplete = store.isComplete(item.id)
        let moveTarget = moveTargetTag(for: item)
        let childCount = item.isFromTodoNode ? store.childCount(for: item.id) : 0
        // TODO items open themselves like regular outline nodes; other tasks open their parent.
        let openID = item.isFromTodoNode ? item.id : (item.parentID ?? item.id)

        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                ReturnSubmittingTextView(
                    text: title,
                    isFocused: editingItemID == item.id,
                    isComplete: isComplete,
                    onFocus: {
                        editingItemID = item.id
                        store.beginTitleEditing(item.id)
                    },
                    onBlur: {
                        store.endTitleEditing(item.id)
                    },
                    onSubmit: {
                        submitTaskRow(item)
                    }
                )
                .frame(minHeight: 44)
                .strikethrough(isComplete)

                if showsProjectTitle, let project = item.projectTitle {
                    Text(titleHidingSidebarMarkers(project))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                editingItemID = nil
                onOpenItem(openID)
            } label: {
                HStack(spacing: 4) {
                    if childCount > 0 {
                        Text("\(childCount)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(childCount > 0 ? "Open note, \(childCount) subitems" : "Open note")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingItemID = item.id
        }
        .containedListRow()
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                store.toggleComplete(item.id)
            } label: {
                Label(isComplete ? "Mark Open" : "Complete", systemImage: isComplete ? "circle" : "checkmark.circle")
            }
            .tint(.green)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                _ = store.removeItem(with: item.id)
                if editingItemID == item.id {
                    editingItemID = nil
                }
            } label: {
                Label("Delete", systemImage: "trash")
            }

            if let moveTarget {
                Button {
                    moveTask(item, to: moveTarget)
                } label: {
                    Label(moveTarget == "l" ? "Later" : "Inbox", systemImage: moveTarget == "l" ? "clock" : "tray")
                }
                .tint(.blue)
            }
        }
        .contextMenu {
            Button("Open") {
                editingItemID = nil
                onOpenItem(item.id)
            }
            Button("Open Parent") {
                editingItemID = nil
                onOpenItem(item.parentID ?? item.id)
            }
            if let moveTarget {
                Button("Move to \(moveTarget == "l" ? "Later" : "Inbox")") {
                    moveTask(item, to: moveTarget)
                }
            }
            Button("Toggle Done") {
                store.toggleComplete(item.id)
            }
            Button("Copy With Subnotes") {
                let items = store.copyableItems(for: [item.id])
                UIPasteboard.general.string = outlinePlainText(from: items)
            }
        }
    }

    private func bucketTag(for item: TaggedOutlineItem) -> String? {
        guard let bucketTitle = item.path.first else { return nil }
        if bucketTitle.compare(inboxTaskTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return "i"
        }
        if bucketTitle.compare(laterTaskTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return "l"
        }
        return nil
    }

    private func supportedTag(for item: TaggedOutlineItem) -> String? {
        item.tags.first { supportedTags.contains($0.lowercased()) }?.lowercased()
    }

    /// The list ("i" or "l") this task can be moved to, or nil for tasks that come from TODO nodes.
    private func moveTargetTag(for item: TaggedOutlineItem) -> String? {
        guard !item.isFromTodoNode else { return nil }
        guard let currentTag = bucketTag(for: item) ?? supportedTag(for: item) else { return nil }
        return currentTag == "l" ? "i" : "l"
    }

    private func submitTaskRow(_ item: TaggedOutlineItem) {
        if store.title(for: item.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editingItemID = nil
            return
        }

        let newID = store.addSibling(after: item.id)
        if bucketTag(for: item) == nil, !item.isFromTodoNode {
            store.addTag(supportedTag(for: item) ?? "i", to: newID)
        }
        editingItemID = newID
    }

    private func moveTask(_ item: TaggedOutlineItem, to targetTag: String) {
        if bucketTag(for: item) != nil, let targetBucketID = store.taskBucketID(filteredBy: targetTag) {
            _ = store.move(item.id, to: .child, relativeTo: targetBucketID)
        } else {
            store.removeTag(targetTag == "l" ? "i" : "l", from: item.id)
            store.addTag(targetTag, to: item.id)
        }
        editingItemID = nil
    }
}

struct PhonePinsView: View {
    @ObservedObject var store: OutlineStore
    let hidesCompletedItems: Bool
    let onOpenItem: (UUID) -> Void

    private var items: [TaggedOutlineItem] {
        let pinnedItems = store.pinnedItems()
        guard hidesCompletedItems else { return pinnedItems }
        return pinnedItems.filter { !store.isComplete($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(items) { item in
                    Button {
                        onOpenItem(item.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(taskSidebarDisplayTitle(store.title(for: item.id)))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(store.isComplete(item.id) ? .secondary : .primary)
                                .strikethrough(store.isComplete(item.id))
                            if !item.path.isEmpty {
                                Text(item.path.map(titleHidingSidebarMarkers).joined(separator: " / "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pins")
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("No Pins", systemImage: "pin", description: Text("Add * to a note title to pin it."))
                }
            }
        }
    }
}

struct PhoneSearchView: View {
    @ObservedObject var store: OutlineStore
    let onOpenItem: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var results: [OutlineSearchResult] {
        store.searchResults(matching: query)
    }

    var body: some View {
        NavigationStack {
            List {
                if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(results) { result in
                        Button {
                            onOpenItem(result.id)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(result.title)
                                    .font(.body.weight(.semibold))
                                    .strikethrough(result.isComplete)
                                    .foregroundStyle(result.isComplete ? .secondary : .primary)
                                if !result.path.isEmpty {
                                    Text(result.path.joined(separator: " / "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                    }
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search notes")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

struct MoveNoteSheet: View {
    @ObservedObject var store: OutlineStore
    let movingID: UUID
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var placement: OutlineDropPlacement = .child

    private var results: [OutlineSearchResult] {
        store.searchResults(matching: query)
            .filter { store.canMove(movingID, relativeTo: $0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Placement", selection: $placement) {
                        Text("Inside").tag(OutlineDropPlacement.child)
                        Text("Before").tag(OutlineDropPlacement.before)
                        Text("After").tag(OutlineDropPlacement.after)
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    if results.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(results) { result in
                            Button {
                                if store.move(movingID, to: placement, relativeTo: result.id) {
                                    onDone()
                                    dismiss()
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(result.title)
                                        .font(.body.weight(.semibold))
                                    if !result.path.isEmpty {
                                        Text(result.path.joined(separator: " / "))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                        }
                    }
                }
            }
            .navigationTitle("Move Note")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find destination")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        onDone()
                        dismiss()
                    }
                }
            }
        }
    }
}
