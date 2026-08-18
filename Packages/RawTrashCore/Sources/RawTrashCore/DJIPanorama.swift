import Foundation
import ImageIO

/// DJI ドローンのパノラマ合成写真を通常写真から分離するロジック。UI 非依存。
///
/// DJI のパノラマ（球体 360 / 広角 3x3 / 任意範囲の横長）は、合成結果の JPEG が
/// 素材写真と同じフォルダに並んで書き出される。これを `PANOJPEG/` サブフォルダへ退避し、
/// 種別が分かるようファイル名のサフィックスを正規化する。
///
/// ## 判定方法
///
/// 実機（Mavic 4 Pro）の写真 295 枚を調べた結果に基づく。**パノラマか否か**と
/// **どの種別か**は別々に決める:
///
/// ### パノラマか否か
///
/// DJI は Exif の `XPKeywords`（TIFF タグ 0x9C9E）に撮影モードを書き込む。実機では
/// 通常写真が `smart` / `single`、パノラマは 3 種すべてが `pano` で、295 枚が完全に分かれた。
/// これを第一の判定に使う。撮影機が申告したモードそのものなので、画像の見た目に依存しない。
///
/// `XPKeywords` を持たない写真（古い DJI 機・他社機）にはアスペクト比で当たる。DJI の静止画は
/// 例外なく 4:3 / 3:2 / 16:9 に収まり（公開カメラ DB Theta-Limited/DroneModels の DJI 55
/// モデルでも同様）、パノラマ合成物はそこから外れる（実測で Wide=1.389、360=2.000、
/// 横長=3.15〜4.56）。ただしこれは消去法なので万能ではない。任意範囲を指定するパノラマ
/// モードで、たまたま標準比に近い範囲を撮られると取りこぼす。だから `XPKeywords` を優先する。
///
/// 機種ごとの解像度テーブルを持つ案は採らなかった。公開 DB は 1 機種 1 解像度しか持たず、
/// 48MP/12MP を切り替えられる機種（Mini 4 Pro など）の片方が欠ける。テーブルに載っていない
/// 解像度で撮った通常写真がパノラマとして誤分離されるため、実害がテーブルの利点を上回る。
///
/// ### 種別（360 / Wide / Pano）
///
/// - **360（球体）** … XMP に `GPano:ProjectionType`（Google Photo Sphere）が書かれる。
///   DJI が球体パノラマにだけ付けるため、これがあれば確定。
/// - **Wide / Pano** … メタデータに差が無く、アスペクト比でしか分けられない。ここを外しても
///   ファイル名のラベルが変わるだけで、`PANO/` への分離自体は正しく行われる。
public enum DJIPanorama {

    // MARK: - 種別

    public enum Kind: String, CaseIterable, Sendable {
        /// 球体パノラマ（equirectangular）。ファイル名サフィックスは `_D360`。
        case sphere360
        /// 広角パノラマ（3x3 など）。サフィックスは `_DWide`。
        case wide
        /// 任意範囲を指定して撮る横長・縦長パノラマ。サフィックスは `_DPano`。
        case pano

        /// 正規化後のファイル名サフィックス（`_` は含まない）。
        public var suffix: String {
            switch self {
            case .sphere360: return "D360"
            case .wide:      return "DWide"
            case .pano:      return "DPano"
            }
        }

        public var displayName: String {
            switch self {
            case .sphere360: return "360"
            case .wide:      return "Wide"
            case .pano:      return "Pano"
            }
        }
    }

    // MARK: - 判定パラメータ

    /// `XPKeywords` がこの語で始まればパノラマとみなす。実機の値は `pano` ちょうどだが、
    /// 別機種が `panorama` のように書く場合に備えて前方一致で見る。
    static let panoramaModeKeyword = "pano"

    /// パノラマの移動先フォルダ名。`JPG` と同じ階層に並べる想定。
    public static let folderName = "PANOJPEG"

    /// DJI の静止画が取りうる標準アスペクト比（長辺 / 短辺）。
    static let standardAspectRatios: [Double] = [4.0 / 3.0, 3.0 / 2.0, 16.0 / 9.0]

    /// 標準比とみなす相対誤差。実機に 4056x3040（4:3 から 0.07% ずれ）のような
    /// 端数を持つ機種があるため少し広く取るが、Wide の 1.389（4:3 から 4.2% ずれ）は
    /// 確実に外れる幅に留める。
    static let aspectTolerance = 0.015

    /// これ以上に細長ければ `.pano`、下回れば `.wide`。実測は Wide=1.389 に対し
    /// 横長パノラマが 3.15 以上で、間に大きな開きがある。
    static let panoAspectThreshold = 2.5

    /// フォールバック判定でパノラマとみなす細長さの下限。
    ///
    /// 標準比のうち最も正方形寄りのもの（4:3 = 1.333）に許容誤差を足した値。パノラマは
    /// 必ずセンサー比より細長くなるので、これより正方形寄りの画像（正方形トリミング・5:4 など）は
    /// パノラマではありえない。実機の Wide は 1.389 でこの下限をわずかに上回るため、
    /// 下限をこれ以上引き上げると本物の Wide を取りこぼす。
    ///
    /// 限界: 標準比の「間」に落ちる比（16:10 = 1.6 など）は下限を超えるので弾けない。
    /// 撮影モード（`XPKeywords`）が読めない画像に限った話であり、読める DJI 機では起きない。
    static var panoramaMinimumRatio: Double { (standardAspectRatios.min() ?? 1) * (1 + aspectTolerance) }

