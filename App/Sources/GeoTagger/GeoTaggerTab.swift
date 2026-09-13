import SwiftUI
import UniformTypeIdentifiers
import GeoTaggerCore

/// 「ジオタグ」タブのルート。HSplitView（左サイドバー | 右ペイン）、
/// 右ペインは VSplitView（地図 / プレビュー / 写真テーブル）。
/// 元 GeoTagger（Electron）の 1 ウィンドウ構成をタブ内の分割ペインで再現する。
struct GeoTaggerTab: View {
    /// 親（ContentView）でこのタブが選択されているか。false → true の遷移で写真フォルダを
    /// 再走査する。TabView は非選択タブのビューも破棄せず保持するため `.onAppear` は
    /// タブ切替で確実には再発火せず、選択状態を親から受け取って判定する必要がある。
    let isActive: Bool

    @StateObject private var viewModel = GeoTaggerViewModel()

    // ペイン寸法（元 app.ts の localStorage 'geo-sidebar-w' / 'geo-bottom-h' 相当）。
    @AppStorage("geoTaggerSidebarWidth") private var sidebarWidth: Double = 280
    @AppStorage("geoTaggerMapHeight") private var mapHeight: Double = 380
    @AppStorage("geoTaggerPreviewHeight") private var previewHeight: Double = 190

    @State private var selectedResult: MatchResult?
    @State private var isDropTargeted = false

    var body: some View {
        HSplitView {
            GpxSidebarView(viewModel: viewModel)
                .frame(minWidth: 240, idealWidth: sidebarWidth, maxWidth: 420)

            VSplitView {
                GeoMapView(
                    mergedGpx: viewModel.mergedGpx,
                    matchResults: viewModel.matchResults,
                    selection: $viewModel.selection
                )
                .frame(minHeight: 200, idealHeight: mapHeight)

                PhotoPreviewPane(result: selectedResult)
                    .frame(minHeight: 130, idealHeight: previewHeight, maxHeight: 320)

                PhotoTableView(results: viewModel.matchResults, selection: $viewModel.selection)
                    .frame(minHeight: 160)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if viewModel.busy, let progress = viewModel.loadProgress {
                loadingOverlay(progress)
            }
        }
        .onChange(of: viewModel.selection) { _, newValue in
            selectedResult = viewModel.matchResults.first { $0.photo.url == newValue }
        }
        .onChange(of: viewModel.matchResults) { _, newResults in
            guard let selection = viewModel.selection else { selectedResult = nil; return }
            selectedResult = newResults.first { $0.photo.url == selection }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // 付与・読み込みの実行中は受け付けない。GPX の追加は matchResults を作り直すため、
            // 付与の書き込み結果を反映する前の状態で上書きしてしまう（ボタン類は busy で
            // 無効化されるが、ドロップだけは無効化の網から漏れる）。
            guard !viewModel.busy else { return false }
            let gpxUrls = urls.filter { $0.pathExtension.lowercased() == "gpx" }
            guard !gpxUrls.isEmpty else { return false }
            viewModel.addGpxFiles(gpxUrls)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            // busy 中はドロップを拒否するので、受け付けられそうな枠線も出さない。
            if isDropTargeted && !viewModel.busy {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        // タブの選択状態が変わるたび（と最初のビュー構築時）に走る。macOS の TabView は
        // 非選択タブのビューも破棄せず保持し、.onAppear / .task の発火はタブ切替で確実には
        // 起きないため、親から受け取った選択状態を唯一の起点にする。id を付けているので
        // ビューが作り直されて再発火しても、ViewModel 側の再入ガードと指紋比較で空振りする。
        .task(id: isActive) {
            guard isActive else { return }
            viewModel.onTabAppear()
        }
    }

    private func loadingOverlay(_ progress: (done: Int, total: Int)) -> some View {
        VStack(spacing: 8) {
            Text("写真を読み込み中…")
            ProgressView(value: Double(progress.done), total: Double(progress.total))
                .frame(width: 240)
            Text("\(progress.done) / \(progress.total)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

#Preview {
    GeoTaggerTab(isActive: true)
}
