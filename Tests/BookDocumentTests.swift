import XCTest
@testable import BookXCore

final class BookDocumentTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures/" + name)
    }
    func testChineseEncodings() throws {
        let gb = try BookDocumentLoader.load(fixture("gb18030.txt"))
        XCTAssertTrue(gb.text.hasPrefix("第一章 春天"))
        XCTAssertTrue(gb.text.contains("不能误判"))
        let utf16 = try BookDocumentLoader.load(fixture("utf16.txt"))
        XCTAssertTrue(utf16.text.contains("带有字节顺序标记"))
    }
    func testEPUBMetadataSpineOrderAndEscapedPaths() throws {
        let book = try BookDocumentLoader.load(fixture("ordered.epub"))
        XCTAssertEqual(book.title, "测试书")
        XCTAssertEqual(book.author, "测试作者")
        XCTAssertTrue(book.text.contains("春天 & 花朵"))
        XCTAssertFalse(book.text.contains("不应出现"))
        let first = try XCTUnwrap(book.text.range(of: "第一章"))
        let second = try XCTUnwrap(book.text.range(of: "第二章"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters[1].offset, second.lowerBound.utf16Offset(in: book.text))
        let chapterStart = String.Index(utf16Offset: book.chapters[1].offset, in: book.text)
        XCTAssertTrue(book.text[chapterStart...].hasPrefix("第二章"))
    }
    func testEPUBTypographyDoesNotRequireExternalDTD() throws {
        let book = try BookDocumentLoader.load(fixture("typography.epub"))
        XCTAssertTrue(book.text.contains("“春天”"))
        XCTAssertTrue(book.text.contains("—"))
        XCTAssertFalse(book.text.contains("\u{00a0}"))
        XCTAssertTrue(book.text.contains(" "))
    }
    func testTXTChapterOffsetsWithSupplementaryCharacters() {
        let text = "开头👨‍👩‍👧‍👦𠮷\n第一章 春天\n正文。\n第１２回 秋天\n结尾。"
        let chapters = BookDocumentLoader.txtChapters(text)
        XCTAssertEqual(chapters.map(\.title), ["第一章 春天", "第１２回 秋天"])
        for chapter in chapters {
            XCTAssertTrue((text as NSString).substring(from: chapter.offset).hasPrefix(chapter.title))
        }
    }
    func testSpeechBookmarkClampsToGraphemeBoundary() {
        let page = ReadingPage(offset: 100, text: "甲𠮷👨‍👩‍👧‍👦乙")
        XCTAssertEqual(SpeechPosition.localOffset(in: page, absolute: nil), 0)
        XCTAssertEqual(SpeechPosition.localOffset(in: page, absolute: 99), 0)
        XCTAssertEqual(SpeechPosition.localOffset(in: page, absolute: 102), 1)
        XCTAssertEqual(SpeechPosition.localOffset(in: page, absolute: 105), 3)
        XCTAssertEqual(SpeechPosition.localOffset(in: page, absolute: 100 + page.text.utf16.count), 0)
    }
    func testSpeechSentenceRangesAndPageIntersection() throws {
        let page = ReadingPage(offset: 100, text: "甲𠮷。乙👨‍👩‍👧‍👦！\n尾声")
        let source = page.text as NSString
        let ranges = SpeechPosition.sentences(in: page.text)
        XCTAssertEqual(ranges.map { source.substring(with: $0) }, ["甲𠮷。", "乙👨‍👩‍👧‍👦！", "尾声"])
        let second = ranges[1]
        let absolute = NSRange(location: page.offset + second.location, length: second.length)
        XCTAssertEqual(SpeechPosition.highlightRange(in: page, absolute: absolute), second)
        XCTAssertNil(SpeechPosition.highlightRange(in: page, absolute: NSRange(location: 0, length: 10)))
        XCTAssertEqual(SpeechPosition.highlightRange(in: page, absolute: NSRange(location: 102, length: 1)),
                       NSRange(location: 1, length: 2))
    }

    func testLibrarySnapshotRotationAndCorruptionRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try LibrarySnapshotStore.load([Int].self, folder: root)
        XCTAssertNil(empty.value)
        for index in 1...4 {
            let data = try JSONEncoder().encode([index])
            try LibrarySnapshotStore.writePrimary(data, folder: root)
            try LibrarySnapshotStore.snapshot(data, folder: root, force: true,
                                              now: Date(timeIntervalSince1970: Double(index)))
        }
        let backups = try LibrarySnapshotStore.snapshots(root)
        XCTAssertEqual(backups.count, 3)
        XCTAssertEqual(try LibrarySnapshotStore.load([Int].self, folder: root).value, [4])
        try Data("broken".utf8).write(to: LibrarySnapshotStore.primary(root))
        let recovered = try LibrarySnapshotStore.load([Int].self, folder: root)
        XCTAssertTrue(recovered.recovered)
        XCTAssertEqual(recovered.value, [4])
        try Data("broken".utf8).write(to: backups[0])
        XCTAssertEqual(try LibrarySnapshotStore.load([Int].self, folder: root).value, [3])
        for file in backups { try Data("broken".utf8).write(to: file) }
        XCTAssertThrowsError(try LibrarySnapshotStore.load([Int].self, folder: root))
    }

    func testFlowOffsetsMatchUTF16AndPreserveText() {
        let text = String(repeating: "𠮷👨‍👩‍👧‍👦春天。\n", count: 500)
        let pages = BookPagination.pages(text, fontSize: 19)
        var offset = 0
        for page in pages {
            XCTAssertEqual(page.offset, offset)
            XCTAssertEqual((text as NSString).substring(with: NSRange(location: offset, length: page.text.utf16.count)), page.text)
            offset += page.text.utf16.count
        }
        XCTAssertEqual(offset, text.utf16.count)
    }
    func testBrokenEPUBFailsInsteadOfImportingEmptyBook() {
        XCTAssertThrowsError(try BookDocumentLoader.load(fixture("broken.epub")))
    }
    func testPaginationPreservesAllCharactersAndResumeAfterFontChange() {
        let text = String(repeating: "春天到了。👨‍👩‍👧‍👦花开了！\n", count: 900)
        let small = BookPagination.pages(text, fontSize: 14)
        let large = BookPagination.pages(text, fontSize: 30)
        XCTAssertEqual(small.map(\.text).joined(), text)
        XCTAssertEqual(large.map(\.text).joined(), text)
        let offset = small[3].offset
        let resumed = BookPagination.pageIndex(for: offset, in: large)
        XCTAssertLessThanOrEqual(large[resumed].offset, offset)
        XCTAssertGreaterThan(large[resumed].offset + large[resumed].text.utf16.count, offset)
        XCTAssertTrue(BookPagination.pages("", fontSize: 19).isEmpty)
    }
}

