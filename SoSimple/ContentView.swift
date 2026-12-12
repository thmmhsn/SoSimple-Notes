//
//  ContentView.swift
//  SoSimple
//
//  Created by thameemh on 2-6-26.
//

import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

private let supportedTags = ["i", "l"]
private let taskRootTitle = "Tasks"
private let inboxTaskTitle = "Inbox"
private let laterTaskTitle = "Later"
private let todoNodeTitle = "TODO"
private let outlineItemDragUTType = UTType(exportedAs: "com.th.SoSimple.outline-item-id")
private let outlineItemDropTypes = [outlineItemDragUTType, UTType.plainText]
private let outlineItemsPasteboardType = NSPasteboard.PasteboardType("com.th.SoSimple.outline-items-json")
private let subnoteICloudContainerIdentifier = "iCloud.com.th.SoSimple"
private let hashtagRegex = try? NSRegularExpression(pattern: #"(?<!\S)#([A-Za-z0-9_-]+)"#)

private func hashtagMatches(in title: String) -> [NSTextCheckingResult] {
    guard let hashtagRegex else { return [] }
    let text = title as NSString
    return hashtagRegex.matches(in: title, range: NSRange(location: 0, length: text.length))
}

private func sidebarDisplayTitle(_ title: String) -> String {
    let cleaned = title
        .replacingOccurrences(of: "  ", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "Untitled" : cleaned
}

private func titleHidingSupportedTags(_ title: String) -> String {
    let text = title as NSString
    var cleaned = title
    for match in hashtagMatches(in: title).reversed() {
        guard match.numberOfRanges > 1 else { continue }
        let tag = text.substring(with: match.range(at: 1))
        guard supportedTags.contains(tag.lowercased()) else { continue }
        cleaned = (cleaned as NSString).replacingCharacters(in: match.range, with: "")
    }
    return sidebarDisplayTitle(cleaned)
}

private func titleHidingSidebarMarkers(_ title: String) -> String {
    sidebarDisplayTitle(title
        .replacingOccurrences(of: "*", with: "")
        .replacingOccurrences(of: "~", with: "")
    )
}

private func taskSidebarDisplayTitle(_ title: String) -> String {
    titleHidingSidebarMarkers(titleHidingSupportedTags(title))
}

private func outlineItemsFromPasteboard(_ pasteboard: NSPasteboard) -> [OutlineItem] {
    if
        let data = pasteboard.data(forType: outlineItemsPasteboardType),
        let items = try? JSONDecoder().decode([OutlineItem].self, from: data),
        !items.isEmpty {
        // Clipboard JSON survives multiple paste operations. Recreate IDs each time
        // so repeated pastes never introduce duplicate outline identities.
        return items.map(copyForPaste)
    }

    for source in attributedPasteSources {
        guard
            let data = pasteboard.data(forType: source.type),
            let attributedString = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: source.documentType,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
            )
        else {
            continue
        }

        let items = outlineItemsFromAttributedString(attributedString)
        if !items.isEmpty {
            return items
        }
    }

    guard let text = pasteboard.string(forType: .string) else { return [] }
    return outlineItemsFromPastedText(text)
}

@discardableResult
private func copyOutlineItemsToPasteboard(_ items: [OutlineItem]) -> Bool {
    guard !items.isEmpty else { return false }

    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()

    let copiedItems = items.map(copyForPaste)
    if let data = try? JSONEncoder().encode(copiedItems) {
        pasteboard.setData(data, forType: outlineItemsPasteboardType)
    }

    return pasteboard.setString(outlinePlainText(from: items), forType: .string)
}

private func copyForPaste(_ item: OutlineItem) -> OutlineItem {
    OutlineItem(
        title: item.title,
        isExpanded: item.isExpanded,
        isComplete: item.isComplete,
        tags: item.tags,
        children: item.children.map(copyForPaste)
    )
}

private func outlinePlainText(from items: [OutlineItem]) -> String {
    var lines: [String] = []
    appendPlainTextLines(from: items, depth: 0, to: &lines)
    return lines.joined(separator: "\n")
}

private func appendPlainTextLines(from items: [OutlineItem], depth: Int, to lines: inout [String]) {
    for item in items {
        lines.append(String(repeating: "\t", count: depth) + item.title)
        appendPlainTextLines(from: item.children, depth: depth + 1, to: &lines)
    }
}

private let attributedPasteSources: [(type: NSPasteboard.PasteboardType, documentType: NSAttributedString.DocumentType)] = [
    (NSPasteboard.PasteboardType("public.html"), .html),
    (.rtf, .rtf)
]

private func outlineItemsFromAttributedString(_ attributedString: NSAttributedString) -> [OutlineItem] {
    let text = attributedString.string as NSString
    guard text.length > 0, attributedString.string.contains("\n") else { return [] }
    var rows: [(levelKey: Int, title: String)] = []

    text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
        guard range.length > 0 else { return }
        let paragraph = text.substring(with: range)
        let title = stripOutlineBullet(from: paragraph)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }

        let paragraphStyle = attributedString.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        let indent = max(paragraphStyle?.headIndent ?? 0, paragraphStyle?.firstLineHeadIndent ?? 0)
        rows.append((Int(indent.rounded()), title))
    }

    return outlineItems(from: rows)
}

private func outlineItemsFromPastedText(_ text: String) -> [OutlineItem] {
    let normalizedText = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    guard normalizedText.contains("\n") else { return [] }

    let rows = normalizedText
        .components(separatedBy: "\n")
        .compactMap { rawLine -> (columns: Int, title: String)? in
            let indent = leadingIndentColumns(in: rawLine)
            let content = rawLine.dropFirst(indent.characterCount)
            let title = stripOutlineBullet(from: String(content))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return (indent.columns, title)
        }

    return outlineItems(from: rows.map { ($0.columns, $0.title) })
}

private func outlineItems(from rows: [(levelKey: Int, title: String)]) -> [OutlineItem] {
    guard !rows.isEmpty else { return [] }
    let sortedLevels = Array(Set(rows.map(\.levelKey))).sorted()
    var roots: [OutlineItem] = []
    var levelPaths: [[Int]] = []

    for row in rows {
        let rawLevel = sortedLevels.firstIndex(of: row.levelKey) ?? 0
        let level = min(rawLevel, levelPaths.count)
        let item = OutlineItem(title: row.title)
        let path: [Int]

        if level == 0 {
            roots.append(item)
            path = [roots.index(before: roots.endIndex)]
        } else {
            let parentPath = levelPaths[level - 1]
            path = append(item, toChildrenOf: parentPath, in: &roots)
        }

        if levelPaths.count > level {
            levelPaths.removeSubrange(level..<levelPaths.count)
        }
        levelPaths.append(path)
    }

    return roots
}

private func leadingIndentColumns(in line: String) -> (columns: Int, characterCount: Int) {
    var columns = 0
    var characterCount = 0
    for character in line {
        if character == "\t" {
            columns += 4
            characterCount += 1
        } else if character == " " || character == "\u{00a0}" || character == "\u{2003}" {
            columns += 1
            characterCount += 1
        } else {
            break
        }
    }
    return (columns, characterCount)
}

private func stripOutlineBullet(from line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let bullets = ["•", "◦", "▪", "‣", "⁃", "-", "–", "—"]
    for bullet in bullets where trimmed.hasPrefix(bullet) {
        let remainder = trimmed.dropFirst(bullet.count)
        if remainder.first?.isWhitespace == true {
            return String(remainder)
        }
    }
    return trimmed
}

private func append(_ item: OutlineItem, toChildrenOf path: [Int], in source: inout [OutlineItem]) -> [Int] {
    guard let firstIndex = path.first else {
        source.append(item)
        return [source.index(before: source.endIndex)]
    }

    if path.count == 1 {
        source[firstIndex].isExpanded = true
        source[firstIndex].children.append(item)
        return path + [source[firstIndex].children.index(before: source[firstIndex].children.endIndex)]
    }

    let childPath = append(item, toChildrenOf: Array(path.dropFirst()), in: &source[firstIndex].children)
    return [firstIndex] + childPath
}

private func tagTextColor(for tag: String, isComplete: Bool) -> NSColor {
    let palette: [NSColor] = [
        NSColor.systemBlue,
        NSColor.systemGreen,
        NSColor.systemOrange,
        NSColor.systemPink,
        NSColor.systemPurple,
        NSColor.systemTeal,
        NSColor.systemYellow,
        NSColor.systemIndigo
    ]
    let hash = tag.lowercased().unicodeScalars.reduce(0) { partialResult, scalar in
        (partialResult &* 31 &+ Int(scalar.value)) & 0x7fffffff
    }
    return palette[hash % palette.count].withAlphaComponent(isComplete ? 0.72 : 1)
}

struct OutlineItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var isExpanded = true
    var isComplete = false
    var tags: [String] = []
    var children: [OutlineItem] = []

    init(
        id: UUID = UUID(),
        title: String,
        isExpanded: Bool = true,
        isComplete: Bool = false,
        tags: [String] = [],
        children: [OutlineItem] = []
    ) {
        self.id = id
        self.title = title
        self.isExpanded = isExpanded
        self.isComplete = isComplete
        self.tags = tags
        self.children = children
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case isExpanded
        case isComplete
        case tags
        case children
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        isExpanded = try container.decodeIfPresent(Bool.self, forKey: .isExpanded) ?? true
        isComplete = try container.decodeIfPresent(Bool.self, forKey: .isComplete) ?? false
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        children = try container.decodeIfPresent([OutlineItem].self, forKey: .children) ?? []
    }
}

struct VisibleOutlineItem: Identifiable {
    let id: UUID
    let depth: Int
}

struct TaggedOutlineItem: Identifiable {
    let id: UUID
    let parentID: UUID?
    let title: String
    let tags: [String]
    let path: [String]
    let projectTitle: String?
    var projectID: UUID? = nil
    var isFromTodoNode = false
    var depth = 0
}

struct OutlineSearchResult: Identifiable {
    let id: UUID
    let title: String
    let path: [String]
    let isComplete: Bool
    let searchableText: String
}

enum OutlineDropPlacement: Equatable {
    case before
    case after
    case child
}

/// The note currently being dragged anywhere in the app. Drop targets only react
/// while this is set, so late drag callbacks after a drop can't leave a stale
/// drop indicator behind.
@MainActor
enum OutlineDragSession {
    static var activeItemID: UUID?
}

struct OutlineItemLocation: Equatable {
    let parentID: UUID?
    let index: Int
}

struct OutlineDropTarget: Equatable {
    let id: UUID
    let placement: OutlineDropPlacement
}

/// A one-shot command sent from the workspace to a single editor pane.
struct PaneCommand: Equatable {
    enum Kind {
        case back
        case forward
        case find
        case findNext
        case findPrevious
    }

    let kind: Kind
    private let token = UUID()

    init(_ kind: Kind) {
        self.kind = kind
    }
}

struct PaneScrollRequest: Equatable {
    let itemID: UUID
    private let token = UUID()

    init(itemID: UUID) {
        self.itemID = itemID
    }
}

/// Inline find-in-note highlighting for one row.
struct FindHighlight: Equatable {
    let query: String
    let isCurrent: Bool
}

private func styledInlineTagText(_ title: String, isComplete: Bool) -> AttributedString {
    var attributed = AttributedString(title.isEmpty ? "Untitled" : title)
    attributed.font = .system(size: 14)
    attributed.foregroundColor = isComplete ? .secondary : .primary
    if isComplete {
        attributed.strikethroughStyle = .single
        attributed.strikethroughColor = NSColor.secondaryLabelColor
    }

    let source = attributed.characters
    let plainText = String(source)
    let nsText = plainText as NSString
    for match in hashtagMatches(in: plainText) {
        guard match.numberOfRanges > 1 else { continue }
        let tag = nsText.substring(with: match.range(at: 1))
        guard supportedTags.contains(tag.lowercased()) else { continue }
        let startOffset = match.range.location
        let endOffset = match.range.location + match.range.length
        guard
            let start = source.index(source.startIndex, offsetBy: startOffset, limitedBy: source.endIndex),
            let end = source.index(source.startIndex, offsetBy: endOffset, limitedBy: source.endIndex)
        else {
            continue
        }

        attributed[start..<end].foregroundColor = Color(nsColor: tagTextColor(for: tag, isComplete: isComplete))
    }

    return attributed
}

private struct RowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newValue in newValue })
    }
}

private struct TemporaryTabbedDocument: Decodable {
    var selectedTabID: UUID?
    var tabs: [TemporaryTab]

    var selectedItems: [OutlineItem]? {
        if let selectedTabID, let tab = tabs.first(where: { $0.id == selectedTabID }) {
            return tab.items
        }
        return tabs.first?.items
    }
}

private struct TemporaryTab: Decodable {
    var id: UUID
    var items: [OutlineItem]
}

private struct OutlineItemSummary {
    let title: String
    let isComplete: Bool
    let childCount: Int
}

private struct SidebarCacheSignature: Equatable {
    let supportedTags: Set<String>
    let isPinned: Bool
    let projectTitle: String?
}

@MainActor
final class OutlineStore: ObservableObject {
    @Published private(set) var items: [OutlineItem] = [] {
        didSet {
            if isApplyingIncrementalMutation {
                if shouldInvalidateDerivedCachesAfterIncrementalMutation {
                    invalidateDerivedCaches()
                    shouldInvalidateDerivedCachesAfterIncrementalMutation = false
                }
                if !isLoadingItems {
                    scheduleSave()
                }
                return
            }

            rebuildIndexes()
            invalidateDerivedCaches()
            if !isLoadingItems {
                scheduleSave()
            }
        }
    }

    let syncMonitor: SyncStatusMonitor
    private let fileManager = FileManager.default
    private let storageURL: URL
    private var itemSummaries: [UUID: OutlineItemSummary] = [:]
    private var parentIDs = Set<UUID>()
    private var parentByID: [UUID: UUID] = [:]
    private var childrenByID: [UUID: [OutlineItem]] = [:]
    private var taskItemsCache: [String: [TaggedOutlineItem]] = [:]
    private var todoProjectParentIDs = Set<UUID>()
    private var pinnedItemsCache: [TaggedOutlineItem]?
    private var searchResultsCache: [OutlineSearchResult]?
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var terminationObserver: NSObjectProtocol?
    private var isLoadingItems = false
    private var isApplyingIncrementalMutation = false
    private var shouldInvalidateDerivedCachesAfterIncrementalMutation = false

