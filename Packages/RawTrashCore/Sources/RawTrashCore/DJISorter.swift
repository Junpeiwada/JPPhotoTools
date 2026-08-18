import Foundation

/// DJI ドローンの SD カードから取り込んだフォルダを、種類ごとのサブフォルダへ仕分ける。
///
/// SD カードの `DCIM/DJI_001/` は動画・字幕・写真・RAW・低解像度プロキシ・飛行ログが
/// 1 フォルダに同居している（実機で 1163 ファイル / 268GB）。これを扱いやすい単位へ分ける。
///
/// ```
/// 対象フォルダ/
///   ├─ MOV/       .MP4 + .SRT（字幕は動画と対で扱うので同居させる）
///   ├─ JPG/       通常写真
///   ├─ PANOJPEG/  パノラマ（DJIPanorama が判定・改名して分離）
///   ├─ DNG/       .DNG
///   ├─ LRF/       低解像度プロキシ
///   └─ HTML/      飛行記録
/// ```
///
/// 対象フォルダ**直下のみ**を見る（再帰なし）。`PANORAMA/` や `MISC/` のような
/// サブフォルダ、および未知の拡張子には触れない。該当ファイルが 0 件の種類は
/// フォルダを作らない。
///
/// `RawTrash`（一般カメラ向けの RAW/JPG ペア仕分け）とは別物。あちらは同名 JPG の有無で
/// 孤立 RAW を退避するのが目的で、こちらは種類別の整理が目的。
public enum DJISorter {

    // MARK: - 対象拡張子（比較は小文字化して行う）

    /// 動画と字幕。DJI は `.MP4` と同名の `.SRT`（飛行データ字幕）を対で書き出す。
    public static let movExtensions: Set<String> = ["mp4", "mov", "srt"]
    /// DJI の RAW。
    public static let dngExtensions: Set<String> = ["dng"]
    /// 低解像度プロキシ（LightRoom Fast / 送信機プレビュー用）。
    public static let lrfExtensions: Set<String> = ["lrf"]
    /// 飛行記録。
    public static let htmlExtensions: Set<String> = ["html", "htm"]

    // MARK: - 結果

    public struct SortResult: Equatable, Sendable {
        public let mov: Int
        /// 今回 `JPG/` へ移した通常写真の枚数（パノラマは含まない）。
        /// パノラマ分離のみモードでは「その場に残した通常写真」の枚数。
        /// いずれも**今回処理した分だけ**を数える（`JPG/` に元からあった写真は含めない）。
        public let jpg: Int
        /// パノラマ分離の内訳。
        public let pano: DJIPanorama.SeparateResult
        public let dng: Int
        public let lrf: Int
        public let html: Int
        /// 直下に JPG しか無く、パノラマ分離だけを行ったかどうか。
        public let panoramaOnly: Bool
        /// 移動に失敗したファイルと理由（パノラマ分離での失敗も合流させる）。
        public let failures: [DJIPanorama.Failure]

        public var total: Int { mov + jpg + pano.moved + dng + lrf + html }

        public init(
            mov: Int, jpg: Int, pano: DJIPanorama.SeparateResult,
            dng: Int, lrf: Int, html: Int, panoramaOnly: Bool,
            failures: [DJIPanorama.Failure] = []
        ) {
            self.mov = mov
            self.jpg = jpg
            self.pano = pano
            self.dng = dng
            self.lrf = lrf
            self.html = html
            self.panoramaOnly = panoramaOnly
            self.failures = failures
        }
    }

    /// 実行前に「何が何件動くか」を示すための集計。移動は一切しない。
    ///
    /// この機能は拡張子だけで振り分けるため、DJI 以外のフォルダを渡されても黙って動いてしまう。
    /// 実行前に件数を確かめられるようにして、取り返しのつかない移動の前に一呼吸置く。
    public struct Preview: Equatable, Sendable {
        public let mov: Int
        public let jpg: Int
        public let dng: Int
        public let lrf: Int
        public let html: Int
        /// 直下に JPG しか無く、パノラマ分離だけになる見込みかどうか。
        public let panoramaOnly: Bool

        /// 移動対象になりうるファイルの総数。
        public var total: Int { mov + jpg + dng + lrf + html }
        /// 動かすものが何も無い状態。
        public var isEmpty: Bool { total == 0 }

        public init(mov: Int, jpg: Int, dng: Int, lrf: Int, html: Int, panoramaOnly: Bool) {
            self.mov = mov
            self.jpg = jpg
            self.dng = dng
            self.lrf = lrf
            self.html = html
            self.panoramaOnly = panoramaOnly
        }
    }

    public enum SortError: Error, LocalizedError, Equatable {
        case folderNotFound(URL)

        public var errorDescription: String? {
            switch self {
            case .folderNotFound(let url):
                return "フォルダが存在しません: \(url.path)"
            }
        }
    }

    // MARK: - 事前集計

