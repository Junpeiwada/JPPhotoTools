import SwiftUI
import MapKit
import GeoTaggerCore

/// MapKit ラッパ: GPX トラック（白縁取り＋黒線）・写真ピン（赤/選択中は青）・
/// ピン⇔テーブル行の双方向選択連動・標準/衛星切替。元 mapHandler.ts の Leaflet 実装を移植。
///
/// SwiftUI の `Map` は写真 1,000 枚規模でピンごとに View を作るため重い。
/// そのため `MKMapView` を直接使い、軌跡とピンは入力が変わったときだけ差し替える。
struct GeoMapView: View {
    let mergedGpx: GpxData?
    let matchResults: [MatchResult]
    @Binding var selection: URL?

    @State private var isSatellite = false
    /// 「全体表示」ボタンが押された回数。値が変わったら地図側で全体表示を実行する。
    @State private var fitRequest = 0

    var body: some View {
        PhotoMapRepresentable(
            mergedGpx: mergedGpx,
            matchResults: matchResults,
            selection: $selection,
            isSatellite: isSatellite,
            fitRequest: fitRequest
        )
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 8) {
                Button("全体表示") { fitRequest += 1 }
                Button(isSatellite ? "地図" : "衛星") { isSatellite.toggle() }
            }
            .buttonStyle(.borderedProminent)
            .padding(8)
        }
    }
}

// MARK: - NSViewRepresentable

private struct PhotoMapRepresentable: NSViewRepresentable {
    let mergedGpx: GpxData?
    let matchResults: [MatchResult]
    @Binding var selection: URL?
    let isSatellite: Bool
    let fitRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> PinMapView {
        let mapView = PinMapView()
        mapView.delegate = context.coordinator
        mapView.showsZoomControls = true
        mapView.showsCompass = true
        mapView.showsScale = true
        context.coordinator.attach(mapView)
        return mapView
    }

