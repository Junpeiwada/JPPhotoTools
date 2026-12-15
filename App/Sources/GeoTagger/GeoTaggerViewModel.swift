import Foundation
import SwiftUI
import GeoTaggerCore

/// GeoTagger タブの状態と操作。元 Electron 版 `app.ts` の状態遷移をそのまま踏襲する。
///
/// 設定（フォルダ・TZ・しきい値）は `UserDefaults` を `geoTagger` プレフィックスで直接読み書きする。
/// ViewModel は ObservableObject のため `@AppStorage` は使えず、ペイン寸法のみ View 側で
/// `@AppStorage` を使う（View 固有の見た目の状態なので自然な置き場所）。
@MainActor
final class GeoTaggerViewModel: ObservableObject {

    // MARK: - 設定キー

    private enum Keys {
        static let photoFolder = "geoTaggerPhotoFolder"
        static let tzMode = "geoTaggerTzMode"
        static let tzOffset = "geoTaggerTzOffset"
        static let overwriteGps = "geoTaggerOverwriteGps"
        static let maxTimeDiff = "geoTaggerMaxTimeDiff"
        static let gapFill = "geoTaggerGapFill"
        static let gapDist = "geoTaggerGapDist"
    }

    private enum Defaults {
        static let photoFolder = "/Users/junpeiwada/Documents/LightroomOutput"
        static let tzMode = TzMode.auto
        static let tzOffset: Double = -8
        static let overwriteGps = false
        static let maxTimeDiff: TimeInterval = 3600
        static let gapFill = true
        static let gapDist: Double = 50
    }

    // MARK: - 公開状態

    /// (GPX ファイルパス, パース結果) のリスト。追加順を維持する。
    @Published private(set) var loadedGpxFiles: [(url: URL, data: GpxData)] = []
    /// loadedGpxFiles をマージ・時刻ソートしたもの。空なら nil。
    @Published private(set) var mergedGpx: GpxData?

    @Published private(set) var photoFolder: URL?
    @Published private(set) var photoItems: [PhotoItem] = []
    @Published private(set) var matchResults: [MatchResult] = []
    @Published var selection: URL?

    @Published var busy: Bool = false
    /// (完了数, 総数)。0 件時は nil で非表示。
    @Published private(set) var loadProgress: (done: Int, total: Int)?
    /// GPX パース進捗 (完了数, 総数)。nil で非表示。GeoShutter 自動読み込みは数十ファイルに
    /// 及び数十秒かかりうるため、ボタン無効化だけでは「動いている」ことが伝わらない。
    @Published private(set) var gpxLoadProgress: (done: Int, total: Int)?
    @Published private(set) var applyProgress: (done: Int, total: Int, success: Int, failed: Int)?
    @Published private(set) var applySummary: String?
    /// 直近の付与で失敗した写真（ファイル名と理由）。applySummary と同じタイミングで消す。
    @Published private(set) var applyFailures: [ApplyFailure] = []

    /// 付与に失敗した写真 1 件ぶん。理由は書き込み側が返した日本語をそのまま持つ。
    struct ApplyFailure: Identifiable, Equatable, Sendable {
        let id: URL
        let fileName: String
        let reason: String
    }

    // MARK: - 設定（UI から双方向バインドできるよう didSet で永続化 + 再マッチ）

    @Published var tzMode: TzMode {
        didSet {
            guard oldValue != tzMode else { return }
            UserDefaults.standard.set(tzMode.rawValue, forKey: Keys.tzMode)
            runPreview()
        }
    }
    @Published var tzOffsetHours: Double {
        didSet {
            guard oldValue != tzOffsetHours else { return }
            UserDefaults.standard.set(tzOffsetHours, forKey: Keys.tzOffset)
            runPreview()
        }
    }
    @Published var overwriteGps: Bool {
        didSet {
            guard oldValue != overwriteGps else { return }
            UserDefaults.standard.set(overwriteGps, forKey: Keys.overwriteGps)
            runPreview()
        }
    }
    @Published var maxTimeDiff: TimeInterval {
        didSet {
            guard oldValue != maxTimeDiff else { return }
            UserDefaults.standard.set(maxTimeDiff, forKey: Keys.maxTimeDiff)
            runPreview()
        }
    }
    @Published var stationaryGapFill: Bool {
        didSet {
            guard oldValue != stationaryGapFill else { return }
            UserDefaults.standard.set(stationaryGapFill, forKey: Keys.gapFill)
            runPreview()
        }
    }
    @Published var stationaryGapMaxDist: Double {
        didSet {
            guard oldValue != stationaryGapMaxDist else { return }
            UserDefaults.standard.set(stationaryGapMaxDist, forKey: Keys.gapDist)
            runPreview()
        }
    }

