import XCTest
@testable import RawTrashCore

/// Exif の IFD0 読み取りテスト。実画像に頼らず、最小限の JPEG バイト列を組み立てて検証する。
/// （`CGImageDestination` では XPKeywords を書けないため、手組みが唯一の再現手段になる）
final class ExifReaderTests: XCTestCase {

    // MARK: - テスト用 JPEG の組み立て

    /// IFD0 にタグ 1 つだけを持つ最小の JPEG を作る。
    ///
    /// - Parameters:
    ///   - value: 格納する値のバイト列
    ///   - type: TIFF 型 ID（1 = BYTE, 2 = ASCII）
    ///   - littleEndian: TIFF ヘッダのバイトオーダ
    private func makeJPEG(
        tag: UInt16,
        value: [UInt8],
        type: UInt16 = 1,
        littleEndian: Bool = true
    ) -> [UInt8] {
        func u16(_ v: UInt16) -> [UInt8] {
            littleEndian ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)]
        }
        func u32(_ v: UInt32) -> [UInt8] {
            let b = [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
            return littleEndian ? b : b.reversed()
        }

        // TIFF ブロックを組む（オフセットは TIFF 先頭からの相対）
        var tiff: [UInt8] = littleEndian ? [0x49, 0x49] : [0x4D, 0x4D]
        tiff += u16(42)
        tiff += u32(8)          // IFD0 は TIFF 先頭 +8
        tiff += u16(1)          // エントリ 1 件

        let inlineFits = value.count <= 4
        // エントリ: タグ(2) 型(2) 個数(4) 値/オフセット(4)
        tiff += u16(tag)
        tiff += u16(type)
        tiff += u32(UInt32(value.count))
        // IFD0(8) + 個数(2) + エントリ(12) + 次IFDオフセット(4) = 26 の直後に値を置く
        let valueOffset: UInt32 = 26
        tiff += inlineFits ? (value + [UInt8](repeating: 0, count: 4 - value.count)) : u32(valueOffset)
        tiff += u32(0)          // 次の IFD 無し
        if !inlineFits { tiff += value }

        // APP1: マーカー(2) 長さ(2) "Exif\0\0"(6) TIFF
        let app1Payload: [UInt8] = Array("Exif".utf8) + [0x00, 0x00] + tiff
        let app1Length = app1Payload.count + 2
        var jpeg: [UInt8] = [0xFF, 0xD8]                              // SOI
        jpeg += [0xFF, 0xE1, UInt8(app1Length >> 8), UInt8(app1Length & 0xFF)]
        jpeg += app1Payload
        jpeg += [0xFF, 0xD9]                                          // EOI
        return jpeg
    }

    /// UTF-16LE + NUL 終端（XPKeywords の格納形式）
    private func utf16LE(_ s: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for unit in Array(s.utf16) {
            bytes.append(UInt8(unit & 0xFF))
            bytes.append(UInt8(unit >> 8))
        }
        bytes += [0x00, 0x00]
        return bytes
    }

    // MARK: - 正常系

    func testReadsXPKeywords() {
        for mode in ["pano", "smart", "single"] {
            let jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE(mode))
            XCTAssertEqual(
                ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg), mode,
                "モード \(mode) を読めること"
            )
        }
    }

    /// ビッグエンディアン（"MM"）の TIFF でも読める。XP 系タグの値自体は常に UTF-16LE。
    func testBigEndianTIFF() {
        let jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE("pano"), littleEndian: false)
        XCTAssertEqual(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg), "pano")
    }

    /// 4 バイト以内に収まる値はオフセットではなくエントリ内に直接入る。
    func testInlineValue() {
        // "a" は UTF-16LE + NUL 終端で 4 バイト
        let jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE("a"))
        XCTAssertEqual(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg), "a")
    }

    /// ASCII 型（type 2）のタグも読める。
    func testASCIIType() {
        let value = Array("default".utf8) + [0x00]
        let jpeg = makeJPEG(tag: 0x010E, value: value, type: 2)  // ImageDescription
        XCTAssertEqual(ExifReader.ifd0String(tag: 0x010E, in: jpeg), "default")
    }

    /// マーカーの前に 0xFF のフィルバイトが並んでいても読める（規格上許されている）。
    func testFillBytesBeforeMarker() {
        var jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE("pano"))
        jpeg.insert(contentsOf: [0xFF, 0xFF, 0xFF], at: 2)  // SOI の直後に詰める
        XCTAssertEqual(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg), "pano")
    }

    /// 数値型（SHORT/LONG）のタグは文字列として読まない。
    func testNumericTypesAreIgnored() {
        let jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: [0x01, 0x02], type: 3)  // SHORT
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg))
    }

    // MARK: - 異常系（壊れた入力でクラッシュせず nil を返す）

    func testMissingTagReturnsNil() {
        let jpeg = makeJPEG(tag: 0x010E, value: Array("x".utf8) + [0], type: 2)
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg))
    }

    func testNotAJPEG() {
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: [0x00, 0x01, 0x02, 0x03]))
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: []))
    }

    /// Exif ではない APP1（XMP など）しか無い JPEG。
    func testAPP1WithoutExifHeader() {
        let payload: [UInt8] = Array("http://ns.adobe.com/xap/1.0/".utf8) + [0x00]
        let length = payload.count + 2
        var jpeg: [UInt8] = [0xFF, 0xD8]
        jpeg += [0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)]
        jpeg += payload
        jpeg += [0xFF, 0xD9]
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg))
    }

    /// 途中で切れたファイル（読み取り上限に引っかかった場合に相当）。
    func testTruncatedData() {
        let full = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE("pano"))
        for cut in [4, 8, 16, 24, full.count - 4] where cut < full.count {
            XCTAssertNil(
                ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: Array(full.prefix(cut))),
                "\(cut) バイトで切れた入力"
            )
        }
    }

    /// 値のオフセットがファイル外を指す壊れた Exif。
    func testOutOfRangeOffset() {
        var jpeg = makeJPEG(tag: ExifReader.tagXPKeywords, value: utf16LE("pano"))
        // エントリの値フィールド（SOI 2 + マーカー 4 + "Exif\0\0" 6 + TIFF 内 18 = 30 バイト目）を
        // 巨大なオフセットへ書き換える
        let valueField = 2 + 4 + 6 + 18
        jpeg[valueField] = 0xFF
        jpeg[valueField + 1] = 0xFF
        jpeg[valueField + 2] = 0xFF
        jpeg[valueField + 3] = 0x7F
        XCTAssertNil(ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: jpeg))
    }
}
