import Foundation

// MARK: - 公開 API

public enum GpsWriteOutcome: Sendable, Equatable {
    /// 書き込み後の読み直しで一致を確認済み
    case success
    /// 画面にそのまま出せる日本語の理由
    case failure(String)
}

/// exiftool を複数枚まとめて起動する一括書き込み。
///
/// - 1 回の起動で `chunkSize` 枚を処理し（引数は `-@ -` の標準入力へ 1 行 1 引数で渡し、
///   `-execute` で 1 枚ずつ区切る）、`maxConcurrent` 個まで並行して走らせる。
///   1 枚ごとに起動する方式より大幅に速い（計画書の実測: 検証込みで約 11.6 秒 → 2.8〜3.4 秒）
/// - 成否は `-echo4` で標準エラーへ出す `{err N 状態}` で 1 枚ずつ取る
/// - exiftool が成功を返した写真も ImageIO で読み直し、一致したものだけを成功にする
/// - 異常終了・停止で結果が出なかった写真だけを、1 枚ずつ 1 回だけ再試行する。
///   exiftool が返した通常のエラー（壊れた JPEG など）は再試行しない
/// - `-stay_open` は使わない（アプリの異常終了で exiftool が残り続けるため）
public struct GpsBatchWriter: Sendable {
    let exiftoolPath: String?
    let chunkSize: Int
    let maxConcurrent: Int
    let stallTimeout: TimeInterval

    public init(exiftoolPath: String? = GpsWriter.detectExiftool(),
                chunkSize: Int = 25, maxConcurrent: Int = 4, stallTimeout: TimeInterval = 60) {
        self.exiftoolPath = exiftoolPath
        self.chunkSize = max(1, chunkSize)
        self.maxConcurrent = max(1, maxConcurrent)
        self.stallTimeout = max(0.05, stallTimeout)
    }

