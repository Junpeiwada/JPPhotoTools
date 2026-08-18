import SwiftUI
import UniformTypeIdentifiers
import RawTrashCore

/// 「取り込み・整理」タブ。フォルダを受け取り、2 つの操作を提供する:
///
/// - **仕分け** … RAW/JPG ペアを仕分けて孤立 RAW を Del/ へ退避（`RawTrash.sort`）
/// - **DJI ファイル仕分け** … MOV / JPG / DNG / LRF / HTML に分け、パノラマは
///   PANOJPEG へ分離する（`DJISorter.sort`）
///
/// 2 つを 1 ボタンにまとめないのは、対象カメラも作られるフォルダ構成も別物のため。
///
/// 変換系タブ（GainForge / JpegResizer）と違い、ファイル単位のプレビューやバッチ並列は無く、
/// 「フォルダを選ぶ → 仕分ける → 件数を見る」だけの単純なフローなので専用の軽量 UI にする。
struct RawTrashTab: View {
    @State private var folder: URL?
    @State private var isSorting = false
    @State private var result: RawTrash.SortResult?
    @State private var errorMessage: String?
    @State private var isDropTargeted = false
    @State private var isSeparating = false
    @State private var djiResult: DJISorter.SortResult?
    /// 実行確認シートに出す事前集計。`nil` の間はシートを出さない。
    @State private var pendingPreview: DJISorter.Preview?

    /// どちらかの処理中は、もう一方の起動もフォルダの差し替えも受け付けない。
    /// 同じフォルダを 2 つの処理が同時に触ると、走査結果が陳腐化して移動が壊れるため。
    private var isBusy: Bool { isSorting || isSeparating }