    init() {
        storageURL = Self.makeStorageURL()
        syncMonitor = SyncStatusMonitor(url: storageURL)
        isLoadingItems = true
        load()
        ensureTaskBuckets()
        rebuildIndexes()
        invalidateDerivedCaches()
        isLoadingItems = false
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingSave()
            }
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        pendingSaveWorkItem?.cancel()
    }

    func visibleItems(focusedItemID: UUID?) -> [VisibleOutlineItem] {
        visibleItems(focusedItemID: focusedItemID, collapsedItemIDs: [], hidesCompletedItems: false)
    }

    func visibleItems(focusedItemID: UUID?, collapsedItemIDs: Set<UUID>, hidesCompletedItems: Bool = false) -> [VisibleOutlineItem] {
        if let focusedItemID {
            return flatten(childrenByID[focusedItemID] ?? [], depth: 0, collapsedItemIDs: collapsedItemIDs, hidesCompletedItems: hidesCompletedItems)
        }
        return flatten(items, depth: 0, collapsedItemIDs: collapsedItemIDs, hidesCompletedItems: hidesCompletedItems)
    }

    func breadcrumbs(focusedItemID: UUID?) -> [OutlineItem] {
        guard let focusedItemID else { return [] }
        var ids = [UUID]()
        var currentID: UUID? = focusedItemID
        while let id = currentID {
            ids.append(id)
            currentID = parentByID[id]
        }

        return ids.reversed().compactMap { id in
            guard let summary = itemSummaries[id] else { return nil }
            return OutlineItem(id: id, title: summary.title, isComplete: summary.isComplete)
        }
    }

    func focusedItem(focusedItemID: UUID?) -> OutlineItem? {
        guard let focusedItemID else { return nil }
        guard let summary = itemSummaries[focusedItemID] else { return nil }
        return OutlineItem(id: focusedItemID, title: summary.title, isComplete: summary.isComplete)
    }

    func item(for id: UUID) -> OutlineItem? {
        findItem(with: id, in: items)
    }

    func path(for id: UUID) -> [String] {
        var ids = [UUID]()
        var currentID: UUID? = id
        while let current = currentID {
            ids.append(current)
            currentID = parentByID[current]
        }

        return ids.reversed().compactMap { itemSummaries[$0]?.title }
    }

    func parentItemIDs() -> Set<UUID> {
        parentIDs
    }

    func parentID(for id: UUID) -> UUID? {
        parentByID[id]
    }

    /// Every note under `id` (or the whole outline when nil), in outline order.
    func descendantIDs(of id: UUID?) -> [UUID] {
        var ids: [UUID] = []
        func append(_ source: [OutlineItem]) {
            for item in source {
                ids.append(item.id)
                append(childrenByID[item.id] ?? item.children)
            }
        }
        append(id.map { childrenByID[$0] ?? [] } ?? items)
        return ids
    }

    func title(for id: UUID) -> String {
        itemSummaries[id]?.title ?? ""
    }

    func allTags() -> [String] {
        supportedTags
    }

    func taggedItems(filteredBy selectedTag: String?) -> [TaggedOutlineItem] {
        var rows: [TaggedOutlineItem] = []
        appendTaggedItems(in: items, path: [], parentID: nil, inheritedProjectTitle: nil, filteredBy: selectedTag, into: &rows)
        return rows
    }

    func taskItems(filteredBy selectedTag: String?) -> [TaggedOutlineItem] {
        let tag = selectedTag == "l" ? "l" : "i"
        if let cachedItems = taskItemsCache[tag] {
            return cachedItems
        }

        let bucketItems: [TaggedOutlineItem]
        if let bucket = taskBucket(for: tag) {
            var rows: [TaggedOutlineItem] = []
            appendTaskItems(in: bucket.children, path: [bucket.title], parentID: bucket.id, inheritedProjectTitle: nil, into: &rows)
            // Nested bucket tasks are shown indented under their parent task.
            bucketItems = rows.map { row in
                var row = row
                row.depth = max(row.path.count - 1, 0)
                return row
            }
        } else {
            bucketItems = []
        }

        var seenIDs = Set(bucketItems.map(\.id))
        let taggedItems = taggedItems(filteredBy: tag).filter { item in
            guard !seenIDs.contains(item.id) else { return false }
            seenIDs.insert(item.id)
            return true
        }

        var todoItems: [TaggedOutlineItem] = []
        if tag == "i" {
            var todoRows: [TaggedOutlineItem] = []
            var parentIDs = Set<UUID>()
            appendTodoNodeItems(in: self.items, parent: nil, into: &todoRows, parentIDs: &parentIDs)
            todoProjectParentIDs = parentIDs
            todoItems = todoRows.filter { item in
                guard !seenIDs.contains(item.id) else { return false }
                seenIDs.insert(item.id)
                return true
            }
        }

        let items = bucketItems + taggedItems + todoItems
        taskItemsCache[tag] = items
        return items
    }

    func taskBucketID(filteredBy selectedTag: String?) -> UUID? {
        let tag = selectedTag == "l" ? "l" : "i"
        return taskBucket(for: tag)?.id
    }

    func pinnedItems() -> [TaggedOutlineItem] {
        if let pinnedItemsCache {
            return pinnedItemsCache
        }
        var items: [TaggedOutlineItem] = []
        appendPinnedItems(in: self.items, path: [], parentID: nil, inheritedProjectTitle: nil, into: &items)
        pinnedItemsCache = items
        return items
    }

    /// Every note, flattened with its breadcrumb path. Cached until the outline changes.
    func allNoteEntries() -> [OutlineSearchResult] {
        allSearchResults()
    }

    func searchResults(matching query: String, limit: Int = 60) -> [OutlineSearchResult] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let allItems = allSearchResults()
        guard !trimmedQuery.isEmpty else {
            return Array(allItems.prefix(limit))
        }

        let tokens = trimmedQuery
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else {
            return Array(allItems.prefix(limit))
        }

        return allItems
            .compactMap { result -> (result: OutlineSearchResult, score: Int)? in
                guard tokens.allSatisfy({ result.searchableText.contains($0) }) else {
                    return nil
                }

                let title = result.title.lowercased()
                var score = 0
                if title.hasPrefix(trimmedQuery.lowercased()) {
                    score += 30
                }
                if tokens.contains(where: { title.hasPrefix($0) }) {
                    score += 15
                }
                if tokens.contains(where: { title.contains($0) }) {
                    score += 8
                }
                score -= min(result.path.count, 8)
                return (result, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.result.title.localizedCaseInsensitiveCompare(rhs.result.title) == .orderedAscending
            }
            .prefix(limit)
            .map(\.result)
    }

    func setTitle(_ title: String, for id: UUID) {
        guard var summary = itemSummaries[id], summary.title != title else { return }
        let oldSignature = sidebarCacheSignature(for: summary.title)
        let newSignature = sidebarCacheSignature(for: title)

        isApplyingIncrementalMutation = true
        shouldInvalidateDerivedCachesAfterIncrementalMutation = oldSignature != newSignature
            || isTaskSystemTitle(summary.title)
            || isTaskSystemTitle(title)
            || isTodoNodeTitle(summary.title)
            || isTodoNodeTitle(title)
            || todoProjectParentIDs.contains(id)
        let didUpdate = update(id) { item in
            item.title = title
        }
        isApplyingIncrementalMutation = false
        shouldInvalidateDerivedCachesAfterIncrementalMutation = false

        guard didUpdate else { return }
        summary = OutlineItemSummary(
            title: title,
            isComplete: summary.isComplete,
            childCount: summary.childCount
        )
        itemSummaries[id] = summary
        searchResultsCache = nil
    }

    func addTag(_ rawTag: String, to id: UUID) {
        guard let tag = normalizedTag(rawTag) else { return }
        guard let resolvedTag = allTags().first(where: { $0.compare(tag, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) else {
            return
        }

        let currentTitle = title(for: id)
        guard !parsedTags(in: currentTitle).contains(where: { $0.compare(resolvedTag, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) else {
            return
        }
        setTitle(currentTitle.trimmingCharacters(in: .whitespaces) + " #\(resolvedTag)", for: id)
    }

    func removeTag(_ tag: String, from id: UUID) {
        setTitle(removeHashtag(tag, from: title(for: id)), for: id)
    }

    func isComplete(_ id: UUID) -> Bool {
        itemSummaries[id]?.isComplete ?? false
    }

    func childCount(for id: UUID) -> Int {
        itemSummaries[id]?.childCount ?? 0
    }

    func addRoot() -> UUID {
        let item = OutlineItem(title: "")
        recordUndoSnapshot(actionName: "New Note")
        items.append(item)
        return item.id
    }

    func addSibling(after id: UUID) -> UUID {
        let sibling = OutlineItem(title: "")
        recordUndoSnapshot(actionName: "New Note")
        if insert(sibling, after: id, in: &items) {
            return sibling.id
        }
        items.append(sibling)
        return sibling.id
    }

    func addChild(to id: UUID) -> UUID {
        let child = OutlineItem(title: "")
        guard itemSummaries[id] != nil else { return child.id }
        recordUndoSnapshot(actionName: "New Note")
        update(id) { item in
            item.isExpanded = true
            item.children.append(child)
        }
        return child.id
    }

    func addFirstChild(to id: UUID) -> UUID {
        let child = OutlineItem(title: "")
        guard itemSummaries[id] != nil else { return child.id }
        recordUndoSnapshot(actionName: "New Note")
        update(id) { item in
            item.isExpanded = true
            item.children.insert(child, at: item.children.startIndex)
        }
        return child.id
    }

    func pasteOutline(_ pastedItems: [OutlineItem], at id: UUID) -> UUID? {
        guard !pastedItems.isEmpty else { return nil }
        recordUndoSnapshot(actionName: "Paste Notes")

        // Only fill in an empty anchor when it has no sub-notes of its own;
        // replacing its children would silently drop existing notes.
        if title(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           childCount(for: id) == 0 {
            var remainingItems = pastedItems
            let firstItem = remainingItems.removeFirst()
            update(id) { item in
                item.title = firstItem.title
                item.isExpanded = firstItem.isExpanded
                item.isComplete = firstItem.isComplete
                item.children = firstItem.children
            }
            if !remainingItems.isEmpty {
                _ = insert(remainingItems, after: id, in: &items)
            }
            return id
        }

        if insert(pastedItems, after: id, in: &items) {
            return pastedItems.first?.id
        }

        items.append(contentsOf: pastedItems)
        return pastedItems.first?.id
    }

    /// Appends pasted items to the end of `parentID`'s children, or to the
    /// root list when `parentID` is nil.
    func pasteOutline(_ pastedItems: [OutlineItem], intoChildrenOf parentID: UUID?) -> UUID? {
        guard !pastedItems.isEmpty else { return nil }
        guard let parentID else {
            recordUndoSnapshot(actionName: "Paste Notes")
            items.append(contentsOf: pastedItems)
            return pastedItems.first?.id
        }
        guard itemSummaries[parentID] != nil else { return nil }
        recordUndoSnapshot(actionName: "Paste Notes")
        update(parentID) { item in
            item.isExpanded = true
            item.children.append(contentsOf: pastedItems)
        }
        return pastedItems.first?.id
    }

    func location(of id: UUID) -> OutlineItemLocation? {
        location(of: id, parentID: nil, in: items)
    }

    /// Whether `id` may be dropped before, after or inside `targetID`.
    func canMove(_ id: UUID, relativeTo targetID: UUID) -> Bool {
        id != targetID
            && !isAncestor(id, of: targetID)
            && itemSummaries[id] != nil
            && itemSummaries[targetID] != nil
    }

    func indent(_ id: UUID, under parentID: UUID) {
        guard id != parentID, !isAncestor(id, of: parentID) else { return }
        _ = mutateAtomically(actionName: "Indent Note") { source in
            guard let item = remove(id, from: &source) else { return false }
            return insertAsChild(item, of: parentID, in: &source)
        }
    }

    /// Indents `id` so it becomes the last child of its previous sibling.
    /// Returns the new parent's ID, or nil if the item has no previous sibling.
    @discardableResult
    func indentUnderPreviousSibling(_ id: UUID, skippingCompleted: Bool = false) -> UUID? {
        guard let location = location(of: id) else { return nil }
        let siblings = location.parentID.flatMap { findItem(with: $0, in: items)?.children } ?? items
        guard location.index > siblings.startIndex else { return nil }

        let newParentID = siblings[..<location.index]
            .last { !skippingCompleted || !$0.isComplete }?
            .id
        guard let newParentID else { return nil }

        let didMove = mutateAtomically(actionName: "Indent Note") { source in
            guard let item = remove(id, from: &source) else { return false }
            return insertAsChild(item, of: newParentID, in: &source)
        }
        return didMove ? newParentID : nil
    }

    @discardableResult
    func outdent(_ id: UUID) -> Bool {
        mutateAtomically(actionName: "Outdent Note") { source in
            outdent(id, in: &source)
        }
    }

    /// Indents several notes in one undoable step. `ids` must be in outline
    /// order; consecutive siblings end up together under the same new parent.
    /// A note whose previous sibling is itself one of `ids` (and so could not
    /// be indented) stays put instead of being nested under it.
    /// Returns the new parents' IDs.
    @discardableResult
    func indentItems(_ ids: [UUID], skippingCompleted: Bool = false) -> Set<UUID> {
        let idSet = Set(ids)
        var newParentIDs = Set<UUID>()
        _ = mutateAtomically(actionName: ids.count == 1 ? "Indent Note" : "Indent Notes") { source in
            for id in ids {
                guard let location = location(of: id, parentID: nil, in: source) else { continue }
                let siblings = location.parentID.flatMap { findItem(with: $0, in: source)?.children } ?? source
                guard let newParent = siblings[..<location.index].last(where: { !skippingCompleted || !$0.isComplete }),
                      !idSet.contains(newParent.id),
                      let item = remove(id, from: &source)
                else { continue }
                guard insertAsChild(item, of: newParent.id, in: &source) else { return false }
                newParentIDs.insert(newParent.id)
            }
            return !newParentIDs.isEmpty
        }
        return newParentIDs
    }

    /// Outdents several notes in one undoable step, keeping their order.
    /// Notes whose parent is in `blockedParentIDs` (or that have no parent)
    /// are left alone. Returns whether anything moved.
    @discardableResult
    func outdentItems(_ ids: [UUID], blockedParentIDs: Set<UUID> = []) -> Bool {
        mutateAtomically(actionName: ids.count == 1 ? "Outdent Note" : "Outdent Notes") { source in
            var didMove = false
            // Each outdented note lands right after its old parent, so walk
            // backwards to keep consecutive siblings in their original order.
            for id in ids.reversed() {
                guard let parentID = location(of: id, parentID: nil, in: source)?.parentID,
                      !blockedParentIDs.contains(parentID)
                else { continue }
                if outdent(id, in: &source) {
                    didMove = true
                }
            }
            return didMove
        }
    }

    /// Marks every note in `ids` complete, or reopens them all when they are
    /// already complete.
    func toggleComplete(_ ids: [UUID]) {
        let existingIDs = ids.filter { itemSummaries[$0] != nil }
        guard !existingIDs.isEmpty else { return }
        if existingIDs.count == 1 {
            toggleComplete(existingIDs[0])
            return
        }
        let newValue = !existingIDs.allSatisfy { isComplete($0) }
        _ = mutateAtomically(actionName: newValue ? "Complete Notes" : "Mark Notes Open") { source in
            var didChange = false
            for id in existingIDs {
                didChange = update(id, in: &source) { item in
                    item.isComplete = newValue
                } || didChange
            }
            return didChange
        }
    }

    /// Whether `id` is the Tasks root, a task bucket (Inbox/Later), or a TODO
    /// node: containers whose children appear as tasks in the sidebar.
    func isTaskContainer(_ id: UUID) -> Bool {
        let title = title(for: id)
        if isTodoNodeTitle(title) {
            return true
        }
        if parentByID[id] == nil {
            return isTitle(title, equalTo: taskRootTitle)
        }
        guard let parentID = parentByID[id], parentByID[parentID] == nil else { return false }
        return isTitle(self.title(for: parentID), equalTo: taskRootTitle)
            && (isTitle(title, equalTo: inboxTaskTitle) || isTitle(title, equalTo: laterTaskTitle))
    }

    @discardableResult
    func move(_ id: UUID, to placement: OutlineDropPlacement, relativeTo targetID: UUID) -> Bool {
        guard canMove(id, relativeTo: targetID) else { return false }

        return mutateAtomically(actionName: "Move Note") { source in
            guard let movedItem = remove(id, from: &source) else { return false }

            switch placement {
            case .before:
                return insert(movedItem, before: targetID, in: &source)
            case .after:
                return insert(movedItem, after: targetID, in: &source)
            case .child:
                return insertAsChild(movedItem, of: targetID, in: &source)
            }
        }
    }

    /// Moves `id` to an explicit parent/index. Used for dropping
    /// an item as the first child of an expanded row.
    @discardableResult
    func move(_ id: UUID, to location: OutlineItemLocation) -> Bool {
        if let parentID = location.parentID {
            guard parentID != id, !isAncestor(id, of: parentID) else { return false }
        }

        return mutateAtomically(actionName: "Move Note") { source in
            guard let movedItem = remove(id, from: &source) else { return false }
            return insert(movedItem, at: location, in: &source)
        }
    }

    func removeIfEmpty(_ id: UUID) -> Bool {
        guard title(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        guard itemSummaries[id] != nil else { return false }
        recordUndoSnapshot(actionName: "Delete Note")
        return remove(id, from: &items) != nil
    }

    func removeItem(with id: UUID) -> Bool {
        guard itemSummaries[id] != nil else { return false }
        recordUndoSnapshot(actionName: "Delete Note")
        return remove(id, from: &items) != nil
    }

    func removeItems(with ids: Set<UUID>, actionName: String? = nil) {
        guard !ids.isEmpty else { return }
        guard ids.contains(where: { itemSummaries[$0] != nil }) else { return }
        recordUndoSnapshot(actionName: actionName ?? (ids.count == 1 ? "Delete Note" : "Delete Notes"))
        removeItems(with: ids, from: &items)
    }

    func replaceItem(
        with id: UUID,
        using replacement: OutlineItem,
        actionName: String = "Edit Note",
        undoManager: UndoManager? = nil
    ) -> Bool {
        guard itemSummaries[id] != nil else { return false }
        var replacement = replacement
        replacement.id = id
        guard item(for: id) != replacement else { return true }
        recordUndoSnapshot(actionName: actionName, undoManager: undoManager)
        return update(id) { item in
            item = replacement
        }
    }

    /// Replaces all top-level notes in one undoable step (AI edits at Home).
    func replaceRootItems(
        with replacement: [OutlineItem],
        actionName: String = "Edit Notes",
        undoManager: UndoManager? = nil
    ) {
        guard items != replacement else { return }
        recordUndoSnapshot(actionName: actionName, undoManager: undoManager)
        items = replacement
    }

    /// Files a pushed draft: appends `note` under `parentID` (nil for the top level),
    /// inside a header titled `newHeader` when given (reusing a same-named one). One
    /// undoable step. Returns the id of the header the note landed in (nil at the top
    /// level), or `.failure` when the parent no longer exists.
    func pushDraft(_ note: OutlineItem, under parentID: UUID?, newHeader: String?) -> Result<UUID?, Error> {
        struct MissingParent: Error {}
        var landedIn: UUID? = parentID
        let didPush = mutateAtomically(actionName: "Push Draft") { source in
            func append(into children: inout [OutlineItem]) {
                let headerTitle = newHeader?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !headerTitle.isEmpty else {
                    children.append(note)
                    return
                }
                if let index = children.firstIndex(where: {
                    $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        .compare(headerTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }) {
                    children[index].isExpanded = true
                    children[index].children.append(note)
                    landedIn = children[index].id
                } else {
                    let header = OutlineItem(title: headerTitle, children: [note])
                    children.append(header)
                    landedIn = header.id
                }
            }
            guard let parentID else {
                append(into: &source)
                return true
            }
            return update(parentID, in: &source) { parent in
                parent.isExpanded = true
                append(into: &parent.children)
            }
        }
        return didPush ? .success(landedIn) : .failure(MissingParent())
    }

    /// Notes the AI just changed. Rows draw a marker behind their text while their id
    /// is in here, then fade it out.
    @Published private(set) var highlightedItemIDs: Set<UUID> = []
    private var highlightClearWorkItem: DispatchWorkItem?

    func flashHighlight(_ ids: Set<UUID>, for duration: TimeInterval = 2) {
        guard !ids.isEmpty else { return }
        highlightClearWorkItem?.cancel()
        highlightedItemIDs = ids
        let work = DispatchWorkItem { [weak self] in
            self?.highlightedItemIDs = []
        }
        highlightClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func toggleExpanded(_ id: UUID) {
        update(id) { item in
            item.isExpanded.toggle()
        }
    }

    func toggleComplete(_ id: UUID) {
        guard var summary = itemSummaries[id] else { return }
        recordUndoSnapshot(actionName: summary.isComplete ? "Mark Note Open" : "Complete Note")

        isApplyingIncrementalMutation = true
        shouldInvalidateDerivedCachesAfterIncrementalMutation = false
        let didUpdate = update(id) { item in
            item.isComplete.toggle()
        }
        isApplyingIncrementalMutation = false
        shouldInvalidateDerivedCachesAfterIncrementalMutation = false

        guard didUpdate else { return }
        summary = OutlineItemSummary(
            title: summary.title,
            isComplete: !summary.isComplete,
            childCount: summary.childCount
        )
        itemSummaries[id] = summary
        searchResultsCache = nil
    }

    func copyableItems(for ids: Set<UUID>) -> [OutlineItem] {
        guard !ids.isEmpty else { return [] }
        var copiedItems: [OutlineItem] = []
        appendCopyableItems(in: items, selectedIDs: ids, to: &copiedItems)
        return copiedItems
    }

    private func recordUndoSnapshot(actionName: String, undoManager preferredUndoManager: UndoManager? = nil) {
        guard !isLoadingItems else { return }
        let undoManager = preferredUndoManager
            ?? NSApp.keyWindow?.firstResponder?.undoManager
            ?? NSApp.keyWindow?.undoManager
        guard let undoManager else { return }
        registerUndoRestoration(of: items, actionName: actionName, with: undoManager)
    }

    private func registerUndoRestoration(
        of snapshot: [OutlineItem],
        actionName: String,
        with undoManager: UndoManager
    ) {
        undoManager.registerUndo(withTarget: self) { [weak undoManager] store in
            guard let undoManager else { return }
            store.restoreUndoSnapshot(snapshot, actionName: actionName, with: undoManager)
        }
        undoManager.setActionName(actionName)
    }

    private func restoreUndoSnapshot(
        _ snapshot: [OutlineItem],
        actionName: String,
        with undoManager: UndoManager
    ) {
        let inverseSnapshot = items
        registerUndoRestoration(of: inverseSnapshot, actionName: actionName, with: undoManager)
        items = snapshot
    }

    private static func makeStorageURL() -> URL {
        let localURL = localStorageURL()
        if
            let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: subnoteICloudContainerIdentifier) ??
                FileManager.default.url(forUbiquityContainerIdentifier: nil) {
            let directory = containerURL
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Subnote", isDirectory: true)
            let cloudURL = directory.appendingPathComponent("outline.json")
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: cloudURL.path),
               FileManager.default.fileExists(atPath: localURL.path) {
                try? FileManager.default.copyItem(at: localURL, to: cloudURL)
            }
            return cloudURL
        }
        return localURL
    }

    private static func localStorageURL() -> URL {
        let baseURL = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        let appFolderName = Bundle.main.bundleIdentifier ?? "SoSimple"
        let appDirectory = (baseURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent(appFolderName, isDirectory: true)
        return appDirectory.appendingPathComponent("outline.json")
    }

    private func load() {
        guard
            let data = try? Data(contentsOf: storageURL)
        else {
            loadDefaultItems()
            return
        }

        if
            let legacyItems = try? JSONDecoder().decode([OutlineItem].self, from: data),
            !legacyItems.isEmpty {
            items = migrateTagsIntoTitles(legacyItems)
            return
        }

        if let temporaryDocument = try? JSONDecoder().decode(TemporaryTabbedDocument.self, from: data),
            let selectedItems = temporaryDocument.selectedItems {
            items = migrateTagsIntoTitles(selectedItems)
            return
        }

        loadDefaultItems()
    }

    private func save() {
        do {
            try fileManager.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(items)
            try data.write(to: storageURL, options: [.atomic])
            syncMonitor.noteSaved()
        } catch {
            syncMonitor.noteSaveFailed(error)
            assertionFailure("Unable to save outline: \(error.localizedDescription)")
        }
    }

    private func scheduleSave() {
        syncMonitor.noteLocalChange()
        pendingSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.save()
            self?.pendingSaveWorkItem = nil
        }
        pendingSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: workItem)
    }

    private func flushPendingSave() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        save()
    }

    private func invalidateDerivedCaches() {
        taskItemsCache.removeAll()
        pinnedItemsCache = nil
        searchResultsCache = nil
    }

    private func rebuildIndexes() {
        var summaries: [UUID: OutlineItemSummary] = [:]
        var parents = Set<UUID>()
        var parentMap: [UUID: UUID] = [:]
        var childMap: [UUID: [OutlineItem]] = [:]
        rebuildIndexes(
            in: items,
            parentID: nil,
            summaries: &summaries,
            parentIDs: &parents,
            parentByID: &parentMap,
            childrenByID: &childMap
        )
        itemSummaries = summaries
        parentIDs = parents
        parentByID = parentMap
        childrenByID = childMap
    }

    private func rebuildIndexes(
        in source: [OutlineItem],
        parentID: UUID?,
        summaries: inout [UUID: OutlineItemSummary],
        parentIDs: inout Set<UUID>,
        parentByID: inout [UUID: UUID],
        childrenByID: inout [UUID: [OutlineItem]]
    ) {
        for item in source {
            summaries[item.id] = OutlineItemSummary(
                title: item.title,
                isComplete: item.isComplete,
                childCount: item.children.count
            )
            childrenByID[item.id] = item.children
            if !item.children.isEmpty {
                parentIDs.insert(item.id)
            }
            if let parentID {
                parentByID[item.id] = parentID
            }
            rebuildIndexes(
                in: item.children,
                parentID: item.id,
                summaries: &summaries,
                parentIDs: &parentIDs,
                parentByID: &parentByID,
                childrenByID: &childrenByID
            )
        }
    }

    private func loadDefaultItems() {
        items = [
            OutlineItem(
                title: "Home",
                children: [
                    OutlineItem(title: "Work"),
                    OutlineItem(title: "Personal")
                ]
            )
        ]
    }

    private func ensureTaskBuckets() {
        if let taskIndex = items.firstIndex(where: { isTitle($0.title, equalTo: taskRootTitle) }) {
            items[taskIndex].isExpanded = true
            if !items[taskIndex].children.contains(where: { isTitle($0.title, equalTo: inboxTaskTitle) }) {
                items[taskIndex].children.append(OutlineItem(title: inboxTaskTitle))
            }
            if !items[taskIndex].children.contains(where: { isTitle($0.title, equalTo: laterTaskTitle) }) {
                items[taskIndex].children.append(OutlineItem(title: laterTaskTitle))
            }
        } else {
            items.append(
                OutlineItem(
                    title: taskRootTitle,
                    children: [
                        OutlineItem(title: inboxTaskTitle),
                        OutlineItem(title: laterTaskTitle)
                    ]
                )
            )
        }
    }

    private func taskBucket(for selectedTag: String?) -> OutlineItem? {
        guard let taskRoot = items.first(where: { isTitle($0.title, equalTo: taskRootTitle) }) else {
            return nil
        }
        let title = selectedTag == "l" ? laterTaskTitle : inboxTaskTitle
        return taskRoot.children.first { isTitle($0.title, equalTo: title) }
    }

    private func isTitle(_ title: String, equalTo expectedTitle: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            .compare(expectedTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private func isTodoNodeTitle(_ title: String) -> Bool {
        var trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(":") {
            trimmed.removeLast()
        }
        return trimmed == todoNodeTitle
    }

    /// Collects the children of every "TODO" node in the outline (outside the Tasks root)
    /// as task rows, using the TODO node's parent as the project title.
    private func appendTodoNodeItems(
        in source: [OutlineItem],
        parent: OutlineItem?,
        into rows: inout [TaggedOutlineItem],
        parentIDs: inout Set<UUID>
    ) {
        for item in source {
            if parent == nil, isTitle(item.title, equalTo: taskRootTitle) {
                continue
            }

            if isTodoNodeTitle(item.title) {
                guard let parent else { continue }
                let parentTitle = taskSidebarDisplayTitle(parent.title.trimmingCharacters(in: .whitespacesAndNewlines))
                parentIDs.insert(parent.id)
                var todoRows: [TaggedOutlineItem] = []
                appendTaskItems(
                    in: item.children,
                    path: [parentTitle],
                    parentID: item.id,
                    inheritedProjectTitle: parentTitle,
                    inheritedProjectID: item.id,
                    into: &todoRows
                )
                for var row in todoRows {
                    row.isFromTodoNode = true
                    row.depth = max(row.path.count - 1, 0)
                    rows.append(row)
                }
                continue
            }

            appendTodoNodeItems(in: item.children, parent: item, into: &rows, parentIDs: &parentIDs)
        }
    }

    private func isTaskSystemTitle(_ title: String) -> Bool {
        isTitle(title, equalTo: taskRootTitle)
            || isTitle(title, equalTo: inboxTaskTitle)
            || isTitle(title, equalTo: laterTaskTitle)
    }

    private func isAncestor(_ possibleAncestorID: UUID, of id: UUID) -> Bool {
        var currentID = parentByID[id]
        while let parentID = currentID {
            if parentID == possibleAncestorID {
                return true
            }
            currentID = parentByID[parentID]
        }
        return false
    }

    @discardableResult
    private func update(_ id: UUID, _ change: (inout OutlineItem) -> Void) -> Bool {
        update(id, in: &items, change)
    }

    @discardableResult
    private func update(_ id: UUID, in source: inout [OutlineItem], _ change: (inout OutlineItem) -> Void) -> Bool {
        for index in source.indices {
            if source[index].id == id {
                change(&source[index])
                return true
            }
            if update(id, in: &source[index].children, change) {
                return true
            }
        }
        return false
    }

    private func findItem(with id: UUID, in source: [OutlineItem]) -> OutlineItem? {
        for item in source {
            if item.id == id {
                return item
            }
            if let child = findItem(with: id, in: item.children) {
                return child
            }
        }
        return nil
    }

    private func insert(_ item: OutlineItem, after id: UUID, in source: inout [OutlineItem]) -> Bool {
        for index in source.indices {
            if source[index].id == id {
                source.insert(item, at: source.index(after: index))
                return true
            }
            if insert(item, after: id, in: &source[index].children) {
                return true
            }
        }
        return false
    }

    private func insert(_ item: OutlineItem, before id: UUID, in source: inout [OutlineItem]) -> Bool {
        for index in source.indices {
            if source[index].id == id {
                source.insert(item, at: index)
                return true
            }
            if insert(item, before: id, in: &source[index].children) {
                return true
            }
        }
        return false
    }

    private func insertAsChild(_ item: OutlineItem, of id: UUID, in source: inout [OutlineItem]) -> Bool {
        for index in source.indices {
            if source[index].id == id {
                source[index].isExpanded = true
                source[index].children.append(item)
                return true
            }
            if insertAsChild(item, of: id, in: &source[index].children) {
                return true
            }
        }
        return false
    }

    private func insert(_ newItems: [OutlineItem], after id: UUID, in source: inout [OutlineItem]) -> Bool {
        for index in source.indices {
            if source[index].id == id {
                source.insert(contentsOf: newItems, at: source.index(after: index))
                return true
            }
            if insert(newItems, after: id, in: &source[index].children) {
                return true
            }
        }
        return false
    }

    /// Applies a structural change to a copy of the tree and publishes it in a
    /// single assignment, so a failed step never loses or duplicates items.
    private func mutateAtomically(actionName: String, _ change: (inout [OutlineItem]) -> Bool) -> Bool {
        var updatedItems = items
        guard change(&updatedItems) else { return false }
        recordUndoSnapshot(actionName: actionName)
        items = updatedItems
        return true
    }

    private func location(of id: UUID, parentID: UUID?, in source: [OutlineItem]) -> OutlineItemLocation? {
        for (index, item) in source.enumerated() {
            if item.id == id {
                return OutlineItemLocation(parentID: parentID, index: index)
            }
            if let location = location(of: id, parentID: item.id, in: item.children) {
                return location
            }
        }
        return nil
    }

    private func insert(_ item: OutlineItem, at location: OutlineItemLocation, in source: inout [OutlineItem]) -> Bool {
        guard let parentID = location.parentID else {
            source.insert(item, at: min(max(location.index, 0), source.count))
            return true
        }

        return update(parentID, in: &source) { parent in
            parent.isExpanded = true
            parent.children.insert(item, at: min(max(location.index, 0), parent.children.count))
        }
    }

    private func remove(_ id: UUID, from source: inout [OutlineItem]) -> OutlineItem? {
        for index in source.indices {
            if source[index].id == id {
                return source.remove(at: index)
            }
            if let removed = remove(id, from: &source[index].children) {
                return removed
            }
        }
        return nil
    }

    private func removeItems(with ids: Set<UUID>, from source: inout [OutlineItem]) {
        source.removeAll { ids.contains($0.id) }
        for index in source.indices {
            removeItems(with: ids, from: &source[index].children)
        }
    }

    private func appendCopyableItems(in source: [OutlineItem], selectedIDs: Set<UUID>, to copiedItems: inout [OutlineItem]) {
        for item in source {
            if selectedIDs.contains(item.id) {
                copiedItems.append(item)
            } else {
                appendCopyableItems(in: item.children, selectedIDs: selectedIDs, to: &copiedItems)
            }
        }
    }

    private func appendTaggedItems(
        in source: [OutlineItem],
        path: [String],
        parentID: UUID?,
        inheritedProjectTitle: String?,
        inheritedProjectID: UUID? = nil,
        filteredBy selectedTag: String?,
        into rows: inout [TaggedOutlineItem]
    ) {
        for item in source {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let tags = parsedTags(in: title)
            let displayTitle = title.isEmpty ? "Untitled" : title
            let currentPath = path + [displayTitle]
            let ownProjectTitle = projectTitle(in: title)
            let currentProjectTitle = ownProjectTitle ?? inheritedProjectTitle
            let currentProjectID = ownProjectTitle != nil ? item.id : inheritedProjectID
            let isIncluded = !tags.isEmpty && (
                selectedTag == nil ||
                tags.contains { $0.compare(selectedTag ?? "", options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            )

            if isIncluded {
                rows.append(
                    TaggedOutlineItem(
                        id: item.id,
                        parentID: parentID,
                        title: displayTitle,
                        tags: tags,
                        path: path,
                        projectTitle: currentProjectTitle,
                        projectID: currentProjectID
                    )
                )
            }

            appendTaggedItems(
                in: item.children,
                path: currentPath,
                parentID: item.id,
                inheritedProjectTitle: currentProjectTitle,
                inheritedProjectID: currentProjectID,
                filteredBy: selectedTag,
                into: &rows
            )
        }
    }

    private func appendTaskItems(
        in source: [OutlineItem],
        path: [String],
        parentID: UUID?,
        inheritedProjectTitle: String?,
        inheritedProjectID: UUID? = nil,
        into rows: inout [TaggedOutlineItem]
    ) {
        for item in source {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.isEmpty ? "Untitled" : title
            let currentPath = path + [displayTitle]
            let ownProjectTitle = projectTitle(in: title)
            let currentProjectTitle = ownProjectTitle ?? inheritedProjectTitle
            let currentProjectID = ownProjectTitle != nil ? item.id : inheritedProjectID
            rows.append(
                TaggedOutlineItem(
                    id: item.id,
                    parentID: parentID,
                    title: displayTitle,
                    tags: [],
                    path: path,
                    projectTitle: currentProjectTitle,
                    projectID: currentProjectID
                )
            )
            appendTaskItems(
                in: item.children,
                path: currentPath,
                parentID: item.id,
                inheritedProjectTitle: currentProjectTitle,
                inheritedProjectID: currentProjectID,
                into: &rows
            )
        }
    }

    private func appendPinnedItems(
        in source: [OutlineItem],
        path: [String],
        parentID: UUID?,
        inheritedProjectTitle: String?,
        into rows: inout [TaggedOutlineItem]
    ) {
        for item in source {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.isEmpty ? "Untitled" : title
            let currentPath = path + [displayTitle]
            let currentProjectTitle = projectTitle(in: title) ?? inheritedProjectTitle
            if title.contains("*") {
                rows.append(
                    TaggedOutlineItem(
                        id: item.id,
                        parentID: parentID,
                        title: displayTitle,
                        tags: parsedTags(in: title),
                        path: path,
                        projectTitle: currentProjectTitle
                    )
                )
            }
            appendPinnedItems(
                in: item.children,
                path: currentPath,
                parentID: item.id,
                inheritedProjectTitle: currentProjectTitle,
                into: &rows
            )
        }
    }

    private func allSearchResults() -> [OutlineSearchResult] {
        if let searchResultsCache {
            return searchResultsCache
        }

        var results: [OutlineSearchResult] = []
        appendSearchResults(in: items, path: [], into: &results)
        searchResultsCache = results
        return results
    }

    private func appendSearchResults(in source: [OutlineItem], path: [String], into results: inout [OutlineSearchResult]) {
        for item in source {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = taskSidebarDisplayTitle(title)
            let displayPath = path.map(taskSidebarDisplayTitle)
            let searchableText = ([title, displayTitle] + path).joined(separator: " ").lowercased()

            results.append(
                OutlineSearchResult(
                    id: item.id,
                    title: displayTitle,
                    path: displayPath,
                    isComplete: item.isComplete,
                    searchableText: searchableText
                )
            )

            appendSearchResults(
                in: item.children,
                path: path + [title.isEmpty ? "Untitled" : title],
                into: &results
            )
        }
    }

    private func projectTitle(in title: String) -> String? {
        guard title.contains("~") else { return nil }
        var cleaned = title.replacingOccurrences(of: "~", with: " ")
        for match in hashtagMatches(in: title).reversed() {
            cleaned = (cleaned as NSString).replacingCharacters(in: match.range, with: " ")
        }
        let projectTitle = cleaned
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return projectTitle.isEmpty ? nil : projectTitle
    }

    private func sidebarCacheSignature(for title: String) -> SidebarCacheSignature {
        SidebarCacheSignature(
            supportedTags: Set(parsedTags(in: title).filter { supportedTags.contains($0.lowercased()) }),
            isPinned: title.contains("*"),
            projectTitle: projectTitle(in: title)
        )
    }

    private func normalizedTag(_ rawTag: String) -> String? {
        let stripped = rawTag
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard !stripped.isEmpty else { return nil }
        return stripped
    }

    private func migrateTagsIntoTitles(_ source: [OutlineItem]) -> [OutlineItem] {
        source.map { item in
            var migrated = item
            let existingTags = Set(parsedTags(in: migrated.title).map { $0.lowercased() })
            let missingTags = migrated.tags.filter { !existingTags.contains($0.lowercased()) }
            if !missingTags.isEmpty {
                migrated.title = (migrated.title.trimmingCharacters(in: .whitespaces) + " " + missingTags.map { "#\($0)" }.joined(separator: " "))
                    .trimmingCharacters(in: .whitespaces)
            }
            migrated.tags = []
            migrated.children = migrateTagsIntoTitles(migrated.children)
            return migrated
        }
    }

    private func parsedTags(in title: String) -> [String] {
        let text = title as NSString
        var seen = Set<String>()
        return hashtagMatches(in: title).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let tag = text.substring(with: match.range(at: 1))
            let key = tag.lowercased()
            guard supportedTags.contains(key) else { return nil }
            guard !seen.contains(key) else { return nil }
            seen.insert(key)
            return key
        }
    }

    private func removeHashtag(_ tag: String, from title: String) -> String {
        let escapedTag = NSRegularExpression.escapedPattern(for: tag)
        let pattern = #"(?<!\S)#"# + escapedTag + #"\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return title
        }

        let text = title as NSString
        let range = NSRange(location: 0, length: text.length)
        return regex
            .stringByReplacingMatches(in: title, range: range, withTemplate: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private func outdent(_ id: UUID, in source: inout [OutlineItem]) -> Bool {
        for parentIndex in source.indices {
            if let childIndex = source[parentIndex].children.firstIndex(where: { $0.id == id }) {
                let item = source[parentIndex].children.remove(at: childIndex)
                source.insert(item, at: source.index(after: parentIndex))
                return true
            }

            if outdent(id, in: &source[parentIndex].children) {
                return true
            }
        }
        return false
    }

    private func flatten(_ source: [OutlineItem], depth: Int, collapsedItemIDs: Set<UUID>, hidesCompletedItems: Bool) -> [VisibleOutlineItem] {
        var rows: [VisibleOutlineItem] = []
        rows.reserveCapacity(source.count)
        appendVisibleItems(
            from: source,
            depth: depth,
            collapsedItemIDs: collapsedItemIDs,
            hidesCompletedItems: hidesCompletedItems,
            into: &rows
        )
        return rows
    }

    private func appendVisibleItems(
        from source: [OutlineItem],
        depth: Int,
        collapsedItemIDs: Set<UUID>,
        hidesCompletedItems: Bool,
        into rows: inout [VisibleOutlineItem]
    ) {
        for item in source {
            let isHidden = hidesCompletedItems && isComplete(item.id)
            if !isHidden {
                rows.append(VisibleOutlineItem(id: item.id, depth: depth))
            }
            if isHidden || !collapsedItemIDs.contains(item.id) {
                appendVisibleItems(
                    from: childrenByID[item.id] ?? item.children,
                    depth: isHidden ? depth : depth + 1,
                    collapsedItemIDs: collapsedItemIDs,
                    hidesCompletedItems: hidesCompletedItems,
                    into: &rows
                )
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var store: OutlineStore
    let minimumWidth: CGFloat
    let updatesWindowTitle: Bool
    let hidesCompletedItems: Bool
    let onAIContextChange: (UUID?) -> Void
    let onActivate: () -> Void
    let onFocusedItemChange: (UUID?) -> Void
    let paneCommand: PaneCommand?
    @Binding private var focusRequest: UUID?
    @State private var paneID = UUID()
    @State private var editingItemID: UUID?
    @State private var focusedItemID: UUID?
    /// Zoom history for this pane (nil = the full outline), like a browser's.
    @State private var backHistory: [UUID?] = []
    @State private var forwardHistory: [UUID?] = []
    @State private var isFindBarPresented = false
    @State private var findQuery = ""
    @State private var findMatchIndex = 0
    @State private var scrollRequest: PaneScrollRequest?
    @FocusState private var isFindFieldFocused: Bool
    @State private var collapsedItemIDs = Set<UUID>()
    @State private var selectedItemIDs = Set<UUID>()
    @State private var activeDropTarget: OutlineDropTarget?
    @State private var draggedItemID: UUID?
    @State private var hasInitializedCollapsedItems = false
    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var selectionDragStart: CGPoint?
    @State private var selectionDragCurrent: CGPoint?
    @State private var isShowingDeleteSelectionConfirmation = false
    @State private var pendingDeleteItemIDs = Set<UUID>()
    @State private var lastSelectionToggleClickID: Int?
    @State private var lastSelectionToggle: (id: UUID, timestamp: TimeInterval, wasMouseDown: Bool)?
    @FocusState private var isFocusedTitleEditing: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OutlineStore,
        minimumWidth: CGFloat = 720,
        updatesWindowTitle: Bool = true,
        focusRequest: Binding<UUID?> = .constant(nil),
        hidesCompletedItems: Bool = false,
        paneCommand: PaneCommand? = nil,
        onAIContextChange: @escaping (UUID?) -> Void = { _ in },
        onActivate: @escaping () -> Void = {},
        initialFocusedItemID: UUID? = nil,
        onFocusedItemChange: @escaping (UUID?) -> Void = { _ in }
    ) {
        self.store = store
        self.minimumWidth = minimumWidth
        self.updatesWindowTitle = updatesWindowTitle
        self.hidesCompletedItems = hidesCompletedItems
        self.paneCommand = paneCommand
        self.onAIContextChange = onAIContextChange
        self.onActivate = onActivate
        self.onFocusedItemChange = onFocusedItemChange
        // Restores the zoomed path when the pane is recreated (e.g. split view toggled).
        self._focusedItemID = State(initialValue: initialFocusedItemID.flatMap { store.item(for: $0) == nil ? nil : $0 })
        self._focusRequest = focusRequest
    }

    var body: some View {
        outlineContent
        .background {
            if updatesWindowTitle {
                WindowTabConfigurator(title: tabTitle)
            }
        }
        .surfaceBackground(.editor)
        .overlay {
            ZStack {
                SelectionClearMouseMonitor(
                    hasSelection: !selectedItemIDs.isEmpty,
                    isDraggingSelection: selectionDragStart != nil,
                    onMouseDown: {
                        clearSelection()
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                PaneActivationMouseMonitor(onMouseDown: onActivate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                RowKeyboardMonitor(
                    paneID: paneID,
                    editingItemID: $editingItemID,
                    selectedItemIDs: $selectedItemIDs,
                    isOutlineEmpty: visibleItems.isEmpty,
                    onMoveUp: { id in
                        if let previousID = previousVisibleItem(before: id) {
                            editingItemID = previousID
                        }
                    },
                    onMoveDown: { id in
                        if let nextID = nextVisibleItem(after: id) {
                            editingItemID = nextID
                        }
                    },
                    onDeleteIfEmpty: { id in
                        deleteIfEmpty(id)
                    },
                    onDeleteSelection: {
                        requestDeleteSelection()
                    },
                    onDeleteRows: {
                        deleteSelectedOrEditingRows()
                    },
                    onCopyOutline: {
                        copyCurrentOutlineItems()
                    },
                    onCutOutline: {
                        cutSelectedOutlineItems()
                    },
                    onPasteOutline: {
                        pasteOutlineAfterSelection()
                    },
                    onToggleCompleteSelection: {
                        store.toggleComplete(selectedRootItemIDsInOrder)
                    },
                    onIndentSelection: {
                        indentSelection()
                    },
                    onOutdentSelection: {
                        outdentSelection()
                    },
                    onClearSelection: {
                        clearSelection()
                    }
                )
                .frame(width: 0, height: 0)

                NavigationGestureMonitor(
                    canGoBack: !backHistory.isEmpty,
                    canGoForward: !forwardHistory.isEmpty,
                    onBack: goBack,
                    onForward: goForward
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                DropStateMouseUpMonitor(
                    isActive: draggedItemID != nil || activeDropTarget != nil,
                    onMouseUp: {
                        activeDropTarget = nil
                        draggedItemID = nil
                        OutlineDragSession.activeItemID = nil
                    }
                )
                .frame(width: 0, height: 0)
            }
        }
        .alert("Delete selected notes?", isPresented: $isShowingDeleteSelectionConfirmation) {
            Button("Cancel", role: .cancel) {
                pendingDeleteItemIDs = []
            }
            Button("Delete", role: .destructive) {
                deletePendingSelection()
            }
        } message: {
            Text("This will delete \(pendingDeleteItemIDs.count) selected notes and their sub-notes.")
        }
        .onChange(of: focusRequest) { _, requestedID in
            guard let requestedID else { return }
            focusItem(requestedID)
            focusRequest = nil
        }
        .onChange(of: focusedItemID) { _, id in
            onFocusedItemChange(id)
        }
        .onChange(of: paneCommand) { _, command in
            guard let command else { return }
            handle(command)
        }
        .onChange(of: activeDropTarget) { _, target in
            springLoadCollapsedDropTarget(target)
        }
        .onChange(of: findQuery) { _, _ in
            findMatchIndex = 0
            revealCurrentFindMatch()
        }
        .onAppear {
            initializeCollapsedItemsIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .copyContentViewSelection)) { _ in
            _ = copyCurrentOutlineItems()
        }
        .frame(minWidth: minimumWidth, minHeight: 520)
    }

    private var outlineContent: some View {
        VStack(spacing: 0) {
            header
            if isFindBarPresented {
                Divider()
                findBar
            }
            Divider()
            ScrollViewReader { scrollProxy in
            ScrollView {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(selectionDragGesture)

                    LazyVStack(alignment: .leading, spacing: 0) {
                        let currentFindMatchID = self.currentFindMatchID
                        if let focusedItem {
                            FocusedTitleTextField(
                                paneID: paneID,
                                text: Binding(
                                    get: { store.title(for: focusedItem.id) },
                                    set: { store.setTitle($0, for: focusedItem.id) }
                                ),
                                onBeginEditing: {
                                    onAIContextChange(focusedItem.id)
                                    isFocusedTitleEditing = true
                                    editingItemID = nil
                                },
                                onCreateRow: { carriedText in
                                    addItemForCurrentView(title: carriedText)
                                },
                                onToggleComplete: {
                                    store.toggleComplete(focusedItem.id)
                                }
                            )
                            .onChange(of: isFocusedTitleEditing) { _, isEditing in
                                if isEditing {
                                    editingItemID = nil
                                }
                            }
                            .frame(height: 34)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 12)
                        }

                        ForEach(visibleItems) { item in
                            OutlineRow(
                                paneID: paneID,
                                item: item,
                                title: Binding(
                                    get: { store.title(for: item.id) },
                                    set: { store.setTitle($0, for: item.id) }
                                ),
                                isExpanded: !collapsedItemIDs.contains(item.id),
                                childCount: store.childCount(for: item.id),
                                isComplete: store.isComplete(item.id),
                                isSelected: selectedItemIDs.contains(item.id),
                                findHighlight: findHighlight(for: item.id, currentMatchID: currentFindMatchID),
                                isHighlighted: store.highlightedItemIDs.contains(item.id),
                                editingItemID: $editingItemID,
                                activeDropTarget: $activeDropTarget,
                                draggedItemID: $draggedItemID,
                                onToggleExpanded: {
                                    toggleExpanded(item.id)
                                },
                                onFocus: {
                                    focusAndEditFirstVisible(item.id)
                                },
                                onRowInteraction: {
                                    onAIContextChange(aiContextItemID(preferred: item.id))
                                    clearSelection()
                                },
                                onToggleSelection: {
                                    toggleRowSelection(item.id)
                                },
                                onAddChild: {
                                    let childID = store.addChild(to: item.id)
                                    collapsedItemIDs.remove(item.id)
                                    onAIContextChange(aiContextItemID(preferred: childID))
                                    editingItemID = childID
                                },
                                onMoveUp: {
                                    if let previousID = previousVisibleItem(before: item.id) {
                                        editingItemID = previousID
                                    }
                                },
                                onMoveDown: {
                                    if let nextID = nextVisibleItem(after: item.id) {
                                        editingItemID = nextID
                                    }
                                },
                                onCreateRow: { carriedText in
                                    if store.childCount(for: item.id) > 0 && !collapsedItemIDs.contains(item.id) {
                                        collapsedItemIDs.remove(item.id)
                                        let newID = store.addFirstChild(to: item.id)
                                        store.setTitle(carriedText, for: newID)
                                        onAIContextChange(aiContextItemID(preferred: newID))
                                        editingItemID = newID
                                    } else {
                                        let newID = store.addSibling(after: item.id)
                                        store.setTitle(carriedText, for: newID)
                                        onAIContextChange(aiContextItemID(preferred: newID))
                                        editingItemID = newID
                                    }
                                },
                                onPasteOutline: { pastedItems in
                                    if let pastedID = store.pasteOutline(pastedItems, at: item.id) {
                                        onAIContextChange(aiContextItemID(preferred: pastedID))
                                        editingItemID = pastedID
                                        collapsedItemIDs.remove(pastedID)
                                    }
                                },
                                onIndent: {
                                    indentItem(item.id)
                                },
                                onOutdent: {
                                    outdentItem(item.id)
                                },
                                onToggleComplete: {
                                    store.toggleComplete(item.id)
                                },
                                onDeleteIfEmpty: {
                                    deleteIfEmpty(item.id)
                                },
                                onMoveDrop: { draggedID, placement in
                                    moveDraggedItem(draggedID, to: placement, relativeTo: item.id)
                                },
                                canAcceptDrop: { draggedID in
                                    store.canMove(draggedID, relativeTo: item.id)
                                }
                            )
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: RowFramePreferenceKey.self,
                                        value: [item.id: proxy.frame(in: .named("outlineSelection"))]
                                    )
                                }
                            )
                        }
                    }
                    .padding(24)

                    if let selectionRectangle {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.12))
                            .overlay(
                                Rectangle()
                                    .stroke(Color.accentColor.opacity(0.7), lineWidth: 1)
                            )
                            .frame(width: selectionRectangle.width, height: selectionRectangle.height)
                            .position(x: selectionRectangle.midX, y: selectionRectangle.midY)
                    }
                }
                .background(
                    // ⌘-drag draws the selection rectangle from anywhere, rows included.
                    CommandSelectionDragMonitor(
                        paneID: paneID,
                        onDrag: { location in
                            updateSelectionDrag(to: location, startsAnywhere: true)
                        },
                        onSelect: { ids in
                            selectedItemIDs = ids
                        },
                        onEnd: { ids in
                            finishCommandSelectionDrag(with: ids)
                        }
                    )
                )
                .coordinateSpace(name: "outlineSelection")
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onPreferenceChange(RowFramePreferenceKey.self) { frames in
                    rowFrames = frames
                }
            }
            // Room to scroll the last rows above the floating AI bar.
            .contentMargins(.bottom, AIAgentBar.reservedHeight, for: .scrollContent)
            // Zooming swaps in a different (often much shorter) list. Without a fresh
            // identity the scroll view keeps the old offset and lazy layout, leaving the
            // zoomed note scrolled out of view so the pane looks empty.
            .id(focusedItemID)
            .onChange(of: scrollRequest) { _, request in
                guard let request else { return }
                // Let newly expanded rows lay out before scrolling to them.
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.15)) {
                        scrollProxy.scrollTo(request.itemID, anchor: .center)
                    }
                }
            }
            }
        }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField(findPlaceholder, text: $findQuery)
                .textFieldStyle(.plain)
                .focused($isFindFieldFocused)
                .onSubmit {
                    moveFindMatch(by: NSEvent.modifierFlags.contains(.shift) ? -1 : 1)
                    isFindFieldFocused = true
                }
                .onExitCommand {
                    closeFindBar()
                }

            if !trimmedFindQuery.isEmpty {
                Text(findMatches.isEmpty ? "No matches" : "\(min(findMatchIndex, findMatches.count - 1) + 1) of \(findMatches.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button {
                moveFindMatch(by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(findMatches.isEmpty)
            .help("Previous match (⇧⌘G)")

            Button {
                moveFindMatch(by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(findMatches.isEmpty)
            .help("Next match (⌘G)")

            Button("Done") {
                closeFindBar()
            }
            .buttonStyle(.borderless)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
    }

    private var findPlaceholder: String {
        guard let focusedItem else { return "Find in all notes" }
        let title = taskSidebarDisplayTitle(focusedItem.title)
        return "Find in \(title)"
    }

    private var trimmedFindQuery: String {
        findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Notes under the current zoom level whose text contains the find query,
    /// in outline order (collapsed notes included).
    private var findMatches: [UUID] {
        let query = trimmedFindQuery
        guard isFindBarPresented, !query.isEmpty else { return [] }
        return store.descendantIDs(of: focusedItemID).filter { id in
            if hidesCompletedItems, store.isComplete(id) { return false }
            return store.title(for: id).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    private var currentFindMatchID: UUID? {
        let matches = findMatches
        return matches.indices.contains(findMatchIndex) ? matches[findMatchIndex] : nil
    }

    private func findHighlight(for id: UUID, currentMatchID: UUID?) -> FindHighlight? {
        let query = trimmedFindQuery
        guard isFindBarPresented, !query.isEmpty,
              store.title(for: id).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        else { return nil }
        return FindHighlight(query: query, isCurrent: id == currentMatchID)
    }

    private func openFindBar() {
        isFindBarPresented = true
        editingItemID = nil
        isFocusedTitleEditing = false
        DispatchQueue.main.async {
            isFindFieldFocused = true
        }
        revealCurrentFindMatch()
    }

    private func closeFindBar() {
        let matches = findMatches
        let currentMatch = matches.indices.contains(findMatchIndex) ? matches[findMatchIndex] : nil
        isFindBarPresented = false
        isFindFieldFocused = false
        // Leave the cursor on the match the user found.
        if let currentMatch {
            editingItemID = currentMatch
        }
    }

    private func moveFindMatch(by offset: Int) {
        let matches = findMatches
        guard !matches.isEmpty else { return }
        findMatchIndex = (min(findMatchIndex, matches.count - 1) + offset + matches.count) % matches.count
        revealCurrentFindMatch()
    }

    /// Expands the current match's collapsed ancestors and scrolls it into view.
    private func revealCurrentFindMatch() {
        let matches = findMatches
        guard matches.indices.contains(findMatchIndex) else { return }
        let id = matches[findMatchIndex]
        var ancestorID = store.parentID(for: id)
        while let currentID = ancestorID, currentID != focusedItemID {
            collapsedItemIDs.remove(currentID)
            ancestorID = store.parentID(for: currentID)
        }
        scrollRequest = PaneScrollRequest(itemID: id)
    }

    private func handle(_ command: PaneCommand) {
        switch command.kind {
        case .back:
            goBack()
        case .forward:
            goForward()
        case .find:
            openFindBar()
        case .findNext:
            if isFindBarPresented { moveFindMatch(by: 1) } else { openFindBar() }
        case .findPrevious:
            if isFindBarPresented { moveFindMatch(by: -1) } else { openFindBar() }
        }
    }

    // MARK: Navigation history

    /// Zooms to `id` (nil = full outline), recording the current view so it
    /// can be returned to with back/forward.
    private func navigate(to id: UUID?) {
        guard id != focusedItemID else { return }
        backHistory.append(focusedItemID)
        if backHistory.count > 200 {
            backHistory.removeFirst(backHistory.count - 200)
        }
        forwardHistory.removeAll()
        focusedItemID = id
    }

    private func goBack() {
        while let entry = backHistory.popLast() {
            guard entry != focusedItemID, isNavigable(entry) else { continue }
            forwardHistory.append(focusedItemID)
            showHistoryEntry(entry)
            return
        }
    }

    private func goForward() {
        while let entry = forwardHistory.popLast() {
            guard entry != focusedItemID, isNavigable(entry) else { continue }
            backHistory.append(focusedItemID)
            showHistoryEntry(entry)
            return
        }
    }

    private func isNavigable(_ id: UUID?) -> Bool {
        guard let id else { return true }
        return store.focusedItem(focusedItemID: id) != nil
    }

    private func showHistoryEntry(_ id: UUID?) {
        isFocusedTitleEditing = false
        selectedItemIDs = []
        editingItemID = nil
        focusedItemID = id
        onAIContextChange(id)
    }

    /// While dragging a note over the middle of a collapsed note, open it after
    /// a short pause so the note can be dropped anywhere inside it.
    private func springLoadCollapsedDropTarget(_ target: OutlineDropTarget?) {
        guard let target, target.placement == .child,
              collapsedItemIDs.contains(target.id),
              store.childCount(for: target.id) > 0
        else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard activeDropTarget == target, OutlineDragSession.activeItemID != nil else { return }
            collapsedItemIDs.remove(target.id)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: goBack) {
                Image(systemName: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .disabled(backHistory.isEmpty)
            .help("Back (⌘[ or swipe right)")

            Button(action: goForward) {
                Image(systemName: "chevron.forward")
            }
            .buttonStyle(.borderless)
            .disabled(forwardHistory.isEmpty)
            .help("Forward (⌘] or swipe left)")

            Button {
                navigate(to: nil)
                editingItemID = nil
                selectedItemIDs = []
                onAIContextChange(nil)
            } label: {
                Image(systemName: "house")
            }
            .buttonStyle(.borderless)
            .help("Show full outline")

            ForEach(breadcrumbs) { item in
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    focusAndEditFirstVisible(item.id)
                } label: {
                    MaxWidthLayout(maxWidth: 220) {
                        Text(item.title.isEmpty ? "Untitled" : item.title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .buttonStyle(.plain)
                .help(item.title)
            }

            Spacer()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20)
        .padding(.vertical, 7)
    }

    private func deleteIfEmpty(_ id: UUID) -> Bool {
        guard store.title(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let previousID = previousVisibleItem(before: id)
        let nextID = nextVisibleItem(after: id)
        guard store.removeIfEmpty(id) else {
            return false
        }

        if focusedItemID == id {
            focusedItemID = nil
        }

        editingItemID = previousID ?? nextID
        return true
    }

    private func focusAndEditFirstVisible(_ id: UUID) {
        isFocusedTitleEditing = false
        selectedItemIDs = []
        navigate(to: id)
        onAIContextChange(id)
        editingItemID = visibleItems.first?.id
    }

    private func focusItem(_ id: UUID) {
        isFocusedTitleEditing = false
        selectedItemIDs = []
        navigate(to: id)
        onAIContextChange(id)
        editingItemID = nil
    }

    private func addItemForCurrentView(title: String = "") {
        isFocusedTitleEditing = false
        if let focusedItemID {
            collapsedItemIDs.remove(focusedItemID)
            let newID = store.addChild(to: focusedItemID)
            store.setTitle(title, for: newID)
            onAIContextChange(focusedItemID)
            editingItemID = newID
        } else {
            let newID = store.addRoot()
            store.setTitle(title, for: newID)
            onAIContextChange(newID)
            editingItemID = newID
        }
    }

    /// ⌘-click: adds a row to the multi-row selection, or removes it if it is
    /// already selected. The row being edited joins the selection first so
    /// ⌘-clicking a second row selects both.
    private func toggleRowSelection(_ id: UUID) {
        // The mouse-up that ends a ⌘-drag selection isn't a ⌘-click.
        if CommandSelectionDragMonitor.didJustEndDrag { return }
        // The chevron button and the row's tap gesture can both report the same
        // click; mouse-down and mouse-up share an event number.
        // The text view handles the mouse-down; the row's tap gesture may then
        // report the matching mouse-up for the same row.
        if let event = NSApp.currentEvent,
           [.leftMouseDown, .leftMouseUp].contains(event.type) {
            if event.eventNumber == lastSelectionToggleClickID { return }
            if event.type == .leftMouseUp,
               let last = lastSelectionToggle,
               last.id == id,
               last.wasMouseDown,
               event.timestamp - last.timestamp < NSEvent.doubleClickInterval {
                lastSelectionToggle = nil
                return
            }
            lastSelectionToggleClickID = event.eventNumber
            lastSelectionToggle = (id, event.timestamp, event.type == .leftMouseDown)
        }

        if selectedItemIDs.isEmpty, let editingItemID, editingItemID != id,
           visibleItems.contains(where: { $0.id == editingItemID }) {
            selectedItemIDs.insert(editingItemID)
        }

        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
        } else {
            selectedItemIDs.insert(id)
        }

        editingItemID = nil
        isFocusedTitleEditing = false
        onAIContextChange(aiContextItemID(preferred: id))
    }

    private func clearSelection() {
        if !selectedItemIDs.isEmpty {
            selectedItemIDs = []
        }
    }

    private var selectionDragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("outlineSelection"))
            .onChanged { value in
                updateSelectionDrag(to: value.location)
            }
            .onEnded { value in
                updateSelectionDrag(to: value.location)
                endSelectionDrag()
            }
    }

    private func finishCommandSelectionDrag(with ids: Set<UUID>) {
        selectionDragStart = nil
        selectionDragCurrent = nil
        applyFinalDragSelection(ids)
    }

    /// Sets the rectangle's selection now and again just after the mouse-up has
    /// been handled, so nothing triggered by that mouse-up can change it.
    private func applyFinalDragSelection(_ ids: Set<UUID>) {
        selectedItemIDs = ids
        editingItemID = nil
        isFocusedTitleEditing = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            selectedItemIDs = ids
            editingItemID = nil
        }
    }

    private func endSelectionDrag() {
        guard selectionDragStart != nil else { return }
        let finalSelection = selectedItemIDs
        selectionDragStart = nil
        selectionDragCurrent = nil
        // A ⌘-click handler on the row under the mouse-up may toggle that row
        // afterwards; the rectangle's selection wins.
        DispatchQueue.main.async {
            selectedItemIDs = finalSelection
        }
    }

    private func requestDeleteSelection() {
        guard !selectedItemIDs.isEmpty else { return }
        pendingDeleteItemIDs = selectedItemIDs
        if selectedItemIDs.count == 1 {
            // A single note can be undone easily; skip the confirmation.
            deletePendingSelection()
        } else {
            isShowingDeleteSelectionConfirmation = true
        }
    }

    /// ⌘⇧⌫: deletes the selected rows, or the row being edited when nothing is
    /// selected. Undoable, so no confirmation.
    private func deleteSelectedOrEditingRows() -> Bool {
        let ids: Set<UUID>
        if !selectedItemIDs.isEmpty {
            ids = selectedItemIDs
        } else if let editingItemID {
            ids = [editingItemID]
        } else {
            return false
        }

        let nextEditingID = itemToEditAfterRemoving(ids)
        store.removeItems(with: ids)
        selectedItemIDs = []
        isFocusedTitleEditing = false
        editingItemID = nextEditingID
        onAIContextChange(aiContextItemID(preferred: nextEditingID ?? focusedItemID))
        return true
    }

    private func deletePendingSelection() {
        let removedIDs = pendingDeleteItemIDs
        let nextEditingID = itemToEditAfterRemoving(removedIDs)
        store.removeItems(with: removedIDs)
        selectedItemIDs = []
        pendingDeleteItemIDs = []
        isFocusedTitleEditing = false
        editingItemID = nextEditingID
    }

    /// Selected notes that are not inside another selected note, in outline order.
    private var selectedRootItemIDsInOrder: [UUID] {
        visibleItems.map(\.id).filter { id in
            guard selectedItemIDs.contains(id) else { return false }
            var ancestorID = store.parentID(for: id)
            while let currentID = ancestorID {
                if selectedItemIDs.contains(currentID) {
                    return false
                }
                ancestorID = store.parentID(for: currentID)
            }
            return true
        }
    }

    private func indentSelection() {
        let ids = selectedRootItemIDsInOrder
        guard !ids.isEmpty else { return }
        let newParentIDs = store.indentItems(ids, skippingCompleted: hidesCompletedItems)
        collapsedItemIDs.subtract(newParentIDs)
    }

    private func outdentSelection() {
        let ids = selectedRootItemIDsInOrder
        guard !ids.isEmpty else { return }
        // Outdenting a direct child of the focused note would move it out of view.
        store.outdentItems(ids, blockedParentIDs: focusedItemID.map { [$0] } ?? [])
    }

    private func copyCurrentOutlineItems() -> Bool {
        let itemIDs: Set<UUID>
        if !selectedItemIDs.isEmpty {
            itemIDs = selectedItemIDs
        } else if let editingItemID {
            itemIDs = [editingItemID]
        } else if isFocusedTitleEditing, let focusedItemID {
            itemIDs = [focusedItemID]
        } else {
            return false
        }

        let items = store.copyableItems(for: itemIDs)
        guard !items.isEmpty else { return false }
        return copyOutlineItemsToPasteboard(items)
    }

    private func cutSelectedOutlineItems() -> Bool {
        guard !selectedItemIDs.isEmpty, copyCurrentOutlineItems() else { return false }

        let cutIDs = selectedItemIDs
        let nextEditingID = itemToEditAfterRemoving(cutIDs)
        store.removeItems(with: cutIDs, actionName: cutIDs.count == 1 ? "Cut Note" : "Cut Notes")
        selectedItemIDs = []
        isFocusedTitleEditing = false
        // Keep the cursor next to where the notes were so ⌘V pastes them back
        // in place (or somewhere else after moving the cursor).
        editingItemID = nextEditingID
        onAIContextChange(aiContextItemID(preferred: nextEditingID ?? focusedItemID))
        return true
    }

    /// The visible row closest to the removed rows that survives removal:
    /// the row just above the first removed row, or else the first row below
    /// that is not inside a removed subtree.
    private func itemToEditAfterRemoving(_ removedIDs: Set<UUID>) -> UUID? {
        let ids = visibleItems.map(\.id)
        guard let firstRemovedIndex = ids.firstIndex(where: { removedIDs.contains($0) }) else {
            return nil
        }
        if firstRemovedIndex > ids.startIndex {
            return ids[ids.index(before: firstRemovedIndex)]
        }
        return ids[firstRemovedIndex...].first { id in
            !isRemoved(id, removedIDs: removedIDs)
        }
    }

    private func isRemoved(_ id: UUID, removedIDs: Set<UUID>) -> Bool {
        var currentID: UUID? = id
        while let checkedID = currentID {
            if removedIDs.contains(checkedID) {
                return true
            }
            currentID = store.parentID(for: checkedID)
        }
        return false
    }

    private func pasteOutlineAfterSelection() -> Bool {
        var pastedItems = outlineItemsFromPasteboard(.general)
        if pastedItems.isEmpty,
           let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty,
           !text.contains("\n"),
           !text.contains("\r") {
            pastedItems = [OutlineItem(title: text)]
        }
        guard !pastedItems.isEmpty else { return false }

        let pastedID: UUID?
        if let anchorID = lastSelectedRootItemID {
            pastedID = store.pasteOutline(pastedItems, at: anchorID)
        } else if selectedItemIDs.isEmpty, visibleItems.isEmpty {
            // Nothing left to anchor to (e.g. every note in this view was cut):
            // paste into the current view.
            pastedID = store.pasteOutline(pastedItems, intoChildrenOf: focusedItemID)
        } else {
            pastedID = nil
        }
        guard let pastedID else { return false }

        selectedItemIDs = []
        collapsedItemIDs.remove(pastedID)
        editingItemID = pastedID
        onAIContextChange(aiContextItemID(preferred: pastedID))
        return true
    }

    private var lastSelectedRootItemID: UUID? {
        selectedRootItemIDsInOrder.last
    }

    private func moveDraggedItem(_ id: UUID, to placement: OutlineDropPlacement, relativeTo targetID: UUID) {
        activeDropTarget = nil
        draggedItemID = nil
        DispatchQueue.main.async {
            activeDropTarget = nil
        }
        guard store.canMove(id, relativeTo: targetID) else { return }

        // The "after" indicator of an expanded row with children is drawn between
        // the row and its first child, so drop there instead of after the subtree.
        let dropsAsFirstChild = placement == .after
            && store.childCount(for: targetID) > 0
            && !collapsedItemIDs.contains(targetID)
            && nextVisibleItem(after: targetID).map { store.parentID(for: $0) == targetID } == true

        let didMove: Bool
        if dropsAsFirstChild {
            didMove = store.move(id, to: OutlineItemLocation(parentID: targetID, index: 0))
        } else {
            didMove = store.move(id, to: placement, relativeTo: targetID)
        }
        guard didMove else { return }

        if placement == .child || dropsAsFirstChild {
            collapsedItemIDs.remove(targetID)
        }
        selectedItemIDs = []
        editingItemID = id
        onAIContextChange(aiContextItemID(preferred: id))
    }

    private func indentItem(_ id: UUID) {
        guard let newParentID = store.indentUnderPreviousSibling(id, skippingCompleted: hidesCompletedItems)
        else { return }

        collapsedItemIDs.remove(newParentID)
        onAIContextChange(aiContextItemID(preferred: id))
        editingItemID = id
    }

    private func outdentItem(_ id: UUID) {
        // Outdenting a direct child of the focused note would move it out of view.
        guard let parentID = store.parentID(for: id), parentID != focusedItemID,
              store.outdent(id)
        else { return }

        onAIContextChange(aiContextItemID(preferred: id))
        editingItemID = id
    }

    private func updateSelectionDrag(to location: CGPoint, startsAnywhere: Bool = false) {
        if selectionDragStart == nil {
            guard startsAnywhere || !isPointInsideRow(location) else { return }
            selectionDragStart = location
            editingItemID = nil
            isFocusedTitleEditing = false
        }

        selectionDragCurrent = location
        // The ⌘-drag monitor reports the covered rows itself.
        guard !startsAnywhere else { return }

        guard let selectionRectangle else {
            selectedItemIDs = []
            return
        }

        let visibleIDs = Set(visibleItems.map(\.id))
        selectedItemIDs = Set(
            rowFrames.compactMap { id, frame in
                guard visibleIDs.contains(id), frame.intersects(selectionRectangle) else {
                    return nil
                }
                return id
            }
        )
    }

    private func toggleExpanded(_ id: UUID) {
        if collapsedItemIDs.contains(id) {
            collapsedItemIDs.remove(id)
        } else {
            collapsedItemIDs.insert(id)
        }
    }

    private func initializeCollapsedItemsIfNeeded() {
        guard !hasInitializedCollapsedItems else { return }
        collapsedItemIDs = store.parentItemIDs()
        hasInitializedCollapsedItems = true
    }

    private func nextVisibleItem(after id: UUID) -> UUID? {
        let ids = visibleItems.map(\.id)
        guard let index = ids.firstIndex(of: id), index < ids.index(before: ids.endIndex) else {
            return nil
        }
        return ids[ids.index(after: index)]
    }

    private func previousVisibleItem(before id: UUID) -> UUID? {
        let ids = visibleItems.map(\.id)
        guard let index = ids.firstIndex(of: id), index > ids.startIndex else {
            return nil
        }
        return ids[ids.index(before: index)]
    }

    private var visibleItems: [VisibleOutlineItem] {
        store.visibleItems(
            focusedItemID: focusedItemID,
            collapsedItemIDs: collapsedItemIDs,
            hidesCompletedItems: hidesCompletedItems
        )
    }

    private var breadcrumbs: [OutlineItem] {
        store.breadcrumbs(focusedItemID: focusedItemID)
    }

    private var focusedItem: OutlineItem? {
        store.focusedItem(focusedItemID: focusedItemID)
    }

    private var tabTitle: String {
        if let focusedItem {
            let focusedTitle = focusedItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !focusedTitle.isEmpty {
                return focusedTitle
            }
        }

        return "Home"
    }

    private var selectionRectangle: CGRect? {
        guard let selectionDragStart, let selectionDragCurrent else {
            return nil
        }

        let width = abs(selectionDragCurrent.x - selectionDragStart.x)
        let height = abs(selectionDragCurrent.y - selectionDragStart.y)
        guard width > 1 || height > 1 else {
            return nil
        }

        return CGRect(
            x: min(selectionDragStart.x, selectionDragCurrent.x),
            y: min(selectionDragStart.y, selectionDragCurrent.y),
            width: width,
            height: height
        )
    }

    private func isPointInsideRow(_ point: CGPoint) -> Bool {
        rowFrames.values.contains { $0.contains(point) }
    }

    private func aiContextItemID(preferred id: UUID?) -> UUID? {
        focusedItemID ?? id
    }
}

struct WorkspaceView: View {
    @ObservedObject var store: OutlineStore
    @State private var isSplitViewEnabled = false
    @State private var isPinnedSidebarEnabled = true
    @State private var isTaskSidebarEnabled = true
    /// Which tab the right sidebar shows: Tasks or Drafts.
    @AppStorage("subnote.rightSidebar.tab") private var rightSidebarTab = RightSidebarTab.tasks
    @State private var isSearchPresented = false
    @AppStorage("subnote.hideDone.global") private var hidesCompletedGlobally = false
    @State private var selectedSidebarTag: String?
    @State private var mainFocusRequest: UUID?
    @State private var secondaryFocusRequest: UUID?
    /// Which split-view pane the user last worked in; pinned notes open there.
    @State private var isSecondaryPaneActive = false
    /// Each pane's zoomed note, kept here so it survives the panes being rebuilt when split view toggles.
    @State private var mainPanePath: UUID?
    @State private var secondaryPanePath: UUID?
    @State private var mainPaneCommand: PaneCommand?
    @State private var secondaryPaneCommand: PaneCommand?
    @State private var splitFraction: CGFloat = 0.5
    /// The AI bar works on the page being viewed: the active pane's zoomed note, or nil
    /// at Home. Not the row with the cursor, and never a page the user has left.
    private var activeAIItemID: UUID? {
        isSplitViewEnabled && isSecondaryPaneActive ? secondaryPanePath : mainPanePath
    }
    @AppStorage(BackgroundSurface.window.storageKey(for: .dark)) private var windowBackgroundDarkHex = BackgroundSurface.window.defaultHex(for: .dark)
    @AppStorage(BackgroundSurface.window.storageKey(for: .light)) private var windowBackgroundLightHex = BackgroundSurface.window.defaultHex(for: .light)
    @Environment(\.colorScheme) private var systemColorScheme

    /// Appearance for content drawn directly on the window background (Pinned sidebar, controls).
    private var chromeColorScheme: ColorScheme {
        let hex = systemColorScheme == .dark ? windowBackgroundDarkHex : windowBackgroundLightHex
        return WindowBackgroundSetting.prefersLightContent(hex) ? .dark : .light
    }

    var body: some View {
        ZStack {
            GeometryReader { proxy in
                // The window title bar is hidden and transparent, so content runs up to the traffic
                // lights. Anything above the title bar (e.g. the native tab bar) still pushes content down.
                let extraTopInset = max(0, proxy.safeAreaInsets.top - WorkspacePanelStyle.titlebarHeight)
                workspacePanels(clearsTrafficLights: extraTopInset == 0)
                    .padding(.top, extraTopInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: .top)
            }
            .surfaceBackground(.window, ignoresSafeArea: true)

            if isSearchPresented {
                SpotlightSearchView(
                    store: store,
                    onOpenItem: { id in
                        isSearchPresented = false
                        openInActivePane(id)
                    },
                    onDismiss: {
                        isSearchPresented = false
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

        }
        .background(
            WorkspaceCommandReceiver(
                onCopySelection: {
                    NotificationCenter.default.post(name: .copyContentViewSelection, object: nil)
                },
                onToggleSplitView: {
                    isSplitViewEnabled.toggle()
                    isSecondaryPaneActive = false
                },
                onTogglePinnedSidebar: {
                    isPinnedSidebarEnabled.toggle()
                },
                onToggleTaskSidebar: {
                    isTaskSidebarEnabled.toggle()
                },
                onOpenSearch: {
                    isSearchPresented = true
                },
                onToggleDrafts: {
                    toggleDraftsTab()
                },
                onPaneCommand: { kind in
                    sendToActivePane(PaneCommand(kind))
                }
            )
        )
        .frame(minWidth: 920, minHeight: 520)
    }

    @ViewBuilder
    private func workspacePanels(clearsTrafficLights: Bool) -> some View {
        HStack(spacing: 0) {
            if isPinnedSidebarEnabled {
                VStack(alignment: .leading, spacing: 0) {
                    windowControls(clearsTrafficLights: clearsTrafficLights)
                    PinnedSidebar(
                        store: store,
                        hidesCompletedItems: hidesCompletedGlobally,
                        onOpenItem: { id in
                            openInActivePane(id)
                        }
                    )
                }
                .frame(width: 240)
                // Sits directly on the window background, so match text to that colour's brightness.
                .environment(\.colorScheme, chromeColorScheme)
            }

            VStack(alignment: .leading, spacing: 0) {
                if !isPinnedSidebarEnabled {
                    // No left sidebar to host the controls, so keep them in the chrome above the editor.
                    windowControls(clearsTrafficLights: clearsTrafficLights)
                        .environment(\.colorScheme, chromeColorScheme)
                        .padding(.bottom, -WorkspacePanelStyle.inset)
                }

                editorPanels
                    // Floats over the editor so the editor keeps its full height and
                    // background; the outline adds bottom scroll margin to clear it.
                    .overlay(alignment: .bottom) {
                        AIAgentBar(
                            store: store,
                            targetItemID: activeAIItemID,
                            onNavigate: { id in
                                if isSplitViewEnabled && isSecondaryPaneActive {
                                    secondaryFocusRequest = id
                                } else {
                                    mainFocusRequest = id
                                }
                            }
                        )
                    }
                    .workspacePanel()
                    .padding(.leading, isPinnedSidebarEnabled ? 0 : WorkspacePanelStyle.inset)
                    .padding(.trailing, WorkspacePanelStyle.inset)
                    .padding(.vertical, WorkspacePanelStyle.inset)
            }

            if isTaskSidebarEnabled {
                Group {
                    switch rightSidebarTab {
                    case .tasks:
                        TagSidebar(
                            store: store,
                            selectedTag: $selectedSidebarTag,
                            onOpenItem: { id in
                                openInActivePane(id)
                            },
                            tabSwitcher: AnyView(RightSidebarTabSwitcher(selection: $rightSidebarTab))
                        )
                    case .drafts:
                        DraftsPanel(
                            store: store,
                            currentItemID: activeAIItemID,
                            onOpenItem: { id in
                                openInActivePane(id)
                            },
                            tabSwitcher: AnyView(RightSidebarTabSwitcher(selection: $rightSidebarTab))
                        )
                    }
                }
                .frame(width: 340)
                .workspacePanel()
                .padding(.trailing, WorkspacePanelStyle.inset)
                .padding(.vertical, WorkspacePanelStyle.inset)
            }
        }
    }

    @ViewBuilder
    private var editorPanels: some View {
        if isSplitViewEnabled {
            // A plain HStack instead of HSplitView: the NSSplitView-backed panes
            // dropped clicks in the right-hand pane.
            GeometryReader { proxy in
                let totalWidth = proxy.size.width
                let minimumPaneWidth = min(240, max(totalWidth / 2 - 1, 0))
                let leftWidth = min(
                    max(totalWidth * splitFraction, minimumPaneWidth),
                    max(totalWidth - minimumPaneWidth - 1, minimumPaneWidth)
                )

                HStack(spacing: 0) {
                    ContentView(
                        store: store,
                        minimumWidth: 0,
                        updatesWindowTitle: false,
                        focusRequest: $mainFocusRequest,
                        hidesCompletedItems: hidesCompletedGlobally,
                        paneCommand: mainPaneCommand,
                        onActivate: {
                            if isSecondaryPaneActive { isSecondaryPaneActive = false }
                        },
                        initialFocusedItemID: mainPanePath,
                        onFocusedItemChange: { mainPanePath = $0 }
                    )
                    .frame(width: leftWidth)
                    .clipped()

                    SplitPaneDivider { locationX in
                        guard totalWidth > 0 else { return }
                        splitFraction = min(max(locationX / totalWidth, 0.15), 0.85)
                    }

                    ContentView(
                        store: store,
                        minimumWidth: 0,
                        updatesWindowTitle: false,
                        focusRequest: $secondaryFocusRequest,
                        hidesCompletedItems: hidesCompletedGlobally,
                        paneCommand: secondaryPaneCommand,
                        onActivate: {
                            if !isSecondaryPaneActive { isSecondaryPaneActive = true }
                        },
                        initialFocusedItemID: secondaryPanePath,
                        onFocusedItemChange: { secondaryPanePath = $0 }
                    )
                    .frame(maxWidth: .infinity)
                    .clipped()
                }
            }
            .coordinateSpace(name: SplitPaneDivider.coordinateSpaceName)
            .background(WindowTabConfigurator(title: "Split View"))
        } else {
            ContentView(
                store: store,
                focusRequest: $mainFocusRequest,
                hidesCompletedItems: hidesCompletedGlobally,
                paneCommand: mainPaneCommand,
                initialFocusedItemID: mainPanePath,
                onFocusedItemChange: { mainPanePath = $0 }
            )
        }
    }

    /// ⇧⌘D: show the Drafts tab, or go back to Tasks when it's already showing.
    private func toggleDraftsTab() {
        if isTaskSidebarEnabled, rightSidebarTab == .drafts {
            rightSidebarTab = .tasks
        } else {
            isTaskSidebarEnabled = true
            rightSidebarTab = .drafts
        }
    }

    private func openInActivePane(_ id: UUID) {
        if isSplitViewEnabled, isSecondaryPaneActive {
            secondaryFocusRequest = id
        } else {
            mainFocusRequest = id
        }
    }

    private func sendToActivePane(_ command: PaneCommand) {
        if isSplitViewEnabled, isSecondaryPaneActive {
            secondaryPaneCommand = command
        } else {
            mainPaneCommand = command
        }
    }

    private func windowControls(clearsTrafficLights: Bool) -> some View {
        HStack(spacing: 2) {
            WindowControlButton(
                systemImage: isPinnedSidebarEnabled ? "pin.fill" : "pin",
                help: isPinnedSidebarEnabled ? "Hide Pins (⌘P)" : "Show Pins (⌘P)"
            ) {
                isPinnedSidebarEnabled.toggle()
            }

            WindowControlButton(
                systemImage: "checklist",
                isActive: isTaskSidebarEnabled,
                help: isTaskSidebarEnabled ? "Hide Tasks and Drafts (⌘I)" : "Show Tasks and Drafts (⌘I)"
            ) {
                isTaskSidebarEnabled.toggle()
            }

            WindowControlButton(
                systemImage: hidesCompletedGlobally ? "checkmark.circle.fill" : "checkmark.circle",
                help: hidesCompletedGlobally ? "Show completed notes globally" : "Hide completed notes globally"
            ) {
                hidesCompletedGlobally.toggle()
            }

            WindowControlButton(
                systemImage: isSplitViewEnabled ? "rectangle" : "rectangle.split.2x1",
                help: isSplitViewEnabled ? "Close Split View" : "Open Split View"
            ) {
                isSplitViewEnabled.toggle()
            }

            SyncStatusIndicator(monitor: store.syncMonitor, showsTitle: false)
                .font(.system(size: 12))
                .frame(width: 24, height: 24)
        }
        .padding(.leading, clearsTrafficLights ? WorkspacePanelStyle.trafficLightsWidth : 10)
        .padding(.trailing, 8)
        .frame(height: WorkspacePanelStyle.titlebarHeight + 8, alignment: .center)
    }
}

enum WorkspacePanelStyle {
    static let inset: CGFloat = 8
    /// Height of a standard title bar (no toolbar, no tab bar).
    static let titlebarHeight: CGFloat = NSWindow.frameRect(
        forContentRect: .zero,
        styleMask: [.titled]
    ).height
    /// Horizontal space reserved for the close / minimise / zoom buttons.
    static let trafficLightsWidth: CGFloat = 78
    static let cornerRadius: CGFloat = 10

}

/// The draggable line between the two editor panes in split view.
private struct SplitPaneDivider: View {
    static let coordinateSpaceName = "editorSplit"
    let onDrag: (CGFloat) -> Void
    @State private var isHovering = false

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                // A wider, invisible grab area around the 1pt line.
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        guard hovering != isHovering else { return }
                        isHovering = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.coordinateSpaceName))
                            .onChanged { value in
                                onDrag(value.location.x)
                            }
                    )
            }
            .zIndex(1)
    }
}

/// Caps its child's width without stretching shorter content (unlike `.frame(maxWidth:)`).
private struct MaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let width = min(proposal.width ?? .infinity, maxWidth)
        return subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct WindowControlButton: View {
    let systemImage: String
    var isActive = false
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isHovering ? 0.1 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
    }
}

private struct WorkspacePanelModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: WorkspacePanelStyle.cornerRadius, style: .continuous)
        content
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.1),
                    lineWidth: 1
                )
            )
    }
}

