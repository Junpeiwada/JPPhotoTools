import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import RawTrashCore

final class DJIPanoramaTests: XCTestCase {
    private var tmp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("DJIPanoramaTests-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tmp)
    }

    // MARK: - 判定ロジック（純粋関数）

    /// 実機（Mavic 4 Pro）で確認した通常写真の解像度は、いずれもパノラマ扱いしない。
    func testNormalPhotoResolutionsAreNotPanorama() {
        let normals = [
            (12288, 8192),  // L3D-100c  3:2
            (8192, 6144),   // FC9287    4:3
            (8064, 6048),   // FC9284    4:3
        ]
        for (w, h) in normals {
            XCTAssertNil(
                DJIPanorama.classify(width: w, height: h, hasGPanoProjection: false),
                "\(w)x\(h) は通常写真"
            )
        }
    }

    /// 他機種の標準解像度（公開カメラ DB より）も通常写真と判定される。
    func testOtherDJIModelResolutionsAreNotPanorama() {
        let normals = [
            (5280, 3956),   // Mavic 3 Hasselblad（4:3 から 0.1% ずれ）
            (4056, 3040),   // Zenmuse H20T（同上）
            (5472, 3648),   // Mavic 2 Pro  3:2
            (4032, 3024),   // Mini 4 Pro 12MP  4:3
            (8000, 6000),   // Mavic Air 2 48MP  4:3
            (6016, 4008),   // Zenmuse X7  3:2
            (3840, 2160),   // 16:9 静止画モード
        ]
        for (w, h) in normals {
            XCTAssertNil(
                DJIPanorama.classify(width: w, height: h, hasGPanoProjection: false),
                "\(w)x\(h) は通常写真"
            )
        }
    }

    /// 実機で確認したパノラマの解像度が、それぞれ正しい種別になる。
    func testPanoramaResolutions() {
        // Wide（3x3）: 4:3 から 4.2% ずれる
        XCTAssertEqual(DJIPanorama.classify(width: 13600, height: 9792, hasGPanoProjection: false), .wide)
        // 横長パノラマ 4 枚
        XCTAssertEqual(DJIPanorama.classify(width: 12688, height: 2782, hasGPanoProjection: false), .pano)
        XCTAssertEqual(DJIPanorama.classify(width: 10896, height: 3112, hasGPanoProjection: false), .pano)
        XCTAssertEqual(DJIPanorama.classify(width: 15488, height: 4910, hasGPanoProjection: false), .pano)
        XCTAssertEqual(DJIPanorama.classify(width: 19200, height: 4272, hasGPanoProjection: false), .pano)
    }

    /// GPano があれば解像度に関わらず 360。
    func testGPanoWins() {
        XCTAssertEqual(DJIPanorama.classify(width: 14400, height: 7200, hasGPanoProjection: true), .sphere360)
        // GPano が無ければ 2:1 はアスペクト比だけで判定される（閾値 2.5 未満なので wide）。
        XCTAssertEqual(DJIPanorama.classify(width: 14400, height: 7200, hasGPanoProjection: false), .wide)
    }

    // MARK: - 撮影モード（XPKeywords）による判定

    /// 撮影モードが pano なら、アスペクト比が標準的でもパノラマとして扱う。
    /// 任意範囲パノラマがたまたま 4:3 や 3:2 に収まった場合を取りこぼさないため。
    func testPanoramaModeOverridesStandardAspectRatio() {
        // 4:3 ちょうど（アスペクト比だけなら通常写真と判定される）
        XCTAssertEqual(
            DJIPanorama.classify(width: 8000, height: 6000, hasGPanoProjection: false, shootingMode: "pano"),
            .wide
        )
        // 3:2 ちょうど
        XCTAssertEqual(
            DJIPanorama.classify(width: 12000, height: 8000, hasGPanoProjection: false, shootingMode: "pano"),
            .wide
        )
        // モード pano かつ GPano あり → 360
        XCTAssertEqual(
            DJIPanorama.classify(width: 8000, height: 6000, hasGPanoProjection: true, shootingMode: "pano"),
            .sphere360
        )
    }