    var body: some View {
        VStack(spacing: 20) {
            Text("取り込み・整理")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)

            dropArea

            if let folder {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(folder.path)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button("フォルダを選択…") { chooseFolder() }
                    .disabled(isBusy)
                Button(isSorting ? "仕分け中…" : "仕分けを実行") { runSort() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(folder == nil || isBusy)
                Divider().frame(height: 16)
                Button(isSeparating ? "仕分け中…" : "DJI ファイルを仕分け") { confirmDJISort() }
                    .disabled(folder == nil || isBusy)
                    .help("MOV / JPG / DNG / LRF / HTML に分け、パノラマは PANOJPEG へ分離します")
            }

            if let result {
                resultView(result)
            }
            if let djiResult {
                djiResultView(djiResult)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.danger)
                    .font(.callout)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog(
            "このフォルダを仕分けますか？",
            isPresented: Binding(get: { pendingPreview != nil }, set: { if !$0 { pendingPreview = nil } }),
            presenting: pendingPreview
        ) { _ in
            Button("仕分ける") { runDJISort() }
            Button("キャンセル", role: .cancel) { pendingPreview = nil }
        } message: { preview in
            Text(confirmationMessage(preview))
        }
    }

    /// 確認シートの本文。拡張子だけで振り分ける機能なので、実行前に何が何件動くかを見せる。
    private func confirmationMessage(_ p: DJISorter.Preview) -> String {
        var lines: [String] = []
        if p.panoramaOnly {
            lines.append("写真 \(p.jpg) 件を調べ、パノラマだけを PANOJPEG/ へ移します。")
        } else {
            lines.append("合計 \(p.total) 件を移動します。")
            var parts: [String] = []
            if p.mov > 0  { parts.append("MOV \(p.mov)") }
            if p.jpg > 0  { parts.append("JPG \(p.jpg)") }
            if p.dng > 0  { parts.append("DNG \(p.dng)") }
            if p.lrf > 0  { parts.append("LRF \(p.lrf)") }
            if p.html > 0 { parts.append("HTML \(p.html)") }
            lines.append(parts.joined(separator: " / "))
        }
        lines.append("この操作は取り消せません。")
        return lines.joined(separator: "\n")
    }

    private var dropArea: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
            .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.5))
            .frame(height: 120)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("整理したいフォルダをここにドロップ")
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                guard !isBusy else { return false }
                return loadDroppedFolder(providers)
            }
    }

    private func resultView(_ r: RawTrash.SortResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("仕分け完了（合計 \(r.total) 件）").font(.headline)
            HStack(spacing: 16) {
                countChip("Del", r.deleted, Palette.danger)
                countChip("RAW", r.raw, Palette.info)
                countChip("JPG", r.jpg, Palette.success)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.elevated, in: RoundedRectangle(cornerRadius: 8))
    }

    private func djiResultView(_ r: DJISorter.SortResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if r.panoramaOnly {
                Text(panoramaOnlySummary(r)).font(.headline)
            } else {
                Text("DJI 仕分け完了（合計 \(r.total) 件）").font(.headline)
                HStack(spacing: 16) {
                    countChip("MOV", r.mov, Palette.info)
                    countChip("JPG", r.jpg, Palette.success)
                    countChip("DNG", r.dng, Palette.neutral)
                    countChip("LRF", r.lrf, Palette.neutral)
                    countChip("HTML", r.html, Palette.neutral)
                }
            }
            if r.pano.moved > 0 {
                HStack(spacing: 16) {
                    Text("PANOJPEG").font(.callout.bold())
                    countChip("360", r.pano.count(.sphere360), Palette.info)
                    countChip("Wide", r.pano.count(.wide), Palette.success)
                    countChip("Pano", r.pano.count(.pano), Palette.warning)
                }
            }
            if r.panoramaOnly && r.pano.moved > 0 {
                Text("通常写真 \(r.jpg) 件はそのまま残しました。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !r.failures.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("\(r.failures.count) 件を移動できませんでした", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.danger)
                    ForEach(r.failures.prefix(5), id: \.file) { f in
                        Text("\(f.file.lastPathComponent): \(f.reason)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if r.failures.count > 5 {
                        Text("ほか \(r.failures.count - 5) 件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.elevated, in: RoundedRectangle(cornerRadius: 8))
    }

    /// パノラマ分離のみモードの見出し。0 件のとき「パノラマが無かった」のか
    /// 「そもそも対象の写真が無かった」のかを区別して伝える。
    private func panoramaOnlySummary(_ r: DJISorter.SortResult) -> String {
        if r.pano.moved > 0 {
            return "パノラマ分離完了（\(r.pano.moved) 件を PANOJPEG/ へ）"
        }
        return r.jpg == 0
            ? "対象の写真がフォルダ直下にありませんでした"
            : "パノラマは見つかりませんでした（写真 \(r.jpg) 件を確認）"
    }

    private func countChip(_ label: String, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text("\(label): \(count)").monospacedDigit()
        }
    }

    // MARK: - アクション

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            setFolder(url)
        }
    }

    /// ドロップされた最初のフォルダ URL を受け取る（ファイルは無視）。
    private func loadDroppedFolder(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue
            else { return }
            Task { @MainActor in setFolder(url) }
        }
        return true
    }

    private func setFolder(_ url: URL) {
        folder = url
        result = nil
        djiResult = nil
        pendingPreview = nil
        errorMessage = nil
    }

    private func runSort() {
        guard let folder else { return }
        isSorting = true
        result = nil
        djiResult = nil  // 古い DJI 仕分け結果が残ると、どの操作の結果か分からなくなる
        errorMessage = nil
        Task {
            let outcome: Result<RawTrash.SortResult, Error> = await Task.detached {
                do { return .success(try RawTrash.sort(folderPath: folder)) }
                catch { return .failure(error) }
            }.value
            isSorting = false
            switch outcome {
            case .success(let r):   result = r
            case .failure(let e):   errorMessage = e.localizedDescription
            }
        }
    }

    /// 実行前に件数を数えて確認シートを出す。動かすものが無ければシートを出さずに終える。
    private func confirmDJISort() {
        guard let folder else { return }
        djiResult = nil
        errorMessage = nil
        do {
            let preview = try DJISorter.preview(folderPath: folder)
            if preview.isEmpty {
                djiResult = DJISorter.SortResult(
                    mov: 0, jpg: 0,
                    pano: DJIPanorama.SeparateResult(counts: [:], kept: 0),
                    dng: 0, lrf: 0, html: 0, panoramaOnly: true
                )
                return
            }
            pendingPreview = preview
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// DJI ファイルを種類別サブフォルダへ仕分ける（`DJISorter.sort`）。
    ///
    /// 対象はドロップされたフォルダ直下のみ。直下に JPG しか無い場合は、すでに仕分け済みの
    /// `JPG/` を渡されたものとみなしてパノラマ分離だけを行う（`DJISorter` 側で切り替わる）。
    private func runDJISort() {
        guard let folder else { return }
        pendingPreview = nil
        isSeparating = true
        djiResult = nil
        errorMessage = nil
        Task {
            let outcome: Result<DJISorter.SortResult, Error> = await Task.detached {
                do { return .success(try DJISorter.sort(folderPath: folder)) }
                catch { return .failure(error) }
            }.value
            isSeparating = false
            switch outcome {
            case .success(let r):   djiResult = r
            case .failure(let e):   errorMessage = e.localizedDescription
            }
        }
    }
}

#Preview {
    RawTrashTab()
}
