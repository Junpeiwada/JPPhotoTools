import Testing
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import GeoTaggerCore

// MARK: - テスト用ヘルパー（同じターゲットの他ファイルの private 関数は使えないため、別名で持つ）

/// 実 exiftool（Homebrew 等）。無い環境では実書き込みのテストを飛ばす
private let realExiftool: String? = GpsWriter.detectExiftool()
private let hasRealExiftool = realExiftool != nil

private func makeTempDir(_ label: String = "batch") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("GpsBatchWriterTests-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// 小さな JPEG（EXIF なし）を書き出す
@discardableResult
private func makeJpeg(at url: URL, seed: Int = 0) throws -> URL {
    let size = 16
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    ctx.setFillColor(red: CGFloat(seed % 255) / 255, green: 0.4, blue: 0.6, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    guard
        let image = ctx.makeImage(),
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    return url
}

private func request(_ url: URL, lat: Double = 35.658581, lon: Double = 139.745433, ele: Double? = 12.5,
                     rewrite: LocalTimeRewrite? = nil) -> GpsWriteRequest {
    GpsWriteRequest(url: url, lat: lat, lon: lon, ele: ele, localRewrite: rewrite)
}

/// onResult の通知回数と結果を集める（任意スレッドから呼ばれる）
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]
    private var outcomes: [Int: GpsWriteOutcome] = [:]

    func record(_ i: Int, _ o: GpsWriteOutcome) {
        lock.lock(); defer { lock.unlock() }
        counts[i, default: 0] += 1
        outcomes[i] = o
    }
    func count(_ i: Int) -> Int { lock.lock(); defer { lock.unlock() }; return counts[i] ?? 0 }
    func outcome(_ i: Int) -> GpsWriteOutcome? { lock.lock(); defer { lock.unlock() }; return outcomes[i] }
    /// 全添字がちょうど 1 回ずつ通知されたか
    func notifiedExactlyOnce(_ n: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return counts.count == n && counts.values.allSatisfy { $0 == 1 } && (0..<n).allSatisfy { counts[$0] != nil }
    }
    func isSuccess(_ i: Int) -> Bool { outcome(i) == .success }
    func failureMessage(_ i: Int) -> String? {
        if case .failure(let m)? = outcome(i) { return m }
        return nil
    }
}

private func run(_ writer: GpsBatchWriter, _ requests: [GpsWriteRequest]) async -> Collector {
    let collector = Collector()
    await writer.write(requests) { collector.record($0, $1) }
    return collector
}

/// 実行可能な偽 exiftool を書き出す
private func makeFakeExiftool(in dir: URL, body: String) throws -> String {
    let url = dir.appendingPathComponent("fake-exiftool-\(UUID().uuidString).sh")
    try ("#!/bin/bash\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url.path
}

/// `-@ -` の標準入力を読み、各写真へ「成功」と偽って返す偽 exiftool の本体（何も書かない）
private let lyingBody = """
while IFS= read -r line; do
  case "$line" in
    "{err "*) n="${line#\\{err }"; n="${n%% *}"; echo "{err $n 0}" >&2 ;;
    -execute*) echo "{ready${line#-execute}}" ;;
  esac
done
"""

private func fileBytes(_ url: URL) throws -> Data { try Data(contentsOf: url) }

// MARK: - GpsVerifier

@Test(.enabled(if: hasRealExiftool))
func verifierMatchesWrittenValuesIncludingEdgeCases() throws {
    let dir = try makeTempDir("verify")
    defer { try? FileManager.default.removeItem(at: dir) }
    // 緯度 0・経度 180・高度が負、南西、通常の 5 パターン
    let cases: [(Double, Double, Double?)] = [
        (0, 180, -12.3), (0, -180, 0), (-33.8688, -70.6693, 2500.25), (35.6585805, 139.7454329, 0.4),
        (-0.000001, 0.000001, nil), (89.999999, -179.999999, -430),
    ]
    for (i, c) in cases.enumerated() {
        let url = try makeJpeg(at: dir.appendingPathComponent("v\(i).jpg"), seed: i)
        let req = request(url, lat: c.0, lon: c.1, ele: c.2)
        try GpsWriter.write(req)
        #expect(GpsVerifier.verify(req) == nil, "ケース \(i): \(String(describing: GpsVerifier.verify(req)))")
    }
}

@Test(.enabled(if: hasRealExiftool))
func verifierDetectsMismatch() throws {
    let dir = try makeTempDir("verify-ng")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let written = request(url, lat: 35.0, lon: 139.0, ele: 10)
    try GpsWriter.write(written)

    #expect(GpsVerifier.verify(request(url, lat: 35.001, lon: 139.0, ele: 10)) != nil) // 緯度違い
    #expect(GpsVerifier.verify(request(url, lat: -35.0, lon: 139.0, ele: 10)) != nil) // 符号違い
    #expect(GpsVerifier.verify(request(url, lat: 35.0, lon: -139.0, ele: 10)) != nil)
    #expect(GpsVerifier.verify(request(url, lat: 35.0, lon: 139.0, ele: -10)) != nil) // 高度の符号違い
    #expect(GpsVerifier.verify(request(url, lat: 35.0, lon: 139.0, ele: nil)) == nil) // 高度 nil は照合しない
    // 日時を書いていないのに書いた体で照合すれば不一致
    let rewrite = LocalTimeRewrite(offsetStr: "+09:00", localDto: "2026:04:13 12:00:00")
    #expect(GpsVerifier.verify(request(url, lat: 35.0, lon: 139.0, ele: 10, rewrite: rewrite)) != nil)
    // GPS の無い写真
    let plain = try makeJpeg(at: dir.appendingPathComponent("plain.jpg"))
    #expect(GpsVerifier.verify(request(plain)) != nil)
}

@Test(.enabled(if: hasRealExiftool))
func verifierChecksLocalRewrite() throws {
    let dir = try makeTempDir("verify-rewrite")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let rewrite = LocalTimeRewrite(offsetStr: "+09:00", localDto: "2026:04:13 12:34:56")
    let req = request(url, rewrite: rewrite)
    try GpsWriter.write(req)
    #expect(GpsVerifier.verify(req) == nil)
    let other = request(url, rewrite: LocalTimeRewrite(offsetStr: "+08:00", localDto: "2026:04:13 12:34:56"))
    #expect(GpsVerifier.verify(other) != nil)
}

@Test func verifierCompareHandlesSignsAndWrapWithoutFiles() {
    let url = URL(fileURLWithPath: "/tmp/none.jpg")
    func props(lat: Double, latRef: String, lon: Double, lonRef: String, alt: Double? = nil, altRef: Int = 0) -> [CFString: Any] {
        var gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: lat, kCGImagePropertyGPSLatitudeRef: latRef,
            kCGImagePropertyGPSLongitude: lon, kCGImagePropertyGPSLongitudeRef: lonRef,
        ]
        if let alt { gps[kCGImagePropertyGPSAltitude] = alt; gps[kCGImagePropertyGPSAltitudeRef] = altRef }
        return [kCGImagePropertyGPSDictionary: gps]
    }
    // 経度 -180 を書いて +180 で読めても同じ地点として一致
    #expect(GpsVerifier.compare(request(url, lat: 0, lon: -180, ele: nil), properties: props(lat: 0, latRef: "N", lon: 180, lonRef: "E")) == nil)
    // 南緯・西経・負の高度
    #expect(GpsVerifier.compare(request(url, lat: -12.5, lon: -45.25, ele: -3), properties: props(lat: 12.5, latRef: "S", lon: 45.25, lonRef: "W", alt: 3, altRef: 1)) == nil)
    // Ref を無視すると一致してしまう取り違えを検出する
    #expect(GpsVerifier.compare(request(url, lat: -12.5, lon: 45.25, ele: nil), properties: props(lat: 12.5, latRef: "N", lon: 45.25, lonRef: "E")) != nil)
    // 丸め（許容差内）は一致、許容差超えは不一致
    #expect(GpsVerifier.compare(request(url, lat: 35.0000004, lon: 139, ele: nil), properties: props(lat: 35.0, latRef: "N", lon: 139, lonRef: "E")) == nil)
    #expect(GpsVerifier.compare(request(url, lat: 35.0001, lon: 139, ele: nil), properties: props(lat: 35.0, latRef: "N", lon: 139, lonRef: "E")) != nil)
    // Ref が読めなければ符号が決まらないので成功にしない
    #expect(GpsVerifier.compare(request(url, lat: 35, lon: 139, ele: nil), properties: [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 35.0, kCGImagePropertyGPSLongitude: 139.0] as [CFString: Any]]) != nil)
}