    func updateNSView(_ mapView: PinMapView, context: Context) {
        // 古い Binding を持ち続けないよう、更新のたびに親を差し替える
        context.coordinator.update(mapView, parent: self)
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: PhotoMapRepresentable

        /// 初期表示（日本付近。元実装と同じ）。
        private static let initialRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 35.6, longitude: 139.7),
            span: MKCoordinateSpan(latitudeDelta: 20, longitudeDelta: 20)
        )

        // 前回反映した入力（変わったときだけ計算・差し替えするため）
        private var lastPoints: [GpxPoint] = []
        private var lastMatchResults: [MatchResult] = []
        private var lastSatellite: Bool?
        private var lastFitRequest: Int
        private var lastFittedPointCount = -1

        private var trackRegion: TrackRegion?
        private var trackOverlays: [MKPolyline] = []
        private var casingOverlay: MKPolyline?
        private var annotations: [URL: PhotoPinAnnotation] = [:]
        /// 地図側へ反映済みの選択。Binding との差分検出と、パンの要否判定に使う。
        private var appliedSelection: URL?

        /// 自分が地図を書き換えている間は、デリゲートから Binding へ書き戻さない（循環防止）。
        private var isApplying = false

        /// ビューサイズが 0 の間は setRegion を保留し、レイアウト後に適用する。
        private var pendingRegion: (region: MKCoordinateRegion, animated: Bool)?

        init(parent: PhotoMapRepresentable) {
            self.parent = parent
            self.lastFitRequest = parent.fitRequest
        }

        func attach(_ mapView: PinMapView) {
            mapView.onLayout = { [weak self, weak mapView] in
                guard let self, let mapView else { return }
                self.flushPendingRegion(mapView)
            }
            show(Self.initialRegion, animated: false, in: mapView)
        }

        // MARK: 更新

        func update(_ mapView: PinMapView, parent: PhotoMapRepresentable) {
            self.parent = parent
            isApplying = true
            defer { isApplying = false }

            syncStyle(mapView)
            syncTrack(mapView)
            syncPins(mapView)
            syncSelection(mapView)

            if parent.fitRequest != lastFitRequest {
                lastFitRequest = parent.fitRequest
                fit(mapView, animated: true)
            }
        }

        private func syncStyle(_ mapView: PinMapView) {
            guard lastSatellite != parent.isSatellite else { return }
            lastSatellite = parent.isSatellite
            mapView.preferredConfiguration = parent.isSatellite
                ? MKHybridMapConfiguration()
                : MKStandardMapConfiguration()
        }

        /// 軌跡: 点列が変わったときだけ、間引き・範囲計算・オーバーレイ差し替えを行う。
        private func syncTrack(_ mapView: PinMapView) {
            let points = parent.mergedGpx?.points ?? []
            // 同じバッファなら == は即座に終わる
            // 等しくても別バッファの配列なら持ち替える（以後の比較が同一バッファ判定で即終わるように）
            guard points != lastPoints else { lastPoints = points; return }
            lastPoints = points

            mapView.removeOverlays(trackOverlays)
            trackOverlays = []
            casingOverlay = nil

            let coords = TrackGeometry.decimate(points).map {
                CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
            }
            if !coords.isEmpty {
                // 白縁取りを先に、黒線を後に追加して上に重ねる
                let casing = MKPolyline(coordinates: coords, count: coords.count)
                let line = MKPolyline(coordinates: coords, count: coords.count)
                casingOverlay = casing
                trackOverlays = [casing, line]
                mapView.addOverlays(trackOverlays)
            }
            trackRegion = TrackGeometry.region(for: points)

            // 自動の全体表示は点数が変わったとき（トラック読み込み時）のみ
            if points.count != lastFittedPointCount {
                lastFittedPointCount = points.count
                fit(mapView, animated: true)
            }
        }

        /// ピン: URL と座標の差分で追加・移動・削除する。status だけの変化では何もしない。
        private func syncPins(_ mapView: PinMapView) {
            // 等しくても別バッファの配列なら持ち替える（以後の比較が全件比較にならないように）
            guard parent.matchResults != lastMatchResults else {
                lastMatchResults = parent.matchResults
                return
            }
            lastMatchResults = parent.matchResults

            var wanted: [URL: CLLocationCoordinate2D] = [:]
            wanted.reserveCapacity(parent.matchResults.count)
            for r in parent.matchResults {
                guard let match = r.match else { continue }
                // 不正な座標（NaN・範囲外）のピンは作らない（setCenter が例外を投げるため）
                let coordinate = CLLocationCoordinate2D(latitude: match.point.lat, longitude: match.point.lon)
                guard CLLocationCoordinate2DIsValid(coordinate) else { continue }
                wanted[r.photo.url] = coordinate
            }

            let removed = annotations.keys.filter { wanted[$0] == nil }
            if !removed.isEmpty {
                mapView.removeAnnotations(removed.compactMap { annotations[$0] })
                for url in removed { annotations[url] = nil }
            }

            var added: [PhotoPinAnnotation] = []
            for (url, coordinate) in wanted {
                if let existing = annotations[url] {
                    if existing.coordinate.latitude != coordinate.latitude
                        || existing.coordinate.longitude != coordinate.longitude {
                        existing.coordinate = coordinate
                    }
                } else {
                    let annotation = PhotoPinAnnotation(url: url, coordinate: coordinate)
                    annotations[url] = annotation
                    added.append(annotation)
                }
            }
            if !added.isEmpty { mapView.addAnnotations(added) }
        }

        /// 選択: Binding の値を地図へ反映する。変わったときだけパン（ズームは保つ）。
        private func syncSelection(_ mapView: PinMapView) {
            let desired = parent.selection
            let target = desired.flatMap { annotations[$0] }

            if desired != appliedSelection {
                appliedSelection = desired
                if let target { pan(to: target.coordinate, in: mapView) }
            }

            let current = mapView.selectedAnnotations.first as? PhotoPinAnnotation
            guard current !== target else { return }
            // 前回と今回の 2 個だけを更新する
            if let current { mapView.deselectAnnotation(current, animated: false) }
            if let target { mapView.selectAnnotation(target, animated: false) }
        }

        // MARK: 表示範囲

        private func fit(_ mapView: PinMapView, animated: Bool) {
            guard let r = trackRegion else { return }
            let region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: r.centerLat, longitude: r.centerLon),
                span: MKCoordinateSpan(latitudeDelta: r.latDelta, longitudeDelta: r.lonDelta)
            )
            show(region, animated: animated, in: mapView)
        }

        private func show(_ region: MKCoordinateRegion, animated: Bool, in mapView: PinMapView) {
            guard mapView.bounds.width > 0, mapView.bounds.height > 0 else {
                pendingRegion = (region, animated)
                return
            }
            pendingRegion = nil
            // regionThatFits は緯度が約 85 度を超えると不正な範囲を返し、setRegion が例外を投げる。
            // 通さず直接渡す（緯度 88・90 でも例外が出ないことを実測で確認済み）
            mapView.setRegion(region, animated: animated)
        }

        /// 選択のパン。サイズ確定後は直接動かし、保留中の範囲は古くなるので消す。
        /// サイズ 0 の間は setCenter を呼べないので、保留中の範囲の中心だけを選択座標に置き換える。
        private func pan(to coordinate: CLLocationCoordinate2D, in mapView: MKMapView) {
            if mapView.bounds.width > 0, mapView.bounds.height > 0 {
                pendingRegion = nil
                mapView.setCenter(coordinate, animated: true)
            } else {
                let span = pendingRegion?.region.span ?? Self.initialRegion.span
                pendingRegion = (MKCoordinateRegion(center: coordinate, span: span), true)
            }
        }

        private func flushPendingRegion(_ mapView: PinMapView) {
            guard pendingRegion != nil,
                  mapView.bounds.width > 0, mapView.bounds.height > 0 else { return }
            // レイアウトの最中に setRegion しない。
            // 保留は非同期の中で取り出す（待つ間の fit や選択のパンで更新された範囲を上書きしないため）
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView, let pending = self.pendingRegion,
                      mapView.bounds.width > 0, mapView.bounds.height > 0 else { return }
                self.pendingRegion = nil
                mapView.setRegion(pending.region, animated: pending.animated)
            }
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.lineJoin = .round
            renderer.lineCap = .round
            if polyline === casingOverlay {
                renderer.strokeColor = .white
                renderer.lineWidth = 6
            } else {
                renderer.strokeColor = .black
                renderer.lineWidth = 2
            }
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation is PhotoPinAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: PinAnnotationView.reuseID)
                ?? PinAnnotationView(annotation: annotation, reuseIdentifier: PinAnnotationView.reuseID)
            view.annotation = annotation
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard !isApplying, let annotation = view.annotation as? PhotoPinAnnotation else { return }
            appliedSelection = annotation.url
            pan(to: annotation.coordinate, in: mapView)
            if parent.selection != annotation.url { parent.selection = annotation.url }
        }

        func mapView(_ mapView: MKMapView, didDeselect view: MKAnnotationView) {
            guard !isApplying else { return }
            // 空き地のクリックでは選択を変えない（現行の挙動）。別のピンを選んだ場合は
            // この後 didSelect で選択済みになるので、何も選ばれていないときだけ元に戻す。
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView, !self.isApplying,
                      mapView.selectedAnnotations.isEmpty,
                      let url = self.parent.selection,
                      let annotation = self.annotations[url] else { return }
                self.isApplying = true
                mapView.selectAnnotation(annotation, animated: false)
                self.isApplying = false
            }
        }
    }
}

