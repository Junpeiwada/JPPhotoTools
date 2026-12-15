import Foundation

public enum GpsWriteError: Error, Sendable {
    case exiftoolNotFound
    case writeFailed(URL, String)
}

/// exiftool プロセス起動による GPS / 日時タグの書き込み。
///
/// 経緯: 当初 ImageIO（CGImageDestinationCopyImageSource）で無劣化書き込みを試みたが、
/// Sony 機の HDR 撮影による MPF 形式 Gain Map（JPEG 内の補助画像）が ImageIO 側の制約で
/// 壊れる（`MPImageType` が `Undefined` 化）ことが実写真での検証で判明し、回避策も
/// 見つからなかった。そのため元 GeoTagger と同じ exiftool 方式（`-overwrite_original` で
/// 無劣化上書き）に戻した。
public enum GpsWriter {
    /// Homebrew の一般的なインストール先を優先的に探す。パッケージ済みアプリはシェルの
    /// PATH を継承しないため、既知パスの直接チェックが必要（元 GeoTagger の main.ts と同じ方式）。
    public static func detectExiftool() -> String? {
        let candidates = ["/opt/homebrew/bin/exiftool", "/usr/local/bin/exiftool", "/usr/bin/exiftool"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    /// 書き込むタグの引数（`-overwrite_original` とパスは含まない）。単発の `write` と
    /// `GpsBatchWriter` で共用する。
    ///
    /// 書き込むタグ（元 GeoTagger と同一）:
    /// - GPSLatitude + GPSLatitudeRef(N/S) / GPSLongitude + GPSLongitudeRef(E/W)
    /// - ele がある場合のみ GPSAltitude + GPSAltitudeRef(0/1)
    /// - localRewrite がある場合のみ DateTimeOriginal / OffsetTimeOriginal /
    ///   OffsetTime / OffsetTimeDigitized
    ///
    /// GPSAltitudeRef は `#` を付けて数値のまま書く。`-GPSAltitudeRef=1` だと exiftool が表示用の
    /// 文字列として解釈し、海面下（1）を指定しても「海抜（0）」で書かれてしまう（exiftool 13.33 で確認。
    /// 負の高度が正の高度として保存される不具合になる）。
    ///
    /// 数値は固定小数で整形する。`Double` の既定の文字列化は微小な値で `1e-05` のような
    /// 指数表記になり、exiftool が正しく解釈できない恐れがあるため。
    static func tagArguments(for request: GpsWriteRequest) -> [String] {
        var args: [String] = [
            "-GPSLatitude=\(fixed(abs(request.lat), 9))",
            "-GPSLatitudeRef=\(request.lat >= 0 ? "N" : "S")",
            "-GPSLongitude=\(fixed(abs(request.lon), 9))",
            "-GPSLongitudeRef=\(request.lon >= 0 ? "E" : "W")",
        ]
        if let ele = request.ele {
            args += ["-GPSAltitude=\(fixed(abs(ele), 4))", "-GPSAltitudeRef#=\(ele >= 0 ? "0" : "1")"]
        }
        if let rewrite = request.localRewrite {
            args += [
                "-DateTimeOriginal=\(rewrite.localDto)",
                "-OffsetTimeOriginal=\(rewrite.offsetStr)",
                "-OffsetTime=\(rewrite.offsetStr)",
                "-OffsetTimeDigitized=\(rewrite.offsetStr)",
            ]
        }
        return args
    }

    /// 書き込む座標が妥当かを調べる。妥当なら nil、不正なら画面に出せる日本語の理由。
    /// NaN・無限大・範囲外は exiftool が Ref だけ書き換えて成功を返すことがあり、読み直し検証も
    /// 素通りしうるため、起動の前に弾く。単発の `write` と `GpsBatchWriter` で共用する。
    static func coordinateError(for request: GpsWriteRequest) -> String? {
        guard request.lat.isFinite, (-90.0...90.0).contains(request.lat) else {
            return "緯度（\(request.lat)）が不正なため、書き込みませんでした"
        }
        guard request.lon.isFinite, (-180.0...180.0).contains(request.lon) else {
            return "経度（\(request.lon)）が不正なため、書き込みませんでした"
        }
        if let ele = request.ele, !ele.isFinite {
            return "高度（\(ele)）が不正なため、書き込みませんでした"
        }
        return nil
    }

    private static func fixed(_ value: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    /// 単発の書き込み。挙動は従来どおり（成功なら戻り、失敗なら throw）。
    /// 標準出力・標準エラーは実行中に並行して読むため、出力が詰まって固まることはない。
    /// 60 秒間まったく出力が無ければ停止とみなして止め、`writeFailed` を投げる。
    public static func write(_ request: GpsWriteRequest) throws {
        try write(request, exiftoolPath: detectExiftool(), stallTimeout: 60)
    }

    static func write(_ request: GpsWriteRequest, exiftoolPath: String?, stallTimeout: TimeInterval) throws {
        guard let exiftoolPath else {
            throw GpsWriteError.exiftoolNotFound
        }

        // 不正な座標では exiftool を起動しない
        if let reason = coordinateError(for: request) {
            throw GpsWriteError.writeFailed(request.url, reason)
        }

        let args = tagArguments(for: request) + ["-overwrite_original", request.url.path]
        let errLines = LockedLines()
        let result = ExiftoolRunner.run(
            executable: exiftoolPath,
            arguments: args,
            stdin: nil,
            stallTimeout: stallTimeout,
            onStdoutLine: { _ in },
            onStderrLine: { errLines.append($0) }
        )

        if let launchError = result.launchError {
            throw GpsWriteError.writeFailed(request.url, launchError)
        }
        if result.stalled {
            throw GpsWriteError.writeFailed(request.url, "exiftool が \(Int(stallTimeout)) 秒間応答しなかったため中断しました")
        }
        // 親が終了しても孫プロセスがパイプを握ったままなら、まだ書き込み中かもしれない。成功にしない
        if result.childMayRemain {
            throw GpsWriteError.writeFailed(request.url, "exiftool の子プロセスが終了していない可能性があり、書き込みが完了したか確認できません")
        }
        guard result.terminationStatus == 0 else {
            let message = errLines.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            throw GpsWriteError.writeFailed(request.url, message.isEmpty ? "exit code \(result.terminationStatus)" : message)
        }
    }
}