// MARK: - ExiftoolRunner（行の組み立て）

@Test func lineBufferHandlesSplitUtf8AndPartialLines() {
    var buffer = ExiftoolRunner.LineBuffer()
    let bytes = Array("写真.jpg\nabc\r\nlast".utf8)
    var lines: [String] = []
    // 1 バイトずつ流しても、マルチバイト文字の途中で壊れない
    for b in bytes { lines += buffer.append(Data([b])) }
    #expect(lines == ["写真.jpg", "abc"])
    #expect(buffer.flush() == "last")
    #expect(buffer.flush() == nil)
}

// MARK: - GpsBatchWriter（実 exiftool）

@Test(.enabled(if: hasRealExiftool))
func batchWritesSixtyPhotosWithSpacesAndJapaneseNames() async throws {
    let dir = try makeTempDir("sixty")
    defer { try? FileManager.default.removeItem(at: dir) }
    let sub = dir.appendingPathComponent("フォルダ with space", isDirectory: true)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    var reqs: [GpsWriteRequest] = []
    for i in 0..<60 {
        let name = i % 3 == 0 ? "写真 テスト \(i).jpg" : (i % 3 == 1 ? "photo \(i).JPG" : "p\(i).jpeg")
        let url = try makeJpeg(at: sub.appendingPathComponent(name), seed: i)
        reqs.append(request(url, lat: 35.0 + Double(i) * 0.001, lon: -100.0 - Double(i) * 0.001, ele: Double(i) - 30))
    }
    let c = await run(GpsBatchWriter(), reqs)
    #expect(c.notifiedExactlyOnce(60))
    for i in 0..<60 {
        #expect(c.isSuccess(i), "添字 \(i): \(String(describing: c.outcome(i)))")
        #expect(GpsVerifier.verify(reqs[i]) == nil)
    }
    // 一時ファイルが残っていない
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: sub.path).filter { $0.hasSuffix("_exiftool_tmp") }
    #expect(leftovers.isEmpty)
}

@Test(.enabled(if: hasRealExiftool))
func batchReportsBrokenJpegWithReasonAndKeepsOthers() async throws {
    let dir = try makeTempDir("broken")
    defer { try? FileManager.default.removeItem(at: dir) }
    let good1 = try makeJpeg(at: dir.appendingPathComponent("g1.jpg"), seed: 1)
    let broken = dir.appendingPathComponent("broken.jpg")
    try Data("これは JPEG ではありません".utf8).write(to: broken)
    let missing = dir.appendingPathComponent("missing.jpg")
    let good2 = try makeJpeg(at: dir.appendingPathComponent("g2.jpg"), seed: 2)
    let before = try fileBytes(broken)

    let c = await run(GpsBatchWriter(), [request(good1), request(broken), request(missing), request(good2)])
    #expect(c.notifiedExactlyOnce(4))
    #expect(c.isSuccess(0))
    #expect(c.isSuccess(3))
    #expect(c.failureMessage(1)?.isEmpty == false)
    #expect(c.failureMessage(2)?.isEmpty == false)
    #expect(try fileBytes(broken) == before) // 壊れた写真は書き換えない
    #expect(!FileManager.default.fileExists(atPath: broken.path + "_exiftool_tmp"))
}