extension View {
    func workspacePanel() -> some View {
        modifier(WorkspacePanelModifier())
    }
}

/// Floating prompt at the bottom of the editor. Typed or spoken instructions go to the
/// local agent, which edits the active note in place (undo with ⌘Z) or opens another note.
struct AIAgentBar: View {
    /// Bar height plus its bottom padding, reserved under scrolling content.
    static let reservedHeight: CGFloat = 80

    @ObservedObject var store: OutlineStore
    let targetItemID: UUID?
    /// Opens a note in the active pane.
    let onNavigate: (UUID) -> Void
    @State private var instruction = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var statusClearTask: Task<Void, Never>?
    @State private var showsMicrophoneSettingsButton = false
    /// Notes to pick from when "open X" matches several notes equally well.
    @State private var navigationChoices: [NoteNavigationCandidate] = []
    @State private var choicesTitle = ""
    @State private var pendingThenInstruction: String?
    @State private var pendingThenIsSpoken = false
    /// The choices are notes to open and add into.
    @State private var pendingChoicesAddInPlace = false
    /// Commands spoken while the agent was still working on the previous one.
    @State private var queuedUtterances: [String] = []
    @FocusState private var isPromptFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.undoManager) private var undoManager
    @StateObject private var voice = VoiceInstructionRecognizer()

    var body: some View {
        VStack(spacing: 0) {
            if !navigationChoices.isEmpty {
                choicesList
                Divider()
            }
            if let errorMessage {
                messageRow {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if showsMicrophoneSettingsButton {
                            Button("Open Microphone Settings…") {
                                VoiceInstructionError.openMicrophoneSettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Divider()
            } else if let statusMessage {
                messageRow {
                    Text(statusMessage).foregroundStyle(.secondary)
                }
                Divider()
            }

            promptField
        }
        .frame(maxWidth: 640)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10), lineWidth: 1)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.14), radius: 18, y: 8)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .onDisappear {
            Task { await voice.cancel() }
        }
        .onChange(of: voice.transcript) { _, transcript in
            if voice.isListening, !transcript.isEmpty || !isSubmitting {
                instruction = transcript
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            // The microphone only stays on while Subnote is in front.
            if voice.isBusy {
                stopListening()
                showStatus("Microphone turned off because Subnote went to the background.")
            }
        }
        .onChange(of: isPromptFocused) { _, focused in
            if focused { OllamaNodeEditor.warmUp() }
        }
    }

    private func messageRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top) {
            content()
                .font(.system(size: 12, weight: .medium))
            Spacer(minLength: 8)
            Button {
                errorMessage = nil
                statusMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var promptPlaceholder: String {
        switch voice.state {
        case .preparing(let message):
            return message
        case .listening, .finishing:
            return isSubmitting ? "Working… keep talking for the next command" : "Listening… say a command"
        case .idle:
            if isSubmitting { return "Working…" }
            return targetItemID == nil
                ? "Ask AI to open a note"
                : "Ask AI to edit or open a note"
        }
    }

    private var promptField: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20)

            TextField(promptPlaceholder, text: $instruction)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($isPromptFocused)
                .disabled(isSubmitting || voice.isBusy)
                .onSubmit { submitOrPickChoice() }
                .onExitCommand { cancelInput() }

            if isSubmitting {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 22)
            } else {
                if !instruction.isEmpty && !voice.isBusy {
                    Button {
                        submit()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Send")
                }
                microphoneButton
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    @ViewBuilder
    private var microphoneButton: some View {
        switch voice.state {
        case .idle:
            Button(action: startListening) {
                Image(systemName: "mic")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
            }
            .buttonStyle(.plain)
            .help("Turn on the microphone for hands-free commands")
        case .preparing:
            ProgressView()
                .controlSize(.small)
                .frame(width: 22)
        case .listening, .finishing:
            Button(action: stopListening) {
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .scaleEffect(1 + CGFloat(voice.level) * 0.35)
                    .animation(.easeOut(duration: 0.12), value: voice.level)
                    .frame(width: 22)
            }
            .buttonStyle(.plain)
            .help("Listening. Pause after each command. Click to turn the microphone off")
        }
    }

    private var voiceContextStrings: [String] {
        guard let targetItemID, let node = store.item(for: targetItemID) else { return [] }
        var titles: [String] = []
        func collect(_ item: OutlineItem) {
            guard titles.count < 100 else { return }
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title.count <= 80 { titles.append(title) }
            item.children.forEach(collect)
        }
        collect(node)
        return titles
    }

    /// With choices showing, typing or saying a number ("2", "second") picks that note.
    private func submitOrPickChoice(_ text: String? = nil, isSpoken: Bool = false) {
        let text = text ?? instruction
        if !navigationChoices.isEmpty {
            let words = ["first": 1, "one": 1, "second": 2, "two": 2, "third": 3, "three": 3, "fourth": 4, "four": 4, "fifth": 5, "five": 5]
            let answer = text.lowercased()
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                .replacingOccurrences(of: "the ", with: "")
                .replacingOccurrences(of: " one", with: "")
            if let number = Int(answer) ?? words[answer], navigationChoices.indices.contains(number - 1) {
                instruction = ""
                open(navigationChoices[number - 1], then: pendingThenInstruction, isSpoken: pendingThenIsSpoken)
                return
            }
        }
        submit(text, isSpoken: isSpoken)
    }

    private func cancelInput() {
        navigationChoices = []
        if voice.isBusy {
            Task { await voice.cancel() }
        }
        instruction = ""
        errorMessage = nil
        isPromptFocused = false
    }

    private func showStatus(_ message: String) {
        statusMessage = message
        statusClearTask?.cancel()
        statusClearTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            statusMessage = nil
        }
    }

    /// Turns on hands-free mode: the microphone stays open and every pause sends one
    /// command, until the mic is clicked off or Subnote leaves the foreground.
    private func startListening() {
        guard !voice.isBusy else { return }
        errorMessage = nil
        statusMessage = nil
        showsMicrophoneSettingsButton = false
        queuedUtterances = []
        if !isSubmitting { instruction = "" }
        OllamaNodeEditor.warmUp()
        Task {
            do {
                try await voice.start(contextualStrings: voiceContextStrings, continuous: true) {
                    takeUtterance()
                }
            } catch {
                if case VoiceInstructionError.microphoneDenied = error {
                    showsMicrophoneSettingsButton = true
                }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Turns the microphone off. Anything said but not yet sent is discarded.
    private func stopListening() {
        guard voice.isBusy else { return }
        queuedUtterances = []
        Task { await voice.cancel() }
        if !isSubmitting { instruction = "" }
    }

    /// Collects the utterance that just ended and runs it, or queues it while the agent
    /// is still busy with the previous one.
    private func takeUtterance() {
        Task {
            let spoken = await voice.takeUtterance().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else { return }
            if isSubmitting {
                queuedUtterances.append(spoken)
            } else {
                handleSpoken(spoken)
            }
        }
    }

    private func handleSpoken(_ spoken: String) {
        let normalized = spoken.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if ["stop listening", "turn off the mic", "turn off mic", "mic off", "microphone off", "stop the mic"].contains(normalized) {
            stopListening()
            showStatus("Microphone off.")
        } else if ["cancel", "never mind", "nevermind", "stop"].contains(normalized) {
            instruction = ""
            navigationChoices = []
        } else {
            instruction = spoken
            submitOrPickChoice(spoken, isSpoken: true)
        }
    }

    /// Runs the next command that was spoken while the agent was busy.
    private func runQueuedUtterance() {
        guard !isSubmitting, !queuedUtterances.isEmpty else { return }
        handleSpoken(queuedUtterances.removeFirst())
    }

    private static let maxAgentSteps = 3

    /// Notes above `id`, from the top level down.
    private func ancestors(of id: UUID?) -> [(id: UUID, title: String)] {
        var result: [(id: UUID, title: String)] = []
        var parent = id.flatMap { store.parentID(for: $0) }
        while let current = parent {
            result.append((current, store.title(for: current)))
            parent = store.parentID(for: current)
        }
        return result.reversed()
    }

    private func submit(_ text: String? = nil, isSpoken: Bool = false) {
        guard !isSubmitting else { return }
        let typed = (text ?? instruction).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        // Fix typos on-device first ("egs" → "eggs" from your notes, "buter" → "butter").
        let vocabulary = InstructionSpellFixer.vocabulary(from: store.allNoteEntries().map(\.title))
        let request = InstructionSpellFixer.correct(typed, vocabulary: vocabulary)
        errorMessage = nil
        statusMessage = nil
        navigationChoices = []
        showsMicrophoneSettingsButton = false

        // "add voice control to pile todos": find the note locally (here "TODO" under
        // "Pile"), wherever it is, open it, and add there.
        for placement in NoteNavigationIntent.parsePlacements(request) {
            let resolution = NoteNavigator.resolve(placement.place, in: store, currentID: targetItemID)
            let item = request.range(of: placement.item, options: .caseInsensitive).map { String(request[$0]) } ?? placement.item
            let addInstruction = "add \(item)"
            if case .match(let candidate, _) = resolution, candidate.score >= Self.placementThreshold {
                // The page itself was named: the model handles it with full context below.
                guard candidate.id != targetItemID else { break }
                addIn(candidate, instruction: addInstruction, isSpoken: isSpoken)
                return
            }
            if case .ambiguous(let candidates, _) = resolution, (candidates.first?.score ?? 0) >= Self.placementThreshold {
                navigationChoices = candidates
                pendingThenInstruction = addInstruction
                pendingThenIsSpoken = isSpoken
                pendingChoicesAddInPlace = true
                choicesTitle = "Add to which one?"
                return
            }
        }

        // "open X" is resolved locally against the note index: instant, no model call.
        if let intent = NoteNavigationIntent.parse(request) {
            let resolution = NoteNavigator.resolve(intent, in: store, currentID: targetItemID)
            // A misspelled command word ("opne") only navigates on a clear match; anything
            // else ("shop for milk" looks like "show …") is left to the model.
            if intent.verbWasFuzzy {
                guard case .match = resolution else {
                    runAgent(startingAt: targetItemID, instruction: request, isSpoken: isSpoken)
                    return
                }
            }
            switch resolution {
            case .match(let candidate, let then):
                open(candidate, then: then, isSpoken: isSpoken)
            case .ambiguous(let candidates, let then):
                navigationChoices = candidates
                pendingThenInstruction = then
                pendingThenIsSpoken = isSpoken
                pendingChoicesAddInPlace = false
                choicesTitle = "Which one?"
            case .notFound(let query, let suggestions):
                if suggestions.isEmpty {
                    errorMessage = "Couldn't find a note called “\(query)”."
                } else {
                    navigationChoices = suggestions
                    pendingThenInstruction = nil
                    pendingThenIsSpoken = isSpoken
                    pendingChoicesAddInPlace = false
                    choicesTitle = "No exact match for “\(query)”. Did you mean:"
                }
            }
            return
        }

        runAgent(startingAt: targetItemID, instruction: request, isSpoken: isSpoken)
    }

    /// How sure the index must be before adding into a named note instead of letting the
    /// model read the request ("add go to the gym" shouldn't land in a "Gym" note by luck).
    private static let placementThreshold = 0.7

    /// Opens the named note, then runs the add there, so the user sees it land.
    private func addIn(_ candidate: NoteNavigationCandidate, instruction: String, isSpoken: Bool) {
        navigationChoices = []
        onNavigate(candidate.id)
        let label = (candidate.path.suffix(1) + [candidate.title.isEmpty ? "Untitled" : candidate.title])
            .joined(separator: " › ")
        runAgent(startingAt: candidate.id, instruction: instruction, isSpoken: isSpoken, label: label)
    }

    /// Opens a note picked by the index (or by the user from the choices), then runs any
    /// remaining instruction there.
    private func open(_ candidate: NoteNavigationCandidate, then: String?, isSpoken: Bool) {
        navigationChoices = []
        if pendingChoicesAddInPlace, let then {
            pendingChoicesAddInPlace = false
            addIn(candidate, instruction: then, isSpoken: isSpoken)
            return
        }
        onNavigate(candidate.id)
        if let then, !then.isEmpty {
            runAgent(startingAt: candidate.id, instruction: then, isSpoken: isSpoken)
        } else {
            finishSubmission()
            showStatus("Opened “\(candidate.title)”.")
        }
    }

    /// - Parameter label: names the edited note in the status message when it isn't
    ///   the open page ("Pile › TODO").
    private func runAgent(startingAt startID: UUID?, instruction request: String, isSpoken: Bool, label: String? = nil) {
        isSubmitting = true
        Task {
            do {
                // Agent loop: each step either edits the current note (done) or opens
                // another note and, if more was asked, keeps going there.
                var currentID = startID
                var currentInstruction = request
                for _ in 0..<Self.maxAgentSteps {
                    let node = currentID.flatMap { store.item(for: $0) }
                    let rootSnapshot = store.items
                    let outcome = try await OllamaNodeEditor.run(
                        node: node,
                        rootItems: store.items,
                        ancestors: ancestors(of: currentID),
                        instruction: currentInstruction,
                        isSpoken: isSpoken
                    )

                    switch outcome {
                    case .edit(let editedNode) where currentID == nil:
                        // At Home: the edited note stands in for the top level.
                        guard store.items == rootSnapshot else {
                            throw AINodeEditError.failed("The notes changed while the AI was working. Try again.")
                        }
                        store.replaceRootItems(with: editedNode.children, actionName: "AI Edit", undoManager: undoManager)
                        store.flashHighlight(AIChangeDiff.changedIDs(
                            from: OutlineItem(id: OllamaNodeEditor.homeID, title: "Home", children: rootSnapshot),
                            to: editedNode
                        ))
                        finishSubmission()
                        showStatus(editedNode.children == rootSnapshot
                            ? "No changes were needed."
                            : "Updated Home. Press ⌘Z to undo.")
                        return

                    case .edit(let editedNode):
                        guard let currentID, let node else { throw AINodeEditError.missingNode }
                        guard store.item(for: currentID) == node else {
                            throw AINodeEditError.failed("The note changed while the AI was working. Try again.")
                        }
                        guard store.replaceItem(
                            with: currentID,
                            using: editedNode,
                            actionName: "AI Edit",
                            undoManager: undoManager
                        ) else {
                            throw AINodeEditError.missingNode
                        }
                        store.flashHighlight(AIChangeDiff.changedIDs(from: node, to: editedNode))
                        finishSubmission()
                        showStatus(editedNode == node
                            ? "No changes were needed."
                            : "Updated “\(label ?? (editedNode.title.isEmpty ? "note" : editedNode.title))”. Press ⌘Z to undo.")
                        return

                    case .navigate(let destinationID, let then):
                        if destinationID == OllamaNodeEditor.homeID {
                            finishSubmission()
                            showStatus("You're already at Home.")
                            return
                        }
                        if destinationID != currentID {
                            onNavigate(destinationID)
                        }
                        guard let then else {
                            finishSubmission()
                            showStatus("Opened “\(store.title(for: destinationID))”.")
                            return
                        }
                        currentID = destinationID
                        currentInstruction = then
                    }
                }
                throw AINodeEditError.failed("That request needed too many steps. Try splitting it up.")
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                isSubmitting = false
                runQueuedUtterance()
            }
        }
    }

    private var choicesList: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(choicesTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    navigationChoices = []
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            .padding(.bottom, 4)

            ForEach(Array(navigationChoices.enumerated()), id: \.element.id) { index, candidate in
                Button {
                    open(candidate, then: pendingThenInstruction, isSpoken: pendingThenIsSpoken)
                } label: {
                    HStack(spacing: 8) {
                        Text("\(index + 1)")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(candidate.title.isEmpty ? "Untitled" : candidate.title)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            if !candidate.path.isEmpty {
                                Text(candidate.path.joined(separator: " › "))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func finishSubmission() {
        isSubmitting = false
        instruction = voice.isListening ? voice.transcript : ""
        // Hand the keyboard back to the window so ⌘Z undoes the AI edit, not prompt typing.
        isPromptFocused = false
        runQueuedUtterance()
    }
}

struct SpotlightSearchView: View {
    @ObservedObject var store: OutlineStore
    let onOpenItem: (UUID) -> Void
    let onDismiss: () -> Void
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var isSearchFocused: Bool
    @AppStorage("subnote.recentSearches") private var recentSearchesStorage = ""
    @Environment(\.colorScheme) private var colorScheme
    private static let maximumRecentSearches = 8

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(colorScheme == .dark ? 0.28 : 0.16)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            VStack(spacing: 0) {
                searchField

                Divider()

                resultList
            }
            .frame(width: 620, height: 430)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.18), radius: 28, y: 18)
            .padding(.top, 82)
        }
        .background(
            SearchKeyboardMonitor(
                resultCount: isShowingRecentSearches ? recentSearches.count : results.count,
                onMoveUp: {
                    selectedIndex = max(0, selectedIndex - 1)
                },
                onMoveDown: {
                    let count = isShowingRecentSearches ? recentSearches.count : results.count
                    selectedIndex = min(max(count - 1, 0), selectedIndex + 1)
                },
                onOpenSelected: {
                    openSelectedResult()
                },
                onDismiss: onDismiss
            )
            .frame(width: 0, height: 0)
        )
        .onAppear {
            selectedIndex = 0
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24)

            TextField("Jump to note", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .regular))
                .focused($isSearchFocused)
                .onSubmit {
                    openSelectedResult()
                }

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 62)
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if isShowingRecentSearches {
                        recentSearchList
                    } else if results.isEmpty {
                        emptyState
                    } else {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                            SpotlightSearchRow(
                                result: result,
                                isSelected: index == selectedIndex,
                                onOpen: {
                                    openResult(result.id)
                                }
                            )
                            .id(result.id)
                        }
                    }
                }
                .padding(8)
            }
            .onChange(of: selectedIndex) { _, index in
                guard !isShowingRecentSearches, results.indices.contains(index) else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(results[index].id, anchor: .center)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Start typing to jump to a note" : "No matching notes")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 96)
    }

    private var recentSearchList: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Recent Searches")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    recentSearchesStorage = ""
                    selectedIndex = 0
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ForEach(Array(recentSearches.enumerated()), id: \.offset) { index, recent in
                Button {
                    query = recent
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        Text(recent)
                            .font(.system(size: 14))
                            .lineLimit(1)
                        Spacer(minLength: 12)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        index == selectedIndex ? Color.accentColor.opacity(colorScheme == .dark ? 0.26 : 0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isShowingRecentSearches: Bool {
        trimmedQuery.isEmpty && !recentSearches.isEmpty
    }

    private var recentSearches: [String] {
        recentSearchesStorage
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private func rememberSearch(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var recents = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        recents.insert(trimmed, at: 0)
        recentSearchesStorage = recents.prefix(Self.maximumRecentSearches).joined(separator: "\n")
    }

    private var results: [OutlineSearchResult] {
        store.searchResults(matching: query)
    }

    private func openResult(_ id: UUID) {
        rememberSearch(query)
        onOpenItem(id)
    }

    private func openSelectedResult() {
        if isShowingRecentSearches {
            let recents = recentSearches
            guard recents.indices.contains(selectedIndex) else { return }
            query = recents[selectedIndex]
            return
        }
        guard !results.isEmpty else { return }
        let index = results.indices.contains(selectedIndex) ? selectedIndex : results.startIndex
        openResult(results[index].id)
    }
}

struct SpotlightSearchRow: View {
    let result: OutlineSearchResult
    let isSelected: Bool
    let onOpen: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                Image(systemName: result.isComplete ? "checkmark.circle.fill" : "doc.text")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(result.isComplete ? .secondary : .primary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 3) {
                    Text(result.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(result.isComplete ? .secondary : .primary)
                        .strikethrough(result.isComplete, color: .secondary)
                        .lineLimit(1)

                    if !result.path.isEmpty {
                        Text(result.path.joined(separator: " / "))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 12)

                if isSelected {
                    Image(systemName: "return")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 48)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.26 : 0.18)
        }
        return Color.clear
    }
}

struct PinnedSidebar: View {
    @ObservedObject var store: OutlineStore
    let hidesCompletedItems: Bool
    let onOpenItem: (UUID) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Pinned")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 4)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        PinnedNoteRow(
                            item: item,
                            title: store.title(for: item.id),
                            isComplete: store.isComplete(item.id),
                            onOpen: {
                                onOpenItem(item.id)
                            }
                        )
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
    }

    private var items: [TaggedOutlineItem] {
        let pinnedItems = store.pinnedItems()
        guard hidesCompletedItems else { return pinnedItems }
        return pinnedItems.filter { !store.isComplete($0.id) }
    }
}

struct PinnedNoteRow: View {
    let item: TaggedOutlineItem
    let title: String
    let isComplete: Bool
    let onOpen: () -> Void

    var body: some View {
        let displayTitle = titleHidingSidebarMarkers(title)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 5))
                    .foregroundStyle(.secondary)
                    .frame(width: 8)
                Text(styledInlineTagText(displayTitle, isComplete: isComplete))
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

struct TagSidebar: View {
    @ObservedObject var store: OutlineStore
    @Binding var selectedTag: String?
    let onOpenItem: (UUID) -> Void
    /// Shown in place of the "Tasks" title when the sidebar has tabs.
    var tabSwitcher: AnyView? = nil

    @State private var paneID = UUID()
    @State private var editingItemID: UUID?
    @State private var selectedItemIDs = Set<UUID>()
    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var selectionDragStart: CGPoint?
    @State private var selectionDragCurrent: CGPoint?
    @State private var isShowingDeleteSelectionConfirmation = false
    @State private var pendingDeleteItemIDs = Set<UUID>()
    @State private var draggedProjectID: String?
    @State private var projectDropTarget: ProjectDropTarget?
    @State private var draggedTaskID: UUID?
    @State private var taskDropTarget: OutlineDropTarget?
    @AppStorage("subnote.hideDone.tasks") private var hidesCompletedItems = false
    @AppStorage("subnote.groupByProject.tasks") private var groupsByProject = true
    @AppStorage("subnote.collapsedProjects.tasks") private var collapsedProjectsStorage = ""
    @AppStorage("subnote.collapsedTodoItems.tasks") private var collapsedTodoItemsStorage = ""
    @AppStorage("subnote.projectOrder.tasks") private var projectOrderStorage = ""
    @State private var isTaskOptionsPresented = false
    @Environment(\.colorScheme) private var colorScheme

    private static let selectionCoordinateSpace = "taskSelection"
    private static let noProjectSectionID = "no-project"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let tabSwitcher {
                    tabSwitcher
                } else {
                    Text("Tasks")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                taskOptionsButton
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            GeometryReader { scrollProxy in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        taskList
                            .padding(14)

                        if let selectionRectangle {
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.12))
                                .overlay(
                                    Rectangle()
                                        .stroke(Color.accentColor.opacity(0.7), lineWidth: 1)
                                )
                                .frame(width: selectionRectangle.width, height: selectionRectangle.height)
                                .position(x: selectionRectangle.midX, y: selectionRectangle.midY)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: scrollProxy.size.height, alignment: .topLeading)
                    .background(
                        // The selection rectangle only starts with ⌘ held, from anywhere in
                        // the list; plain drags are left for reordering projects.
                        CommandSelectionDragMonitor(
                            paneID: paneID,
                            onDrag: { location in
                                updateSelectionDrag(current: location)
                            },
                            onSelect: { ids in
                                selectedItemIDs = ids
                            },
                            onEnd: { ids in
                                selectionDragStart = nil
                                selectionDragCurrent = nil
                                selectedItemIDs = ids
                                editingItemID = nil
                                // Re-apply after the mouse-up so a row's ⌘-click
                                // handler can't change the selection.
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                    selectedItemIDs = ids
                                    editingItemID = nil
                                }
                            }
                        )
                    )
                    .coordinateSpace(name: Self.selectionCoordinateSpace)
                    .onPreferenceChange(RowFramePreferenceKey.self) { frames in
                        rowFrames = frames
                    }
                }
            }
        }
        .surfaceBackground(.tasks)
        .overlay {
            ZStack {
                SelectionClearMouseMonitor(
                    hasSelection: !selectedItemIDs.isEmpty,
                    isDraggingSelection: selectionDragStart != nil,
                    onMouseDown: {
                        clearSelection()
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                RowKeyboardMonitor(
                    paneID: paneID,
                    editingItemID: $editingItemID,
                    selectedItemIDs: $selectedItemIDs,
                    isOutlineEmpty: false,
                    onMoveUp: { id in
                        if let previousID = previousItem(before: id) {
                            editingItemID = previousID
                        }
                    },
                    onMoveDown: { id in
                        if let nextID = nextItem(after: id) {
                            editingItemID = nextID
                        }
                    },
                    onDeleteIfEmpty: { id in
                        deleteIfEmpty(id)
                    },
                    onDeleteSelection: {
                        requestDeleteSelection()
                    },
                    onDeleteRows: {
                        deleteSelectedOrEditingRows()
                    },
                    onCopyOutline: {
                        copySelectedTasks()
                    },
                    onCutOutline: {
                        cutSelectedTasks()
                    },
                    onPasteOutline: {
                        false
                    },
                    onToggleCompleteSelection: {
                        store.toggleComplete(selectedRootItemIDsInOrder)
                    },
                    onIndentSelection: {
                        indentTaskItems(selectedRootItemIDsInOrder)
                    },
                    onOutdentSelection: {
                        outdentTaskItems(selectedRootItemIDsInOrder)
                    },
                    onClearSelection: {
                        clearSelection()
                    }
                )
                .frame(width: 0, height: 0)

                DropStateMouseUpMonitor(
                    isActive: draggedProjectID != nil || projectDropTarget != nil
                        || draggedTaskID != nil || taskDropTarget != nil,
                    onMouseUp: {
                        draggedProjectID = nil
                        projectDropTarget = nil
                        if draggedTaskID != nil {
                            OutlineDragSession.activeItemID = nil
                        }
                        draggedTaskID = nil
                        taskDropTarget = nil
                    }
                )
                .frame(width: 0, height: 0)
            }
        }
        .alert("Delete selected tasks?", isPresented: $isShowingDeleteSelectionConfirmation) {
            Button("Cancel", role: .cancel) {
                pendingDeleteItemIDs = []
            }
            Button("Delete", role: .destructive) {
                deletePendingSelection()
            }
        } message: {
            Text("This will delete \(pendingDeleteItemIDs.count) selected tasks and their sub-notes.")
        }
        .onAppear {
            if selectedTag == nil {
                selectedTag = "i"
            }
        }
    }

    @ViewBuilder
    private var taskList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if groupsByProject {
                ForEach(projectSections, id: \.id) { section in
                    let isCollapsed = collapsedProjectIDs.contains(section.id)
                    ProjectSectionHeader(
                        title: section.title,
                        count: section.items.count,
                        isCollapsed: isCollapsed,
                        dropPlacement: projectDropTarget?.id == section.id ? projectDropTarget?.placement : nil
                    ) {
                        if NSEvent.modifierFlags.contains(.option), let projectID = section.projectID {
                            editingItemID = nil
                            onOpenItem(projectID)
                        } else {
                            toggleProjectCollapsed(section.id)
                        }
                    }
                    .onDrag {
                        beginProjectDrag(section.id)
                    }
                    .onDrop(
                        of: [UTType.plainText],
                        delegate: ProjectSectionDropDelegate(
                            sectionID: section.id,
                            draggedProjectID: $draggedProjectID,
                            dropTarget: $projectDropTarget,
                            onReorder: reorderProject
                        )
                    )

                    if !isCollapsed {
                        ForEach(section.items) { item in
                            todoRow(for: item, showsProjectTitle: false, extraIndent: 18)
                        }
                    }
                }
            } else {
                ForEach(items) { item in
                    todoRow(for: item, showsProjectTitle: true)
                }
            }
        }
    }

    private func todoRow(for item: TaggedOutlineItem, showsProjectTitle: Bool, extraIndent: CGFloat = 0) -> some View {
        TaggedTodoRow(
            paneID: paneID,
            item: item,
            title: Binding(
                get: { store.title(for: item.id) },
                set: { store.setTitle($0, for: item.id) }
            ),
            isComplete: store.isComplete(item.id),
            editingItemID: $editingItemID,
            onOpen: {
                editingItemID = nil
                onOpenItem(item.parentID ?? item.id)
            },
            onMoveUp: {
                if let previousID = previousItem(before: item.id) {
                    editingItemID = previousID
                }
            },
            onMoveDown: {
                if let nextID = nextItem(after: item.id) {
                    editingItemID = nextID
                }
            },
            onToggleComplete: {
                store.toggleComplete(item.id)
            },
            onCreateRow: { carriedText in
                let newID = store.addSibling(after: item.id)
                store.setTitle(carriedText, for: newID)
                if !isBucketItem(item), !item.isFromTodoNode {
                    let tag = item.tags.first { supportedTags.contains($0.lowercased()) } ?? "i"
                    store.addTag(tag, to: newID)
                }
                editingItemID = newID
            },
            onPasteOutline: { pastedItems in
                if let pastedID = store.pasteOutline(pastedItems, at: item.id) {
                    editingItemID = pastedID
                }
            },
            onDeleteIfEmpty: {
                deleteIfEmpty(item.id)
            },
            showsProjectTitle: showsProjectTitle,
            extraIndent: extraIndent,
            hasChildren: isHierarchical(item) && store.childCount(for: item.id) > 0,
            isCollapsed: collapsedTodoItemIDs.contains(item.id),
            onToggleCollapsed: {
                toggleTodoItemCollapsed(item.id)
            },
            onOptionOpen: {
                editingItemID = nil
                onOpenItem(item.id)
            },
            isSelected: selectedItemIDs.contains(item.id),
            onToggleSelection: {
                toggleRowSelection(item.id)
            },
            onIndent: {
                indentTaskItems([item.id])
                editingItemID = item.id
            },
            onOutdent: {
                outdentTaskItems([item.id])
                editingItemID = item.id
            },
            dropPlacement: taskDropTarget?.id == item.id ? taskDropTarget?.placement : nil,
            onBeginDrag: {
                beginTaskDrag(item.id)
            }
        )
        .onDrop(
            of: outlineItemDropTypes,
            delegate: OutlineRowDropDelegate(
                targetID: item.id,
                activeDropTarget: $taskDropTarget,
                draggedItemID: $draggedTaskID,
                onMoveDrop: { draggedID, placement in
                    moveTask(draggedID, to: placement, relativeTo: item)
                },
                canAcceptDrop: { draggedID in
                    store.canMove(draggedID, relativeTo: item.id)
                },
                rowHeight: rowFrames[item.id]?.height ?? 28,
                // Tagged notes are a flat list; dropping into one would hide
                // the dropped task, so only tree rows take children.
                allowsChildDrop: isHierarchical(item)
            )
        )
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: RowFramePreferenceKey.self,
                    value: [item.id: proxy.frame(in: .named(Self.selectionCoordinateSpace))]
                )
            }
        )
    }

    private var taskOptionsButton: some View {
        Button {
            isTaskOptionsPresented.toggle()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Task options")
        .popover(isPresented: $isTaskOptionsPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Hide Done", isOn: $hidesCompletedItems)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13, weight: .semibold))
                Toggle("Group by Project", isOn: $groupsByProject)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13, weight: .semibold))
            }
            .padding(12)
            .frame(minWidth: 150, alignment: .leading)
        }
    }

    private var tags: [String] {
        store.allTags()
    }

    /// Inbox and Later tasks combined into one list.
    private var allTaskItems: [TaggedOutlineItem] {
        var seenIDs = Set<UUID>()
        return (store.taskItems(filteredBy: "i") + store.taskItems(filteredBy: "l")).filter { item in
            seenIDs.insert(item.id).inserted
        }
    }

    /// Rows shown as a tree (TODO-node and Inbox/Later tasks) that can be
    /// collapsed, rather than tagged notes shown as a flat list.
    private func isHierarchical(_ item: TaggedOutlineItem) -> Bool {
        item.isFromTodoNode || isBucketItem(item)
    }

    private var items: [TaggedOutlineItem] {
        let taskItems = allTaskItems
        let collapsedTodoIDs = collapsedTodoItemIDs
        let treeParentByID = Dictionary(
            taskItems.filter(isHierarchical).map { ($0.id, $0.parentID) },
            uniquingKeysWith: { first, _ in first }
        )
        return taskItems.filter { item in
            if hidesCompletedItems, store.isComplete(item.id) {
                return false
            }
            if isHierarchical(item), !collapsedTodoIDs.isEmpty {
                var ancestorID = item.parentID
                while let currentID = ancestorID, let nextID = treeParentByID[currentID] {
                    if collapsedTodoIDs.contains(currentID) {
                        return false
                    }
                    ancestorID = nextID
                }
            }
            return true
        }
    }

    private var projectOrder: [String] {
        projectOrderStorage.split(separator: "\n").map(String.init)
    }

    private var projectSections: [(id: String, title: String, projectID: UUID?, items: [TaggedOutlineItem])] {
        var order: [String?] = []
        var grouped: [String?: [TaggedOutlineItem]] = [:]
        for item in items {
            if grouped[item.projectTitle] == nil {
                order.append(item.projectTitle)
            }
            grouped[item.projectTitle, default: []].append(item)
        }
        // Projects the user dragged into place keep that order; others follow
        // alphabetically.
        let orderIndex = Dictionary(
            projectOrder.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let projects = order.compactMap { $0 }
            .sorted { lhs, rhs in
                switch (orderIndex["project:" + lhs], orderIndex["project:" + rhs]) {
                case let (lhsIndex?, rhsIndex?):
                    return lhsIndex < rhsIndex
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                case (nil, nil):
                    return titleHidingSidebarMarkers(lhs).localizedCaseInsensitiveCompare(titleHidingSidebarMarkers(rhs)) == .orderedAscending
                }
            }
        var sections: [(id: String, title: String, projectID: UUID?, items: [TaggedOutlineItem])] = projects.map { project in
            let projectItems = grouped[project] ?? []
            return (
                id: "project:" + project,
                title: titleHidingSidebarMarkers(project),
                projectID: projectItems.lazy.filter(\.isFromTodoNode).compactMap(\.projectID).first
                    ?? projectItems.lazy.compactMap(\.projectID).first,
                items: projectItems
            )
        }
        if let unassigned = grouped[nil], !unassigned.isEmpty {
            sections.append((id: Self.noProjectSectionID, title: "No Project", projectID: nil, items: unassigned))
        }
        return sections
    }

    private func beginTaskDrag(_ id: UUID) -> NSItemProvider {
        editingItemID = nil
        selectedItemIDs = []
        taskDropTarget = nil
        draggedTaskID = id
        OutlineDragSession.activeItemID = id
        return outlineItemDragProvider(for: id)
    }

    /// Moves a dragged task next to (or into) the task it was dropped on.
    private func moveTask(_ draggedID: UUID, to placement: OutlineDropPlacement, relativeTo target: TaggedOutlineItem) {
        draggedTaskID = nil
        taskDropTarget = nil
        guard store.canMove(draggedID, relativeTo: target.id) else { return }

        // The "after" line of an expanded task with sub-tasks sits between it
        // and its first sub-task, so drop there instead of after the subtree.
        let dropsAsFirstChild = placement == .after
            && isHierarchical(target)
            && store.childCount(for: target.id) > 0
            && !collapsedTodoItemIDs.contains(target.id)
            && nextItem(after: target.id).map { store.parentID(for: $0) == target.id } == true

        let didMove: Bool
        if dropsAsFirstChild {
            didMove = store.move(draggedID, to: OutlineItemLocation(parentID: target.id, index: 0))
        } else {
            didMove = store.move(draggedID, to: placement, relativeTo: target.id)
        }
        guard didMove else { return }
        if placement == .child || dropsAsFirstChild {
            expandTodoItems([target.id])
        }
        selectedItemIDs = []
        editingItemID = nil
    }

    private func beginProjectDrag(_ sectionID: String) -> NSItemProvider {
        editingItemID = nil
        selectedItemIDs = []
        projectDropTarget = nil
        draggedProjectID = sectionID
        return NSItemProvider(object: sectionID as NSString)
    }

    /// Moves the dragged project before or after the project it was dropped on.
    private func reorderProject(_ draggedID: String, onto targetID: String, placement: OutlineDropPlacement) {
        guard draggedID != targetID, draggedID != Self.noProjectSectionID else { return }
        var ids = projectSections.map(\.id).filter { $0 != Self.noProjectSectionID }
        guard let fromIndex = ids.firstIndex(of: draggedID) else { return }
        ids.remove(at: fromIndex)

        let insertIndex: Int
        if targetID == Self.noProjectSectionID {
            insertIndex = ids.endIndex
        } else if let targetIndex = ids.firstIndex(of: targetID) {
            insertIndex = placement == .before ? targetIndex : ids.index(after: targetIndex)
        } else {
            return
        }
        ids.insert(draggedID, at: insertIndex)

        // Keep the saved position of projects that are hidden right now.
        let shownIDs = Set(ids)
        let hiddenIDs = projectOrder.filter { !shownIDs.contains($0) }
        projectOrderStorage = (ids + hiddenIDs).joined(separator: "\n")
    }

    private var displayedItems: [TaggedOutlineItem] {
        guard groupsByProject else { return items }
        let collapsed = collapsedProjectIDs
        return projectSections
            .filter { !collapsed.contains($0.id) }
            .flatMap(\.items)
    }

    private var collapsedTodoItemIDs: Set<UUID> {
        Set(collapsedTodoItemsStorage.split(separator: "\n").compactMap { UUID(uuidString: String($0)) })
    }

    private func toggleTodoItemCollapsed(_ id: UUID) {
        var ids = collapsedTodoItemIDs
        if ids.contains(id) {
            ids.remove(id)
        } else {
            ids.insert(id)
        }
        collapsedTodoItemsStorage = ids.map(\.uuidString).sorted().joined(separator: "\n")
    }

    private func expandTodoItems(_ idsToExpand: Set<UUID>) {
        var ids = collapsedTodoItemIDs
        guard !ids.isDisjoint(with: idsToExpand) else { return }
        ids.subtract(idsToExpand)
        collapsedTodoItemsStorage = ids.map(\.uuidString).sorted().joined(separator: "\n")
    }

    private var collapsedProjectIDs: Set<String> {
        Set(collapsedProjectsStorage.split(separator: "\n").map(String.init))
    }

    private func toggleProjectCollapsed(_ id: String) {
        var ids = collapsedProjectIDs
        if ids.contains(id) {
            ids.remove(id)
        } else {
            ids.insert(id)
            if let editingItemID,
               projectSections.first(where: { $0.id == id })?.items.contains(where: { $0.id == editingItemID }) == true {
                self.editingItemID = nil
            }
        }
        collapsedProjectsStorage = ids.sorted().joined(separator: "\n")
    }

    private func isBucketItem(_ item: TaggedOutlineItem) -> Bool {
        guard let bucketTitle = item.path.first else { return false }
        return bucketTitle.compare(inboxTaskTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            || bucketTitle.compare(laterTaskTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    // MARK: Indent / outdent

    private func indentTaskItems(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let newParentIDs = store.indentItems(ids, skippingCompleted: hidesCompletedItems)
        expandTodoItems(newParentIDs)
    }

    private func outdentTaskItems(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        // Moving a task out of Inbox/Later or a TODO node would drop it from
        // the task list, so those stay put.
        let blockedParentIDs = Set(ids.compactMap { store.parentID(for: $0) }.filter { store.isTaskContainer($0) })
        store.outdentItems(ids, blockedParentIDs: blockedParentIDs)
    }

    // MARK: Selection

    private func toggleRowSelection(_ id: UUID) {
        // The mouse-up that ends a ⌘-drag selection isn't a ⌘-click.
        if CommandSelectionDragMonitor.didJustEndDrag { return }
        if selectedItemIDs.isEmpty, let editingItemID, editingItemID != id,
           displayedItems.contains(where: { $0.id == editingItemID }) {
            selectedItemIDs.insert(editingItemID)
        }

        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
        } else {
            selectedItemIDs.insert(id)
        }
        editingItemID = nil
    }

    private func clearSelection() {
        if !selectedItemIDs.isEmpty {
            selectedItemIDs = []
        }
    }

    /// Selected tasks that are not inside another selected task, in list order.
    private var selectedRootItemIDsInOrder: [UUID] {
        displayedItems.map(\.id).filter { id in
            guard selectedItemIDs.contains(id) else { return false }
            var ancestorID = store.parentID(for: id)
            while let currentID = ancestorID {
                if selectedItemIDs.contains(currentID) {
                    return false
                }
                ancestorID = store.parentID(for: currentID)
            }
            return true
        }
    }

    /// The first point reported by the ⌘-drag monitor is where the drag started.
    private func updateSelectionDrag(current: CGPoint) {
        if selectionDragStart == nil {
            // ⌘-drags never start a task or project drag, so a leftover drag
            // flag must not block the selection.
            selectionDragStart = current
            editingItemID = nil
        }

        selectionDragCurrent = current
        // The ⌘-drag monitor reports the covered rows itself.
    }

    private var selectionRectangle: CGRect? {
        guard let selectionDragStart, let selectionDragCurrent else { return nil }
        let width = abs(selectionDragCurrent.x - selectionDragStart.x)
        let height = abs(selectionDragCurrent.y - selectionDragStart.y)
        guard width > 1 || height > 1 else { return nil }
        return CGRect(
            x: min(selectionDragStart.x, selectionDragCurrent.x),
            y: min(selectionDragStart.y, selectionDragCurrent.y),
            width: width,
            height: height
        )
    }

    private func requestDeleteSelection() {
        guard !selectedItemIDs.isEmpty else { return }
        pendingDeleteItemIDs = selectedItemIDs
        if selectedItemIDs.count == 1 {
            deletePendingSelection()
        } else {
            isShowingDeleteSelectionConfirmation = true
        }
    }

    private func deleteSelectedOrEditingRows() -> Bool {
        let ids = selectedItemIDs.isEmpty ? Set([editingItemID].compactMap { $0 }) : selectedItemIDs
        guard !ids.isEmpty else { return false }
        store.removeItems(with: ids, actionName: ids.count == 1 ? "Delete Task" : "Delete Tasks")
        selectedItemIDs = []
        editingItemID = nil
        return true
    }

    private func deletePendingSelection() {
        let removedIDs = pendingDeleteItemIDs
        store.removeItems(with: removedIDs, actionName: removedIDs.count == 1 ? "Delete Task" : "Delete Tasks")
        selectedItemIDs = []
        pendingDeleteItemIDs = []
        editingItemID = nil
    }

    private func copySelectedTasks() -> Bool {
        let ids: Set<UUID>
        if !selectedItemIDs.isEmpty {
            ids = selectedItemIDs
        } else if let editingItemID {
            ids = [editingItemID]
        } else {
            return false
        }
        let copiedItems = store.copyableItems(for: ids)
        guard !copiedItems.isEmpty else { return false }
        return copyOutlineItemsToPasteboard(copiedItems)
    }

    private func cutSelectedTasks() -> Bool {
        guard !selectedItemIDs.isEmpty, copySelectedTasks() else { return false }
        let cutIDs = selectedItemIDs
        store.removeItems(with: cutIDs, actionName: cutIDs.count == 1 ? "Cut Task" : "Cut Tasks")
        selectedItemIDs = []
        editingItemID = nil
        return true
    }

    private func deleteIfEmpty(_ id: UUID) -> Bool {
        guard store.title(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let previousID = previousItem(before: id)
        let nextID = nextItem(after: id)
        guard store.removeIfEmpty(id) else {
            return false
        }

        editingItemID = previousID ?? nextID
        return true
    }

    private func nextItem(after id: UUID) -> UUID? {
        let ids = displayedItems.map(\.id)
        guard let index = ids.firstIndex(of: id), index < ids.index(before: ids.endIndex) else {
            return nil
        }
        return ids[ids.index(after: index)]
    }

    private func previousItem(before id: UUID) -> UUID? {
        let ids = displayedItems.map(\.id)
        guard let index = ids.firstIndex(of: id), index > ids.startIndex else {
            return nil
        }
        return ids[ids.index(before: index)]
    }
}

struct ProjectDropTarget: Equatable {
    let id: String
    let placement: OutlineDropPlacement
}

/// Drop target on a task-sidebar project header, for reordering projects.
private struct ProjectSectionDropDelegate: DropDelegate {
    let sectionID: String
    @Binding var draggedProjectID: String?
    @Binding var dropTarget: ProjectDropTarget?
    let onReorder: (String, String, OutlineDropPlacement) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        draggedProjectID != nil
    }

    func dropEntered(info: DropInfo) {
        updateDropTarget(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let draggedProjectID, draggedProjectID != sectionID else {
            clearDropTarget()
            return DropProposal(operation: draggedProjectID == nil ? .cancel : .forbidden)
        }
        updateDropTarget(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        clearDropTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        let placement = placement(for: info)
        let draggedID = draggedProjectID
        draggedProjectID = nil
        dropTarget = nil
        guard let draggedID, draggedID != sectionID else { return false }
        onReorder(draggedID, sectionID, placement)
        return true
    }

    private func updateDropTarget(for info: DropInfo) {
        guard let draggedProjectID, draggedProjectID != sectionID else {
            clearDropTarget()
            return
        }
        dropTarget = ProjectDropTarget(id: sectionID, placement: placement(for: info))
    }

    private func clearDropTarget() {
        if dropTarget?.id == sectionID {
            dropTarget = nil
        }
    }

    private func placement(for info: DropInfo) -> OutlineDropPlacement {
        info.location.y < 14 ? .before : .after
    }
}

struct FilterChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isSelected ? Color.secondary.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

struct ProjectSectionHeader: View {
    let title: String
    let count: Int
    let isCollapsed: Bool
    var dropPlacement: OutlineDropPlacement? = nil
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .frame(width: 28, height: 26)
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    // Dark gray (light gray in dark mode) so the project reads quieter than its tasks.
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .lineLimit(1)
                if isCollapsed {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 6)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 26)
            .padding(.vertical, 1)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: dropPlacement == .before ? .top : .bottom) {
            if dropPlacement != nil {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .padding(.leading, 8)
            }
        }
        .help(isCollapsed ? "Expand project (⌥-click to open, drag to reorder)" : "Collapse project (⌥-click to open, drag to reorder)")
    }
}

struct TaggedTodoRow: View {
    let paneID: UUID
    let item: TaggedOutlineItem
    @Binding var title: String
    let isComplete: Bool
    @Binding var editingItemID: UUID?

    let onOpen: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onToggleComplete: () -> Void
    let onCreateRow: (String) -> Void
    let onPasteOutline: ([OutlineItem]) -> Void
    let onDeleteIfEmpty: () -> Bool
    var showsProjectTitle = true
    var extraIndent: CGFloat = 0
    var hasChildren = false
    var isCollapsed = false
    var onToggleCollapsed: (() -> Void)? = nil
    var onOptionOpen: (() -> Void)? = nil
    var isSelected = false
    var onToggleSelection: (() -> Void)? = nil
    var onIndent: () -> Void = {}
    var onOutdent: () -> Void = {}
    var dropPlacement: OutlineDropPlacement? = nil
    var onBeginDrag: () -> NSItemProvider = { NSItemProvider() }

    var body: some View {
        let displayProjectTitle = showsProjectTitle ? item.projectTitle.map(titleHidingSidebarMarkers) : nil

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                if hasChildren {
                    Button {
                        if NSEvent.modifierFlags.contains(.command), let onToggleSelection {
                            onToggleSelection()
                        } else if NSEvent.modifierFlags.contains(.option) {
                            (onOptionOpen ?? onOpen)()
                        } else {
                            onToggleCollapsed?()
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .frame(width: 28, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onDrag(onBeginDrag)
                    .help(isCollapsed ? "Expand (⌥-click to open, drag to move)" : "Collapse (⌥-click to open, drag to move)")
                } else {
                    Button {
                        if NSEvent.modifierFlags.contains(.command), let onToggleSelection {
                            onToggleSelection()
                        } else {
                            onOpen()
                        }
                    } label: {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 6))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onDrag(onBeginDrag)
                    .help("Open note (drag to move)")
                }

                OutlineTextField(
                    paneID: paneID,
                    id: item.id,
                    text: $title,
                    editingItemID: $editingItemID,
                    onMoveUp: onMoveUp,
                    onMoveDown: onMoveDown,
                    onCreateRow: onCreateRow,
                    onPasteOutline: onPasteOutline,
                    onIndent: onIndent,
                    onOutdent: onOutdent,
                    onToggleComplete: onToggleComplete,
                    onDeleteIfEmpty: onDeleteIfEmpty,
                    onOptionFocus: onOptionOpen ?? onOpen,
                    onBeginEditing: {},
                    onCommandSelect: onToggleSelection,
                    wrapsText: true,
                    isComplete: isComplete
                )
                .frame(minHeight: 26)
                .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
            }

            if let displayProjectTitle {
                Text(displayProjectTitle)
                    .fontWeight(.semibold)
                    .font(.system(size: 12))
                    .foregroundStyle(.gray.opacity(0.7))
                    .lineLimit(2)
                    .padding(.leading, 28)
                    .padding(.top, 1)
            }

        }
        .padding(.vertical, 1)
        .padding(.horizontal, 8)
        .padding(.leading, CGFloat(item.depth) * 18 + extraIndent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected || dropPlacement == .child ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .overlay(alignment: dropPlacement == .before ? .top : .bottom) {
            if dropPlacement == .before || dropPlacement == .after {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .padding(.leading, CGFloat(item.depth) * 18 + extraIndent + 36)
            }
        }
        .contentShape(Rectangle())
        .onDrag(onBeginDrag)
    }
}

struct OutlineRow: View {
    let paneID: UUID
    let item: VisibleOutlineItem
    @Binding var title: String
    let isExpanded: Bool
    let childCount: Int
    let isComplete: Bool
    let isSelected: Bool
    let findHighlight: FindHighlight?
    /// Just changed by the AI: show a marker behind the text that fades out.
    var isHighlighted = false
    @Binding var editingItemID: UUID?
    @Binding var activeDropTarget: OutlineDropTarget?
    @Binding var draggedItemID: UUID?

    let onToggleExpanded: () -> Void
    let onFocus: () -> Void
    let onRowInteraction: () -> Void
    let onToggleSelection: () -> Void
    let onAddChild: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onCreateRow: (String) -> Void
    let onPasteOutline: ([OutlineItem]) -> Void
    let onIndent: () -> Void
    let onOutdent: () -> Void
    let onToggleComplete: () -> Void
    let onDeleteIfEmpty: () -> Bool
    let onMoveDrop: (UUID, OutlineDropPlacement) -> Void
    var canAcceptDrop: (UUID) -> Bool = { _ in true }

    var body: some View {
        let isEditing = editingItemID == item.id
        // Show the whole note while it is edited or holds a find match.
        let showsFullText = isEditing || findHighlight != nil

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 0) {
                Color.clear
                    .frame(width: CGFloat(item.depth) * 28)

                Button {
                    let modifiers = NSEvent.modifierFlags
                    if modifiers.contains(.command) {
                        onToggleSelection()
                        return
                    }
                    onRowInteraction()
                    if modifiers.contains(.option) {
                        onFocus()
                    } else if childCount > 0 {
                        onToggleExpanded()
                    }
                } label: {
                    Image(systemName: childCount == 0 ? "circle.fill" : isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: childCount == 0 ? 6 : 10))
                        .foregroundStyle(.secondary)
                        .bold()
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onDrag {
                    beginDragProvider(for: item.id)
                }
                
                OutlineTextField(
                    paneID: paneID,
                    id: item.id,
                    text: $title,
                    editingItemID: $editingItemID,
                    onMoveUp: onMoveUp,
                    onMoveDown: onMoveDown,
                    onCreateRow: onCreateRow,
                    onPasteOutline: onPasteOutline,
                    onIndent: onIndent,
                    onOutdent: onOutdent,
                    onToggleComplete: onToggleComplete,
                    onDeleteIfEmpty: onDeleteIfEmpty,
                    onOptionFocus: onFocus,
                    onBeginEditing: onRowInteraction,
                    onCommandSelect: onToggleSelection,
                    wrapsText: showsFullText,
                    isComplete: isComplete,
                    findHighlight: findHighlight
                )
                .frame(minHeight: 34, maxHeight: showsFullText ? nil : 34)
                .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
                .background(alignment: .leading) {
                    changeHighlight
                }
            }

//            Button(action: onFocus) {
//                Image(systemName: "scope")
//            }
//            .buttonStyle(.borderless)
//            .help("Focus")
//
//            Button {
//                if NSEvent.modifierFlags.contains(.command) {
//                    onFocus()
//                } else {
//                    onAddChild()
//                }
//            } label: {
//                Image(systemName: "plus")
//            }
//            .buttonStyle(.borderless)
//            .help("Add child")
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(rowBackgroundColor)
        )
        .overlay(alignment: .top) {
            if dropPlacement == .before {
                dropIndicator
            }
        }
        .overlay(alignment: .bottom) {
            if dropPlacement == .after {
                dropIndicator
            }
        }
        .onDrag {
            beginDragProvider(for: item.id)
        }
        .onDrop(
            of: outlineItemDropTypes,
            delegate: OutlineRowDropDelegate(
                targetID: item.id,
                activeDropTarget: $activeDropTarget,
                draggedItemID: $draggedItemID,
                onMoveDrop: onMoveDrop,
                canAcceptDrop: canAcceptDrop
            )
        )
        .onDisappear {
            if activeDropTarget?.id == item.id {
                activeDropTarget = nil
            }
            if draggedItemID == item.id {
                draggedItemID = nil
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            TapGesture().onEnded {
                let modifiers = NSEvent.modifierFlags
                if modifiers.contains(.command) {
                    onToggleSelection()
                    return
                }
                onRowInteraction()
                if modifiers.contains(.option) {
                    onFocus()
                }
            }
        )
    }

    private var dropPlacement: OutlineDropPlacement? {
        guard activeDropTarget?.id == item.id else { return nil }
        return activeDropTarget?.placement
    }

    private var rowBackgroundColor: Color {
        if dropPlacement == .child {
            return Color.accentColor.opacity(0.12)
        }
        if isSelected {
            return Color.accentColor.opacity(0.18)
        }
        return Color.clear
    }

    /// A marker-pen highlight sized to the title, like a text background colour.
    private var changeHighlight: some View {
        Text(title.isEmpty ? " " : title)
            .font(.system(size: 16))
            .lineLimit(1)
            .hidden()
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.yellow.opacity(0.45))
            )
            .padding(.leading, -4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isHighlighted ? 1 : 0)
            .animation(isHighlighted ? .easeIn(duration: 0.15) : .easeOut(duration: 0.9), value: isHighlighted)
            .allowsHitTesting(false)
    }

    private var dropIndicator: some View {
        Rectangle()
            .fill(Color.accentColor)
            .frame(height: 2)
            .padding(.leading, CGFloat(item.depth) * 28 + 42)
    }

    private func beginDragProvider(for id: UUID) -> NSItemProvider {
        editingItemID = nil
        activeDropTarget = nil
        draggedItemID = id
        OutlineDragSession.activeItemID = id
        return outlineItemDragProvider(for: id)
    }
}