    /// 別機種が `panorama` のように書く場合に備え、前方一致で見る。
    func testPanoramaModePrefixMatch() {
        XCTAssertEqual(
            DJIPanorama.classify(width: 8000, height: 6000, hasGPanoProjection: false, shootingMode: "panorama"),
            .wide
        )
        XCTAssertEqual(
            DJIPanorama.classify(width: 8000, height: 6000, hasGPanoProjection: false, shootingMode: "PANO"),
            .wide
        )
    }

    /// 撮影モードが読めて pano 以外なら通常写真。比が標準から外れていても分離しない
    /// （トリミング済み JPEG などの誤分離を防ぐ）。
    func testNonPanoramaModeIsNeverSeparated() {
        for mode in ["smart", "single", "hdr", "aeb"] {
            XCTAssertNil(
                DJIPanorama.classify(width: 13600, height: 9792, hasGPanoProjection: false, shootingMode: mode),
                "モード \(mode) は通常写真"
            )
            XCTAssertNil(
                DJIPanorama.classify(width: 12688, height: 2782, hasGPanoProjection: false, shootingMode: mode),
                "モード \(mode) は極端な横長でも通常写真"
            )
        }
    }

    /// 撮影モードが読めない機種ではアスペクト比にフォールバックする。
    func testFallsBackToAspectRatioWhenModeUnavailable() {
        XCTAssertNil(DJIPanorama.classify(width: 8064, height: 6048, hasGPanoProjection: false, shootingMode: nil))
        XCTAssertEqual(
            DJIPanorama.classify(width: 13600, height: 9792, hasGPanoProjection: false, shootingMode: nil),
            .wide
        )
        XCTAssertEqual(
            DJIPanorama.classify(width: 12688, height: 2782, hasGPanoProjection: false, shootingMode: nil),
            .pano
        )
    }

    /// 縦位置・縦パノラマは長辺/短辺で正規化して扱う。
    func testPortraitOrientation() {
        // 縦位置の通常写真（4:3 を縦にしただけ）は通常写真のまま。
        XCTAssertNil(DJIPanorama.classify(width: 6048, height: 8064, hasGPanoProjection: false))
        // 縦パノラマは pano。
        XCTAssertEqual(DJIPanorama.classify(width: 3000, height: 8000, hasGPanoProjection: false), .pano)
    }

    func testInvalidSize() {
        XCTAssertNil(DJIPanorama.classify(width: 0, height: 0, hasGPanoProjection: false))
    }

    /// 標準比から外れていても、最も横長の標準比より正方形寄りならパノラマではない。
    /// パノラマは必ずセンサー比より細長くなるため、下限が無いとトリミング済み写真や
    /// スクリーンショットを掴んで移動・改名してしまう。
    func testSquarishImagesAreNotPanorama() {
        let squarish = [
            (2000, 2000),  // 正方形トリミング  1.00
            (2500, 2000),  // 5:4              1.25
            (1600, 1200),  // 4:3              1.333（標準比そのもの）
            (3000, 2000),  // 3:2              1.50（標準比そのもの）
            (2000, 2000),  // 縦横同値
            (1200, 1600),  // 縦位置 4:3
        ]
        for (w, h) in squarish {
            XCTAssertNil(
                DJIPanorama.classify(width: w, height: h, hasGPanoProjection: false),
                "\(w)x\(h) はパノラマではない"
            )
        }
    }

    /// フォールバック判定の既知の限界。標準比の「間」に落ちる比は弾けない。
    /// 実機の Wide が 4:3 のすぐ上（1.389）にあるため、下限をこれ以上上げられないことによる。
    /// 撮影モードが読める DJI 機では起きない（モードが優先されるため）。
    func testKnownLimitationOfAspectFallback() {
        // 16:10 = 1.60。パノラマではないが、モード情報が無ければ区別できない。
        XCTAssertEqual(DJIPanorama.classify(width: 2560, height: 1600, hasGPanoProjection: false), .wide)
        // モードが読めれば正しく通常写真になる。
        XCTAssertNil(
            DJIPanorama.classify(width: 2560, height: 1600, hasGPanoProjection: false, shootingMode: "single")
        )
    }

    /// 下限を入れても、実機の Wide（4:3 から 4.2% 細長い）は取りこぼさない。
    func testLowerBoundStillCatchesRealWide() {
        XCTAssertEqual(DJIPanorama.classify(width: 13600, height: 9792, hasGPanoProjection: false), .wide)
    }