@Test(.enabled(if: hasRealExiftool))
func batchFailsReadOnlyFolderWithoutDamagingPhoto() async throws {
    let dir = try makeTempDir("readonly")
    let ro = dir.appendingPathComponent("ro", isDirectory: true)
    try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
    let roPhoto = try makeJpeg(at: ro.appendingPathComponent("a.jpg"))
    let okPhoto = try makeJpeg(at: dir.appendingPathComponent("b.jpg"))
    let before = try fileBytes(roPhoto)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.path)
        try? FileManager.default.removeItem(at: dir)
    }
    // root で動いていると書けてしまうため、その場合は検証対象外
    guard geteuid() != 0 else { return }

    let c = await run(GpsBatchWriter(), [request(roPhoto), request(okPhoto)])
    #expect(c.notifiedExactlyOnce(2))
    #expect(c.failureMessage(0)?.isEmpty == false)
    #expect(c.isSuccess(1))
    #expect(try fileBytes(roPhoto) == before)
}

@Test(.enabled(if: hasRealExiftool))
func batchMergesDuplicatesAndRejectsConflictingOnes() async throws {
    let dir = try makeTempDir("dup")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try makeJpeg(at: dir.appendingPathComponent("a.jpg"), seed: 1)
    let b = try makeJpeg(at: dir.appendingPathComponent("b.jpg"), seed: 2)
    let reqs = [request(a), request(b), request(a), request(a, lat: 10, lon: 20)]
    let c = await run(GpsBatchWriter(), reqs)
    #expect(c.notifiedExactlyOnce(4))
    #expect(c.isSuccess(0))
    #expect(c.isSuccess(1))
    #expect(c.isSuccess(2))               // 同じ内容の重複は代表の結果に従う
    #expect(c.failureMessage(3) != nil)   // 内容違いの重複は書かない
    #expect(GpsVerifier.verify(reqs[0]) == nil) // 先に来た内容が書かれている
}

@Test(.enabled(if: hasRealExiftool))
func batchKeepsPreexistingTmpFileAndFailsThatPhoto() async throws {
    let dir = try makeTempDir("pretmp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try makeJpeg(at: dir.appendingPathComponent("a.jpg"), seed: 1)
    let b = try makeJpeg(at: dir.appendingPathComponent("b.jpg"), seed: 2)
    let tmp = URL(fileURLWithPath: a.path + "_exiftool_tmp")
    try Data("元からある一時ファイル".utf8).write(to: tmp)
    let beforeA = try fileBytes(a)

    let c = await run(GpsBatchWriter(), [request(a), request(b)])
    #expect(c.notifiedExactlyOnce(2))
    #expect(c.failureMessage(0)?.contains("一時ファイル") == true)
    #expect(c.isSuccess(1))
    #expect(try fileBytes(tmp) == Data("元からある一時ファイル".utf8)) // 消さない
    #expect(try fileBytes(a) == beforeA)
}

@Test(.enabled(if: hasRealExiftool))
func batchHandlesNewlineAndSpecialPathsOneByOne() async throws {
    let dir = try makeTempDir("newline")
    defer { try? FileManager.default.removeItem(at: dir) }
    let nl = try makeJpeg(at: dir.appendingPathComponent("a\nb.jpg"), seed: 1)
    let hash = try makeJpeg(at: dir.appendingPathComponent("#hash file.jpg"), seed: 2)
    let plain = try makeJpeg(at: dir.appendingPathComponent("plain.jpg"), seed: 3)
    let reqs = [request(nl), request(hash), request(plain)]
    let c = await run(GpsBatchWriter(), reqs)
    #expect(c.notifiedExactlyOnce(3))
    for i in 0..<3 { #expect(c.isSuccess(i), "添字 \(i): \(String(describing: c.outcome(i)))") }
}

@Test(.enabled(if: hasRealExiftool))
func batchWithNoRequestsReturnsImmediately() async {
    let c = await run(GpsBatchWriter(), [])
    #expect(c.notifiedExactlyOnce(0))
}

@Test(.enabled(if: hasRealExiftool))
func batchNotifiesEveryIndexOnceEvenWhenTaskIsCancelled() async throws {
    let dir = try makeTempDir("cancel")
    defer { try? FileManager.default.removeItem(at: dir) }
    var reqs: [GpsWriteRequest] = []
    for i in 0..<40 {
        reqs.append(request(try makeJpeg(at: dir.appendingPathComponent("c\(i).jpg"), seed: i)))
    }
    let collector = Collector()
    let captured = reqs
    let task = Task {
        await GpsBatchWriter(chunkSize: 5, maxConcurrent: 2).write(captured) { collector.record($0, $1) }
    }
    task.cancel()
    await task.value
    #expect(collector.notifiedExactlyOnce(40))
    // 成功と報告された写真はすべて実際に正しく書けている（書きかけの写真が成功にならない）
    for i in 0..<40 where collector.isSuccess(i) {
        #expect(GpsVerifier.verify(reqs[i]) == nil)
    }
}

@Test func batchFailsAllWhenExiftoolIsMissing() async throws {
    let reqs = (0..<5).map { request(URL(fileURLWithPath: "/tmp/none-\($0).jpg")) }
    for path in [nil, "/nonexistent/exiftool"] as [String?] {
        let c = await run(GpsBatchWriter(exiftoolPath: path), reqs)
        #expect(c.notifiedExactlyOnce(5))
        for i in 0..<5 { #expect(c.failureMessage(i)?.contains("exiftool") == true) }
    }
}

// MARK: - GpsBatchWriter（偽の exiftool）

@Test func batchRejectsLyingExiftoolThroughVerification() async throws {
    let dir = try makeTempDir("lying")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = try makeFakeExiftool(in: dir, body: lyingBody)
    let photos = try (0..<6).map { try makeJpeg(at: dir.appendingPathComponent("l\($0).jpg"), seed: $0) }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, chunkSize: 4, stallTimeout: 10), photos.map { request($0) })
    #expect(c.notifiedExactlyOnce(6))
    for i in 0..<6 {
        // 成功と偽られても、読み直して GPS が無ければ成功にしない
        #expect(c.failureMessage(i)?.contains("読み直し") == true, "添字 \(i): \(String(describing: c.outcome(i)))")
    }
}

@Test(.enabled(if: hasRealExiftool))
func batchRetriesUnresolvedPhotosAfterCrash() async throws {
    let dir = try makeTempDir("crash")
    defer { try? FileManager.default.removeItem(at: dir) }
    let state = dir.appendingPathComponent("state-crashed").path
    // 1 回目の起動だけ、最初の 1 枚を本物の exiftool で書いたあと SIGKILL で死ぬ。2 回目以降は本物
    let fake = try makeFakeExiftool(in: dir, body: """
    if [ ! -e "\(state)" ]; then
      touch "\(state)"
      sed -n '1,/^-execute0$/p' | "\(realExiftool!)" "$@"
      kill -9 $$
    fi
    exec "\(realExiftool!)" "$@"
    """)
    let photos = try (0..<8).map { try makeJpeg(at: dir.appendingPathComponent("k\($0).jpg"), seed: $0) }
    let reqs = photos.map { request($0) }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, chunkSize: 8, stallTimeout: 10), reqs)
    #expect(c.notifiedExactlyOnce(8))
    for i in 0..<8 {
        #expect(c.isSuccess(i), "添字 \(i): \(String(describing: c.outcome(i)))")
        #expect(GpsVerifier.verify(reqs[i]) == nil)
    }
}