/// Drag payload for a note, shared by the outline and the Tasks sidebar so a
/// note can be dropped on either.
private func outlineItemDragProvider(for id: UUID) -> NSItemProvider {
    let provider = NSItemProvider(object: id.uuidString as NSString)
    let data = Data(id.uuidString.utf8)
    provider.registerDataRepresentation(
        forTypeIdentifier: outlineItemDragUTType.identifier,
        visibility: .ownProcess
    ) { completion in
        completion(data, nil)
        return nil
    }
    return provider
}

private struct OutlineRowDropDelegate: DropDelegate {
    let targetID: UUID
    @Binding var activeDropTarget: OutlineDropTarget?
    @Binding var draggedItemID: UUID?
    let onMoveDrop: (UUID, OutlineDropPlacement) -> Void
    let canAcceptDrop: (UUID) -> Bool
    var rowHeight: CGFloat = 36
    var allowsChildDrop = true

    func validateDrop(info: DropInfo) -> Bool {
        canDrop(info: info)
    }

    func dropEntered(info: DropInfo) {
        updateDropTarget(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard canDrop(info: info) else {
            if activeDropTarget?.id == targetID {
                activeDropTarget = nil
            }
            return DropProposal(operation: .cancel)
        }

        updateDropTarget(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if activeDropTarget?.id == targetID {
            activeDropTarget = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let placement = placement(for: info)
        let droppedID = OutlineDragSession.activeItemID
        activeDropTarget = nil
        draggedItemID = nil
        OutlineDragSession.activeItemID = nil

        guard let droppedID, canAcceptDrop(droppedID) else { return false }
        onMoveDrop(droppedID, placement)
        return true
    }

    private func canDrop(info: DropInfo) -> Bool {
        guard let id = OutlineDragSession.activeItemID else { return false }
        return canAcceptDrop(id)
    }

    private func updateDropTarget(for info: DropInfo) {
        guard canDrop(info: info) else {
            if activeDropTarget?.id == targetID {
                activeDropTarget = nil
            }
            return
        }

        activeDropTarget = OutlineDropTarget(id: targetID, placement: placement(for: info))
    }

    private func placement(for info: DropInfo) -> OutlineDropPlacement {
        guard allowsChildDrop else {
            return info.location.y < rowHeight / 2 ? .before : .after
        }
        let topZone = rowHeight * 0.28
        let bottomZone = rowHeight * 0.72

        if info.location.y <= topZone {
            return .before
        }
        if info.location.y >= bottomZone {
            return .after
        }
        return .child
    }
}

struct OutlineTextField: NSViewRepresentable {
    let paneID: UUID
    let id: UUID
    @Binding var text: String
    @Binding var editingItemID: UUID?
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onCreateRow: (String) -> Void
    let onPasteOutline: ([OutlineItem]) -> Void
    let onIndent: () -> Void
    let onOutdent: () -> Void
    let onToggleComplete: () -> Void
    let onDeleteIfEmpty: () -> Bool
    let onOptionFocus: () -> Void
    let onBeginEditing: () -> Void
    var onCommandSelect: (() -> Void)? = nil
    var wrapsText = false
    let isComplete: Bool
    var findHighlight: FindHighlight? = nil

    func makeNSView(context: Context) -> KeyHandlingTextView {
        let textView = KeyHandlingTextView()
        textView.paneID = paneID
        textView.representedItemID = id
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 16)
        textView.textContainerInset = NSSize(width: 0, height: 7)
        textView.textContainer?.lineFragmentPadding = 0
        configureWrapping(for: textView)
        textView.delegate = context.coordinator
        textView.onMoveUp = onMoveUp
        textView.onMoveDown = onMoveDown
        textView.onCreateRow = onCreateRow
        textView.onPasteOutline = onPasteOutline
        textView.onIndent = onIndent
        textView.onOutdent = onOutdent
        textView.onToggleComplete = onToggleComplete
        textView.onDeleteIfEmpty = onDeleteIfEmpty
        textView.onOptionFocus = onOptionFocus
        textView.onCommandSelect = onCommandSelect
        textView.onBeginEditing = onBeginEditing
        textView.onDidBecomeFirstResponder = { [weak coordinator = context.coordinator] in
            coordinator?.markAsEditing()
        }
        applyCompletionStyle(to: textView)
        return textView
    }

    func updateNSView(_ textView: KeyHandlingTextView, context: Context) {
        context.coordinator.parent = self

        // Mutating the text, attributes, or text container while NSTextView runs its
        // mouse-tracking loop invalidates layout it is still using and crashes AppKit.
        // Replay the latest update once the click has finished instead.
        if textView.isTrackingMouse {
            textView.pendingUpdate = { [weak textView] in
                guard let textView else { return }
                updateNSView(textView, context: context)
            }
            return
        }

        textView.paneID = paneID
        textView.representedItemID = id

        if textView.string != text {
            setStringWithoutUndo(text, in: textView)
        }

        textView.onMoveUp = onMoveUp
        textView.onMoveDown = onMoveDown
        textView.onCreateRow = onCreateRow
        textView.onPasteOutline = onPasteOutline
        textView.onIndent = onIndent
        textView.onOutdent = onOutdent
        textView.onToggleComplete = onToggleComplete
        textView.onDeleteIfEmpty = onDeleteIfEmpty
        textView.onOptionFocus = onOptionFocus
        textView.onCommandSelect = onCommandSelect
        textView.onBeginEditing = onBeginEditing
        textView.onDidBecomeFirstResponder = { [weak coordinator = context.coordinator] in
            coordinator?.markAsEditing()
        }
        textView.delegate = context.coordinator
        configureWrapping(for: textView)
        applyCompletionStyle(to: textView)

        let shouldEdit = editingItemID == id
        let isFirstResponder = textView.window?.firstResponder === textView
        if shouldEdit, !isFirstResponder, canClaimFirstResponder(textView) {
            DispatchQueue.main.async {
                guard canClaimFirstResponder(textView) else { return }
                textView.window?.makeFirstResponder(textView)
                textView.selectedRange = NSRange(location: textView.string.count, length: 0)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: KeyHandlingTextView, context: Context) -> CGSize? {
        guard wrapsText,
              let width = proposal.width, width.isFinite, width > 0,
              let textContainer = textView.textContainer,
              let layoutManager = textView.layoutManager
        else { return nil }

        // Don't resize the text container while a click is being tracked; keep the
        // current size until the tracking loop ends and the pending update runs.
        if textView.isTrackingMouse {
            return CGSize(width: width, height: max(34, textView.frame.height))
        }

        let measuringSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        if textContainer.containerSize != measuringSize {
            textContainer.containerSize = measuringSize
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height
        let height = ceil(usedHeight + textView.textContainerInset.height * 2)
        return CGSize(width: width, height: max(34, height))
    }

    private func configureWrapping(for textView: NSTextView) {
        if let keyHandlingTextView = textView as? KeyHandlingTextView {
            keyHandlingTextView.wrapsText = wrapsText
        }
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = wrapsText
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = !wrapsText
        if wrapsText, let textContainer = textView.textContainer,
           textContainer.containerSize.height != .greatestFiniteMagnitude {
            // Lift the single-line height cap so every wrapped line gets laid out.
            textContainer.containerSize = NSSize(
                width: textContainer.containerSize.width,
                height: .greatestFiniteMagnitude
            )
        }
        let maximumNumberOfLines = wrapsText ? 0 : 1
        if textView.textContainer?.maximumNumberOfLines != maximumNumberOfLines {
            textView.textContainer?.maximumNumberOfLines = maximumNumberOfLines
        }
        let lineBreakMode: NSLineBreakMode = wrapsText ? .byWordWrapping : .byTruncatingTail
        if textView.textContainer?.lineBreakMode != lineBreakMode {
            textView.textContainer?.lineBreakMode = lineBreakMode
        }
    }

    private func applyCompletionStyle(to textView: NSTextView) {
        let textColor = isComplete ? NSColor.secondaryLabelColor : NSColor.labelColor
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16),
            .foregroundColor: textColor,
            .strikethroughStyle: isComplete ? NSUnderlineStyle.single.rawValue : 0,
            .strikethroughColor: textColor
        ]
        textView.textColor = textColor
        textView.typingAttributes = attributes

        let range = NSRange(location: 0, length: (textView.string as NSString).length)
        if range.length > 0 {
            textView.textStorage?.setAttributes(attributes, range: range)
            let text = textView.string as NSString
            for match in hashtagMatches(in: textView.string) {
                guard match.numberOfRanges > 1 else { continue }
                let tag = text.substring(with: match.range(at: 1))
                guard supportedTags.contains(tag.lowercased()) else { continue }
                textView.textStorage?.addAttributes(
                    [
                        .foregroundColor: tagTextColor(for: tag, isComplete: isComplete),
                        .strikethroughColor: textColor
                    ],
                    range: match.range
                )
            }

            if let findHighlight, !findHighlight.query.isEmpty {
                let highlightColor = findHighlight.isCurrent
                    ? NSColor.systemYellow.withAlphaComponent(0.85)
                    : NSColor.systemYellow.withAlphaComponent(0.35)
                var searchRange = NSRange(location: 0, length: text.length)
                while searchRange.length > 0 {
                    let found = text.range(
                        of: findHighlight.query,
                        options: [.caseInsensitive, .diacriticInsensitive],
                        range: searchRange
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    textView.textStorage?.addAttribute(.backgroundColor, value: highlightColor, range: found)
                    if findHighlight.isCurrent {
                        textView.textStorage?.addAttribute(.foregroundColor, value: NSColor.black, range: found)
                    }
                    let nextLocation = NSMaxRange(found)
                    searchRange = NSRange(location: nextLocation, length: text.length - nextLocation)
                }
            }
        }
    }

    private func canClaimFirstResponder(_ textView: KeyHandlingTextView) -> Bool {
        guard let firstResponder = textView.window?.firstResponder as? KeyHandlingTextView else {
            return true
        }

        return firstResponder.paneID == paneID
    }

    private func setStringWithoutUndo(_ string: String, in textView: NSTextView) {
        let undoManager = textView.undoManager
        let shouldReenableUndo = undoManager?.isUndoRegistrationEnabled == true
        if shouldReenableUndo {
            undoManager?.disableUndoRegistration()
        }
        textView.string = string
        if shouldReenableUndo {
            undoManager?.enableUndoRegistration()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OutlineTextField

        init(_ parent: OutlineTextField) {
            self.parent = parent
        }

        func markAsEditing() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.editingItemID != self.parent.id else { return }
                self.parent.editingItemID = self.parent.id
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.onBeginEditing()
            parent.editingItemID = parent.id
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string.replacingOccurrences(of: "\n", with: "")
        }

        func textViewDidChangeSelection(_ notification: Notification) {
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == NSSelectorFromString("moveUp:") {
                parent.onMoveUp()
                return true
            }

            if commandSelector == NSSelectorFromString("moveDown:") {
                parent.onMoveDown()
                return true
            }

            if commandSelector == NSSelectorFromString("insertTabIgnoringFieldEditor:")
                || commandSelector == NSSelectorFromString("insertTab:") {
                parent.onIndent()
                return true
            }

            if commandSelector == NSSelectorFromString("insertBacktabIgnoringFieldEditor:")
                || commandSelector == NSSelectorFromString("insertBacktab:") {
                parent.onOutdent()
                return true
            }

            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                let carriedText = (textView as? KeyHandlingTextView)?.splitTextAtCursor() ?? ""
                parent.onCreateRow(carriedText)
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onIndent()
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onOutdent()
                return true
            default:
                return false
            }
        }

    }
}

struct FocusedTitleTextField: NSViewRepresentable {
    let paneID: UUID
    @Binding var text: String
    let onBeginEditing: () -> Void
    let onCreateRow: (String) -> Void
    var onToggleComplete: (() -> Void)? = nil

    func makeNSView(context: Context) -> KeyHandlingTextView {
        let textView = KeyHandlingTextView()
        textView.paneID = paneID
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 18, weight: .semibold)
        textView.textContainerInset = NSSize(width: 0, height: 6)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.maximumNumberOfLines = 1
        textView.textContainer?.lineBreakMode = .byTruncatingTail
        textView.delegate = context.coordinator
        textView.onCreateRow = onCreateRow
        textView.onToggleComplete = onToggleComplete
        return textView
    }

    func updateNSView(_ textView: KeyHandlingTextView, context: Context) {
        context.coordinator.parent = self

        if textView.isTrackingMouse {
            textView.pendingUpdate = { [weak textView] in
                guard let textView else { return }
                updateNSView(textView, context: context)
            }
            return
        }

        textView.paneID = paneID

        if textView.string != text {
            setStringWithoutUndo(text, in: textView)
        }

        textView.onCreateRow = onCreateRow
        textView.onToggleComplete = onToggleComplete
        textView.delegate = context.coordinator
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private func setStringWithoutUndo(_ string: String, in textView: NSTextView) {
        let undoManager = textView.undoManager
        let shouldReenableUndo = undoManager?.isUndoRegistrationEnabled == true
        if shouldReenableUndo {
            undoManager?.disableUndoRegistration()
        }
        textView.string = string
        if shouldReenableUndo {
            undoManager?.enableUndoRegistration()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusedTitleTextField

        init(_ parent: FocusedTitleTextField) {
            self.parent = parent
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.onBeginEditing()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string.replacingOccurrences(of: "\n", with: "")
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == NSSelectorFromString("insertNewline:")
                || commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let carriedText = (textView as? KeyHandlingTextView)?.splitTextAtCursor() ?? ""
                parent.onCreateRow(carriedText)
                return true
            }

            return false
        }
    }
}

struct SelectionClearMouseMonitor: NSViewRepresentable {
    let hasSelection: Bool
    let isDraggingSelection: Bool
    let onMouseDown: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.hasSelection = hasSelection
        view.isDraggingSelection = isDraggingSelection
        view.onMouseDown = onMouseDown
    }

    final class MonitorView: NSView {
        var hasSelection = false
        var isDraggingSelection = false
        var onMouseDown: (() -> Void)?
        private var eventMonitor: Any?

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard
                    let self,
                    event.window === self.window,
                    self.hasSelection,
                    !self.isDraggingSelection,
                    // ⌘-click adds to or removes from the selection; don't clear it.
                    !event.modifierFlags.contains(.command)
                else {
                    return event
                }

                // Any plain click in the window ends this list's selection, so
                // keys like Delete never act on a selection in another pane.
                self.onMouseDown?()

                return event
            }
        }
    }
}