    /// onResult の Int は requests の添字。全添字に対してちょうど 1 回ずつ、任意のスレッドから呼び、
    /// すべて呼び終えてから戻る。exiftool が無いときも全件を failure で通知する。
    ///
    /// Task が取り消されても、書き込み中の写真は壊さず最後まで処理させる。まだ始めていない写真は
    /// 書き込まずに failure で通知する。
    public func write(_ requests: [GpsWriteRequest],
                      onResult: @escaping @Sendable (Int, GpsWriteOutcome) -> Void) async {
        guard !requests.isEmpty else { return }
        let reporter = ResultReporter(count: requests.count, onResult: onResult)

        guard let exiftoolPath, FileManager.default.isExecutableFile(atPath: exiftoolPath) else {
            for i in requests.indices {
                reporter.report(i, .failure("exiftool が見つかりません。ターミナルで brew install exiftool を実行してください"))
            }
            return
        }

        let jobs = Self.makeJobs(requests, chunkSize: chunkSize, reporter: reporter)
        let cancel = CancelFlag()
        let worker = BatchWorker(exiftoolPath: exiftoolPath, stallTimeout: stallTimeout,
                                 reporter: reporter, cancel: cancel)
        let queue = JobQueue(jobs)

        await withTaskCancellationHandler {
            // ブロックする待機（プロセス待ち）は協調スレッドプールに乗せず、GCD のスレッドで行う
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for _ in 0..<min(maxConcurrent, jobs.count) {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        while let job = queue.next() {
                            worker.process(job)
                        }
                        group.leave()
                    }
                }
                // 仕事が 0 件でも notify は即座に呼ばれる。resume はここ 1 箇所だけ
                group.notify(queue: .global(qos: .userInitiated)) {
                    continuation.resume()
                }
            }
        } onCancel: {
            cancel.cancel()
        }

        // 安全網: どの経路でも通知が漏れないよう、未通知の添字を失敗で埋める
        reporter.reportRemaining(.failure("内部エラーのため結果を取得できませんでした"))
    }

    // MARK: 計画

    /// 1 枚分の仕事。`indices` の先頭が代表で、同じ内容の重複要求の添字が続く。
    struct Entry: Sendable {
        let request: GpsWriteRequest
        let indices: [Int]
        var path: String { request.url.path }
        var tmpPath: String { request.url.path + "_exiftool_tmp" }
    }

    enum Job: Sendable {
        /// `-@ -` の標準入力でまとめて渡す
        case chunk([Entry])
        /// 標準入力で渡せないパス（改行を含むなど）。コマンドラインで 1 枚ずつ渡す
        case single(Entry)
    }

    static func makeJobs(_ requests: [GpsWriteRequest], chunkSize: Int, reporter: ResultReporter) -> [Job] {
        // 同じパスの重複は 1 件にまとめる（同時に同じ写真へ書かない）。
        // 別名（シンボリックリンク等）も同一視するため、キーはシンボリックリンクを解決したパスにする
        var order: [String] = []
        var groups: [String: [Int]] = [:]
        for (i, request) in requests.enumerated() {
            // 不正な座標は、重複の判定（NaN は自分自身とも等しくない）より先に弾く
            if let reason = GpsWriter.coordinateError(for: request) {
                reporter.report(i, .failure(reason))
                continue
            }
            let key = request.url.resolvingSymlinksInPath().standardizedFileURL.path
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(i)
        }

        var batchable: [Entry] = []
        var jobs: [Job] = []
        for key in order {
            let indices = groups[key]!
            // 書き込み・検証・一時ファイルの判定は、リンク解決後の実体に対して行う
            // （リンクの側だけが書き換わって、実体に書かずに成功を返すのを防ぐ）
            let original = requests[indices[0]]
            let primary = GpsWriteRequest(url: URL(fileURLWithPath: key), lat: original.lat, lon: original.lon,
                                          ele: original.ele, localRewrite: original.localRewrite)
            var followers: [Int] = []
            for i in indices.dropFirst() {
                if sameContent(requests[i], primary) {
                    followers.append(i)
                } else {
                    reporter.report(i, .failure("同じ写真への書き込み要求が内容違いで重複していたため、書き込みませんでした"))
                }
            }
            let entry = Entry(request: primary, indices: [indices[0]] + followers)

            // 元から一時ファイルがある写真には書かない。exiftool は失敗し、その一時ファイルが
            // 何の残骸か（別プロセスが書き込み中かもしれない）こちらでは判断できないため、消さずに知らせる
            if pathExists(entry.tmpPath) {
                let message = "同じ場所に一時ファイル（\((entry.tmpPath as NSString).lastPathComponent)）が元からあるため、書き込みませんでした。内容を確認して削除してから、もう一度お試しください"
                entry.indices.forEach { reporter.report($0, .failure(message)) }
                continue
            }

            if needsDirectArgument(entry.path) {
                jobs.append(.single(entry))
            } else {
                batchable.append(entry)
            }
        }

        var start = 0
        while start < batchable.count {
            let end = min(start + chunkSize, batchable.count)
            jobs.append(.chunk(Array(batchable[start..<end])))
            start = end
        }
        return jobs
    }

    /// LF（0x0A）または CR（0x0D）のバイトを含むか
    static func containsLineBreakByte(_ text: String) -> Bool {
        text.utf8.contains { $0 == 0x0A || $0 == 0x0D }
    }

    private static func sameContent(_ a: GpsWriteRequest, _ b: GpsWriteRequest) -> Bool {
        a.lat == b.lat && a.lon == b.lon && a.ele == b.ele && a.localRewrite == b.localRewrite
    }

    /// `-@` の引数ファイルは 1 行 1 引数で、行頭 `#` はコメント、前後の空白は落とされうる。
    /// 改行・先頭末尾の空白を含むパスは正しく渡せないため、コマンドライン経由にする。
    /// 改行の判定は文字ではなくバイトで行う。Swift では "\r\n" が 1 文字なので、
    /// `contains("\n")` をすり抜けて、別の引数を差し込まれる（他の写真のタグを消される）恐れがある。
    static func needsDirectArgument(_ path: String) -> Bool {
        if containsLineBreakByte(path) { return true }
        if path.hasPrefix(" ") || path.hasSuffix(" ") || path.hasPrefix("\t") || path.hasSuffix("\t") { return true }
        if path.hasPrefix("#") || path.hasPrefix("-") || path.isEmpty { return true }
        return false
    }
}

