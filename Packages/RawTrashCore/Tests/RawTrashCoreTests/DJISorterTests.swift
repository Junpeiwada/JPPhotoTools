import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import RawTrashCore

final class DJISorterTests: XCTestCase {
    private var tmp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("DJISorterTests-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tmp)
    }

    private func touch(_ name: String) throws {
        try Data().write(to: tmp.appendingPathComponent(name))
    }

    /// 指定サイズの JPEG を書き出す（パノラマ判定にかけるため実画像が要る）。
    private func writeJPEG(_ name: String, width: Int, height: Int) throws {
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let image = ctx.makeImage() else { throw XCTSkip("CGContext を作れませんでした") }
        guard let dest = CGImageDestinationCreateWithURL(
            tmp.appendingPathComponent(name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { throw XCTSkip("CGImageDestination を作れませんでした") }
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func exists(_ path: String) -> Bool {
        fm.fileExists(atPath: tmp.appendingPathComponent(path).path)
    }

    private func count(in path: String) -> Int {
        (try? fm.contentsOfDirectory(atPath: tmp.appendingPathComponent(path).path))?
            .filter { $0 != DJIPanorama.folderName }.count ?? 0
    }

    // MARK: - フル仕分け

    func testFullSort() throws {
        try touch("DJI_20260810122554_0001_D.MP4")
        try touch("DJI_20260810122554_0001_D.SRT")
        try touch("DJI_20260810122554_0001_D.LRF")
        try touch("DJI_20260810123035_0011_D.html")
        try touch("DJI_20260810122746_0003_D.DNG")
        try writeJPEG("DJI_20260810122746_0003_D.JPG", width: 1200, height: 800)   // 通常 3:2
        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)  // Wide 1.389
        try writeJPEG("DJI_20260813194707_0236_D.JPG", width: 3172, height: 695)   // Pano 4.56
        // 触ってはいけないもの
        try touch("note.txt")
        try fm.createDirectory(at: tmp.appendingPathComponent("PANORAMA/001_0011"), withIntermediateDirectories: true)
        try Data().write(to: tmp.appendingPathComponent("PANORAMA/001_0011/PANO_0001.DNG"))

        let r = try DJISorter.sort(folderPath: tmp)

        XCTAssertFalse(r.panoramaOnly)
        XCTAssertEqual(r.mov, 2, "MP4 と SRT")
        XCTAssertEqual(r.dng, 1)
        XCTAssertEqual(r.lrf, 1)
        XCTAssertEqual(r.html, 1)
        XCTAssertEqual(r.jpg, 1, "通常写真だけが JPG/ に残る")
        XCTAssertEqual(r.pano.moved, 2)
        XCTAssertEqual(r.pano.count(.wide), 1)
        XCTAssertEqual(r.pano.count(.pano), 1)

        XCTAssertTrue(exists("MOV/DJI_20260810122554_0001_D.MP4"))
        XCTAssertTrue(exists("MOV/DJI_20260810122554_0001_D.SRT"))
        XCTAssertTrue(exists("LRF/DJI_20260810122554_0001_D.LRF"))
        XCTAssertTrue(exists("HTML/DJI_20260810123035_0011_D.html"))
        XCTAssertTrue(exists("DNG/DJI_20260810122746_0003_D.DNG"))
        XCTAssertTrue(exists("JPG/DJI_20260810122746_0003_D.JPG"))
        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_DWide.JPG"), "改名されて PANOJPEG/ へ")
        XCTAssertTrue(exists("PANOJPEG/DJI_20260813194707_0236_DPano.JPG"))
        XCTAssertFalse(exists("JPG/PANOJPEG"), "JPG/ の中ではなく同じ階層に置く")
        XCTAssertFalse(exists("JPG/PANO"), "旧構成は作らない")

        XCTAssertTrue(exists("note.txt"), "未知の拡張子は触らない")
        XCTAssertTrue(exists("PANORAMA/001_0011/PANO_0001.DNG"), "PANORAMA/ は無傷")
    }

    /// 該当ファイルが無い種類のフォルダは作らない。
    func testNoEmptyFolders() throws {
        try touch("DJI_0001_D.MP4")
        try touch("DJI_0003_D.DNG")

        _ = try DJISorter.sort(folderPath: tmp)

        XCTAssertTrue(exists("MOV"))
        XCTAssertTrue(exists("DNG"))
        XCTAssertFalse(exists("LRF"), "LRF が無いのでフォルダも作らない")
        XCTAssertFalse(exists("HTML"))
        XCTAssertFalse(exists("JPG"))
    }

    // MARK: - パノラマ分離のみモード

    /// 直下に JPG しか無ければ、写真は動かさず PANOJPEG/ だけ作る
    /// （仕分け済みの JPG/ フォルダを直接ドロップした場合）。
    func testPanoramaOnlyMode() throws {
        try writeJPEG("DJI_20260810122746_0003_D.JPG", width: 1200, height: 800)
        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)

        let r = try DJISorter.sort(folderPath: tmp)

        XCTAssertTrue(r.panoramaOnly)
        XCTAssertEqual(r.pano.moved, 1)
        XCTAssertEqual(r.jpg, 1)
        XCTAssertFalse(exists("JPG"), "JPG/ の中にさらに JPG/ を作らない")
        XCTAssertTrue(exists("DJI_20260810122746_0003_D.JPG"), "通常写真はその場に残る")
        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_DWide.JPG"))
    }

    /// 空フォルダでも落ちない。
    func testEmptyFolder() throws {
        let r = try DJISorter.sort(folderPath: tmp)
        XCTAssertEqual(r.total, 0)
        XCTAssertTrue(r.panoramaOnly, "DJI ファイルが皆無なら分離モード扱い")
        XCTAssertFalse(exists("PANOJPEG"))
    }

    /// 大文字小文字を問わず拡張子を判定する。
    func testCaseInsensitiveExtensions() throws {
        try touch("a.mp4")
        try touch("b.Srt")
        try touch("c.dng")
        try touch("d.Lrf")
        try touch("e.HTML")

        let r = try DJISorter.sort(folderPath: tmp)

        XCTAssertEqual(r.mov, 2)
        XCTAssertEqual(r.dng, 1)
        XCTAssertEqual(r.lrf, 1)
        XCTAssertEqual(r.html, 1)
    }

    func testFolderNotFound() {
        let missing = tmp.appendingPathComponent("ここには無い")
        XCTAssertThrowsError(try DJISorter.sort(folderPath: missing)) { error in
            XCTAssertEqual(error as? DJISorter.SortError, .folderNotFound(missing))
        }
    }

    // MARK: - 事前集計

    /// preview はファイルを一切動かさず、件数だけを返す。
    func testPreviewDoesNotMoveAnything() throws {
        try touch("a.mp4")
        try touch("b.SRT")
        try touch("c.dng")
        try touch("d.lrf")
        try touch("e.html")
        try writeJPEG("f.JPG", width: 1200, height: 800)
        try touch("note.txt")

        let p = try DJISorter.preview(folderPath: tmp)

        XCTAssertEqual(p.mov, 2)
        XCTAssertEqual(p.dng, 1)
        XCTAssertEqual(p.lrf, 1)
        XCTAssertEqual(p.html, 1)
        XCTAssertEqual(p.jpg, 1)
        XCTAssertEqual(p.total, 6, "note.txt は数えない")
        XCTAssertFalse(p.panoramaOnly)
        XCTAssertFalse(p.isEmpty)

        // 何も動いていない
        XCTAssertTrue(exists("a.mp4"))
        XCTAssertFalse(exists("MOV"))
        XCTAssertFalse(exists("JPG"))
    }

    /// JPG しか無ければ panoramaOnly が立つ。
    func testPreviewDetectsPanoramaOnly() throws {
        try writeJPEG("a.JPG", width: 1200, height: 800)
        let p = try DJISorter.preview(folderPath: tmp)
        XCTAssertTrue(p.panoramaOnly)
        XCTAssertEqual(p.jpg, 1)
    }

    /// 対象が皆無なら isEmpty。UI はこれを見て確認シートを出さずに済ませる。
    func testPreviewEmpty() throws {
        try touch("note.txt")
        let p = try DJISorter.preview(folderPath: tmp)
        XCTAssertTrue(p.isEmpty)
        XCTAssertEqual(p.total, 0)
    }

    func testPreviewFolderNotFound() {
        let missing = tmp.appendingPathComponent("ここには無い")
        XCTAssertThrowsError(try DJISorter.preview(folderPath: missing)) { error in
            XCTAssertEqual(error as? DJISorter.SortError, .folderNotFound(missing))
        }
    }

    // MARK: - 件数の正しさ

    /// JPG/ に元から写真がある状態で仕分けても、今回移した分だけを数える。
    func testCountsOnlyFilesMovedThisTime() throws {
        // 既存の JPG/ に写真を置いておく
        let jpgDir = tmp.appendingPathComponent("JPG")
        try fm.createDirectory(at: jpgDir, withIntermediateDirectories: true)
        let saved = tmp!
        tmp = jpgDir
        try writeJPEG("old1.JPG", width: 1200, height: 800)
        try writeJPEG("old2.JPG", width: 1200, height: 800)
        tmp = saved

        // 今回の対象
        try touch("new.MP4")
        try writeJPEG("new.JPG", width: 1200, height: 800)

        let r = try DJISorter.sort(folderPath: tmp)

        XCTAssertEqual(r.jpg, 1, "既存の 2 枚は数えない")
        XCTAssertEqual(r.mov, 1)
        XCTAssertEqual(r.total, 2)
    }

    /// 移動先に同名があっても上書きしない。
    func testNoOverwrite() throws {
        let movDir = tmp.appendingPathComponent("MOV")
        try fm.createDirectory(at: movDir, withIntermediateDirectories: true)
        try Data("既存".utf8).write(to: movDir.appendingPathComponent("a.mp4"))
        try touch("a.mp4")

        _ = try DJISorter.sort(folderPath: tmp)

        XCTAssertTrue(exists("MOV/a_1.mp4"), "連番で退避")
        XCTAssertEqual(
            try Data(contentsOf: movDir.appendingPathComponent("a.mp4")), Data("既存".utf8),
            "既存ファイルは書き換わらない"
        )
    }
}