// MARK: - 地図ビュー（サイズ確定の検知・スクロールでの拡大縮小）

/// レイアウト確定の通知（サイズ 0 の間に出した setRegion の保留解除用）と、スクロールでの拡大縮小を足した MKMapView。
private final class PinMapView: MKMapView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    /// スクロールで、カーソルの下の地点を固定したまま拡大縮小する（元アプリの Leaflet と同じ操作）。
    /// MKMapView の既定では 2 本指スクロールが移動になる。移動はドラッグでできるので置き換える。
    override func scrollWheel(with event: NSEvent) {
        // トラックパッドは細かい量が連続で届き、ホイールは 1 目盛りごとに粗く届くため感度を分ける。
        // 高速に回したときに一気に飛ばないよう、1 回の変化量は抑える。
        let sensitivity = event.hasPreciseScrollingDeltas ? 0.008 : 0.15
        let amount = min(max(event.scrollingDeltaY * sensitivity, -0.5), 0.5)
        guard amount != 0 else { return }
        zoom(by: exp(-amount), around: convert(event.locationInWindow, from: nil))
    }

    /// 表示距離を factor 倍にする（1 未満で拡大）。方位を保つため visibleMapRect ではなくカメラを動かす。
    private func zoom(by factor: Double, around point: CGPoint) {
        let anchor = convert(point, toCoordinateFrom: self)
        guard CLLocationCoordinate2DIsValid(anchor),
              let camera = camera.copy() as? MKMapCamera else { return }

        let oldCenter = camera.centerCoordinate
        let oldDistance = camera.centerCoordinateDistance
        let a = MKMapPoint(anchor)
        let c = MKMapPoint(oldCenter)

        // 地図は東西につながっているので、カーソルまでの差は近い側で取る
        let world = MKMapSize.world.width
        var dx = c.x - a.x
        if dx > world / 2 { dx -= world } else if dx < -world / 2 { dx += world }
        var x = (a.x + dx * factor).truncatingRemainder(dividingBy: world)
        if x < 0 { x += world }
        let y = min(max(a.y + (c.y - a.y) * factor, 0), MKMapSize.world.height)
        let newCenter = MKMapPoint(x: x, y: y).coordinate
        guard CLLocationCoordinate2DIsValid(newCenter) else { return }

        // カメラの距離はメートル。緯度が変わると地図上の縮尺も変わるため補正する
        // （しないと縮小時にカーソルの下の地点がずれていく）
        let scale = MKMetersPerMapPointAtLatitude(newCenter.latitude) / MKMetersPerMapPointAtLatitude(oldCenter.latitude)
        camera.centerCoordinate = newCenter
        camera.centerCoordinateDistance = oldDistance * factor * scale
        setCamera(camera, animated: false)

        // 拡大・縮小の限界では距離が変わらない。中心だけが動き続けないよう元に戻す
        if abs(self.camera.centerCoordinateDistance / oldDistance - 1) < 1e-6 {
            camera.centerCoordinate = oldCenter
            camera.centerCoordinateDistance = oldDistance
            setCamera(camera, animated: false)
        }
    }
}