func pathExists(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0
}

// MARK: - 結果通知・取り消し・仕事キュー

/// 全添字へちょうど 1 回だけ通知する。二重通知は無視する。onResult はロックの外で呼ぶ。
final class ResultReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var done: [Bool]
    private let onResult: @Sendable (Int, GpsWriteOutcome) -> Void

    init(count: Int, onResult: @escaping @Sendable (Int, GpsWriteOutcome) -> Void) {
        self.done = Array(repeating: false, count: count)
        self.onResult = onResult
    }

    func report(_ index: Int, _ outcome: GpsWriteOutcome) {
        lock.lock()
        guard done.indices.contains(index), !done[index] else {
            lock.unlock()
            return
        }
        done[index] = true
        lock.unlock()
        onResult(index, outcome)
    }

    func reportRemaining(_ outcome: GpsWriteOutcome) {
        lock.lock()
        let remaining = done.indices.filter { !done[$0] }
        lock.unlock()
        for i in remaining { report(i, outcome) }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

final class JobQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [GpsBatchWriter.Job]
    private var cursor = 0
    init(_ jobs: [GpsBatchWriter.Job]) { self.jobs = jobs }
    func next() -> GpsBatchWriter.Job? {
        lock.lock(); defer { lock.unlock() }
        guard cursor < jobs.count else { return nil }
        defer { cursor += 1 }
        return jobs[cursor]
    }
}

/// 複数スレッドから行を足せる小さな入れ物
final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    /// 溜めすぎ防止（異常な量の出力でメモリを食わない）
    private let limit = 2000
    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        if lines.count < limit { lines.append(line) }
    }
    func joined() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

// MARK: - 1 本の仕事の処理

/// 仕事（チャンク / 単発）を処理する。GCD のワーカースレッド上でブロックしながら実行される。
final class BatchWorker: @unchecked Sendable {
    let exiftoolPath: String
    let stallTimeout: TimeInterval
    let reporter: ResultReporter
    let cancel: CancelFlag

    init(exiftoolPath: String, stallTimeout: TimeInterval, reporter: ResultReporter, cancel: CancelFlag) {
        self.exiftoolPath = exiftoolPath
        self.stallTimeout = stallTimeout
        self.reporter = reporter
        self.cancel = cancel
    }

    func process(_ job: GpsBatchWriter.Job) {
        switch job {
        case .chunk(let entries): run(entries, direct: false)
        case .single(let entry): run([entry], direct: true)
        }
    }

    private func finish(_ entry: GpsBatchWriter.Entry, _ outcome: GpsWriteOutcome) {
        entry.indices.forEach { reporter.report($0, outcome) }
    }

    private func run(_ entries: [GpsBatchWriter.Entry], direct: Bool) {
        // 取り消し済みなら、まだ何も書いていないので書かずに通知する
        if cancel.isCancelled {
            entries.forEach { finish($0, .failure("取り消されたため、書き込みませんでした")) }
            return
        }

        let first = attempt(entries, direct: direct)
        for (position, entry) in first.unresolved.enumerated() {
            if first.childMayRemain {
                // 親が終了しても孫プロセスがパイプを握っていた。まだ書き込み中のプロセスがありうるので、
                // 再試行も一時ファイルの削除もしない
                finish(entry, .failure("exiftool の子プロセスが終了していない可能性があり、書き込み中かもしれないため、再試行も一時ファイルの削除もしませんでした。\(first.note)"))
                continue
            }
            // 異常終了したチャンクで今回生じたと言えるのは、最初の未確定の 1 枚の一時ファイルだけ
            // （exiftool は 1 枚ずつ順に処理する）。2 枚目以降は別の何かが作ったものかもしれない
            retryOnce(entry, isFirstUnresolved: position == 0, firstNote: first.note)
        }
    }