@Test(.enabled(if: hasRealExiftool))
func batchRemovesTmpLeftByCrashBeforeRetry() async throws {
    let dir = try makeTempDir("crash-tmp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let state = dir.appendingPathComponent("state-crashed").path
    // 1 回目: 書き込み中に死んだふりをして一時ファイルを残す（書き込み前には無かったもの）
    let target = try makeJpeg(at: dir.appendingPathComponent("t.jpg"))
    let fake = try makeFakeExiftool(in: dir, body: """
    if [ ! -e "\(state)" ]; then
      touch "\(state)"
      echo partial > "\(target.path)_exiftool_tmp"
      kill -9 $$
    fi
    exec "\(realExiftool!)" "$@"
    """)
    let req = request(target)
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), [req])
    #expect(c.isSuccess(0), "\(String(describing: c.outcome(0)))")
    #expect(!FileManager.default.fileExists(atPath: target.path + "_exiftool_tmp"))
    #expect(GpsVerifier.verify(req) == nil)
}

@Test(.enabled(if: hasRealExiftool))
func batchFailsPhotoWhenExiftoolKeepsCrashing() async throws {
    let dir = try makeTempDir("crash-always")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = try makeFakeExiftool(in: dir, body: "kill -9 $$")
    let photos = try (0..<3).map { try makeJpeg(at: dir.appendingPathComponent("z\($0).jpg"), seed: $0) }
    let before = try photos.map { try fileBytes($0) }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), photos.map { request($0) })
    #expect(c.notifiedExactlyOnce(3))
    for i in 0..<3 {
        #expect(c.failureMessage(i)?.isEmpty == false)
        #expect(try fileBytes(photos[i]) == before[i]) // 元の写真は無傷
    }
}

@Test(.enabled(if: hasRealExiftool))
func batchKillsStalledProcessAndRetries() async throws {
    let dir = try makeTempDir("stall")
    defer { try? FileManager.default.removeItem(at: dir) }
    let state = dir.appendingPathComponent("state-stalled").path
    // 1 回目: SIGTERM を無視して止まる（sleep に置き換わるので孫プロセスは残らない）。
    // SIGKILL で確実に死ぬので再試行してよい。2 回目以降は本物。
    // 孫プロセスが残る場合は再試行しない（batchDoesNotRetryOrCleanUpWhenGrandchildHoldsPipes で確認）
    let fake = try makeFakeExiftool(in: dir, body: """
    if [ ! -e "\(state)" ]; then
      touch "\(state)"
      trap '' TERM
      exec sleep 30
    fi
    exec "\(realExiftool!)" "$@"
    """)
    let photos = try (0..<4).map { try makeJpeg(at: dir.appendingPathComponent("s\($0).jpg"), seed: $0) }
    let reqs = photos.map { request($0) }
    let start = Date()
    let c = await run(GpsBatchWriter(exiftoolPath: fake, chunkSize: 4, stallTimeout: 0.6), reqs)
    let elapsed = Date().timeIntervalSince(start)
    #expect(c.notifiedExactlyOnce(4))
    for i in 0..<4 {
        #expect(c.isSuccess(i), "添字 \(i): \(String(describing: c.outcome(i)))")
    }
    #expect(elapsed < 20, "停止の検出と強制終了が遅すぎる: \(elapsed) 秒") // sleep 30 の完了を待っていない
}