    /// 対象フォルダ直下を数えるだけで、ファイルは動かさない。
    ///
    /// パノラマの枚数は画像を 1 枚ずつ読まないと分からず、事前集計にそのコストを
    /// 掛けるのは割に合わないため、ここでは JPEG の総数だけを返す。
    public static func preview(
        folderPath folder: URL,
        fileManager fm: FileManager = .default
    ) throws -> Preview {
        guard FileMover.directoryExists(folder, fm: fm) else {
            throw SortError.folderNotFound(folder)
        }
        let files = try FileMover.regularFiles(in: folder, fm: fm)
        func countOf(_ extensions: Set<String>) -> Int {
            files.filter { extensions.contains($0.pathExtension.lowercased()) }.count
        }
        let mov = countOf(movExtensions)
        let dng = countOf(dngExtensions)
        let lrf = countOf(lrfExtensions)
        let html = countOf(htmlExtensions)
        let jpg = countOf(RawTrash.jpgExtensions)
        return Preview(
            mov: mov, jpg: jpg, dng: dng, lrf: lrf, html: html,
            panoramaOnly: mov == 0 && dng == 0 && lrf == 0 && html == 0
        )
    }

    // MARK: - 仕分け

    /// 対象フォルダ直下の DJI ファイルを種類別サブフォルダへ移動する。
    ///
    /// 直下に JPG 以外の DJI ファイル（動画・RAW・プロキシ・飛行記録）が 1 つも無い場合は、
    /// すでに仕分け済みの `JPG/` フォルダを直接渡されたものとみなし、写真は動かさずに
    /// パノラマ分離だけを行う。そうしないと `JPG/` の中にさらに `JPG/` を作ってしまう。
    @discardableResult
    public static func sort(
        folderPath folder: URL,
        fileManager fm: FileManager = .default
    ) throws -> SortResult {
        guard FileMover.directoryExists(folder, fm: fm) else {
            throw SortError.folderNotFound(folder)
        }

        let files = try FileMover.regularFiles(in: folder, fm: fm)
        func matching(_ extensions: Set<String>) -> [URL] {
            files.filter { extensions.contains($0.pathExtension.lowercased()) }
        }

        let movs = matching(movExtensions)
        let dngs = matching(dngExtensions)
        let lrfs = matching(lrfExtensions)
        let htmls = matching(htmlExtensions)
        let jpgs = matching(RawTrash.jpgExtensions)

        // --- パノラマ分離のみモード ---
        if movs.isEmpty, dngs.isEmpty, lrfs.isEmpty, htmls.isEmpty {
            let pano = try DJIPanorama.separate(folderPath: folder, fileManager: fm)
            return SortResult(
                mov: 0, jpg: pano.kept, pano: pano,
                dng: 0, lrf: 0, html: 0, panoramaOnly: true,
                failures: pano.failures
            )
        }

        // --- フル仕分け ---
        var failures: [DJIPanorama.Failure] = []
        let movResult = try move(movs, into: "MOV", under: folder, fm: fm)
        let dngResult = try move(dngs, into: "DNG", under: folder, fm: fm)
        let lrfResult = try move(lrfs, into: "LRF", under: folder, fm: fm)
        let htmlResult = try move(htmls, into: "HTML", under: folder, fm: fm)
        failures += movResult.failures + dngResult.failures + lrfResult.failures + htmlResult.failures

        // 写真はいったん JPG/ へ集めてから、その中のパノラマを PANOJPEG/ へ移す。
        // PANOJPEG/ は JPG/ の中ではなく同じ階層に置くので、走査対象（JPG/）と移動先
        // （親直下の PANOJPEG/）が別になる。同一ボリューム内の移動は rename で済むため、
        // 2 段階でも実質のコストは無い。
        let jpgDir = folder.appendingPathComponent("JPG")
        let jpgResult = try move(jpgs, into: "JPG", under: folder, fm: fm)
        failures += jpgResult.failures

        // 今回移した写真だけを数えたいので、パノラマ分離の kept（JPG/ 全体の残数）ではなく
        // 「今回 JPG/ へ移せた枚数 − そこから PANOJPEG/ へ抜けた枚数」で求める。
        // JPG/ に元から写真があった場合に件数が混ざるのを防ぐ。
        let pano: DJIPanorama.SeparateResult
        if jpgResult.moved == 0 {
            pano = DJIPanorama.SeparateResult(counts: [:], kept: 0)
        } else {
            pano = try DJIPanorama.separate(
                folderPath: jpgDir,
                destination: folder.appendingPathComponent(DJIPanorama.folderName),
                fileManager: fm
            )
            failures += pano.failures
        }

        return SortResult(
            mov: movResult.moved,
            jpg: max(0, jpgResult.moved - pano.moved),
            pano: pano,
            dng: dngResult.moved,
            lrf: lrfResult.moved,
            html: htmlResult.moved,
            panoramaOnly: false,
            failures: failures
        )
    }

    /// 0 件なら何もしない（空フォルダを作らない）。
    ///
    /// 1 件の失敗で全体を止めず、移動できた件数と失敗一覧を返す。大量のファイルを扱うため、
    /// 途中で投げると「どこまで移動できたか」が呼び出し元に伝わらなくなる。
    private static func move(
        _ files: [URL], into name: String, under folder: URL, fm: FileManager
    ) throws -> (moved: Int, failures: [DJIPanorama.Failure]) {
        guard !files.isEmpty else { return (0, []) }
        let dir = folder.appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var moved = 0
        var failures: [DJIPanorama.Failure] = []
        for file in files {
            do {
                try FileMover.move(file, into: dir, fm: fm)
                moved += 1
            } catch {
                failures.append(DJIPanorama.Failure(file: file, reason: error.localizedDescription))
            }
        }
        return (moved, failures)
    }
}