    /// 結果が出なかった写真を 1 枚ずつ 1 回だけ再試行する。
    private func retryOnce(_ entry: GpsBatchWriter.Entry, isFirstUnresolved: Bool, firstNote: String) {
        let tmpName = (entry.tmpPath as NSString).lastPathComponent
        if isFirstUnresolved {
            // この写真の一時ファイルは書き込み前には無かった（起動の直前に確認済み）ので、
            // いま在れば今回の中断で生じたもの。再試行の前に消す（残ると exiftool が失敗する）。
            if !removeLeftoverTmp(of: entry) {
                finish(entry, .failure("中断で残った一時ファイル（\(tmpName)）を削除できませんでした。\(firstNote)"))
                return
            }
        } else if pathExists(entry.tmpPath) {
            // 今回の中断で生じたとは言えない一時ファイル。消さずに知らせる
            finish(entry, .failure("同じ場所に一時ファイル（\(tmpName)）があり、今回の中断で生じたものか判断できないため、消さずに書き込みませんでした。内容を確認して削除してから、もう一度お試しください。\(firstNote)"))
            return
        }
        // 停止の直前に書き込みが済んでいた場合は、書き直さずに検証だけで成功にできる
        if GpsVerifier.verify(entry.request) == nil {
            finish(entry, .success)
            return
        }
        // 取り消しの判定は、掃除と検証のあと、再試行の起動の直前で行う
        // （先に判定すると、中断で残った一時ファイルが残って以後ずっと書けなくなる）
        if cancel.isCancelled {
            finish(entry, .failure("取り消されたため、再試行しませんでした。\(firstNote)"))
            return
        }
        let retry = attempt([entry], direct: true)
        if retry.unresolved.isEmpty { return }
        if retry.childMayRemain {
            finish(entry, .failure("exiftool の子プロセスが終了していない可能性があり、書き込み中かもしれないため、一時ファイルの削除はしませんでした。\(retry.note)"))
            return
        }
        // 再試行の起動前に一時ファイルが無いことは確認済みなので、いま在れば再試行で生じたもの
        let removed = removeLeftoverTmp(of: entry)
        // 異常終了しても、停止の直前に書き込みが済んでいることがある。失敗と報告する前に検証する
        if GpsVerifier.verify(entry.request) == nil {
            if removed {
                finish(entry, .success)
            } else {
                finish(entry, .failure("書き込みは確認できましたが、一時ファイル（\(tmpName)）を削除できませんでした。内容を確認して削除してください"))
            }
            return
        }
        finish(entry, .failure("exiftool が異常終了または停止したため書き込めませんでした（再試行しても同様）。\(retry.note)"))
    }