/// Lets a ⌘-drag that starts anywhere in the pane's scroll area (rows included)
/// draw the selection rectangle. Once ⌘ is down at mouse-down, the drag events are
/// consumed so rows don't start text selection or drag-to-reorder. Reported points
/// are in this view's (flipped) coordinates, which match the SwiftUI space it backs.
struct CommandSelectionDragMonitor: NSViewRepresentable {
    /// Rows whose text views carry this pane ID are the ones that get selected.
    let paneID: UUID
    let onDrag: (CGPoint) -> Void
    /// The rows under the rectangle, found from the on-screen row views so the
    /// selection always matches what the rectangle covers.
    let onSelect: (Set<UUID>) -> Void
    let onEnd: (Set<UUID>) -> Void

    /// When the last ⌘-drag selection ended. The mouse-up that ends the drag can
    /// also reach a row as a ⌘-click; row toggles ignore it for a moment.
    @MainActor static var lastDragEndTime: TimeInterval = 0

    @MainActor static var didJustEndDrag: Bool {
        ProcessInfo.processInfo.systemUptime - lastDragEndTime < 0.4
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.paneID = paneID
        view.onDrag = onDrag
        view.onSelect = onSelect
        view.onEnd = onEnd
    }

    final class MonitorView: NSView {
        var paneID: UUID?
        var onDrag: ((CGPoint) -> Void)?
        var onSelect: ((Set<UUID>) -> Void)?
        var onEnd: ((Set<UUID>) -> Void)?
        private var eventMonitor: Any?
        private var trackingStart: CGPoint?
        private var trackingStartInWindow: CGPoint?
        private var isDragging = false
        private var selectedIDs = Set<UUID>()

