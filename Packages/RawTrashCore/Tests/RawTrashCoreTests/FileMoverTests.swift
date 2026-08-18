import XCTest
@testable import RawTrashCore

/// `FileMover` の移動失敗経路のテスト。
///
/// 通常の移動は `RawTrashTests` / `DJISorterTests` が実ファイルで押さえているため、
/// ここでは実機で再現しづらい失敗（クロスボリューム時の copy+remove フォールバック、
/// 後始末の失敗による複製）を `FileManager` の差し替えで再現する。
final class FileMoverTests: XCTestCase {
    private var tmp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("FileMoverTests-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tmp)
    }

    // MARK: - スタブ

    /// `moveItem` を必ず失敗させ、copy + remove のフォールバック経路を通す FileManager。
    private final class StubFileManager: FileManager, @unchecked Sendable {
        enum Failure { case none, removeSource, removeAll }
        let failure: Failure
        init(failure: Failure) {
            self.failure = failure
            super.init()
        }

        struct StubError: Error {}

        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            throw StubError()  // クロスボリューム相当
        }

        override func removeItem(at URL: URL) throws {
            switch failure {
            case .none:         try super.removeItem(at: URL)
            case .removeSource, .removeAll: throw StubError()
            }
        }
    }

    private func makeFile(_ name: String, _ body: String = "photo") throws -> URL {
        let url = tmp.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        return url
    }

    // MARK: - フォールバック

    /// moveItem が失敗しても copy + remove で移動が完了する（元は消える）。
    func testFallbackCopyThenRemoveSucceeds() throws {
        let src = try makeFile("a.jpg")
        let dstDir = tmp.appendingPathComponent("dst")
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

        let stub = StubFileManager(failure: .none)
        let dest = try FileMover.move(src, into: dstDir, fm: stub)

        XCTAssertTrue(fm.fileExists(atPath: dest.path), "移動先にできている")
        XCTAssertFalse(fm.fileExists(atPath: src.path), "元は消えている（移動の不変条件）")
        XCTAssertEqual(try Data(contentsOf: dest), Data("photo".utf8))
    }

    /// copy 後に元を消せず、コピー先の掃除もできない場合は複製が残る。
    /// 黙って moveItem のエラーを返すと複製に気づけないため、専用エラーで区別する。
    func testDuplicationIsReportedExplicitly() throws {
        let src = try makeFile("b.jpg")
        let dstDir = tmp.appendingPathComponent("dst")
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

        let stub = StubFileManager(failure: .removeAll)

        XCTAssertThrowsError(try FileMover.move(src, into: dstDir, fm: stub)) { error in
            guard case FileMover.MoveError.duplicated(let source, let copy)? = error as? FileMover.MoveError
            else {
                return XCTFail("複製を示す専用エラーであること: \(error)")
            }
            XCTAssertEqual(source.lastPathComponent, "b.jpg")
            XCTAssertEqual(copy.lastPathComponent, "b.jpg")
            // 実際に両方残っている（エラーの主張と現実が一致している）
            XCTAssertTrue(self.fm.fileExists(atPath: source.path))
            XCTAssertTrue(self.fm.fileExists(atPath: copy.path))
        }
    }

    /// エラーメッセージに両方のパスが含まれ、利用者がどちらを残すか判断できる。
    func testDuplicationErrorMessageNamesBothPaths() {
        let src = URL(fileURLWithPath: "/tmp/src/a.jpg")
        let copy = URL(fileURLWithPath: "/tmp/dst/a.jpg")
        let message = FileMover.MoveError.duplicated(source: src, copy: copy).errorDescription ?? ""
        XCTAssertTrue(message.contains(src.path))
        XCTAssertTrue(message.contains(copy.path))
    }
}