@Test func batchFailsStalledPhotosWhenRetryAlsoStalls() async throws {
    let dir = try makeTempDir("stall-always")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = try makeFakeExiftool(in: dir, body: "trap '' TERM\nsleep 30 &\nwait")
    let photos = try (0..<2).map { try makeJpeg(at: dir.appendingPathComponent("s\($0).jpg"), seed: $0) }
    let before = try photos.map { try fileBytes($0) }
    let start = Date()
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 0.5), photos.map { request($0) })
    #expect(c.notifiedExactlyOnce(2))
    for i in 0..<2 {
        #expect(c.failureMessage(i)?.isEmpty == false)
        #expect(try fileBytes(photos[i]) == before[i])
    }
    #expect(Date().timeIntervalSince(start) < 25)
}

@Test func batchSurvivesExiftoolThatDiesBeforeReadingStdin() async throws {
    let dir = try makeTempDir("sigpipe")
    defer { try? FileManager.default.removeItem(at: dir) }
    // 標準入力を読まずに即終了する。書き込み側が SIGPIPE で落ちないこと
    let fake = try makeFakeExiftool(in: dir, body: "exit 3")
    // 長い日本語パスを 25 枚分渡す（子が死んだ後に書き込みが走っても落ちないことの確認）
    let longName = String(repeating: "あ", count: 80)
    var reqs: [GpsWriteRequest] = []
    for i in 0..<25 {
        reqs.append(request(dir.appendingPathComponent("\(longName)\(i).jpg")))
    }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), reqs)
    #expect(c.notifiedExactlyOnce(25))
    for i in 0..<25 { #expect(c.failureMessage(i) != nil) }
}

@Test(.enabled(if: hasRealExiftool))
func singleWriteStillWorksAndReportsErrors() throws {
    let dir = try makeTempDir("single")
    defer { try? FileManager.default.removeItem(at: dir) }
    let ok = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    try GpsWriter.write(request(ok))
    #expect(GpsVerifier.verify(request(ok)) == nil)

    let broken = dir.appendingPathComponent("broken.jpg")
    try Data("x".utf8).write(to: broken)
    #expect(throws: GpsWriteError.self) { try GpsWriter.write(request(broken)) }
}

@Test func singleWriteStopsWhenExiftoolStalls() throws {
    let dir = try makeTempDir("single-stall")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = try makeFakeExiftool(in: dir, body: "trap '' TERM\nsleep 30 &\nwait")
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let start = Date()
    #expect(throws: GpsWriteError.self) {
        try GpsWriter.write(request(photo), exiftoolPath: fake, stallTimeout: 0.5)
    }
    #expect(Date().timeIntervalSince(start) < 25)
}

@Test func singleWriteDoesNotHangOnLargeOutput() throws {
    let dir = try makeTempDir("single-big")
    defer { try? FileManager.default.removeItem(at: dir) }
    // 標準エラー・標準出力へ 1MB 以上を吐いてから失敗する。終了を待ってから読む実装だとパイプが詰まって固まる
    let fake = try makeFakeExiftool(in: dir, body: """
    head -c 2000000 /dev/zero | tr '\\0' 'x' >&2
    head -c 2000000 /dev/zero | tr '\\0' 'y'
    exit 1
    """)
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    #expect(throws: GpsWriteError.self) {
        try GpsWriter.write(request(photo), exiftoolPath: fake, stallTimeout: 20)
    }
}

// MARK: - レビュー指摘の修正（注入・不正座標・一時ファイル・孫プロセスなど）

/// 起動のたびに 1 行足す偽 exiftool の前置き。`\(count)` の行数が起動回数
private func countLaunches(_ countFile: String) -> String { "echo x >> \"\(countFile)\"\n" }

private func launchCount(_ countFile: String) -> Int {
    guard let text = try? String(contentsOfFile: countFile, encoding: .utf8) else { return 0 }
    return text.split(separator: "\n").count
}

@Test func lineBreakDetectionWorksOnBytesNotCharacters() {
    // Swift では "\r\n" が 1 文字なので、文字単位の contains では見逃す
    #expect(GpsBatchWriter.needsDirectArgument("/tmp/IMG.jpg\r\n-all=\r\n.jpg"))
    #expect(GpsBatchWriter.needsDirectArgument("/tmp/a\nb.jpg"))
    #expect(GpsBatchWriter.needsDirectArgument("/tmp/a\rb.jpg"))
    #expect(!GpsBatchWriter.needsDirectArgument("/tmp/plain.jpg"))
}

@Test(.enabled(if: hasRealExiftool))
func batchDoesNotLetCrlfNameInjectArgumentsIntoOtherPhoto() async throws {
    let dir = try makeTempDir("crlf")
    defer { try? FileManager.default.removeItem(at: dir) }
    // 依頼していない写真。先に GPS を書いておけば、-all= が走れば確実にバイト列が変わる
    let victim = try makeJpeg(at: dir.appendingPathComponent("IMG.jpg"), seed: 7)
    try GpsWriter.write(request(victim, lat: 1, lon: 2, ele: nil))
    let before = try fileBytes(victim)
    // 名前に CRLF を含む写真（標準入力に入れると IMG.jpg と -all= の行に分かれる）
    let evil = try makeJpeg(at: dir.appendingPathComponent("IMG.jpg\r\n-all=\r\n.jpg"), seed: 8)
    let plain = try makeJpeg(at: dir.appendingPathComponent("plain.jpg"), seed: 9)
    let c = await run(GpsBatchWriter(), [request(evil), request(plain)])
    #expect(c.notifiedExactlyOnce(2))
    #expect(c.isSuccess(1))
    #expect(try fileBytes(victim) == before) // 依頼していない写真は 1 バイトも変わらない
}