    /// TimeZoneResolver は init throws のため、初回付与時に一度だけ生成して使い回す。
    private var timeZoneResolver: TimeZoneResolver?
    /// 一度でも写真フォルダを読み込んだか。初回だけ GPX の自動読み込みを行うための判定に使う。
    private var didLoadFolderOnce = false
    /// 写真フォルダ読み込みの再入ガード。`busy` は Task の中で立つので同期の判定には使えず、
    /// タブ表示直後に複数の発火経路が続けて呼ばれると二重走査になりうる。
    ///
    /// 走査中に来た要求は引数の違いを問わず捨てる。これが安全なのは、フォルダを差し替える
    /// `chooseAndLoadPhotoFolder` の呼び出し元（サイドバーの「選択…」）が `busy` で
    /// 無効化されていて走査中には押せないから。ボタンの無効化を外すなら、ここは破棄では
    /// なく「進行中をキャンセルして差し替える」に変える必要がある。
    @Published private(set) var isLoadingPhotoFolder = false
    /// 付与の実行中。付与中に届いたマッチング結果で「書込済」が「ok」に戻らないよう、
    /// `busy`（GPX 読み込みや走査でも立つ）とは別に持つ。
    private var isApplying = false
    /// 直近の走査時のフォルダ指紋。一致していればタブ復帰時の自動再走査を省く。
    private var lastScanSignature: String?

    // MARK: - 派生値

    var noOffsetCount: Int {
        photoItems.filter { $0.offsetStr == nil }.count
    }

    var okCount: Int {
        matchResults.filter { $0.status == .ok || $0.status == .done }.count
    }

    var warningCount: Int {
        matchResults.filter { $0.status == .warning }.count
    }

    var skipCount: Int {
        matchResults.filter { $0.status == .skip }.count
    }

    var canApply: Bool {
        !busy && !isLoadingPhotoFolder && matchResults.contains { $0.status == .ok }
    }

    var gpxSummaryText: String? {
        guard let mergedGpx, !mergedGpx.points.isEmpty else { return nil }
        return GpxParser.summary(mergedGpx)
    }

    // MARK: - 初期化

    init() {
        let ud = UserDefaults.standard
        let tzModeRaw = ud.string(forKey: Keys.tzMode) ?? Defaults.tzMode.rawValue
        self.tzMode = TzMode(rawValue: tzModeRaw) ?? Defaults.tzMode
        self.tzOffsetHours = ud.object(forKey: Keys.tzOffset) as? Double ?? Defaults.tzOffset
        self.overwriteGps = ud.object(forKey: Keys.overwriteGps) as? Bool ?? Defaults.overwriteGps
        self.maxTimeDiff = ud.object(forKey: Keys.maxTimeDiff) as? TimeInterval ?? Defaults.maxTimeDiff
        self.stationaryGapFill = ud.object(forKey: Keys.gapFill) as? Bool ?? Defaults.gapFill
        self.stationaryGapMaxDist = ud.object(forKey: Keys.gapDist) as? Double ?? Defaults.gapDist

        let folderPath = ud.string(forKey: Keys.photoFolder) ?? Defaults.photoFolder
        self.photoFolder = URL(fileURLWithPath: folderPath)
    }