    // MARK: - 結果

    public struct SeparateResult: Equatable, Sendable {
        /// 種別ごとの件数（実際に移動できたものだけ）。
        public let counts: [Kind: Int]
        /// 分離せずフォルダに残した通常写真の枚数。
        public let kept: Int
        /// 移動に失敗したファイルと理由。1 件の失敗で全体を止めず、
        /// 移動できたものは残したまま、失敗を呼び出し元へ伝えるために持つ。
        public let failures: [Failure]
        /// 分離したパノラマの総数。
        public var moved: Int { counts.values.reduce(0, +) }

        public init(counts: [Kind: Int], kept: Int, failures: [Failure] = []) {
            self.counts = counts
            self.kept = kept
            self.failures = failures
        }

        public func count(_ kind: Kind) -> Int { counts[kind] ?? 0 }
    }

    /// 移動できなかったファイル 1 件分。
    public struct Failure: Equatable, Sendable {
        public let file: URL
        public let reason: String

        public init(file: URL, reason: String) {
            self.file = file
            self.reason = reason
        }
    }

    public enum SeparateError: Error, LocalizedError, Equatable {
        case folderNotFound(URL)

        public var errorDescription: String? {
            switch self {
            case .folderNotFound(let url):
                return "フォルダが存在しません: \(url.path)"
            }
        }
    }

    // MARK: - 分離

    /// `folder` 直下の JPEG を走査し、パノラマと判定したものを `PANOJPEG/` へ移動する。
    ///
    /// - Parameters:
    ///   - folder: 走査対象。直下のみ（再帰なし）。
    ///   - destination: 移動先。省略時は `folder` 直下の `PANOJPEG/`。種類別仕分け
    ///                  （`DJISorter`）では写真が `JPG/` に集められた後で走査するため、
    ///                  移動先だけを親フォルダ側の `PANOJPEG/` に向ける。
    ///   - rename: `true` なら `_D360` / `_DWide` / `_DPano` にサフィックスを正規化する。
    ///             DJI は種別サフィックスを付け忘れることがあり（実機で 30 枚中 18 枚が欠落）、
    ///             表記揺れ（`_DWIDE` / `_DWIde`）や誤ラベルも実在したため既定で有効。
    @discardableResult
    public static func separate(
        folderPath folder: URL,
        destination: URL? = nil,
        rename: Bool = true,
        fileManager fm: FileManager = .default
    ) throws -> SeparateResult {
        guard FileMover.directoryExists(folder, fm: fm) else {
            throw SeparateError.folderNotFound(folder)
        }

        let files = try FileMover.regularFiles(in: folder, fm: fm)
            .filter { RawTrash.jpgExtensions.contains($0.pathExtension.lowercased()) }

        // 判定を先に済ませる。移動しながら走査すると対象が変わるため。
        let classified = files.compactMap { url -> (URL, Kind)? in
            guard let kind = classify(imageAt: url) else { return nil }
            return (url, kind)
        }

        guard !classified.isEmpty else {
            return SeparateResult(counts: [:], kept: files.count)
        }

        // 1 枚でもパノラマがある場合にだけ移動先を作る（空フォルダを残さない）。
        let panoDir = destination ?? folder.appendingPathComponent(folderName)
        try fm.createDirectory(at: panoDir, withIntermediateDirectories: true)

        // 1 件の失敗で全体を止めない。大量のファイルを扱うため、途中で投げると
        // 「どこまで移動できたか」が呼び出し元に伝わらなくなる。
        var counts: [Kind: Int] = [:]
        var failures: [Failure] = []
        for (url, kind) in classified {
            let newName = rename ? normalizedName(for: url, kind: kind) : url.lastPathComponent
            do {
                try FileMover.move(url, into: panoDir, as: newName, fm: fm)
                counts[kind, default: 0] += 1
            } catch {
                failures.append(Failure(file: url, reason: error.localizedDescription))
            }
        }

        return SeparateResult(
            counts: counts,
            kept: files.count - classified.count,
            failures: failures
        )
    }

    // MARK: - 判定

    /// 画像 1 枚を判定する。パノラマでなければ `nil`。
    ///
    /// 読み取りに失敗した画像（壊れている・JPEG でない）は `nil` を返して手を出さない。
    /// 判定できないものを動かさないのが安全側。
    public static func classify(imageAt url: URL) -> Kind? {
        guard let size = pixelSize(of: url) else { return nil }
        // GPano の検出はファイル先頭 128KB の読み込みを伴う。撮影モードだけで通常写真と
        // 決まる場合はその I/O が無駄になるため、@autoclosure で必要になるまで遅らせる。
        return classify(
            width: size.width,
            height: size.height,
            hasGPanoProjection: hasGPanoProjection(url),
            shootingMode: shootingMode(of: url)
        )
    }