@Test func batchFailsPhotoWhoseValueContainsLineBreakWithoutLaunching() async throws {
    let dir = try makeTempDir("lb-value")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count) + lyingBody)
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let before = try fileBytes(photo)
    let rewrite = LocalTimeRewrite(offsetStr: "+09:00", localDto: "2026:04:13 12:00:00\r\n-all=")
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), [request(photo, rewrite: rewrite)])
    #expect(c.failureMessage(0)?.contains("改行") == true, "\(String(describing: c.outcome(0)))")
    #expect(launchCount(count) == 0)
    #expect(try fileBytes(photo) == before)
}

@Test func batchRejectsNonFiniteAndOutOfRangeCoordinatesWithoutLaunching() async throws {
    let dir = try makeTempDir("badcoord")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count) + lyingBody)
    let cases: [(Double, Double, Double?)] = [
        (.nan, 139, nil), (35, .nan, nil), (.infinity, 139, nil), (35, -.infinity, nil),
        (90.0001, 139, nil), (-91, 139, nil), (35, 180.5, nil), (35, -181, nil),
        (35, 139, .nan), (35, 139, .infinity),
    ]
    let photos = try cases.indices.map { try makeJpeg(at: dir.appendingPathComponent("n\($0).jpg"), seed: $0) }
    let before = try photos.map { try fileBytes($0) }
    let reqs = zip(photos, cases).map { request($0, lat: $1.0, lon: $1.1, ele: $1.2) }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), reqs)
    #expect(c.notifiedExactlyOnce(cases.count))
    for i in cases.indices {
        #expect(c.failureMessage(i)?.isEmpty == false, "ケース \(i): \(String(describing: c.outcome(i)))")
        #expect(try fileBytes(photos[i]) == before[i])
    }
    #expect(launchCount(count) == 0)

    // 同じ NaN の重複も「内容違いの重複」ではなく不正な座標として弾く
    let dup = try makeJpeg(at: dir.appendingPathComponent("dup.jpg"))
    let c2 = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10),
                       [request(dup, lat: .nan), request(dup, lat: .nan)])
    #expect(c2.failureMessage(1)?.contains("不正") == true, "\(String(describing: c2.outcome(1)))")
    #expect(launchCount(count) == 0)
}

@Test func singleWriteRejectsInvalidCoordinatesWithoutLaunching() throws {
    let dir = try makeTempDir("single-badcoord")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count))
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    for req in [request(photo, lat: .nan), request(photo, lon: 200), request(photo, ele: .infinity)] {
        #expect(throws: GpsWriteError.self) {
            try GpsWriter.write(req, exiftoolPath: fake, stallTimeout: 5)
        }
    }
    #expect(launchCount(count) == 0)
}

@Test func verifierTreatsNaNAsMismatch() {
    let url = URL(fileURLWithPath: "/tmp/none.jpg")
    let gps: [CFString: Any] = [
        kCGImagePropertyGPSLatitude: 35.0, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 139.0, kCGImagePropertyGPSLongitudeRef: "E",
        kCGImagePropertyGPSAltitude: 10.0, kCGImagePropertyGPSAltitudeRef: 0,
    ]
    let props: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps]
    #expect(GpsVerifier.compare(request(url, lat: 35, lon: 139, ele: 10), properties: props) == nil)
    #expect(GpsVerifier.compare(request(url, lat: .nan, lon: 139, ele: 10), properties: props) != nil)
    #expect(GpsVerifier.compare(request(url, lat: 35, lon: .nan, ele: 10), properties: props) != nil)
    #expect(GpsVerifier.compare(request(url, lat: 35, lon: 139, ele: .nan), properties: props) != nil)
}