    /// `<ファイル>_exiftool_tmp` が在れば消す。消せない（または通常ファイルでない）ときは false。
    private func removeLeftoverTmp(of entry: GpsBatchWriter.Entry) -> Bool {
        let tmp = entry.tmpPath
        guard pathExists(tmp) else { return true }
        var st = stat()
        guard lstat(tmp, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return unlink(tmp) == 0
    }

    /// 1 回の exiftool 起動。結果が出た写真は検証して通知し、出なかった写真を返す。
    ///
    /// - direct == false: `-@ -` の標準入力で渡し、`{err N 状態}` を拾って 1 枚ずつ確定する
    /// - direct == true: 1 枚をコマンドラインで渡し、終了コードで確定する
    private func attempt(_ entries: [GpsBatchWriter.Entry], direct: Bool)
        -> (unresolved: [GpsBatchWriter.Entry], note: String, childMayRemain: Bool) {
        let tracker = AttemptTracker(entries: entries, worker: self)

        // 起動の直前に、各写真の一時ファイルを再確認する（makeJobs のあとに別の何かが作ったかもしれない）。
        // あればその写真は書かずに failure にする。標準入力の番号 N は entries の添字のままにする
        var launchable: [Int] = []
        for (n, entry) in entries.enumerated() {
            if pathExists(entry.tmpPath) {
                let message = "同じ場所に一時ファイル（\((entry.tmpPath as NSString).lastPathComponent)）があるため、書き込みませんでした。内容を確認して削除してから、もう一度お試しください"
                tracker.markHandled(n)
                finish(entry, .failure(message))
            } else {
                launchable.append(n)
            }
        }

        var arguments: [String]
        var stdin: Data?
        if direct {
            guard let n = launchable.first else { return ([], "", false) }
            let entry = entries[n]
            arguments = GpsWriter.tagArguments(for: entry.request) + ["-overwrite_original", entry.path]
            stdin = nil
        } else {
            arguments = ["-@", "-"]
            var text = ""
            for n in launchable {
                let entry = entries[n]
                let args = GpsWriter.tagArguments(for: entry.request) + ["-overwrite_original", entry.path, "-echo4", "{err \(n) ${status}}", "-execute\(n)"]
                // 1 行 1 引数の標準入力に、改行のバイトを含む引数は入れられない（別の引数になってしまう）
                if args.contains(where: { GpsBatchWriter.containsLineBreakByte($0) }) {
                    tracker.markHandled(n)
                    finish(entry, .failure("改行を含む値があり、標準入力で安全に渡せないため、書き込みませんでした"))
                    continue
                }
                for arg in args { text += arg + "\n" }
            }
            if text.isEmpty { return ([], "", false) }
            stdin = Data(text.utf8)
        }

        let result = ExiftoolRunner.run(
            executable: exiftoolPath,
            arguments: arguments,
            stdin: stdin,
            stallTimeout: stallTimeout,
            onStdoutLine: { _ in },
            onStderrLine: { line in tracker.stderrLine(line, direct: direct) }
        )

        let abnormal = result.launchError != nil || result.stalled || result.signaled || result.childMayRemain
        if direct && !abnormal {
            // 単発は終了コードが結果。stderr の全行を理由に使う
            tracker.resolve(0, status: result.terminationStatus)
        }
        // 検証（GCD 上で並行実行中）をすべて待ってから未確定を数える
        tracker.waitForVerification()

        let unresolved = tracker.unresolvedEntries()
        var note = ""
        if let launchError = result.launchError {
            note = "exiftool を起動できませんでした（\(launchError)）"
        } else if result.stalled {
            note = "exiftool が \(Int(stallTimeout)) 秒間応答しなかったため中断しました"
        } else if !unresolved.isEmpty {
            let tail = tracker.recentStderr()
            note = "exiftool が異常終了しました（終了コード \(result.terminationStatus)）" + (tail.isEmpty ? "" : "：\(tail)")
        }
        return (unresolved, note, result.childMayRemain)
    }

    /// 1 回の起動中の確定状況。stderr の行は ExiftoolRunner の内部キューから呼ばれる。
    final class AttemptTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let entries: [GpsBatchWriter.Entry]
        private unowned let worker: BatchWorker
        private var resolved: Set<Int> = []
        /// 直前の {err} 行より後に出た stderr の行（＝次に確定する写真の理由）
        private var pendingLines: [String] = []
        private var recent: [String] = []
        private let group = DispatchGroup()

        init(entries: [GpsBatchWriter.Entry], worker: BatchWorker) {
            self.entries = entries
            self.worker = worker
        }

        /// 起動に入れなかった写真（すでに結果を通知済み）を、未確定に数えないようにする
        func markHandled(_ n: Int) {
            lock.lock(); defer { lock.unlock() }
            resolved.insert(n)
        }

        func stderrLine(_ line: String, direct: Bool) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !direct, let (n, status) = Self.parseMarker(trimmed) {
                resolve(n, status: Int32(status))
                return
            }
            lock.lock()
            pendingLines.append(trimmed)
            recent.append(trimmed)
            if recent.count > 3 { recent.removeFirst() }
            lock.unlock()
        }

        /// `{err N 状態}` を解釈する。形式が違えば nil（通常のエラー文として扱う）
        static func parseMarker(_ line: String) -> (Int, Int)? {
            guard line.hasPrefix("{err "), line.hasSuffix("}") else { return nil }
            let inner = line.dropFirst(5).dropLast()
            let parts = inner.split(separator: " ")
            guard parts.count == 2, let n = Int(parts[0]), let s = Int(parts[1]) else { return nil }
            return (n, s)
        }

