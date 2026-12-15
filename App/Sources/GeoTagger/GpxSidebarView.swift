import SwiftUI
import GeoTaggerCore

/// 左サイドバー: GPX リスト・写真フォルダ・TZ 設定・しきい値設定・付与ボタン。
/// 元 index.html の `#sidebar` を SwiftUI Form 風に再現する。
struct GpxSidebarView: View {
    @ObservedObject var viewModel: GeoTaggerViewModel
    @State private var showApplyConfirm = false

    private let tzOffsets: [Int] = Array(-12...14)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                gpxSection
                Divider()
                photoFolderSection
                Divider()
                tzSection
                Divider()
                optionsSection
                Divider()
                applySection
            }
            .padding(12)
        }
        .frame(minWidth: 260, idealWidth: 280)
    }

    // MARK: - GPX

    private var gpxSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("GPX ファイル").font(.headline)

            Button("GeoShutter から読み込む") { viewModel.autoLoadGeoShutter() }
                .disabled(viewModel.busy)
                .frame(maxWidth: .infinity)

            HStack {
                Button("選択…") { chooseGpxFiles() }
                    .disabled(viewModel.busy)
                Button("クリア") { viewModel.clearGpxFiles() }
                    .disabled(viewModel.busy || viewModel.loadedGpxFiles.isEmpty)
            }

            if let gpxLoadProgress = viewModel.gpxLoadProgress {
                ProgressView(value: Double(gpxLoadProgress.done), total: Double(gpxLoadProgress.total))
                Text("GPX を読み込み中… \(gpxLoadProgress.done) / \(gpxLoadProgress.total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if viewModel.loadedGpxFiles.isEmpty {
                Text("ここに GPX をドロップ（複数可）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(viewModel.loadedGpxFiles, id: \.url) { entry in
                        HStack {
                            Text(entry.url.lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(entry.url.path)
                            Spacer()
                            Button {
                                viewModel.removeGpxFile(entry.url)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .disabled(viewModel.busy)
                        }
                    }
                }
            }

            if let summary = viewModel.gpxSummaryText {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func chooseGpxFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.init(filenameExtension: "gpx")].compactMap { $0 }
        if panel.runModal() == .OK {
            viewModel.addGpxFiles(panel.urls)
        }
    }

    // MARK: - 写真フォルダ

    private var photoFolderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("写真フォルダ").font(.headline)
            HStack {
                Text(viewModel.photoFolder?.path ?? "—")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // ボタン 2 個と横並びで幅を食うため中略が強く効く。全体はツールチップで見せる。
                    .help(viewModel.photoFolder?.path ?? "—")
                Spacer()
                Button("更新") { viewModel.refreshPhotoFolder() }
                    .disabled(viewModel.busy || viewModel.photoFolder == nil)
                    .help("写真フォルダをもう一度走査して、増減したファイルを取り込みます")
                Button("選択…") { choosePhotoFolder() }
                    .disabled(viewModel.busy)
            }

            if let loadProgress = viewModel.loadProgress {
                ProgressView(value: Double(loadProgress.done), total: Double(loadProgress.total))
                Text("\(loadProgress.done) / \(loadProgress.total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !viewModel.photoItems.isEmpty {
                Text("\(viewModel.photoItems.count) 枚  ✓ \(viewModel.okCount)件  ⚠ \(viewModel.warningCount)件  — \(viewModel.skipCount)件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if viewModel.noOffsetCount > 0 {
                Text("⚠ OffsetTimeOriginal がないファイルが \(viewModel.noOffsetCount) 枚あります（手動 TZ を検討してください）。")
                    .font(.caption)
                    .foregroundStyle(Palette.warning)
            }

            if !viewModel.overwriteGps && viewModel.skipCount > 0 {
                Text("— \(viewModel.skipCount) 件は既に GPS が付いているためスキップされています。上書きするには下の「既存の GPS タグを上書き」を ON にしてください。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func choosePhotoFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.chooseAndLoadPhotoFolder(url)
        }
    }

    // MARK: - タイムゾーン

    private var tzSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("タイムゾーン").font(.headline)

            Picker("", selection: $viewModel.tzMode) {
                Text("Exif 自動（推奨）").tag(TzMode.auto)
                Text("手動").tag(TzMode.manual)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Picker("オフセット", selection: $viewModel.tzOffsetHours) {
                ForEach(tzOffsets, id: \.self) { h in
                    Text("UTC\(h >= 0 ? "+" : "")\(h)").tag(Double(h))
                }
            }
            .disabled(viewModel.tzMode != .manual)
            .frame(maxWidth: 160)
        }
        // 設定変更は didSet から再マッチを走らせ matchResults を差し替える。付与の実行中に
        // 触られると、書き込み結果の書き戻しと取り合いになるため他のコントロールと揃えて塞ぐ。
        .disabled(viewModel.busy)
    }

    // MARK: - オプション

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("オプション").font(.headline)

            Toggle("既存の GPS タグを上書き", isOn: $viewModel.overwriteGps)

            HStack {
                Text("最大時間差")
                TextField("", value: $viewModel.maxTimeDiff, format: .number)
                    .frame(width: 70)
                Text("秒")
            }

            Toggle("静止ギャップ補完", isOn: $viewModel.stationaryGapFill)

            HStack {
                Text("補完距離閾値")
                TextField("", value: $viewModel.stationaryGapMaxDist, format: .number)
                    .frame(width: 70)
                    .disabled(!viewModel.stationaryGapFill)
                Text("m")
            }
            .opacity(viewModel.stationaryGapFill ? 1.0 : 0.4)
        }
        // tzSection と同じ理由（didSet からの再マッチが付与の書き戻しと競合する）。
        .disabled(viewModel.busy)
    }

    // MARK: - 付与

    private var applySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("付与") { showApplyConfirm = true }
                .disabled(!viewModel.canApply)
                .frame(maxWidth: .infinity)
                .keyboardShortcut(.defaultAction)
                .confirmationDialog(
                    "✓ 完了 \(viewModel.okCount) 件に GPS タグを書き込みます。よろしいですか？",
                    isPresented: $showApplyConfirm,
                    titleVisibility: .visible
                ) {
                    Button("書き込む") { viewModel.startApply() }
                    Button("キャンセル", role: .cancel) {}
                }

            if let progress = viewModel.applyProgress {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                Text("\(progress.done) / \(progress.total)（✓ \(progress.success)\(progress.failed > 0 ? "  ⚠ \(progress.failed)" : "")）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let summary = viewModel.applySummary {
                Text(summary)
                    .font(.caption)
            }

            if !viewModel.applyFailures.isEmpty {
                failureList
            }
        }
    }

    /// 付与に失敗した写真の一覧。件数が多くてもサイドバーが伸びないよう高さを抑えてスクロールさせ、
    /// 行は LazyVStack で必要な分だけ描く。理由は長いので行内では 2 行までにし、全文はツールチップで読める。
    private var failureList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("失敗した写真（\(viewModel.applyFailures.count) 件）")
                .font(.caption)
                .foregroundStyle(Palette.danger)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(viewModel.applyFailures) { failure in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(failure.fileName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(failure.reason)
                                .font(.caption2)
                                .foregroundStyle(Palette.danger)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help("\(failure.fileName)\n\(failure.reason)")
                    }
                }
            }
            .frame(maxHeight: 160)
        }
    }
}