@Test(.enabled(if: hasRealExiftool))
func batchKeepsSecondUnresolvedPhotosTmpFile() async throws {
    let dir = try makeTempDir("second-tmp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let state = dir.appendingPathComponent("state-crashed").path
    let a = try makeJpeg(at: dir.appendingPathComponent("a.jpg"), seed: 1)
    let b = try makeJpeg(at: dir.appendingPathComponent("b.jpg"), seed: 2)
    let d = try makeJpeg(at: dir.appendingPathComponent("d.jpg"), seed: 3)
    // 1 回目: 実行中に 1 枚目と 2 枚目の一時ファイルが現れ、そのまま死ぬ。2 回目以降は本物
    let fake = try makeFakeExiftool(in: dir, body: """
    if [ ! -e "\(state)" ]; then
      touch "\(state)"
      echo first > "\(a.path)_exiftool_tmp"
      echo second > "\(b.path)_exiftool_tmp"
      kill -9 $$
    fi
    exec "\(realExiftool!)" "$@"
    """)
    let reqs = [request(a), request(b), request(d)]
    let c = await run(GpsBatchWriter(exiftoolPath: fake, chunkSize: 3, stallTimeout: 10), reqs)
    #expect(c.notifiedExactlyOnce(3))
    #expect(c.isSuccess(0), "\(String(describing: c.outcome(0)))")             // 最初の未確定: 一時ファイルを消して再試行
    #expect(!FileManager.default.fileExists(atPath: a.path + "_exiftool_tmp"))
    #expect(c.failureMessage(1)?.contains("一時ファイル") == true)               // 2 枚目: 消さず failure
    #expect(try fileBytes(URL(fileURLWithPath: b.path + "_exiftool_tmp")) == Data("second\n".utf8))
    #expect(GpsVerifier.verify(reqs[1]) != nil)                                   // 書いていない
    #expect(c.isSuccess(2), "\(String(describing: c.outcome(2)))")
}

@Test(.enabled(if: hasRealExiftool))
func batchRecheckesTmpJustBeforeLaunchAndKeepsPhotoNumbering() async throws {
    let dir = try makeTempDir("recheck")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try makeJpeg(at: dir.appendingPathComponent("a.jpg"), seed: 1)
    let b = try makeJpeg(at: dir.appendingPathComponent("b.jpg"), seed: 2)
    let d = try makeJpeg(at: dir.appendingPathComponent("d.jpg"), seed: 3)
    // 計画（makeJobs）のあと・起動の前に一時ファイルが現れた状況を、attempt を通さず
    // makeJobs 済みの計画へ後から足して再現する
    let reporterBox = Collector()
    let reporter = ResultReporter(count: 3, onResult: { reporterBox.record($0, $1) })
    let jobs = GpsBatchWriter.makeJobs([request(a), request(b), request(d)], chunkSize: 3, reporter: reporter)
    try Data("後から現れた".utf8).write(to: URL(fileURLWithPath: b.path + "_exiftool_tmp"))
    let worker = BatchWorker(exiftoolPath: realExiftool!, stallTimeout: 10, reporter: reporter, cancel: CancelFlag())
    for job in jobs { worker.process(job) }
    reporter.reportRemaining(.failure("未通知"))
    #expect(reporterBox.isSuccess(0), "\(String(describing: reporterBox.outcome(0)))")
    #expect(reporterBox.failureMessage(1)?.contains("一時ファイル") == true)
    #expect(reporterBox.isSuccess(2), "\(String(describing: reporterBox.outcome(2)))") // 番号がずれていない
    #expect(try fileBytes(URL(fileURLWithPath: b.path + "_exiftool_tmp")) == Data("後から現れた".utf8))
    #expect(GpsVerifier.verify(request(b)) != nil)
}

@Test(.enabled(if: hasRealExiftool))
func batchCleansTmpEvenWhenCancelledDuringCrash() async throws {
    let dir = try makeTempDir("cancel-crash")
    defer { try? FileManager.default.removeItem(at: dir) }
    let started = dir.appendingPathComponent("started").path
    let go = dir.appendingPathComponent("go").path
    let target = try makeJpeg(at: dir.appendingPathComponent("t.jpg"))
    let before = try fileBytes(target)
    // 書き込み中のふりをして一時ファイルを作り、取り消しが届いてから死ぬ
    let fake = try makeFakeExiftool(in: dir, body: """
    echo partial > "\(target.path)_exiftool_tmp"
    touch "\(started)"
    while [ ! -e "\(go)" ]; do sleep 0.05; done
    kill -9 $$
    """)
    let collector = Collector()
    let req = request(target)
    let task = Task {
        await GpsBatchWriter(exiftoolPath: fake, stallTimeout: 30).write([req]) { collector.record($0, $1) }
    }
    for _ in 0..<200 where !FileManager.default.fileExists(atPath: started) {
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    task.cancel()
    try Data().write(to: URL(fileURLWithPath: go))
    await task.value
    #expect(collector.notifiedExactlyOnce(1))
    #expect(collector.failureMessage(0)?.contains("取り消") == true, "\(String(describing: collector.outcome(0)))")
    // 取り消されても、中断で残った一時ファイルは片づける（残ると以後ずっと書けなくなる）
    #expect(!FileManager.default.fileExists(atPath: target.path + "_exiftool_tmp"))
    #expect(try fileBytes(target) == before)
}

@Test func batchAddsStderrToMismatchReasonWhenNoErrorLine() async throws {
    let dir = try makeTempDir("stderr-reason")
    defer { try? FileManager.default.removeItem(at: dir) }
    // Error で始まらない stderr の文（die 等）を出して状態 1 を返すが、写真は書かない
    let fake = try makeFakeExiftool(in: dir, body: """
    while IFS= read -r line; do
      case "$line" in
        "{err "*) n="${line#\\{err }"; n="${n%% *}"; echo "die: something went wrong" >&2; echo "{err $n 1}" >&2 ;;
        -execute*) echo "{ready${line#-execute}}" ;;
      esac
    done
    """)
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), [request(photo)])
    let message = c.failureMessage(0) ?? ""
    #expect(message.contains("読み直し"), "\(message)")
    #expect(message.contains("die: something went wrong"), "\(message)")
    // stderr が無いときは添えない
    let quiet = try makeFakeExiftool(in: dir, body: lyingBody)
    let c2 = await run(GpsBatchWriter(exiftoolPath: quiet, stallTimeout: 10), [request(photo)])
    #expect(c2.failureMessage(0)?.contains("exiftool のメッセージ") == false)
}

@Test(.enabled(if: hasRealExiftool))
func batchSucceedsWhenRetryCrashesAfterWriting() async throws {
    let dir = try makeTempDir("retry-crash-after-write")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    // 1 回目: 何もせず死ぬ。2 回目（再試行）: 本物で書いたあとに死ぬ
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count) + """
    if [ "$(wc -l < "\(count)")" -le 1 ]; then kill -9 $$; fi
    "\(realExiftool!)" "$@"
    kill -9 $$
    """)
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let req = request(photo)
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), [req])
    #expect(c.isSuccess(0), "\(String(describing: c.outcome(0)))")
    #expect(launchCount(count) == 2)
    #expect(GpsVerifier.verify(req) == nil)
}