    /// タブが表示されるたびに呼ぶ。初回は保存済みフォルダを読み込み、2 回目以降
    /// （他タブから戻ってきたとき）は写真フォルダを再走査して最新の状態に追従する。
    ///
    /// GPX の自動読み込みは初回のみ。タブを切り替えるたびに走らせると、ユーザーが
    /// 「クリア」した GPX が勝手に復活してしまうため。
    ///
    /// 付与や GPX 読み込みの実行中は再走査しない。特に付与中の割り込みは、書き込み結果を
    /// 反映する前の `matchResults` を作り直したうえ `busy` を落としてしまい、付与ボタンの
    /// 再有効化（＝同一ファイルへの二重 exiftool 実行）まで招く。実行後の状態を見たい場合は
    /// 「更新」ボタンを使う。
    func onTabAppear() {
        guard !busy, let photoFolder else { return }
        let isFirstLoad = !didLoadFolderOnce
        Task { await loadPhotoFolder(photoFolder, autoLoadGpx: isFirstLoad, skipIfUnchanged: true) }
    }

    private var options: MatchOptions {
        MatchOptions(
            maxTimeDiff: maxTimeDiff,
            overwriteGps: overwriteGps,
            tzMode: tzMode,
            tzOffsetHours: tzOffsetHours,
            stationaryGapFill: stationaryGapFill,
            stationaryGapMaxDist: stationaryGapMaxDist
        )
    }

    // MARK: - GPX 操作

    /// .gpx を追加する。重複パスは無視。パース失敗・空ファイルも無視。
    /// パース（XML ストリーミング、GeoShutter 自動読み込みは数十ファイルに及ぶことがある）は
    /// メインスレッドをブロックしないようバックグラウンドで実行する。
    ///
    /// `XMLParser` の同期パースは async な一時停止点を持たない CPU 拘束処理のため、
    /// `TaskGroup`/`Task.detached` に直接乗せると Swift Concurrency の協調スレッドプール
    /// （コア数で固定サイズ）を専有し、無関係な MainActor の処理まで数秒〜十数秒単位で
    /// 遅延することを実測で確認した（同時実行数をコア数に制限しても軽減はするが解消しない）。
    /// そのため各ファイルのパースは `DispatchQueue.global()`（伸縮可能なスレッドプール）に
    /// 逃がし、`withCheckedContinuation` で async に橋渡しする。
    func addGpxFiles(_ urls: [URL]) {
        let newUrls = urls.filter { url in
            url.pathExtension.lowercased() == "gpx" && !loadedGpxFiles.contains(where: { $0.url == url })
        }
        guard !newUrls.isEmpty else { return }
        Task { await parseAndAppendGpxFiles(newUrls) }
    }

    private func parseAndAppendGpxFiles(_ urls: [URL]) async {
        busy = true
        gpxLoadProgress = (0, urls.count)
        defer {
            busy = false
            gpxLoadProgress = nil
        }

        let parsed = await withTaskGroup(of: (URL, GpxData?).self) { group -> [URL: GpxData] in
            for url in urls {
                group.addTask { (url, await Self.parseGpxOffCooperativePool(url)) }
            }
            var byURL: [URL: GpxData] = [:]
            var done = 0
            for await (url, data) in group {
                if let data {
                    byURL[url] = data
                }
                done += 1
                gpxLoadProgress = (done, urls.count)
            }
            return byURL
        }
        guard !parsed.isEmpty else { return }

        // 追加順を維持するため urls の順で並べ直す（元実装踏襲）
        for url in urls {
            if let data = parsed[url] {
                loadedGpxFiles.append((url, data))
            }
        }
        await recomputeMergedGpxAndPreview()
    }