    /// 撮影モードが pano なら、正方形でも分離する（撮影機の申告を優先する）。
    func testSquareIsPanoramaWhenModeSaysSo() {
        XCTAssertEqual(
            DJIPanorama.classify(width: 2000, height: 2000, hasGPanoProjection: false, shootingMode: "pano"),
            .wide
        )
    }

    /// XPKeywords に複数キーワードが並ぶ機種に備える。
    func testCompoundShootingMode() {
        XCTAssertEqual(DJIPanorama.isPanoramaMode("single;pano"), true)
        XCTAssertEqual(DJIPanorama.isPanoramaMode("pano,hdr"), true)
        XCTAssertEqual(DJIPanorama.isPanoramaMode("hdr; panorama"), true)
        XCTAssertEqual(DJIPanorama.isPanoramaMode("single;smart"), false)
        XCTAssertNil(DJIPanorama.isPanoramaMode(nil))
    }

    // MARK: - リネーム

    func testNormalizedName() {
        let cases: [(String, DJIPanorama.Kind, String)] = [
            // サフィックス欠落を補う
            ("DJI_20260812173058_0180_D.JPG",     .sphere360, "DJI_20260812173058_0180_D360.JPG"),
            ("DJI_20260812184713_0197_D.JPG",     .wide,      "DJI_20260812184713_0197_DWide.JPG"),
            // 表記揺れを正す
            ("DJI_20260810123500_0019_DWIDE.JPG", .wide,      "DJI_20260810123500_0019_DWide.JPG"),
            ("DJI_20260811161253_0081_DWIde.JPG", .wide,      "DJI_20260811161253_0081_DWide.JPG"),
            // 誤ラベルを正す（実機にあった事例）
            ("DJI_20260812110337_0109_DWide.JPG", .sphere360, "DJI_20260812110337_0109_D360.JPG"),
            // 既に正しいものは変わらない
            ("DJI_20260810123057_0012_D360.JPG",  .sphere360, "DJI_20260810123057_0012_D360.JPG"),
            // サフィックスが無い場合はそのまま付ける
            ("DJI_20260811142209_0042.JPG",       .wide,      "DJI_20260811142209_0042_DWide.JPG"),
            // DJI 以外の命名でも壊さない
            ("IMG_1234.JPG",                      .pano,      "IMG_1234_DPano.JPG"),
            // _D で始まる無関係な語は剥がさない
            ("holiday_Denmark.JPG",               .wide,      "holiday_Denmark_DWide.JPG"),
        ]
        for (input, kind, expected) in cases {
            let url = URL(fileURLWithPath: "/tmp/\(input)")
            XCTAssertEqual(DJIPanorama.normalizedName(for: url, kind: kind), expected, "入力: \(input)")
        }
    }

    // MARK: - 分離（実ファイル）

    /// 指定サイズの JPEG を実際に書き出す。ImageIO でヘッダを読ませるため。
    private func writeJPEG(_ name: String, width: Int, height: Int) throws {
        let bytesPerRow = width * 4
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let image = ctx.makeImage() else {
            throw XCTSkip("CGContext を作れませんでした")
        }
        let url = tmp.appendingPathComponent(name)
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw XCTSkip("CGImageDestination を作れませんでした")
        }
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func exists(_ relativePath: String) -> Bool {
        fm.fileExists(atPath: tmp.appendingPathComponent(relativePath).path)
    }

    /// パノラマだけが PANO/ へ移動し、通常写真は残る。名前も正規化される。
    func testSeparateMovesOnlyPanoramas() throws {
        // 通常写真（4:3 と 3:2）
        try writeJPEG("DJI_20260810122746_0003_D.JPG", width: 1200, height: 800)   // 3:2
        try writeJPEG("DJI_20260810122751_0004_D.JPG", width: 1600, height: 1200)  // 4:3
        // Wide（4:3 から外れる）
        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)  // 1.389
        // 横長パノラマ
        try writeJPEG("DJI_20260813194707_0236_D.JPG", width: 3172, height: 695)   // 4.56
        // 対象外の拡張子は触らない
        try Data().write(to: tmp.appendingPathComponent("note.txt"))

        let result = try DJIPanorama.separate(folderPath: tmp)