        override var isFlipped: Bool { true }

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                return self.handle(event)
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            switch event.type {
            case .leftMouseDown:
                trackingStart = nil
                trackingStartInWindow = nil
                isDragging = false
                selectedIDs = []
                let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                if flags == [.command], isInsidePane(event) {
                    trackingStart = convert(event.locationInWindow, from: nil)
                    trackingStartInWindow = event.locationInWindow
                }
                return event

            case .leftMouseDragged:
                guard let trackingStart else { return event }
                let location = convert(event.locationInWindow, from: nil)
                if !isDragging {
                    guard hypot(location.x - trackingStart.x, location.y - trackingStart.y) >= 3 else {
                        return nil
                    }
                    isDragging = true
                    onDrag?(trackingStart)
                }
                onDrag?(location)
                if let trackingStartInWindow {
                    selectedIDs = rowIDs(betweenWindowY: trackingStartInWindow.y, and: event.locationInWindow.y)
                    onSelect?(selectedIDs)
                }
                return nil

            case .leftMouseUp:
                let wasDragging = isDragging
                trackingStart = nil
                trackingStartInWindow = nil
                isDragging = false
                if wasDragging {
                    CommandSelectionDragMonitor.lastDragEndTime = ProcessInfo.processInfo.systemUptime
                    onEnd?(selectedIDs)
                }
                return event

            default:
                return event
            }
        }