    /// `XMLParser` の同期パースを `DispatchQueue.global()`（伸縮可能なスレッドプール）上で実行し、
    /// Swift Concurrency の協調スレッドプールを占有しないようにする。QoS は `.utility`
    /// （進捗表示のあるバックグラウンド一括処理向け）にして、OS スケジューラがメインスレッドを
    /// 優先できるようにする。
    private nonisolated static func parseGpxOffCooperativePool(_ url: URL) async -> GpxData? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = try? GpxParser.parse(contentsOf: url)
                continuation.resume(returning: (data?.points.isEmpty == false) ? data : nil)
            }
        }
    }

    func removeGpxFile(_ url: URL) {
        loadedGpxFiles.removeAll { $0.url == url }
        Task { await recomputeMergedGpxAndPreview() }
    }

    func clearGpxFiles() {
        loadedGpxFiles.removeAll()
        mergedGpx = nil
        resetMatchResultsToPending()
    }

    /// GPX マージ（数十万〜百万点規模になりうる）とマッチングをバックグラウンドで実行する。
    private func recomputeMergedGpxAndPreview() async {
        let dataList = loadedGpxFiles.map(\.data)
        guard !dataList.isEmpty else {
            mergedGpx = nil
            resetMatchResultsToPending()
            return
        }

        busy = true
        defer { busy = false }

        let merged = await Task.detached(priority: .userInitiated) {
            GpxParser.merge(dataList)
        }.value
        mergedGpx = merged

        guard !photoItems.isEmpty else { return }
        await runPreviewAsync(gpx: merged)
    }

    private func resetMatchResultsToPending() {
        matchResults = photoItems.map { MatchResult.pending($0) }
    }

    // MARK: - GeoShutter 自動読み込み

    /// GeoShutter フォルダから写真の撮影期間に重なる GPX を自動検出して読み込む。
    func autoLoadGeoShutter() {
        guard !photoItems.isEmpty else { return }
        let utcTimes = photoItems.compactMap(\.datetime)
        let candidateMin: Date
        let candidateMax: Date
        if !utcTimes.isEmpty {
            candidateMin = utcTimes.min()!
            candidateMax = utcTimes.max()!
        } else {
            // offsetStr なしのみの場合は raw 文字列を UTC 近似として使う（元実装と同じフォールバック）
            let rawDates = photoItems.compactMap { photo -> Date? in
                guard !photo.datetimeRaw.isEmpty else { return nil }
                return ExifReader.parseExifDate(photo.datetimeRaw, offsetStr: "+00:00")
            }
            guard !rawDates.isEmpty else { return }
            candidateMin = rawDates.min()!
            candidateMax = rawDates.max()!
        }

        let urls = GeoShutterLocator.candidates(
            photoMinUTC: candidateMin,
            photoMaxUTC: candidateMax,
            in: GeoShutterLocator.defaultFolder
        )
        guard !urls.isEmpty else { return }
        addGpxFiles(urls)
    }

    // MARK: - 写真フォルダ読み込み

    /// フォルダを選び直したときは GPX の自動読み込みを行う（`autoLoadGpx` 既定値 true）。
    /// 別フォルダへの切り替えは「別の撮影分の作業を始める」操作で、タブを行き来しただけの
    /// 再走査とは意味が違うため、`onTabAppear` の「初回のみ」ルールとは意図的に揃えていない。
    func chooseAndLoadPhotoFolder(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: Keys.photoFolder)
        photoFolder = url
        Task { await loadPhotoFolder(url) }
    }

    /// 「更新」ボタン。現在の写真フォルダをもう一度走査し、ファイルの増減・外部での
    /// 書き換えを取り込んで再マッチする。読み込み済みの GPX はそのまま保持する。
    ///
    /// 指紋が同じでも必ず走査し直す。ユーザーが明示的に押した操作なので、何も起きないと
    /// 「効いていない」と受け取られるため。
    func refreshPhotoFolder() {
        guard !busy, let photoFolder else { return }
        Task { await loadPhotoFolder(photoFolder, autoLoadGpx: false) }
    }

    /// 写真フォルダを走査して EXIF を読み、マッチング結果を作り直す。
    ///
    /// - Parameters:
    ///   - autoLoadGpx: GPX が 1 つも読み込まれていないとき GeoShutter から自動検出するか。
    ///     初回読み込みのみ true にする。
    ///   - skipIfUnchanged: 前回の走査からフォルダの中身が変わっていなければ何もしないか。
    ///     タブ復帰時の自動再走査で使う。変化がないのに数百枚の EXIF 読み取りとマッチングを
    ///     やり直すと、結果は同じまま選択行とスクロール位置だけが失われるため。
    func loadPhotoFolder(_ folder: URL, autoLoadGpx: Bool = true, skipIfUnchanged: Bool = false) async {
        guard !isLoadingPhotoFolder else { return }
        isLoadingPhotoFolder = true
        defer { isLoadingPhotoFolder = false }

        // 列挙と指紋計算は読み込みオーバーレイを出す前に済ませる（変化なしのときに
        // オーバーレイが一瞬だけ瞬くのを避ける）。ただしどちらもファイル数ぶんの同期 I/O
        // なので、数千枚やネットワークボリュームでメインスレッドを止めないよう逃がす。
        // ここで await を挟んでも、再入は isLoadingPhotoFolder が既に防いでいる。
        let (urls, signature) = await Task.detached(priority: .userInitiated) {
            let urls = ExifReader.listJpegs(in: folder)
            return (urls, ExifReader.folderSignature(of: urls))
        }.value
        if skipIfUnchanged, signature == lastScanSignature { return }

        lastScanSignature = signature
        busy = true
        defer { busy = false }

        // 付与サマリは今回の走査より前の結果を指しているので消す。残すと、再マッチで
        // 「スキップ」に変わった行と「完了：成功 N 件」が同時に出て矛盾する。
        //
        // exiftool は mtime を書き換えるため付与後は必ず指紋が変わる。つまりタブを離れて
        // 戻るだけで再走査が走り、サマリが消えて全行が「スキップ」表示になる。付与直後の
        // 結果を残さないのは意図した割り切り（「全件フル再走査」方針の帰結）。
        // applyFailures も applySummary と同じ理由（古い付与結果を指す）で同時に消す。
        applySummary = nil
        applyFailures = []

        guard !urls.isEmpty else {
            photoItems = []
            matchResults = []
            loadProgress = nil
            return
        }

        loadProgress = (0, urls.count)
        let items = await ExifReader.readPhotos(at: urls) { [weak self] done, total in
            Task { @MainActor in
                self?.loadProgress = (done, total)
            }
        }
        loadProgress = nil

        photoItems = items
        resetMatchResultsToPending()

        // 走査結果が空のままでは「初回」を消費しない。既定フォルダが存在しない環境で
        // 空走査が 1 回走っただけで初回扱いを使い切ると、後から写真を入れてタブに戻っても
        // GeoShutter の自動読み込みが二度と走らなくなる。
        didLoadFolderOnce = true

        if loadedGpxFiles.isEmpty {
            if autoLoadGpx { autoLoadGeoShutter() }
        } else if mergedGpx != nil {
            runPreview()
        }
    }

    // MARK: - プレビュー（マッチング）

    func runPreview() {
        guard let mergedGpx, !photoItems.isEmpty else { return }
        Task { await runPreviewAsync(gpx: mergedGpx) }
    }

    /// マッチング本体（写真数 × GPX 点数）をバックグラウンドで実行する。
    private func runPreviewAsync(gpx: GpxData) async {
        let photos = photoItems
        let opts = options
        let results = await Task.detached(priority: .userInitiated) {
            Matcher.matchAll(gpxPoints: gpx.points, photos: photos, options: opts)
        }.value
        // 付与中に代入すると、反映済みの「書込済」が「ok」に戻りうるので捨てる。
        guard !isApplying else { return }
        matchResults = results
    }

    // MARK: - 付与

    /// 付与の開始。`busy` はここで**同期に**立てる。`Task { await runApply() }` の中で
    /// 立てると、ボタン押下から Task が走り出すまでの隙間で `busy == false` のままになり、
    /// `onTabAppear` の `guard !busy` をすり抜けて再走査が割り込みうる。
    func startApply() {
        guard !busy, !isLoadingPhotoFolder else { return }
        busy = true
        isApplying = true
        Task {
            defer {
                isApplying = false
                busy = false
            }
            await runApply()
        }
    }

    /// GPS/日時タグの書き込み。exiftool の起動・並列化・書き込み後の検証は
    /// `GpsBatchWriter`（GeoTaggerCore）が担い、非同期に結果を 1 枚ずつ通知してくる。
    /// 呼び出しはメインスレッドを塞がない。
    ///
    /// `busy` の管理は呼び出し元の `startApply()` が持つ。
    private func runApply() async {
        let targets = matchResults.filter { $0.status == .ok }
        guard !targets.isEmpty else { return }

        applySummary = nil
        applyFailures = []

        let resolver: TimeZoneResolver?
        if timeZoneResolver == nil {
            resolver = try? TimeZoneResolver()
            timeZoneResolver = resolver
        } else {
            resolver = timeZoneResolver
        }

        var items: [GpsWriteRequest] = []
        for result in targets {
            guard let match = result.match, let utcTime = result.utcTime else { continue }

            let localRewrite: LocalTimeRewrite?
            if !result.photo.datetimeRaw.isEmpty {
                localRewrite = resolver?.resolve(lat: match.point.lat, lon: match.point.lon, utcTime: utcTime)
            } else {
                localRewrite = nil
            }

            let request = GpsWriteRequest(
                url: result.photo.url,
                lat: match.point.lat,
                lon: match.point.lon,
                ele: match.point.ele,
                localRewrite: localRewrite
            )
            items.append(request)
        }

        // match / utcTime が無く書き込み対象から外れた行があっても、成功 + 失敗 = total になるよう
        // 総数は実際に書き込む件数で数える。
        guard !items.isEmpty else { return }
        let total = items.count
        applyProgress = (0, total, 0, 0)

        // matchResults への書き込みを 1 件ごとに @Published へ反映すると、並列化により
        // 同一フレーム内で複数回発火して SwiftUI から
        // "onChange(of: Array<MatchResult>) action tried to update multiple times per frame"
        // という警告が出る（実測で確認済み）。結果はバッファへ溜め、約 0.2 秒ごとにまとめて反映する。
        // onResult は任意のスレッドから呼ばれるため、バッファはロックで守る。
        let buffer = ApplyResultBuffer()
                let flusher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if Task.isCancelled { break }
                self?.flushApplyResults(buffer, items: items, total: total)
            }
        }

        await GpsBatchWriter().write(items) { requestIndex, outcome in
            buffer.append(requestIndex, outcome)
        }

        // 定期反映を止め、その完了を待ってから最後の反映をする。待たないと、止める直前に
        // 走り出した古い反映が完了後の状態を上書きしうる（MainActor 上で直列に実行される）。
        flusher.cancel()
        await flusher.value
        flushApplyResults(buffer, items: items, total: total)

        applySummary = "完了：成功 \(buffer.successCount) 件 / 失敗 \(buffer.failedCount) 件"
        applyProgress = nil
    }

    /// バッファに溜まった結果を matchResults・失敗一覧・進捗へ 1 回でまとめて反映する。
    private func flushApplyResults(
        _ buffer: ApplyResultBuffer,
        items: [GpsWriteRequest],
        total: Int
    ) {
        let (drained, success, failed) = buffer.drain()
        guard !drained.isEmpty else { return }

        // 付与中に一覧が差し替わっても別の写真へ結果が付かないよう、行は URL で引く。
        // 見つからない行は表の更新だけ飛ばす（失敗一覧と件数には入れる）。
        var local = matchResults
        var rowByURL: [URL: Int] = [:]
        for (i, r) in local.enumerated() where rowByURL[r.photo.url] == nil {
            rowByURL[r.photo.url] = i
        }
        var newFailures: [ApplyFailure] = []
        for (requestIndex, outcome) in drained {
            let url = items[requestIndex].url
            let row = rowByURL[url]
            switch outcome {
            case .success:
                if let row {
                    local[row].status = .done
                    local[row].statusLabel = "✓ 書込済"
                }
            case .failure(let reason):
                if let row {
                    local[row].status = .error
                    local[row].statusLabel = "⚠ 書込失敗"
                }
                newFailures.append(ApplyFailure(
                    id: url,
                    fileName: url.lastPathComponent,
                    reason: reason
                ))
            }
        }
        matchResults = local
        if !newFailures.isEmpty { applyFailures += newFailures }
        applyProgress = (success + failed, total, success, failed)
    }
}