        /// 写真 n の結果が確定した。成功系は読み直し検証を GCD 上で行ってから通知する。
        func resolve(_ n: Int, status: Int32) {
            lock.lock()
            guard entries.indices.contains(n), !resolved.contains(n) else {
                lock.unlock()
                return
            }
            resolved.insert(n)
            let lines = pendingLines
            pendingLines = []
            lock.unlock()

            let entry = entries[n]
            let errorText = Self.reason(from: lines)
            let hasError = lines.contains { $0.hasPrefix("Error") }

            if status != 0 && hasError {
                // exiftool が返した通常のエラー。再試行しない
                worker.finish(entry, .failure("書き込みに失敗しました：\(errorText)"))
                return
            }
            // 状態 0、またはエラー文の無い非 0（変更なし等）は、読み直して判断する
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [worker, group] in
                defer { group.leave() }
                if let mismatch = GpsVerifier.verify(entry.request) {
                    let prefix = status == 0 ? "" : "（exiftool の終了状態 \(status)）"
                    // die の文など、exiftool が stderr に出した理由も添える（空なら添えない）
                    let detail = lines.isEmpty ? "" : "（exiftool のメッセージ：\(errorText)）"
                    worker.finish(entry, .failure(mismatch + prefix + detail))
                } else {
                    worker.finish(entry, .success)
                }
            }
        }

        func waitForVerification() { group.wait() }

        func unresolvedEntries() -> [GpsBatchWriter.Entry] {
            lock.lock(); defer { lock.unlock() }
            return entries.indices.filter { !resolved.contains($0) }.map { entries[$0] }
        }

        func recentStderr() -> String {
            lock.lock(); defer { lock.unlock() }
            return recent.joined(separator: " / ")
        }

        private static func reason(from lines: [String]) -> String {
            let errors = lines.filter { $0.hasPrefix("Error") }
            let chosen = errors.isEmpty ? lines : errors
            guard !chosen.isEmpty else { return "exiftool が理由を返しませんでした" }
            return chosen.map { line in
                line.hasPrefix("Error: ") ? String(line.dropFirst(7)) : line
            }.joined(separator: " / ")
        }
    }
}

// MARK: - exiftool プロセスの実行

/// exiftool を 1 回起動して終わりまで見届ける（呼び出しスレッドはブロックする。協調スレッドプール上では呼ばない）。
///
/// - 標準出力・標準エラーは DispatchSource で並行に読み、行に組み立てる（UTF-8 の途中や行の途中で
///   切れても、改行バイトが来るまで溜めてから復号する）
/// - 標準入力への書き込みは SIGPIPE を無効にした fd で行い、子が先に死んでもアプリは落ちない
/// - `stallTimeout` 秒間、標準出力にも標準エラーにも何も出なければ SIGTERM、応じなければ SIGKILL
/// - プロセス終了後に孫プロセスがパイプを握っていても、短い猶予の後に読み取りを打ち切る
enum ExiftoolRunner {
    struct Result: Sendable {
        var terminationStatus: Int32 = -1
        /// シグナルで死んだ（クラッシュ・kill）
        var signaled = false
        /// 停止監視で止めた
        var stalled = false
        var launchError: String?
        /// 親が終了した（または強制終了扱いにした）のに、出力のパイプが閉じなかった。
        /// 孫プロセスが残っていて、まだ書き込み中かもしれない。出力を最後まで読み終えていれば false
        var childMayRemain = false
    }

    static func run(executable: String, arguments: [String], stdin: Data?, stallTimeout: TimeInterval,
                    onStdoutLine: @escaping @Sendable (String) -> Void,
                    onStderrLine: @escaping @Sendable (String) -> Void) -> Result {
        let session = Session(executable: executable, arguments: arguments, stdin: stdin,
                              stallTimeout: stallTimeout, onStdoutLine: onStdoutLine, onStderrLine: onStderrLine)
        return session.runAndWait()
    }

    /// 行の組み立て。改行（0x0A）で区切ってから UTF-8 復号するので、マルチバイト文字の途中で
    /// 読みが切れても壊れない。
    struct LineBuffer {
        private var buffer = Data()
        /// 改行の無い異常に長い出力でメモリを食わないための上限
        private let maxLineBytes = 1 << 20

