import Foundation
import CoreGraphics

struct EPUBLocation: Codable, Sendable, Hashable {
    let resource: Int
    let offset: Int // UTF-16 position within the resource, independent of font or viewport.
}

struct EPUBChapterImage: Sendable, Equatable {
    let path: String
    let alternative: String
    let precedingText: String
}

struct EPUBChapterPages: Sendable {
    let resource: Int
    let length: Int
    let pages: [ReadingPage]
    // Retain illustration placement for the upcoming rich-page renderer.
    // Do not inject image placeholders into the UTF-16 bookmark stream.
    var images: [EPUBChapterImage] = []
}

struct ReadingLayout: Sendable {
    let size: CGSize
    let font: Double
    let spacing: Double
    let paged: Bool
    func pages(_ text: String) throws -> [ReadingPage] {
        try Task.checkCancellation()
        let result = try paged ? ScreenPagination.pages(text, size: size, fontSize: font, lineSpacing: spacing)
            : BookPagination.pages(text, fontSize: font)
        try Task.checkCancellation()
        return result
    }
}

/// ZIPFoundation handles archive access. The existing XML parser handles XHTML.
/// Only the current resource and its immediate neighbors are prepared, never a full book.
enum EPUBReadingEngine {
    static func chapter(_ source: URL, index: EPUBResourceIndex, at resource: Int,
                        layout: ReadingLayout) async throws -> EPUBChapterPages {
        let text = try await EPUBResourceStore.chapter(source, index: index, at: resource)
        let textPages = try layout.pages(text).map {
            ReadingPage(offset: $0.offset, text: $0.text, resourceIndex: resource)
        }
        // Parse only the requested XHTML resource, keeping its ordered image references.
        // The text pagination remains unchanged until rich pages can render the images.
        let blocks: [EPUBContentBlock]
        do { blocks = try await EPUBResourceStore.blocks(source, index: index, at: resource) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Keep the existing text fallback for malformed illustration markup.
            try Task.checkCancellation()
            blocks = []
        }
        // Keep a rolling text anchor across adjacent XHTML blocks. An image
        // following a short paragraph must still be anchored to preceding prose,
        // rather than losing the context of the previous block.
        var precedingText = ""
        var images: [EPUBChapterImage] = []
        for block in blocks {
            switch block.kind {
            case .text(let value):
                precedingText = String((precedingText + value).suffix(160))
            case .image(let path, let alternative):
                images.append(EPUBChapterImage(path: path, alternative: alternative,
                                               precedingText: precedingText))
            }
        }
        // Insert one native curl sheet per image, in the order of the XHTML.
        // Resolve each image to the nearest preceding text page without changing
        // the UTF-16 offsets of the original text pages or legacy bookmarks.
        let source = text as NSString
        var placed: [(page: Int, ordinal: Int, image: EPUBChapterImage)] = []
        for (ordinal, item) in images.enumerated() {
            let tail = String(item.precedingText.suffix(28)).trimmingCharacters(in: .whitespacesAndNewlines)
            let match = tail.isEmpty ? NSRange(location: 0, length: 0)
                : source.range(of: tail, options: .backwards)
            let target = match.location == NSNotFound ? 0 : NSMaxRange(match)
            let page = textPages.lastIndex(where: { $0.offset <= target }) ?? 0
            placed.append((page, ordinal, item))
        }
        var pages: [ReadingPage] = []
        for (position, page) in textPages.enumerated() {
            pages.append(page)
            for entry in placed where entry.page == position {
                pages.append(ReadingPage(offset: page.offset, text: entry.image.alternative,
                                         resourceIndex: resource, imagePath: entry.image.path))
            }
        }
        return EPUBChapterPages(resource: resource, length: text.utf16.count,
                                pages: pages, images: images)
    }
    static func readableChapter(_ source: URL, index: EPUBResourceIndex, startingAt resource: Int,
                                direction: Int, layout: ReadingLayout) async throws -> EPUBChapterPages? {
        var position = resource
        while index.resources.indices.contains(position) {
            try Task.checkCancellation()
            let result = try await chapter(source, index: index, at: position, layout: layout)
            if !result.pages.isEmpty { return result }
            position += direction < 0 ? -1 : 1
        }
        return nil
    }
    static func legacyLocation(_ source: URL, index: EPUBResourceIndex, offset: Int) async throws -> EPUBLocation {
        guard offset > 0 else { return EPUBLocation(resource: 0, offset: 0) }
        if let chapters = BookDocumentStore.cachedChapters(source), chapters.count == index.resources.count {
            let position = chapters.lastIndex(where: { $0.offset <= offset }) ?? 0
            return EPUBLocation(resource: position, offset: max(0, offset - chapters[position].offset))
        }
        // One-time compatibility path for historical bookmarks without cached metadata.
        // Extract only as far as the bookmark; new bookmarks never use whole-book offsets.
        var remaining = offset
        for position in index.resources.indices {
            try Task.checkCancellation()
            let text = try await EPUBResourceStore.chapter(source, index: index, at: position)
            guard !text.isEmpty else { continue }
            if remaining < text.utf16.count { return EPUBLocation(resource: position, offset: max(0, remaining)) }
            remaining -= text.utf16.count + 2
        }
        return EPUBLocation(resource: max(0, index.resources.count - 1), offset: Int.max)
    }
}

/// Cancel the detached work too, rather than merely discarding a late UI result.
func readerWorker<T: Sendable>(priority: TaskPriority = .userInitiated,
                              _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task.detached(priority: priority, operation: operation)
    return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        let result = try await task.value
        try Task.checkCancellation()
        return result
    } onCancel: { task.cancel() }
}

extension ReadingPage {
    var location: EPUBLocation { EPUBLocation(resource: resourceIndex ?? -1, offset: offset) }
}

/// Pure window update, shared by all presentation modes and regression tests.
enum EPUBWindow {
    static func adding(_ chapter: EPUBChapterPages, to existing: [Int: EPUBChapterPages],
                       anchor: EPUBLocation) -> (chapters: [Int: EPUBChapterPages], pages: [ReadingPage], selected: Int) {
        var chapters = existing
        chapters[chapter.resource] = chapter
        let retained = Set(chapters.keys.sorted {
            let a = abs($0 - anchor.resource), b = abs($1 - anchor.resource)
            return a == b ? $0 < $1 : a < b
        }.prefix(5))
        chapters = chapters.filter { retained.contains($0.key) }
        let pages = chapters.keys.sorted().flatMap { chapters[$0]!.pages }
        let selected = pages.firstIndex { $0.location == anchor } ?? 0
        return (chapters, pages, selected)
    }
}