/// `GpsBatchWriter` の onResult（任意スレッド）から MainActor の定期反映へ結果を渡すバッファ。
/// 成功・失敗の累計は反映済みかどうかに関係なく全件の合計を持つ。
private final class ApplyResultBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(Int, GpsWriteOutcome)] = []
    private var success = 0
    private var failed = 0

    func append(_ index: Int, _ outcome: GpsWriteOutcome) {
        lock.lock()
        defer { lock.unlock() }
        pending.append((index, outcome))
        if outcome == .success { success += 1 } else { failed += 1 }
    }

    /// 未反映の結果を取り出す。累計も同じ時点の値を返す（進捗と反映済み行を食い違わせない）。
    func drain() -> (results: [(Int, GpsWriteOutcome)], success: Int, failed: Int) {
        lock.lock()
        defer { lock.unlock() }
        let taken = pending
        pending = []
        return (taken, success, failed)
    }

    var successCount: Int { lock.lock(); defer { lock.unlock() }; return success }
    var failedCount: Int { lock.lock(); defer { lock.unlock() }; return failed }
}

// MARK: - 表示フォーマット共通ヘルパー

/// テーブル・プレビューパネル双方で使う日時表示・状態色などの整形ロジック。
/// 元 app.ts の `gpxTimeToLocal` / `statusClass` 相当。
enum GeoTaggerFormat {
    /// 表の全行で呼ばれるため、DateFormatter（生成が重い）は 1 つを使い回す。
    /// 設定後は変更しないので、メインスレッド以外から読んでも問題ない。
    private static let utcMinuteFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// EXIF 原文 "2026:04:13 04:52:50" を "2026-04-13 04:52" + オフセットに整形。
    static func datetimeRaw(_ raw: String, offsetStr: String?) -> String {
        guard !raw.isEmpty else { return "—" }
        let prefix = String(raw.prefix(16))
        let parts = prefix.split(separator: " ", maxSplits: 1).map(String.init)
        guard let datePart = parts.first else { return "—" }
        let dateComponents = datePart.split(separator: ":")
        guard dateComponents.count == 3 else { return "—" }
        let dateStr = dateComponents.joined(separator: "-")
        let timeStr = parts.count > 1 ? parts[1] : ""
        let base = timeStr.isEmpty ? dateStr : "\(dateStr) \(timeStr)"
        if let offsetStr { return "\(base) \(offsetStr)" }
        return base
    }