        XCTAssertEqual(result.moved, 2)
        XCTAssertEqual(result.count(.wide), 1)
        XCTAssertEqual(result.count(.pano), 1)
        XCTAssertEqual(result.kept, 2)

        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_DWide.JPG"))
        XCTAssertTrue(exists("PANOJPEG/DJI_20260813194707_0236_DPano.JPG"))
        XCTAssertTrue(exists("DJI_20260810122746_0003_D.JPG"), "通常写真は残る")
        XCTAssertTrue(exists("DJI_20260810122751_0004_D.JPG"), "通常写真は残る")
        XCTAssertTrue(exists("note.txt"), "JPEG 以外は触らない")
    }

    /// rename: false なら名前を変えずに移動するだけ。
    func testSeparateWithoutRename() throws {
        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)

        let result = try DJIPanorama.separate(folderPath: tmp, rename: false)

        XCTAssertEqual(result.moved, 1)
        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_D.JPG"))
    }

    /// パノラマが 1 枚も無ければ PANO/ を作らない。
    func testNoPanoramaLeavesNoFolder() throws {
        try writeJPEG("DJI_20260810122746_0003_D.JPG", width: 1200, height: 800)

        let result = try DJIPanorama.separate(folderPath: tmp)

        XCTAssertEqual(result.moved, 0)
        XCTAssertEqual(result.kept, 1)
        XCTAssertFalse(exists("PANOJPEG"), "空の PANOJPEG/ は作らない")
    }

    /// 同名が既にあっても上書きせず連番で退避する。
    func testNoOverwrite() throws {
        let panoDir = tmp.appendingPathComponent(DJIPanorama.folderName)
        try fm.createDirectory(at: panoDir, withIntermediateDirectories: true)
        try Data("既存".utf8).write(to: panoDir.appendingPathComponent("DJI_20260812184713_0197_DWide.JPG"))

        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)
        let result = try DJIPanorama.separate(folderPath: tmp)

        XCTAssertEqual(result.moved, 1)
        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_DWide_1.JPG"), "既存を避けて連番で退避")
        XCTAssertEqual(
            try Data(contentsOf: panoDir.appendingPathComponent("DJI_20260812184713_0197_DWide.JPG")),
            Data("既存".utf8),
            "既存ファイルは書き換わらない"
        )
    }

    /// 移動先を明示すると、走査対象の外へ出せる（種類別仕分けが JPG/ の中を走査して
    /// 親直下の PANOJPEG/ へ移すのに使う）。
    func testSeparateToExplicitDestination() throws {
        let jpgDir = tmp.appendingPathComponent("JPG")
        try fm.createDirectory(at: jpgDir, withIntermediateDirectories: true)
        // JPG/ の中に写真を置く
        let saved = tmp!
        tmp = jpgDir
        try writeJPEG("DJI_20260810122746_0003_D.JPG", width: 1200, height: 800)
        try writeJPEG("DJI_20260812184713_0197_D.JPG", width: 1700, height: 1224)
        tmp = saved

        let dest = tmp.appendingPathComponent(DJIPanorama.folderName)
        let r = try DJIPanorama.separate(folderPath: jpgDir, destination: dest)

        XCTAssertEqual(r.moved, 1)
        XCTAssertTrue(exists("PANOJPEG/DJI_20260812184713_0197_DWide.JPG"), "JPG/ の外へ出る")
        XCTAssertFalse(exists("JPG/PANOJPEG"), "JPG/ の中には作らない")
        XCTAssertTrue(exists("JPG/DJI_20260810122746_0003_D.JPG"), "通常写真は JPG/ に残る")
    }

    func testFolderNotFound() {
        let missing = tmp.appendingPathComponent("ここには無い")
        XCTAssertThrowsError(try DJIPanorama.separate(folderPath: missing)) { error in
            XCTAssertEqual(error as? DJIPanorama.SeparateError, .folderNotFound(missing))
        }
    }

    // MARK: - 実ファイル経路（メタデータ読み取りと判定の結線）

    /// `classify(imageAt:)` が Exif の撮影モードを実際に参照していることを固定する。
    /// 純粋関数と ExifReader は個別にテストされているが、両者を繋ぐ結線が外れると
    /// 主判定がアスペクト比だけに落ちるので、そこを検出できるようにしておく。
    func testClassifyReadsShootingModeFromFile() throws {
        // 4:3 ちょうど（アスペクト比だけなら通常写真と判定される）の JPEG に
        // XPKeywords = pano を持つ APP1 を差し込む。
        try writeJPEGWithShootingMode("square.jpg", width: 800, height: 600, mode: "pano")
        let url = tmp.appendingPathComponent("square.jpg")

        XCTAssertEqual(DJIPanorama.shootingMode(of: url), "pano", "Exif から撮影モードを読めること")
        XCTAssertEqual(
            DJIPanorama.classify(imageAt: url), .wide,
            "アスペクト比が標準でも、撮影モードが pano なら分離対象になること"
        )

        try writeJPEGWithShootingMode("normal.jpg", width: 800, height: 600, mode: "smart")
        let normal = tmp.appendingPathComponent("normal.jpg")
        XCTAssertEqual(DJIPanorama.shootingMode(of: normal), "smart")
        XCTAssertNil(DJIPanorama.classify(imageAt: normal))
    }

    /// `separate` も撮影モードを見て動くこと（UI が通る経路でも結線が生きているか）。
    func testSeparateUsesShootingMode() throws {
        try writeJPEGWithShootingMode("pano.jpg", width: 800, height: 600, mode: "pano")
        try writeJPEGWithShootingMode("normal.jpg", width: 800, height: 600, mode: "smart")

        let r = try DJIPanorama.separate(folderPath: tmp)

        XCTAssertEqual(r.moved, 1)
        XCTAssertEqual(r.kept, 1)
        XCTAssertTrue(exists("PANOJPEG/pano_DWide.jpg"))
        XCTAssertTrue(exists("normal.jpg"))
    }

    /// CGImageDestination が書いた JPEG の SOI 直後に、XPKeywords だけを持つ
    /// Exif APP1 を差し込む。ImageIO は XPKeywords を書けないため手組みする。
    private func writeJPEGWithShootingMode(_ name: String, width: Int, height: Int, mode: String) throws {
        try writeJPEG(name, width: width, height: height)
        let url = tmp.appendingPathComponent(name)
        var bytes = [UInt8](try Data(contentsOf: url))
        guard bytes.count > 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
            throw XCTSkip("JPEG の SOI が見つかりませんでした")
        }
        bytes.insert(contentsOf: exifAPP1(xpKeywords: mode), at: 2)
        try Data(bytes).write(to: url)
    }

    /// XPKeywords 1 件だけを含む Exif APP1 セグメント（リトルエンディアン）。
    private func exifAPP1(xpKeywords: String) -> [UInt8] {
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func u32(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        var value: [UInt8] = []
        for unit in Array(xpKeywords.utf16) {
            value.append(UInt8(unit & 0xFF))
            value.append(UInt8(unit >> 8))
        }
        value += [0x00, 0x00]  // NUL 終端

        var tiff: [UInt8] = [0x49, 0x49]      // "II"
        tiff += u16(42)
        tiff += u32(8)                        // IFD0 オフセット
        tiff += u16(1)                        // エントリ 1 件
        tiff += u16(0x9C9E)                   // XPKeywords
        tiff += u16(1)                        // BYTE
        tiff += u32(UInt32(value.count))
        tiff += u32(26)                       // 値のオフセット（IFD 直後）
        tiff += u32(0)                        // 次の IFD 無し
        tiff += value

        let payload: [UInt8] = Array("Exif".utf8) + [0x00, 0x00] + tiff
        let length = payload.count + 2
        return [0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }

    // MARK: - GPano 検出

    func testGPanoDetection() throws {
        let withTag = tmp.appendingPathComponent("with.jpg")
        var data = Data(repeating: 0xAB, count: 5000)
        data.append(Data(#"<rdf:Description GPano:ProjectionType="equirectangular"/>"#.utf8))
        try data.write(to: withTag)
        XCTAssertTrue(DJIPanorama.hasGPanoProjection(withTag))

        let without = tmp.appendingPathComponent("without.jpg")
        try Data(repeating: 0xAB, count: 5000).write(to: without)
        XCTAssertFalse(DJIPanorama.hasGPanoProjection(without))

        // 読み取り上限より後ろにあるタグは見ない（巨大ファイルを全読みしないための割り切り）。
        XCTAssertFalse(DJIPanorama.hasGPanoProjection(withTag, byteLimit: 100))
    }
}