    /// 判定の本体（純粋関数）。ファイル I/O を伴わないのでテストしやすい。
    ///
    /// - Parameters:
    ///   - shootingMode: Exif `XPKeywords` の値。読めなかった場合は `nil` を渡す。
    ///
    /// アスペクト比は**長辺 / 短辺**に正規化して扱う。縦位置で記録された写真や、
    /// DJI の縦パノラマを取りこぼさないため。
    static func classify(
        width: Int,
        height: Int,
        hasGPanoProjection: @autoclosure () -> Bool,
        shootingMode: String? = nil
    ) -> Kind? {
        guard width > 0, height > 0 else { return nil }
        let ratio = Double(max(width, height)) / Double(min(width, height))

        // --- パノラマか否か ---
        switch isPanoramaMode(shootingMode) {
        case .some(true):
            break  // 撮影機がパノラマと申告している。アスペクト比を問わず分離対象。
        case .some(false):
            // 撮影モードが読めて、それがパノラマでないなら通常写真。GPano も見ない
            // （球体パノラマなら必ず pano モードで撮られているため）。
            return nil
        case .none:
            // モードが読めない機種向けのフォールバック。標準比のいずれかに収まるなら通常写真。
            let isStandard = standardAspectRatios.contains { abs(ratio - $0) / $0 <= aspectTolerance }
            if isStandard { return nil }
            // さらに細長さの下限を要求する。標準比から外れていても、それより正方形寄り
            // （正方形トリミング・5:4 など）はパノラマではありえないため。この下限が無いと、
            // 単に比率が珍しいだけの写真を掴んで移動・改名してしまう。
            guard ratio > panoramaMinimumRatio else { return nil }
        }

        // --- 種別の細分 ---
        // GPano があれば球体パノラマ。DJI はこれを球体にしか付けない。
        if hasGPanoProjection() { return .sphere360 }
        return ratio >= panoAspectThreshold ? .pano : .wide
    }

    /// 撮影モードがパノラマを指しているか。読み取れなかった場合は `nil`。
    ///
    /// 値は実機では `pano` ちょうどだが、`single;pano` のように複数キーワードを
    /// セミコロンやカンマで並べる機種に備えて、区切って各要素の前方一致を見る。
    static func isPanoramaMode(_ shootingMode: String?) -> Bool? {
        guard let shootingMode else { return nil }
        return shootingMode
            .lowercased()
            .split(whereSeparator: { $0 == ";" || $0 == "," })
            .contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(panoramaModeKeyword) }
    }

    // MARK: - メタデータ読み取り

    /// 画像のピクセルサイズ。ImageIO はヘッダだけを読むので巨大な JPEG でも軽い。
    public static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    /// Exif `XPKeywords` に入った撮影モード（`pano` / `smart` / `single` など）。
    /// このタグを持たない機種では `nil`。
    public static func shootingMode(of url: URL) -> String? {
        ExifReader.ifd0String(tag: ExifReader.tagXPKeywords, in: url)
    }

    /// XMP に `GPano:ProjectionType` が書かれているか。
    ///
    /// ImageIO のプロパティ辞書には GPano 名前空間が現れないため、ファイル先頭から
    /// XMP パケットを直接探す。実機では XMP は 40KB 以内に置かれていたので、
    /// 余裕を見て 128KB だけ読む（全体を読むと 1 枚 70MB になり実用に耐えない）。
    static func hasGPanoProjection(_ url: URL, byteLimit: Int = 128 * 1024) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: byteLimit) else { return false }
        // XMP は属性形式（GPano:ProjectionType="equirectangular"）でも要素形式でも
        // このタグ名が現れるため、名前の出現だけを見れば足りる。
        return head.range(of: Data("GPano:ProjectionType".utf8)) != nil
    }

    // MARK: - リネーム

    /// 既知のサフィックス（`_D` と種別付き）を 1 つだけ剥がすためのパターン。
    /// `_D` で始まる任意語を剥がすと `_Delete` のような無関係な語まで落ちるため、
    /// DJI が実際に使う種別だけを列挙する。
    private static let knownSuffixPattern = try! NSRegularExpression(
        pattern: "_D(360|180|WIDE|PANO)?$",
        options: [.caseInsensitive]
    )

    /// 種別に応じた正規化後のファイル名を返す（拡張子は元のまま）。
    ///
    /// 例: `DJI_20260812173058_0180_D.JPG` → `DJI_20260812173058_0180_D360.JPG`
    ///     `DJI_20260810123500_0019_DWIDE.JPG` → `DJI_20260810123500_0019_DWide.JPG`
    static func normalizedName(for url: URL, kind: Kind) -> String {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let range = NSRange(base.startIndex..., in: base)
        let stripped = knownSuffixPattern.stringByReplacingMatches(
            in: base, options: [], range: range, withTemplate: ""
        )
        let name = "\(stripped)_\(kind.suffix)"
        return ext.isEmpty ? name : "\(name).\(ext)"
    }
}
