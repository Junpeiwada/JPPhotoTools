import SwiftUI
import CoreImage
import GeoTaggerCore

/// 選択写真のプレビューパネル。サムネイル + メタ情報。元 index.html の `#preview-panel` 相当。
struct PhotoPreviewPane: View {
    let result: MatchResult?

    @State private var thumbnail: NSImage?
    /// `thumbnail` がどの写真のものか。
    @State private var loadedURL: URL?
    @Environment(\.displayScale) private var displayScale

    /// 未選択時も選択時と同一の骨格（サムネ枠＋グリッド）を描画する。
    /// 別ビュー階層に分岐させると行クリック時にレイアウトが一気に切り替わって見えるため、
    /// 値だけをプレースホルダ（「—」）に差し替えて骨格は常に同じにする。
    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            Group {
                if let thumbnail {
                    HDRImageView(image: thumbnail)
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .overlay {
                            if result == nil {
                                Image(systemName: "photo")
                                    .font(.largeTitle)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                }
            }
            .frame(minWidth: 140, idealWidth: 220, maxWidth: 280, minHeight: 105, idealHeight: 165, maxHeight: 210)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 12) {
                Text(result?.photo.url.lastPathComponent ?? "写真リストから行を選択")
                    .font(.headline)
                    .foregroundStyle(result == nil ? .secondary : .primary)

                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 28, verticalSpacing: 8) {
                    GridRow {
                        metaRow("撮影時刻", result.map { GeoTaggerFormat.datetimeRaw($0.photo.datetimeRaw, offsetStr: $0.photo.offsetStr) } ?? "—")
                        metaRow("GPX時刻", GeoTaggerFormat.gpxTimeToLocal(result?.match?.point.time, offsetStr: result?.photo.offsetStr))
                    }
                    GridRow {
                        metaRow("座標", result?.match.map { GeoTaggerFormat.coord(lat: $0.point.lat, lon: $0.point.lon, digits: 5) } ?? "—")
                        metaRow("高度", result?.match?.point.ele.map { String(format: "%.1f m", $0) } ?? "—")
                    }
                    GridRow {
                        metaRow("時間差", result?.match.map { Matcher.fmtDiff($0.diffSec) } ?? "—")
                        HStack(spacing: 6) {
                            Text("状態").font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                            Text(result?.statusLabel ?? "—")
                                .foregroundStyle(result.map { GeoTaggerFormat.statusColor($0.status) } ?? .secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .task(id: ThumbnailKey(url: result?.photo.url, scale: displayScale)) {
            await loadThumbnail(for: result?.photo.url)
        }
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
            Text(value).font(.callout)
        }
    }

    /// 背景で表示サイズまで縮小してから表示する。
    /// 原寸の `NSImage` を渡すと描画時にメインスレッドで原寸展開されて画面が止まるため。
    /// 選択が移ると `.task(id:)` が取り消されるので、古い読み込みは破棄され古い結果は表示しない。
    // （HDR 描画は末尾の HDRImageView が担う）
    /// 倍率だけが変わった再読み込みでは、新しい画像ができるまで今の画像を残す（ちらつき防止）。
    private func loadThumbnail(for url: URL?) async {
        if url != loadedURL {
            thumbnail = nil
            loadedURL = nil
        }
        guard let url else { return }
        let scale = max(displayScale, 1)
        let work = Task.detached(priority: .userInitiated) {
            PreviewLoader.load(url: url, backingScale: scale)
        }
        // 切り出した読み込みへも取り消しを伝える（detached は親の取り消しを引き継がない）
        let loaded = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled else { return }
        thumbnail = loaded?.image
        loadedURL = loaded == nil ? nil : url
    }
}

/// `.task(id:)` のキー。写真か表示倍率のどちらが変わっても読み込み直す。
private struct ThumbnailKey: Equatable {
    let url: URL?
    let scale: CGFloat
}

/// 背景スレッドから MainActor へ渡すための入れ物（生成後は変更しない NSImage だけを運ぶ）。
private struct LoadedPreview: @unchecked Sendable {
    let image: NSImage
}

/// プレビュー画像の読み込みと縮小。
private enum PreviewLoader {
    /// 枠の最大サイズ（pt）。`body` の `.frame(maxWidth: 280, maxHeight: 210)` と合わせる。
    static let maxPointSize = CGSize(width: 280, height: 210)

    /// CIContext はスレッドセーフ（生成が重いので使い回す）。
    private static let ciContext = CIContext()

    static func load(url: URL, backingScale: CGFloat) -> LoadedPreview? {
        if let small = downscaled(url: url, backingScale: backingScale) {
            return small
        }
        // 縮小に失敗しても画像が出なくならないよう、従来どおりの読み込みへ戻す
        guard !Task.isCancelled, let image = NSImage(contentsOf: url) else { return nil }
        return LoadedPreview(image: image)
    }

    /// ゲインマップ付きは `expandToHDR` で拡張レンジの値に展開して縮小し、
    /// 拡張リニア Display P3 の浮動小数 CGImage にする（1.0 超の輝度を保つため）。
    /// EXIF の向きは `applyOrientationProperty` で反映し、縦横比は一様な縮尺で保つ。
    private static func downscaled(url: URL, backingScale: CGFloat) -> LoadedPreview? {
        guard let ci = CIImage(contentsOf: url, options: [.expandToHDR: true, .applyOrientationProperty: true]),
              let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        else { return nil }
        let extent = ci.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return nil }

        let scale = min(
            maxPointSize.width * backingScale / extent.width,
            maxPointSize.height * backingScale / extent.height,
            1
        )
        // Lanczos は外側の透明を混ぜて外周が半透明になるので、端を延長してから縮小し、
        // 出力は縮小後サイズの有限矩形で切り出す（原点が 0 でない extent も考慮する）。
        let scaled: CIImage
        let outRect: CGRect
        if scale < 1 {
            scaled = ci.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: 1.0,
            ])
            outRect = CGRect(
                x: extent.minX * scale,
                y: extent.minY * scale,
                width: (extent.width * scale).rounded(),
                height: (extent.height * scale).rounded()
            )
        } else {
            scaled = ci
            outRect = extent
        }
        guard !Task.isCancelled, outRect.width >= 1, outRect.height >= 1,
              let cg = ciContext.createCGImage(scaled, from: outRect, format: .RGBAh, colorSpace: colorSpace)
        else { return nil }
        // 点（pt）サイズ = ピクセル / backingScale にして Retina で等倍描画させる
        let size = NSSize(width: CGFloat(cg.width) / backingScale, height: CGFloat(cg.height) / backingScale)
        return LoadedPreview(image: NSImage(cgImage: cg, size: size))
    }
}

/// `NSImageView` を EDR（HDR）描画有効でラップする。
/// SwiftUI の `Image(nsImage:)` は EDR 描画パスを持たず SDR にクランプされるため、
/// HDR 画像（ゲインマップ付き HEIC/JPEG など）を正しく表示するには AppKit のビューが必要。
private struct HDRImageView: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.imageAlignment = .alignCenter
        // 拡張ダイナミックレンジで描画（対応ディスプレイでハイライトが伸びる）
        view.preferredImageDynamicRange = .high
        // 枠に追従して縮小できるよう圧縮抵抗を下げる
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = image
        return view
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        nsView.image = image
        nsView.preferredImageDynamicRange = .high
    }
}