        /// Rows of this pane whose on-screen row text overlaps the vertical span
        /// between two window y positions (rows span the pane's full width).
        private func rowIDs(betweenWindowY firstY: CGFloat, and secondY: CGFloat) -> Set<UUID> {
            guard let paneID, let root = window?.contentView else { return [] }
            let minY = min(firstY, secondY)
            let maxY = max(firstY, secondY)
            var ids = Set<UUID>()
            func visit(_ view: NSView) {
                if let textView = view as? KeyHandlingTextView,
                   textView.paneID == paneID,
                   let id = textView.representedItemID,
                   !textView.isHiddenOrHasHiddenAncestor {
                    let frame = textView.convert(textView.bounds, to: nil)
                    if frame.minY <= maxY, frame.maxY >= minY {
                        ids.insert(id)
                    }
                }
                for subview in view.subviews {
                    visit(subview)
                }
            }
            visit(root)
            return ids
        }

        /// The click is within the visible scroll area of this pane, not only over
        /// the content, so a drag can start in empty space below the last row.
        private func isInsidePane(_ event: NSEvent) -> Bool {
            if let scrollView = enclosingScrollView {
                let point = scrollView.convert(event.locationInWindow, from: nil)
                return scrollView.bounds.contains(point)
            }
            return bounds.contains(convert(event.locationInWindow, from: nil))
        }
    }
}

/// Reports any click inside its bounds without intercepting it, so the workspace
/// can tell which split-view pane the user is working in.
struct PaneActivationMouseMonitor: NSViewRepresentable {
    let onMouseDown: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onMouseDown = onMouseDown
    }

    final class MonitorView: NSView {
        var onMouseDown: (() -> Void)?
        private var eventMonitor: Any?

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                if self.bounds.contains(point) {
                    self.onMouseDown?()
                }
                return event
            }
        }
    }
}