    /// GPX マッチ時刻（UTC）を写真の offsetStr による現地表示へ変換。offsetStr が無ければ UTC 表記。
    static func gpxTimeToLocal(_ gpxTime: Date?, offsetStr: String?) -> String {
        guard let gpxTime else { return "—" }
        let utcFormatter = utcMinuteFormatter
        guard let offsetStr, let seconds = offsetSeconds(from: offsetStr) else {
            return utcFormatter.string(from: gpxTime) + " UTC"
        }
        let local = gpxTime.addingTimeInterval(TimeInterval(seconds))
        return utcFormatter.string(from: local) + " \(offsetStr)"
    }

    /// "+09:00" / "-08:00" → 秒数
    private static func offsetSeconds(from offsetStr: String) -> Int? {
        // 正規表現（毎回コンパイルされる）を使わず、"+HH:MM" の 6 バイトを直接読む。
        // ASCII の数字以外・桁数違い・符号なしは従来どおり nil。
        let b = Array(offsetStr.utf8)
        guard b.count == 6, b[0] == 0x2B || b[0] == 0x2D, b[3] == 0x3A else { return nil }
        func digit(_ i: Int) -> Int? {
            (0x30...0x39).contains(b[i]) ? Int(b[i]) - 0x30 : nil
        }
        guard let h1 = digit(1), let h2 = digit(2), let m1 = digit(4), let m2 = digit(5) else { return nil }
        let sign = b[0] == 0x2B ? 1 : -1
        return sign * ((h1 * 10 + h2) * 60 + (m1 * 10 + m2)) * 60
    }

    static func coord(lat: Double, lon: Double, digits: Int = 4) -> String {
        String(format: "%.\(digits)f, %.\(digits)f", lat, lon)
    }

    static func statusColor(_ status: MatchStatus) -> Color {
        switch status {
        case .ok, .done: return Palette.success
        case .warning: return Palette.warning
        case .error: return Palette.danger
        case .skip: return Palette.neutral
        case .pending: return Palette.text2
        }
    }
}
