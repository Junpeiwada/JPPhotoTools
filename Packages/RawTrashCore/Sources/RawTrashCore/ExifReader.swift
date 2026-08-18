import Foundation

/// JPEG の Exif から IFD0 のタグを読む最小限のリーダー。
///
/// `ImageIO` のプロパティ辞書は Exif のごく一部しか公開しておらず、DJI が撮影モードを
/// 書き込む `XPKeywords`（TIFF タグ `0x9C9E`）は取得できない。そのため IFD0 だけを
/// 自前で走査する。SubIFD やメーカーノートには降りない（必要が無く、複雑さだけ増えるため）。
///
/// 巨大な JPEG を全部読まないよう、先頭の一定バイトだけを対象にする。Exif の APP1 は
/// JPEG の先頭付近に置かれる決まりなので、これで取りこぼさない。
enum ExifReader {

    /// Windows XP 系タグ。DJI はここに撮影モード（`pano` / `smart` / `single` など）を書く。
    /// 値は UTF-16LE のバイト列として格納される。
    static let tagXPKeywords: UInt16 = 0x9C9E

    /// IFD0 から指定タグを文字列として読む。見つからなければ `nil`。
    static func ifd0String(tag: UInt16, in url: URL, byteLimit: Int = 128 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: byteLimit) else { return nil }
        return ifd0String(tag: tag, in: [UInt8](data))
    }

    /// バイト列から読む本体。`Data` ではなく `[UInt8]` を扱うのは、`Data` のスライスが
    /// 元データ基準のインデックスを引き継ぎ、0 始まりの前提で書くと添字がずれるため。
    static func ifd0String(tag: UInt16, in bytes: [UInt8]) -> String? {
        guard let exif = exifSegmentRange(in: bytes) else { return nil }
        return readIFD0(tag: tag, bytes: bytes, tiffStart: exif)
    }

    // MARK: - JPEG セグメント走査

    /// Exif の APP1 セグメント内の TIFF ヘッダ開始位置を返す。
    ///
    /// APP1 は XMP にも使われるため、`Exif\0\0` で始まるものだけを拾う。
    private static func exifSegmentRange(in bytes: [UInt8]) -> Int? {
        // SOI
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }

        var i = 2
        while i + 4 <= bytes.count {
            guard bytes[i] == 0xFF else { return nil }  // マーカー境界が壊れている
            // マーカーの前に 0xFF のフィルバイトが並ぶことが規格上許されている。
            // 読み飛ばさないと 0xFF をマーカー種別と誤読して長さを取り違える。
            while i + 4 <= bytes.count, bytes[i + 1] == 0xFF { i += 1 }
            guard i + 4 <= bytes.count else { return nil }
            let marker = bytes[i + 1]

            // スタンドアロンマーカー（長さフィールドを持たない）
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) {
                i += 2
                continue
            }
            // 画像データ本体に入ったら Exif は無い
            if marker == 0xDA || marker == 0xD9 { return nil }

            let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            guard length >= 2 else { return nil }
            let payload = i + 4
            let payloadEnd = i + 2 + length

            if marker == 0xE1, payload + 6 <= bytes.count,
               bytes[payload] == 0x45, bytes[payload + 1] == 0x78,   // "Ex"
               bytes[payload + 2] == 0x69, bytes[payload + 3] == 0x66, // "if"
               bytes[payload + 4] == 0x00, bytes[payload + 5] == 0x00 {
                return payload + 6  // TIFF ヘッダの先頭
            }
            i = payloadEnd
        }
        return nil
    }

    // MARK: - TIFF / IFD0

    private static func readIFD0(tag wanted: UInt16, bytes: [UInt8], tiffStart: Int) -> String? {
        // TIFF ヘッダ: バイトオーダ(2) + 42(2) + IFD0 オフセット(4)
        guard tiffStart + 8 <= bytes.count else { return nil }
        let littleEndian: Bool
        switch (bytes[tiffStart], bytes[tiffStart + 1]) {
        case (0x49, 0x49): littleEndian = true   // "II"
        case (0x4D, 0x4D): littleEndian = false  // "MM"
        default: return nil
        }
        func u16(_ at: Int) -> UInt16? {
            guard at >= 0, at + 2 <= bytes.count else { return nil }
            return littleEndian
                ? UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
                : UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
        }
        func u32(_ at: Int) -> UInt32? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            let b = (UInt32(bytes[at]), UInt32(bytes[at + 1]), UInt32(bytes[at + 2]), UInt32(bytes[at + 3]))
            return littleEndian
                ? b.0 | b.1 << 8 | b.2 << 16 | b.3 << 24
                : b.0 << 24 | b.1 << 16 | b.2 << 8 | b.3
        }

        guard u16(tiffStart + 2) == 42, let ifd0Offset = u32(tiffStart + 4) else { return nil }
        let ifd0 = tiffStart + Int(ifd0Offset)
        guard let entryCount = u16(ifd0) else { return nil }

        // エントリは 12 バイト固定。タグ(2) + 型(2) + 個数(4) + 値またはオフセット(4)。
        for n in 0..<Int(entryCount) {
            let entry = ifd0 + 2 + n * 12
            guard let tag = u16(entry), tag == wanted,
                  let type = u16(entry + 2), let count = u32(entry + 4)
            else { continue }

            let byteSize = Int(count) * typeSize(type)
            guard byteSize > 0 else { return nil }

            // 4 バイトを超える値は TIFF 先頭からのオフセットで示される。
            let valueStart: Int
            if byteSize <= 4 {
                valueStart = entry + 8
            } else {
                guard let offset = u32(entry + 8) else { return nil }
                valueStart = tiffStart + Int(offset)
            }
            guard valueStart >= 0, valueStart + byteSize <= bytes.count else { return nil }
            let raw = Array(bytes[valueStart..<(valueStart + byteSize)])

            return decode(raw, type: type, littleEndian: littleEndian)
        }
        return nil
    }

    /// TIFF の型 ID に対する 1 要素あたりのバイト数。
    ///
    /// このリーダーは値を**文字列として**取り出すことだけを目的にしているため、
    /// 文字列を運びうる 1 バイト単位の型（BYTE / ASCII / SBYTE / UNDEFINED）だけを扱う。
    /// SHORT や LONG など数値型は 0 を返して読み取り対象から外す。
    private static func typeSize(_ type: UInt16) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1   // BYTE / ASCII / SBYTE / UNDEFINED
        default:         return 0   // 数値型は文字列として意味を持たないため扱わない
        }
    }

    /// 値を文字列にする。XPKeywords は BYTE 列に UTF-16LE を詰めた形で、
    /// ASCII 型のタグは NUL 終端の ASCII になる。
    private static func decode(_ raw: [UInt8], type: UInt16, littleEndian: Bool) -> String? {
        if type == 2 {
            // ASCII: 末尾の NUL を落とす
            let trimmed = raw.prefix { $0 != 0 }
            return String(decoding: trimmed, as: UTF8.self)
        }
        // BYTE/UNDEFINED: XPKeywords 等の UTF-16LE 文字列
        var units: [UInt16] = []
        units.reserveCapacity(raw.count / 2)
        var i = 0
        while i + 1 < raw.count {
            let unit = UInt16(raw[i]) | UInt16(raw[i + 1]) << 8  // XP 系タグは常に LE
            if unit == 0 { break }  // NUL 終端
            units.append(unit)
            i += 2
        }
        guard !units.isEmpty else { return nil }
        return String(decoding: units, as: UTF16.self)
    }
}