struct DropStateMouseUpMonitor: NSViewRepresentable {
    let isActive: Bool
    let onMouseUp: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.isActive = isActive
        view.onMouseUp = onMouseUp
    }

    final class MonitorView: NSView {
        var isActive = false
        var onMouseUp: (() -> Void)?
        private var eventMonitor: Any?

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp, .otherMouseUp]) { [weak self] event in
                guard
                    let self,
                    event.window === self.window,
                    self.isActive
                else {
                    return event
                }

                DispatchQueue.main.async { [weak self] in
                    self?.onMouseUp?()
                }

                return event
            }
        }
    }
}

/// Browser-style back/forward for one editor pane: a two-finger trackpad
/// swipe (when "Swipe between pages" is on), a three-finger swipe, or the
/// mouse's back/forward buttons over the pane.
struct NavigationGestureMonitor: NSViewRepresentable {
    let canGoBack: Bool
    let canGoForward: Bool
    let onBack: () -> Void
    let onForward: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.canGoBack = canGoBack
        view.canGoForward = canGoForward
        view.onBack = onBack
        view.onForward = onForward
    }

    final class MonitorView: NSView {
        var canGoBack = false
        var canGoForward = false
        var onBack: (() -> Void)?
        var onForward: (() -> Void)?
        private var eventMonitor: Any?
        /// Whether the current scroll gesture may still turn into a page swipe.
        private var isSwipeCandidate = false

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe, .otherMouseDown]) { [weak self] event in
                guard let self, event.window === self.window, self.containsEvent(event) else {
                    return event
                }

                switch event.type {
                case .otherMouseDown:
                    // Buttons 4 and 5 on most mice are back and forward.
                    if event.buttonNumber == 3 {
                        self.onBack?()
                        return nil
                    }
                    if event.buttonNumber == 4 {
                        self.onForward?()
                        return nil
                    }
                    return event
                case .swipe:
                    if event.deltaX > 0 {
                        self.onBack?()
                        return nil
                    }
                    if event.deltaX < 0 {
                        self.onForward?()
                        return nil
                    }
                    return event
                case .scrollWheel:
                    return self.handleScroll(event)
                default:
                    return event
                }
            }
        }

        private func containsEvent(_ event: NSEvent) -> Bool {
            let point = convert(event.locationInWindow, from: nil)
            return bounds.contains(point)
        }

        private func handleScroll(_ event: NSEvent) -> NSEvent? {
            if event.phase == .began {
                isSwipeCandidate = true
            }
            guard isSwipeCandidate, event.phase == .began || event.phase == .changed else {
                return event
            }
            let deltaX = event.scrollingDeltaX
            let deltaY = event.scrollingDeltaY
            guard deltaX != 0 || deltaY != 0 else { return event }
            // Decide on the first movement: mostly vertical means a normal scroll.
            isSwipeCandidate = false
            guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
                  abs(deltaX) > abs(deltaY) * 1.5,
                  (deltaX > 0 && canGoBack) || (deltaX < 0 && canGoForward)
            else {
                return event
            }

            var direction: CGFloat = 0
            event.trackSwipeEvent(
                options: [.lockDirection, .clampGestureAmount],
                dampenAmountThresholdMin: canGoForward ? -1 : 0,
                max: canGoBack ? 1 : 0
            ) { [weak self] gestureAmount, phase, isComplete, _ in
                if phase == .ended {
                    direction = gestureAmount
                } else if phase == .cancelled {
                    direction = 0
                }
                guard isComplete, let self else { return }
                if direction > 0 {
                    self.onBack?()
                } else if direction < 0 {
                    self.onForward?()
                }
                direction = 0
            }
            return nil
        }
    }
}

final class KeyHandlingTextView: NSTextView {
    var paneID: UUID?
    var representedItemID: UUID?
    var wrapsText = false {
        didSet {
            guard wrapsText != oldValue else { return }
            invalidateIntrinsicContentSize()
        }
    }
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    var onCreateRow: ((String) -> Void)?
    var onPasteOutline: (([OutlineItem]) -> Void)?
    var onIndent: (() -> Void)?
    var onOutdent: (() -> Void)?
    var onToggleComplete: (() -> Void)?
    var onDeleteIfEmpty: (() -> Bool)?
    var onOptionFocus: (() -> Void)?
    var onCommandSelect: (() -> Void)?
    var onBeginEditing: (() -> Void)?
    var onDidBecomeFirstResponder: (() -> Void)?
    /// True while AppKit's nested mouse-tracking loop (inside `super.mouseDown`) runs.
    private(set) var isTrackingMouse = false
    /// SwiftUI update deferred because it arrived during mouse tracking.
    var pendingUpdate: (() -> Void)?
    private var hasPendingFirstResponderNotification = false

    override func becomeFirstResponder() -> Bool {
        let didBecome = super.becomeFirstResponder()
        if didBecome {
            if isTrackingMouse {
                hasPendingFirstResponderNotification = true
            } else {
                onDidBecomeFirstResponder?()
            }
        }
        return didBecome
    }

    override var intrinsicContentSize: NSSize {
        guard wrapsText, let textContainer, let layoutManager else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 34)
        }

        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        let height = ceil(usedRect.height + textContainerInset.height * 2)
        return NSSize(width: NSView.noIntrinsicMetric, height: max(34, height))
    }

    override func didChangeText() {
        super.didChangeText()
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if wrapsText {
            invalidateIntrinsicContentSize()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        // ⌘-click adds the row to (or removes it from) the multi-row selection
        // without starting to edit it.
        if event.modifierFlags.contains(.command), let onCommandSelect {
            onCommandSelect()
            return
        }

        // ⌥-click zooms into the row.
        if event.modifierFlags.contains(.option) {
            onBeginEditing?()
            onOptionFocus?()
            return
        }

        // AppKit runs a nested tracking loop inside super.mouseDown, and SwiftUI and
        // main-queue work keep running during it. Changing the row's text layout (or
        // tearing the row down) in that loop crashes NSTextView, so state changes,
        // focus notifications, and representable updates are held until the click
        // has finished. The text system objects are kept alive for the whole loop.
        let retainedTextStorage = textStorage
        let retainedLayoutManager = layoutManager
        let retainedTextContainer = textContainer
        withExtendedLifetime((self, retainedTextStorage, retainedLayoutManager, retainedTextContainer)) {
            isTrackingMouse = true
            super.mouseDown(with: event)
            isTrackingMouse = false
        }

        onBeginEditing?()

        if let pendingUpdate {
            self.pendingUpdate = nil
            pendingUpdate()
        }

        if hasPendingFirstResponderNotification {
            hasPendingFirstResponderNotification = false
            onDidBecomeFirstResponder?()
        }
    }

    override func paste(_ sender: Any?) {
        let pastedItems = outlineItemsFromPasteboard(.general)
        guard !pastedItems.isEmpty else {
            super.paste(sender)
            return
        }

        onPasteOutline?(pastedItems)
    }

    override func keyDown(with event: NSEvent) {
        if isUpArrow(event) {
            onMoveUp?()
            return
        }

        if isDownArrow(event) {
            onMoveDown?()
            return
        }

        if isDelete(event), string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if onDeleteIfEmpty?() == true {
                return
            }
        }

        if isReturn(event), event.modifierFlags.contains(.command) {
            onToggleComplete?()
        } else if isReturn(event) {
            guard let onCreateRow else { return }
            onCreateRow(splitTextAtCursor())
        } else if isTab(event) {
            handleTab(event)
        } else {
            super.keyDown(with: event)
        }
    }

    /// Removes the selection and any text after the cursor from this field and
    /// returns the text that followed the cursor, so Return can carry it into
    /// the newly created row.
    func splitTextAtCursor() -> String {
        let currentText = string as NSString
        let selection = selectedRange()
        guard selection.location != NSNotFound else { return "" }
        let start = min(selection.location, currentText.length)
        let carryStart = min(NSMaxRange(selection), currentText.length)
        guard start < currentText.length else { return "" }

        let carriedText = currentText.substring(from: carryStart)
        let removalRange = NSRange(location: start, length: currentText.length - start)
        guard shouldChangeText(in: removalRange, replacementString: "") else { return "" }

        textStorage?.replaceCharacters(in: removalRange, with: "")
        didChangeText()
        setSelectedRange(NSRange(location: start, length: 0))
        return carriedText
    }

    func appendInboxTaskMarkerIfNeeded() {
        let text = string as NSString
        let alreadyTagged = hashtagMatches(in: string).contains { match in
            guard match.numberOfRanges > 1 else { return false }
            return text.substring(with: match.range(at: 1)).caseInsensitiveCompare("i") == .orderedSame
        }
        guard !alreadyTagged else { return }
        appendMarker("#i")
    }

    func appendProjectMarkerIfNeeded() {
        guard !string.contains("~") else { return }
        appendMarker("~")
    }

    private func appendMarker(_ marker: String) {
        let currentText = string as NSString
        let insertionRange = NSRange(location: currentText.length, length: 0)
        let needsSeparator = string.last.map { !$0.isWhitespace } ?? false
        let appendedText = needsSeparator ? " \(marker)" : marker
        guard shouldChangeText(in: insertionRange, replacementString: appendedText) else { return }

        textStorage?.replaceCharacters(in: insertionRange, with: appendedText)
        didChangeText()
        setSelectedRange(NSRange(location: insertionRange.location + (appendedText as NSString).length, length: 0))
    }

    private func handleTab(_ event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            onOutdent?()
        } else {
            onIndent?()
        }
    }

    private func isTab(_ event: NSEvent) -> Bool {
        event.keyCode == 48 || event.charactersIgnoringModifiers == "\t"
    }

    private func isReturn(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    private func isUpArrow(_ event: NSEvent) -> Bool {
        event.specialKey == .upArrow || event.keyCode == 126
    }

    private func isDownArrow(_ event: NSEvent) -> Bool {
        event.specialKey == .downArrow || event.keyCode == 125
    }

    private func isDelete(_ event: NSEvent) -> Bool {
        event.keyCode == 51 || event.keyCode == 117
    }
}

struct RowKeyboardMonitor: NSViewRepresentable {
    let paneID: UUID
    @Binding var editingItemID: UUID?
    @Binding var selectedItemIDs: Set<UUID>
    let isOutlineEmpty: Bool
    let onMoveUp: (UUID) -> Void
    let onMoveDown: (UUID) -> Void
    let onDeleteIfEmpty: (UUID) -> Bool
    let onDeleteSelection: () -> Void
    let onDeleteRows: () -> Bool
    let onCopyOutline: () -> Bool
    let onCutOutline: () -> Bool
    let onPasteOutline: () -> Bool
    var onToggleCompleteSelection: (() -> Void)? = nil
    var onIndentSelection: (() -> Void)? = nil
    var onOutdentSelection: (() -> Void)? = nil
    var onClearSelection: (() -> Void)? = nil

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onToggleCompleteSelection = onToggleCompleteSelection
        view.onIndentSelection = onIndentSelection
        view.onOutdentSelection = onOutdentSelection
        view.onClearSelection = onClearSelection
        view.paneID = paneID
        view.editingItemID = editingItemID
        view.selectedItemIDs = selectedItemIDs
        view.isOutlineEmpty = isOutlineEmpty
        view.onMoveUp = onMoveUp
        view.onMoveDown = onMoveDown
        view.onDeleteIfEmpty = onDeleteIfEmpty
        view.onDeleteSelection = onDeleteSelection
        view.onDeleteRows = onDeleteRows
        view.onCopyOutline = onCopyOutline
        view.onCutOutline = onCutOutline
        view.onPasteOutline = onPasteOutline
    }

    final class MonitorView: NSView {
        var paneID: UUID?
        var editingItemID: UUID?
        var selectedItemIDs = Set<UUID>()
        var isOutlineEmpty = false
        var onMoveUp: ((UUID) -> Void)?
        var onMoveDown: ((UUID) -> Void)?
        var onDeleteIfEmpty: ((UUID) -> Bool)?
        var onDeleteSelection: (() -> Void)?
        var onDeleteRows: (() -> Bool)?
        var onCopyOutline: (() -> Bool)?
        var onCutOutline: (() -> Bool)?
        var onPasteOutline: (() -> Bool)?
        var onToggleCompleteSelection: (() -> Void)?
        var onIndentSelection: (() -> Void)?
        var onOutdentSelection: (() -> Void)?
        var onClearSelection: (() -> Void)?
        private var eventMonitor: Any?

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        /// True while the user types into some text field other than a row
        /// whose editing ended when rows were selected (e.g. a search field).
        private var isTypingElsewhere: Bool {
            guard let firstResponder = self.window?.firstResponder as? NSText else { return false }
            guard let rowTextView = firstResponder as? KeyHandlingTextView else { return true }
            return rowTextView.paneID != self.paneID
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard
                    let self,
                    event.window === self.window
                else {
                    return event
                }

                let shortcutFlags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                let isReturnKey = event.keyCode == 36 || event.keyCode == 76
                let isDeleteKey = event.keyCode == 51 || event.keyCode == 117

                // Selected rows (⌘-click or drag-select) act as a group. Selecting
                // rows ends text editing, but the last edited row may still hold
                // keyboard focus, so handle these before the text view sees them.
                if !self.selectedItemIDs.isEmpty, !self.isTypingElsewhere {
                    if isDeleteKey, shortcutFlags.isEmpty || shortcutFlags == [.command] {
                        self.onDeleteSelection?()
                        return nil
                    }

                    if isReturnKey, shortcutFlags == [.command], let onToggleCompleteSelection = self.onToggleCompleteSelection {
                        onToggleCompleteSelection()
                        return nil
                    }

                    if event.keyCode == 48, shortcutFlags.isEmpty, let onIndentSelection = self.onIndentSelection {
                        onIndentSelection()
                        return nil
                    }

                    if event.keyCode == 48, shortcutFlags == [.shift], let onOutdentSelection = self.onOutdentSelection {
                        onOutdentSelection()
                        return nil
                    }

                    if event.keyCode == 53, let onClearSelection = self.onClearSelection {
                        onClearSelection()
                        return nil
                    }
                }

                // ⌘↩ toggles completion of the row being edited. Handle it here,
                // ahead of menu key equivalents, so it always reaches the row.
                if isReturnKey, shortcutFlags == [.command], self.selectedItemIDs.isEmpty,
                   let firstResponder = self.window?.firstResponder as? KeyHandlingTextView,
                   firstResponder.paneID == self.paneID,
                   let onToggleComplete = firstResponder.onToggleComplete {
                    onToggleComplete()
                    return nil
                }
                if shortcutFlags == [.command], !self.selectedItemIDs.isEmpty {
                    if self.isCutShortcut(event) {
                        return self.onCutOutline?() == true ? nil : event
                    }

                    if self.isPasteShortcut(event) {
                        return self.onPasteOutline?() == true ? nil : event
                    }
                }

                // An empty view has no row to paste into; let ⌘V add the
                // clipboard notes as long as no text field is being edited.
                if shortcutFlags == [.command],
                   self.selectedItemIDs.isEmpty,
                   self.isOutlineEmpty,
                   self.isPasteShortcut(event),
                   !(self.window?.firstResponder is NSText) {
                    return self.onPasteOutline?() == true ? nil : event
                }

                if self.isCopyShortcut(event) {
                    if shortcutFlags == [.command], !self.selectedItemIDs.isEmpty {
                        return self.onCopyOutline?() == true ? nil : event
                    }

                    if shortcutFlags == [.command, .shift],
                       let firstResponder = self.window?.firstResponder as? KeyHandlingTextView {
                        guard firstResponder.paneID == self.paneID else {
                            return event
                        }
                        return self.onCopyOutline?() == true ? nil : event
                    }

                    if shortcutFlags == [.command, .shift], !self.selectedItemIDs.isEmpty {
                        return self.onCopyOutline?() == true ? nil : event
                    }
                }

                // ⌘⇧⌫ deletes the selected rows, or the row being edited in this pane.
                if shortcutFlags == [.command, .shift], event.keyCode == 51 || event.keyCode == 117 {
                    if !self.selectedItemIDs.isEmpty {
                        return self.onDeleteRows?() == true ? nil : event
                    }
                    if let firstResponder = self.window?.firstResponder as? KeyHandlingTextView,
                       firstResponder.paneID == self.paneID,
                       let editingItemID = self.editingItemID,
                       firstResponder.representedItemID == editingItemID {
                        return self.onDeleteRows?() == true ? nil : event
                    }
                }

                guard
                    let firstResponder = self.window?.firstResponder as? KeyHandlingTextView,
                    firstResponder.paneID == self.paneID
                else {
                    return event
                }

                if shortcutFlags == [.command],
                   self.selectedItemIDs.isEmpty,
                   firstResponder.representedItemID == self.editingItemID {
                    if self.isInboxTaskShortcut(event) {
                        firstResponder.appendInboxTaskMarkerIfNeeded()
                        return nil
                    }

                    if self.isProjectShortcut(event) {
                        firstResponder.appendProjectMarkerIfNeeded()
                        return nil
                    }
                }

                guard let editingItemID = self.editingItemID else {
                    return event
                }

                guard
                    firstResponder.representedItemID == editingItemID
                else {
                    return event
                }

                if shortcutFlags == [.command, .shift] {
                    return event
                }

                if event.specialKey == .upArrow || event.keyCode == 126 {
                    self.onMoveUp?(editingItemID)
                    return nil
                }

                if event.specialKey == .downArrow || event.keyCode == 125 {
                    self.onMoveDown?(editingItemID)
                    return nil
                }

                if event.keyCode == 51 || event.keyCode == 117 {
                    if self.onDeleteIfEmpty?(editingItemID) == true {
                        return nil
                    }
                }

                return event
            }
        }

        private func isCopyShortcut(_ event: NSEvent) -> Bool {
            event.keyCode == 8 || event.charactersIgnoringModifiers?.lowercased() == "c"
        }

        private func isCutShortcut(_ event: NSEvent) -> Bool {
            event.keyCode == 7 || event.charactersIgnoringModifiers?.lowercased() == "x"
        }

        private func isPasteShortcut(_ event: NSEvent) -> Bool {
            event.keyCode == 9 || event.charactersIgnoringModifiers?.lowercased() == "v"
        }

        private func isInboxTaskShortcut(_ event: NSEvent) -> Bool {
            event.keyCode == 34 || event.charactersIgnoringModifiers?.lowercased() == "i"
        }

        private func isProjectShortcut(_ event: NSEvent) -> Bool {
            event.keyCode == 35 || event.charactersIgnoringModifiers?.lowercased() == "p"
        }
    }
}

struct SearchKeyboardMonitor: NSViewRepresentable {
    let resultCount: Int
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onOpenSelected: () -> Void
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.resultCount = resultCount
        view.onMoveUp = onMoveUp
        view.onMoveDown = onMoveDown
        view.onOpenSelected = onOpenSelected
        view.onDismiss = onDismiss
    }

    final class MonitorView: NSView {
        var resultCount = 0
        var onMoveUp: (() -> Void)?
        var onMoveDown: (() -> Void)?
        var onOpenSelected: (() -> Void)?
        var onDismiss: (() -> Void)?
        private var eventMonitor: Any?

        deinit {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }
        }

        func install() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard
                    let self,
                    event.window === self.window
                else {
                    return event
                }

                switch event.keyCode {
                case 53:
                    self.onDismiss?()
                    return nil
                case 126:
                    self.onMoveUp?()
                    return nil
                case 125:
                    self.onMoveDown?()
                    return nil
                case 36:
                    if self.resultCount > 0 {
                        self.onOpenSelected?()
                        return nil
                    }
                    return event
                default:
                    return event
                }
            }
        }
    }
}

struct WindowTabConfigurator: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> ConfiguringView {
        ConfiguringView(title: title)
    }

    func updateNSView(_ view: ConfiguringView, context: Context) {
        view.title = title
        view.configureWindow()
    }

    final class ConfiguringView: NSView {
        var title: String

        init(title: String) {
            self.title = title
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureWindow()
        }

        func configureWindow() {
            guard let window else { return }
            window.title = title
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.tabbingMode = .preferred
            window.tabbingIdentifier = "SubnoteOutlineWindow"
        }
    }
}

struct WorkspaceCommandReceiver: NSViewRepresentable {
    let onCopySelection: () -> Void
    let onToggleSplitView: () -> Void
    let onTogglePinnedSidebar: () -> Void
    let onToggleTaskSidebar: () -> Void
    let onOpenSearch: () -> Void
    var onToggleDrafts: () -> Void = {}
    var onPaneCommand: (PaneCommand.Kind) -> Void = { _ in }

    func makeNSView(context: Context) -> ReceiverView {
        let view = ReceiverView()
        view.onCopySelection = onCopySelection
        view.onToggleSplitView = onToggleSplitView
        view.onTogglePinnedSidebar = onTogglePinnedSidebar
        view.onToggleTaskSidebar = onToggleTaskSidebar
        view.onOpenSearch = onOpenSearch
        view.onToggleDrafts = onToggleDrafts
        view.onPaneCommand = onPaneCommand
        view.install()
        return view
    }

    func updateNSView(_ view: ReceiverView, context: Context) {
        view.onCopySelection = onCopySelection
        view.onToggleSplitView = onToggleSplitView
        view.onTogglePinnedSidebar = onTogglePinnedSidebar
        view.onToggleTaskSidebar = onToggleTaskSidebar
        view.onOpenSearch = onOpenSearch
        view.onToggleDrafts = onToggleDrafts
        view.onPaneCommand = onPaneCommand
    }

    final class ReceiverView: NSView {
        var onCopySelection: (() -> Void)?
        var onToggleSplitView: (() -> Void)?
        var onTogglePinnedSidebar: (() -> Void)?
        var onToggleTaskSidebar: (() -> Void)?
        var onOpenSearch: (() -> Void)?
        var onToggleDrafts: (() -> Void)?
        var onPaneCommand: ((PaneCommand.Kind) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var keyMonitor: Any?

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        func install() {
            guard observers.isEmpty else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActiveWindow else { return event }

                let shortcutFlags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                if shortcutFlags == [.command] {
                    switch event.keyCode {
                    case 35: // P
                        self.onTogglePinnedSidebar?()
                        return nil
                    case 34: // I
                        self.onToggleTaskSidebar?()
                        return nil
                    case 3: // F
                        self.onPaneCommand?(.find)
                        return nil
                    case 5: // G
                        self.onPaneCommand?(.findNext)
                        return nil
                    case 33: // [
                        self.onPaneCommand?(.back)
                        return nil
                    case 30: // ]
                        self.onPaneCommand?(.forward)
                        return nil
                    default:
                        return event
                    }
                }
                guard shortcutFlags == [.command, .shift] else { return event }

                switch event.keyCode {
                case 125:
                    self.onToggleSplitView?()
                    return nil
                case 31: // O
                    self.onOpenSearch?()
                    return nil
                case 2: // D
                    self.onToggleDrafts?()
                    return nil
                case 5: // G
                    self.onPaneCommand?(.findPrevious)
                    return nil
                default:
                    return event
                }
            }

            observers.append(NotificationCenter.default.addObserver(
                forName: .copyWorkspaceSelection,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onCopySelection?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .toggleWorkspaceSplitView,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onToggleSplitView?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .toggleWorkspacePinnedSidebar,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onTogglePinnedSidebar?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .toggleWorkspaceTaskSidebar,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onToggleTaskSidebar?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .toggleWorkspaceDrafts,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onToggleDrafts?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .openWorkspaceSearch,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onOpenSearch?()
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .findInWorkspacePane,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActiveWindow else { return }
                self.onPaneCommand?(.find)
            })

            observers.append(NotificationCenter.default.addObserver(
                forName: .navigateWorkspacePane,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, self.isActiveWindow else { return }
                let isForward = (notification.userInfo?["forward"] as? Bool) == true
                self.onPaneCommand?(isForward ? .forward : .back)
            })


        }

        private var isActiveWindow: Bool {
            window === NSApp.keyWindow || window === NSApp.mainWindow
        }
    }
}

extension Notification.Name {
    static let copyWorkspaceSelection = Notification.Name("SoSimpleCopyWorkspaceSelection")
    static let copyContentViewSelection = Notification.Name("SoSimpleCopyContentViewSelection")
    static let toggleWorkspaceSplitView = Notification.Name("SoSimpleToggleWorkspaceSplitView")
    static let toggleWorkspacePinnedSidebar = Notification.Name("SoSimpleToggleWorkspacePinnedSidebar")
    static let toggleWorkspaceTaskSidebar = Notification.Name("SoSimpleToggleWorkspaceTaskSidebar")
    static let openWorkspaceSearch = Notification.Name("SoSimpleOpenWorkspaceSearch")
    static let findInWorkspacePane = Notification.Name("SoSimpleFindInWorkspacePane")
    static let navigateWorkspacePane = Notification.Name("SoSimpleNavigateWorkspacePane")
    static let toggleWorkspaceDrafts = Notification.Name("SoSimpleToggleWorkspaceDrafts")
}

#Preview {
    WorkspaceView(store: OutlineStore())
}