#if canImport(CoreText)
import CoreText

extension BookDocumentTests {
    func testScreenPaginationFitsWithoutDroppingText() throws {
        let text = String(repeating: "春天来了。👨‍👩‍👧‍👦一起读书！\n\nA long English sentence to wrap across lines.\n", count: 100)
        for size in [CGSize(width: 320, height: 480), CGSize(width: 393, height: 650)] {
            for font in [19.0, 30.0] {
                let pages = try ScreenPagination.pages(text, size: size, fontSize: font, lineSpacing: 8)
                XCTAssertGreaterThan(pages.count, 1)
                XCTAssertEqual(pages.map(\.text).joined(), text)
                var offset = 0
                for page in pages {
                    XCTAssertEqual(page.offset, offset)
                    let rect = CGRect(x: 0, y: 0, width: size.width - 48, height: size.height - 40)
                    let frame = ScreenPagination.frame(ScreenPagination.attributed(page.text, fontSize: font, lineSpacing: 8), rect: rect)
                    XCTAssertEqual(CTFrameGetVisibleStringRange(frame).length, (page.text as NSString).length)
                    offset += page.text.utf16.count
                }
            }
        }
    }
}
#endif

extension BookDocumentTests {
    func testParsedBookCacheSurvivesReopenAndRejectsStaleOrBrokenData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let book = root.appendingPathComponent("book.txt")
        try "第一章 缓存正文".write(to: book, atomically: true, encoding: .utf8)
        let first = try BookDocumentStore.load(book, directory: cache)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("book.txt.parsed").path))
        XCTAssertEqual(try BookDocumentStore.load(book, directory: cache).text, first.text)
        try "第二章 修改后必须读取新的正文".write(to: book, atomically: true, encoding: .utf8)
        XCTAssertEqual(try BookDocumentStore.load(book, directory: cache).text, "第二章 修改后必须读取新的正文")
        try Data("broken".utf8).write(to: cache.appendingPathComponent("book.txt.parsed"))
        XCTAssertEqual(try BookDocumentStore.load(book, directory: cache).text, "第二章 修改后必须读取新的正文")
    }
}
