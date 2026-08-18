import Foundation

/// フォルダ走査とファイル移動の共通ヘルパ。`RawTrash`（RAW/JPG 仕分け）と
/// `DJIPanorama`（パノラマ分離）の両方が使う。
///
/// もともと `RawTrash` の private メソッドだったものを切り出したもの。移動失敗時の
/// ロールバックは写真の消失・複製に直結するため、実装を 1 箇所に集約して両者で共有する。
enum FileMover {

    /// 移動に失敗し、かつ後始末もできなかった場合のエラー。
    ///
    /// copy は成功したが元ファイルを消せず、コピー先の掃除にも失敗した状態を表す。
    /// このとき同じ写真が 2 箇所に残る（複製）。黙って `moveItem` のエラーだけを返すと
    /// 呼び出し元が複製の発生に気づけないため、専用のエラーとして区別する。
    enum MoveError: Error, LocalizedError {
        case duplicated(source: URL, copy: URL)

        var errorDescription: String? {
            switch self {
            case .duplicated(let source, let copy):
                return """
                    ファイルの移動に失敗し、同じ内容が 2 箇所に残りました。\
                    どちらを残すか確認してください: \(source.path) と \(copy.path)
                    """
            }
        }
    }

    /// 対象フォルダ直下の通常ファイルのみ（ディレクトリを除外、再帰なし）。
    static func regularFiles(in url: URL, fm: FileManager) throws -> [URL] {
        let entries = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        return try entries.filter { entry in
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey])
            return values.isRegularFile == true
        }
    }

    /// `src` を `destDir` 直下へ移動する。宛先に同名があれば連番（`name_1.ext`）で退避し、
    /// 写真の上書き消失を防ぐ。まず `moveItem`、失敗時はクロスボリューム対策で copy + remove に
    /// フォールバックする。移動後の名前を変えたい場合は `newName` を渡す。
    @discardableResult
    static func move(_ src: URL, into destDir: URL, as newName: String? = nil, fm: FileManager) throws -> URL {
        let dest = uniqueDestination(for: newName ?? src.lastPathComponent, in: destDir, fm: fm)
        do {
            try fm.moveItem(at: src, to: dest)
        } catch let moveError {
            // クロスボリューム等で rename できないときの copy + remove。ただし copy 成功後に
            // remove が失敗すると同一写真が 2 箇所に残る（複製）ため、その場合はコピー先を
            // 掃除して元 moveItem のエラーを投げ直す。「移動」の不変条件（元が消える）を守り、
            // 失敗を握りつぶさず呼び出し元へ伝える。
            do {
                try fm.copyItem(at: src, to: dest)
                try fm.removeItem(at: src)
            } catch {
                // コピー先を掃除できれば「移動しなかった」状態に戻せるので、元の
                // moveItem エラーを投げ直す。掃除にも失敗した場合は複製が残ったままなので、
                // それと分かるエラーに変えて呼び出し元へ伝える。
                do {
                    try fm.removeItem(at: dest)
                } catch {
                    throw MoveError.duplicated(source: src, copy: dest)
                }
                throw moveError
            }
        }
        return dest
    }

    /// `destDir` 内で衝突しないファイル URL を返す。`name.ext` が既にあれば
    /// `name_1.ext`, `name_2.ext`, … と番号を上げていく。
    static func uniqueDestination(for fileName: String, in destDir: URL, fm: FileManager) -> URL {
        let candidate = destDir.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }

        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var n = 1
        while true {
            let numbered = ext.isEmpty ? "\(base)_\(n)" : "\(base)_\(n).\(ext)"
            let url = destDir.appendingPathComponent(numbered)
            if !fm.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    static func directoryExists(_ url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