// MARK: - ピン

private final class PhotoPinAnnotation: NSObject, MKAnnotation {
    let url: URL
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String? { url.lastPathComponent }

    init(url: URL, coordinate: CLLocationCoordinate2D) {
        self.url = url
        self.coordinate = coordinate
    }
}

/// ピン画像（全ピンで共有して再利用する）。
/// 描画ハンドラ方式なので、ライト/ダークの切り替え時に OS が描き直して色が追従する。
@MainActor
private enum PinImages {
    static let normal = make(assetName: "Danger")
    static let selected = make(assetName: "Info")

    /// Palette.danger / Palette.info と同じアセット（動的色）を AppKit 側で直接引く。
    /// SwiftUI の Color を NSColor へ変換すると外観が固定されることがあるため。
    private static func make(assetName: String) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        return NSImage(size: size, flipped: false) { rect in
            let fill = NSColor(named: NSColor.Name(assetName)) ?? .systemRed
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            fill.setFill()
            circle.fill()
            NSColor.white.setStroke()
            circle.lineWidth = 2
            circle.stroke()
            return true
        }
    }
}

private final class PinAnnotationView: MKAnnotationView {
    static let reuseID = "PhotoPin"

    /// 選択中のピンにだけ出すファイル名ラベル。
    private let label = NSTextField(labelWithString: "")

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        // 全ピンを常に表示する（まとめたり間引いたりしない）
        displayPriority = .required
        collisionMode = .none
        canShowCallout = false

        label.font = .systemFont(ofSize: 11)
        label.drawsBackground = true
        label.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.85)
        label.isHidden = true
        addSubview(label)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override var annotation: MKAnnotation? {
        didSet { refresh() }
    }

    override func setSelected(_ selected: Bool, animated: Bool) {
        super.setSelected(selected, animated: animated)
        refresh()
    }

    private func refresh() {
        let name = annotation?.title ?? nil
        image = isSelected ? PinImages.selected : PinImages.normal
        // 全ピンはツールチップでファイル名を見せる
        toolTip = name
        label.stringValue = name ?? ""
        label.sizeToFit()
        label.frame.origin = CGPoint(x: bounds.maxX + 4, y: (bounds.height - label.frame.height) / 2)
        label.isHidden = !isSelected
    }
}