        mutating func append(_ data: Data) -> [String] {
            buffer.append(data)
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(Self.decode(buffer[buffer.startIndex..<nl]))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            if buffer.count > maxLineBytes {
                lines.append(Self.decode(buffer[...]))
                buffer.removeAll()
            }
            return lines
        }

        mutating func flush() -> String? {
            guard !buffer.isEmpty else { return nil }
            defer { buffer.removeAll() }
            return Self.decode(buffer[...])
        }

        private static func decode(_ slice: Data.SubSequence) -> String {
            var bytes = Data(slice)
            if bytes.last == 0x0D { bytes.removeLast() }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// 状態はすべて専用の直列キュー `q` の上でだけ触る（ロック不要）。
    private final class Session: @unchecked Sendable {
        private let q = DispatchQueue(label: "GpsBatchWriter.exiftool", qos: .userInitiated)
        private let executable: String
        private let arguments: [String]
        private let stdinData: Data?
        private let stallTimeout: TimeInterval
        private let onStdoutLine: @Sendable (String) -> Void
        private let onStderrLine: @Sendable (String) -> Void
        /// 終了後に孫プロセスがパイプを握っていても待つ上限
        private let pipeGrace: TimeInterval
        /// SIGTERM から SIGKILL までの猶予
        private let killGrace: TimeInterval

        private let process = Process()
        private var outSource: DispatchSourceRead?
        private var errSource: DispatchSourceRead?
        private var timer: DispatchSourceTimer?
        private var outLines = LineBuffer()
        private var errLines = LineBuffer()
        private var outClosed = false
        private var errClosed = false
        /// 読み取りが EOF（または読み取り失敗）に達したか。キャンセルの完了より早く立つ
        private var outEOF = false
        private var errEOF = false
        private var exited = false
        private var finished = false
        private var lastActivity = DispatchTime.now()
        private var result = Result()
        private let done = DispatchSemaphore(value: 0)

        init(executable: String, arguments: [String], stdin: Data?, stallTimeout: TimeInterval,
             onStdoutLine: @escaping @Sendable (String) -> Void,
             onStderrLine: @escaping @Sendable (String) -> Void) {
            self.executable = executable
            self.arguments = arguments
            self.stdinData = stdin
            self.stallTimeout = stallTimeout
            self.onStdoutLine = onStdoutLine
            self.onStderrLine = onStderrLine
            self.pipeGrace = min(2, max(0.1, stallTimeout))
            self.killGrace = min(5, max(0.2, stallTimeout))
        }

        func runAndWait() -> Result {
            q.async { self.start() }
            done.wait()
            return q.sync { result }
        }

        private func start() {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            // 既定の QoS だと低優先度で動いて遅い（計画書の実測）。通常以上にする
            process.qualityOfService = .userInitiated

            let outPipe = Pipe()
            let errPipe = Pipe()
            let inPipe = stdinData != nil ? Pipe() : nil
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = inPipe ?? FileHandle.nullDevice
            process.terminationHandler = { [self] _ in
                self.q.async { self.handleExit() }
            }

            do {
                try process.run()
            } catch {
                for handle in [outPipe.fileHandleForReading, outPipe.fileHandleForWriting,
                               errPipe.fileHandleForReading, errPipe.fileHandleForWriting] {
                    try? handle.close()
                }
                if let inPipe {
                    try? inPipe.fileHandleForReading.close()
                    try? inPipe.fileHandleForWriting.close()
                }
                process.terminationHandler = nil
                result.launchError = error.localizedDescription
                finished = true
                done.signal()
                return
            }

            // 親側に残った子供用の端を閉じる。閉じないと子が死んでも EOF が来ない
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            if let inPipe { try? inPipe.fileHandleForReading.close() }

            lastActivity = .now()
            outSource = makeSource(outPipe.fileHandleForReading, isErr: false)
            errSource = makeSource(errPipe.fileHandleForReading, isErr: true)

            if let inPipe, let data = stdinData {
                startWritingStdin(inPipe.fileHandleForWriting, data: data)
            }

            let interval = max(0.02, min(1, stallTimeout / 4))
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + interval, repeating: interval)
            t.setEventHandler { [self] in checkStall() }
            t.resume()
            timer = t
        }

        /// 標準入力への書き込み。ブロッキングの write を GCD の別スレッドで行う（読み取りを止めないため）。
        /// 渡す量は 1 回 25 枚分で小さく、パイプのバッファに収まるため通常ブロックしない。
        private func startWritingStdin(_ handle: FileHandle, data: Data) {
            let fd = handle.fileDescriptor
            // 子が先に死んでいても SIGPIPE でアプリが落ちないよう、この fd だけ無効にする
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .userInitiated).async {
                data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                        if n > 0 {
                            offset += n
                        } else if n < 0 && errno == EINTR {
                            continue
                        } else {
                            break // EPIPE など。子が読まなくなった
                        }
                    }
                }
                // 閉じて EOF を伝える（exiftool は EOF まで読んで終了する）
                try? handle.close()
            }
        }

        private func makeSource(_ handle: FileHandle, isErr: Bool) -> DispatchSourceRead {
            let fd = handle.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                var buf = [UInt8](repeating: 0, count: 65536)
                let n = read(fd, &buf, buf.count)
                if n > 0 {
                    lastActivity = .now()
                    guard !finished else { return }
                    let data = Data(buf[0..<n])
                    if isErr {
                        for line in errLines.append(data) { onStderrLine(line) }
                    } else {
                        for line in outLines.append(data) { onStdoutLine(line) }
                    }
                } else if n == 0 {
                    if isErr { errEOF = true } else { outEOF = true }
                    source.cancel() // EOF
                } else if errno != EAGAIN && errno != EINTR {
                    if isErr { errEOF = true } else { outEOF = true }
                    source.cancel()
                }
            }
            source.setCancelHandler { [weak self] in
                // fd はキャンセル後にだけ閉じる（読み取り中に閉じない）
                try? handle.close()
                guard let self else { return }
                // 行の途中で終わった最後の断片も渡す
                if !finished {
                    if isErr {
                        if let rest = errLines.flush() { onStderrLine(rest) }
                    } else {
                        if let rest = outLines.flush() { onStdoutLine(rest) }
                    }
                }
                if isErr { errClosed = true } else { outClosed = true }
                finishIfReady()
            }
            source.resume()
            return source
        }

        private func checkStall() {
            guard !exited, !finished, !result.stalled else { return }
            let idle = Double(DispatchTime.now().uptimeNanoseconds - lastActivity.uptimeNanoseconds) / 1e9
            guard idle > stallTimeout else { return }
            result.stalled = true
            let pid = process.processIdentifier
            kill(pid, SIGTERM)
            q.asyncAfter(deadline: .now() + killGrace) { [self] in
                guard !exited, !finished else { return }
                kill(pid, SIGKILL)
                // SIGKILL でも終了通知が来ない場合の最終手段（無限に待たない）
                q.asyncAfter(deadline: .now() + 10) { [self] in
                    guard !finished else { return }
                    forceFinish()
                }
            }
        }

        private func handleExit() {
            guard !exited else { return }
            exited = true
            result.terminationStatus = process.terminationStatus
            result.signaled = process.terminationReason == .uncaughtSignal
            timer?.cancel()
            timer = nil
            // 孫プロセスがパイプを握ったままでも、猶予のあと読み取りを打ち切る
            q.asyncAfter(deadline: .now() + pipeGrace) { [self] in
                // 猶予までに EOF が来なかった＝孫プロセスがパイプを握っている。印を付けて打ち切る
                if !(outEOF && errEOF) { result.childMayRemain = true }
                outSource?.cancel()
                errSource?.cancel()
            }
            finishIfReady()
        }

        private func finishIfReady() {
            guard !finished, exited, outClosed, errClosed else { return }
            finished = true
            process.terminationHandler = nil
            outSource = nil
            errSource = nil
            done.signal()
        }

        private func forceFinish() {
            finished = true
            timer?.cancel()
            timer = nil
            outSource?.cancel()
            errSource?.cancel()
            process.terminationHandler = nil
            result.signaled = true
            result.childMayRemain = true
            done.signal()
        }
    }
}