@Test(.enabled(if: hasRealExiftool))
func batchWritesToSymlinkTargetWhenLinkAndTargetAreBothGiven() async throws {
    let dir = try makeTempDir("symlink")
    defer { try? FileManager.default.removeItem(at: dir) }
    let real = try makeJpeg(at: dir.appendingPathComponent("real.jpg"))
    let link = dir.appendingPathComponent("link.jpg")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let c = await run(GpsBatchWriter(), [request(link), request(real)])
    #expect(c.notifiedExactlyOnce(2))
    #expect(c.isSuccess(0), "\(String(describing: c.outcome(0)))")
    #expect(c.isSuccess(1), "\(String(describing: c.outcome(1)))")
    #expect(GpsVerifier.verify(request(real)) == nil) // 実体に書けている
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil) // リンクのまま

    // 実体の一時ファイルは、リンク経由の依頼でも見つけて書かない
    let real2 = try makeJpeg(at: dir.appendingPathComponent("real2.jpg"))
    let link2 = dir.appendingPathComponent("link2.jpg")
    try FileManager.default.createSymbolicLink(at: link2, withDestinationURL: real2)
    try Data("残骸".utf8).write(to: URL(fileURLWithPath: real2.path + "_exiftool_tmp"))
    let c2 = await run(GpsBatchWriter(), [request(link2)])
    #expect(c2.failureMessage(0)?.contains("一時ファイル") == true, "\(String(describing: c2.outcome(0)))")
    #expect(GpsVerifier.verify(request(real2)) != nil)
}

@Test func batchDoesNotRetryOrCleanUpWhenGrandchildHoldsPipes() async throws {
    let dir = try makeTempDir("grandchild")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    let photo = try makeJpeg(at: dir.appendingPathComponent("a.jpg"))
    let before = try fileBytes(photo)
    // 書き込み中のふりをして一時ファイルを作り、パイプを握った孫プロセスを残したまま親だけ終了する
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count) + """
    echo partial > "\(photo.path)_exiftool_tmp"
    sleep 4 &
    exit 0
    """)
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 0.5), [request(photo)])
    #expect(c.failureMessage(0)?.contains("子プロセス") == true, "\(String(describing: c.outcome(0)))")
    #expect(launchCount(count) == 1) // 再試行しない
    #expect(try fileBytes(URL(fileURLWithPath: photo.path + "_exiftool_tmp")) == Data("partial\n".utf8)) // 消さない
    #expect(try fileBytes(photo) == before)

    // 単発の書き込みも成功扱いにしない
    let photo2 = try makeJpeg(at: dir.appendingPathComponent("b.jpg"))
    let fake2 = try makeFakeExiftool(in: dir, body: "sleep 4 &\nexit 0")
    #expect(throws: GpsWriteError.self) {
        try GpsWriter.write(request(photo2), exiftoolPath: fake2, stallTimeout: 0.5)
    }
}

@Test func runnerDoesNotMarkChildMayRemainOnNormalExit() throws {
    let dir = try makeTempDir("runner-normal")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = try makeFakeExiftool(in: dir, body: "echo out\necho err >&2\nexit 0")
    let result = ExiftoolRunner.run(executable: fake, arguments: [], stdin: nil, stallTimeout: 0.5,
                                    onStdoutLine: { _ in }, onStderrLine: { _ in })
    #expect(!result.childMayRemain)
    #expect(result.terminationStatus == 0)
    // 孫プロセスが残れば印が付く
    let leaky = try makeFakeExiftool(in: dir, body: "sleep 3 &\nexit 0")
    let r2 = ExiftoolRunner.run(executable: leaky, arguments: [], stdin: nil, stallTimeout: 0.5,
                                onStdoutLine: { _ in }, onStderrLine: { _ in })
    #expect(r2.childMayRemain)
}

@Test func batchDoesNotRetryOrdinaryExiftoolErrors() async throws {
    let dir = try makeTempDir("no-retry")
    defer { try? FileManager.default.removeItem(at: dir) }
    let count = dir.appendingPathComponent("count").path
    // 通常のエラー（Error 行 + 状態 1）を返す偽 exiftool
    let fake = try makeFakeExiftool(in: dir, body: countLaunches(count) + """
    while IFS= read -r line; do
      case "$line" in
        "{err "*) n="${line#\\{err }"; n="${n%% *}"; echo "Error: File format error" >&2; echo "{err $n 1}" >&2 ;;
        -execute*) echo "{ready${line#-execute}}" ;;
      esac
    done
    """)
    let photos = try (0..<2).map { try makeJpeg(at: dir.appendingPathComponent("e\($0).jpg"), seed: $0) }
    let c = await run(GpsBatchWriter(exiftoolPath: fake, stallTimeout: 10), photos.map { request($0) })
    #expect(c.notifiedExactlyOnce(2))
    for i in 0..<2 { #expect(c.failureMessage(i)?.contains("File format error") == true) }
    #expect(launchCount(count) == 1)
}

// MARK: - 計測（GEOTAGGER_BENCH_DIR 指定時のみ）

private let benchDir: String? = ProcessInfo.processInfo.environment["GEOTAGGER_BENCH_DIR"]

@Test(.enabled(if: benchDir != nil && hasRealExiftool))
func benchmarkBatchWriteOnCopiedPhotos() async throws {
    let source = URL(fileURLWithPath: benchDir!, isDirectory: true)
    let originals = Array(ExifReader.listJpegs(in: source).prefix(280))
    try #require(!originals.isEmpty)

    // 元の写真には触らない。必ず一時フォルダへコピーしてから書く
    let work = try makeTempDir("bench")
    defer { try? FileManager.default.removeItem(at: work) }
    var reqs: [GpsWriteRequest] = []
    for (i, url) in originals.enumerated() {
        let dest = work.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        reqs.append(request(dest, lat: 35.0 + Double(i) * 0.0001, lon: 139.0, ele: 10))
    }

    let start = Date()
    let c = await run(GpsBatchWriter(), reqs)
    let elapsed = Date().timeIntervalSince(start)
    print("【計測】\(reqs.count) 枚の一括書き込み（検証込み）: \(String(format: "%.2f", elapsed)) 秒")

    #expect(c.notifiedExactlyOnce(reqs.count))
    for i in reqs.indices { #expect(c.isSuccess(i), "添字 \(i): \(String(describing: c.outcome(i)))") }
}
