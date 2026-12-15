import Testing
import Foundation
@testable import GeoTaggerCore

private func pt(_ lat: Double, _ lon: Double) -> GpxPoint {
    GpxPoint(lat: lat, lon: lon, ele: nil, time: Date(timeIntervalSince1970: 0))
}

@Suite("TrackGeometry")
struct TrackGeometryTests {
    @Test func 空の軌跡は空配列とnil() {
        #expect(TrackGeometry.decimate([]).isEmpty)
        #expect(TrackGeometry.region(for: []) == nil)
    }

    @Test func 上限以下はそのまま返す() {
        let points = (0..<10).map { pt(Double($0), Double($0)) }
        let result = TrackGeometry.decimate(points, maxPoints: 10)
        #expect(result.count == 10)
        #expect(result.first == TrackCoordinate(lat: 0, lon: 0))
        #expect(result.last == TrackCoordinate(lat: 9, lon: 9))
    }

    @Test func 上限超えは間引いて先頭と末尾を残す() {
        let points = (0..<1_000_001).map { pt(Double($0 % 90), Double($0 % 180)) }
        let result = TrackGeometry.decimate(points)
        #expect(result.count == TrackGeometry.defaultMaxPoints)
        #expect(result.first == TrackCoordinate(lat: points[0].lat, lon: points[0].lon))
        #expect(result.last == TrackCoordinate(lat: points.last!.lat, lon: points.last!.lon))
    }

    @Test func 間引き後も元の順序を保つ() {
        let points = (0..<20_000).map { pt(0, Double($0) / 20_000 * 100) }
        let result = TrackGeometry.decimate(points)
        for i in 1..<result.count { #expect(result[i].lon >= result[i - 1].lon) }
    }

    @Test func 通常の範囲は余白1_3倍() throws {
        let r = try #require(TrackGeometry.region(for: [pt(35, 139), pt(36, 140)]))
        #expect(abs(r.centerLat - 35.5) < 1e-9)
        #expect(abs(r.centerLon - 139.5) < 1e-9)
        #expect(abs(r.latDelta - 1.3) < 1e-9)
        #expect(abs(r.lonDelta - 1.3) < 1e-9)
    }

    @Test func 点が1つだけなら最小0_01度() throws {
        let r = try #require(TrackGeometry.region(for: [pt(35, 139)]))
        #expect(r.latDelta == 0.01)
        #expect(r.lonDelta == 0.01)
    }

    @Test func 子午線またぎは太平洋側で中心を求める() throws {
        // 東経170 と 西経170 の中心は 180 度付近（幅は 20 度）
        let r = try #require(TrackGeometry.region(for: [pt(0, 170), pt(0, -170)]))
        #expect(abs(abs(r.centerLon) - 180) < 1e-9)
        #expect(abs(r.lonDelta - 26) < 1e-9)
    }

    @Test func 日本から米国西海岸の中心は日付変更線の東側() throws {
        let r = try #require(TrackGeometry.region(for: [pt(35, 139), pt(37, -122)]))
        // 139 と 238 の中点 188.5 → -171.5
        #expect(abs(r.centerLon - (-171.5)) < 1e-9)
    }

    @Test func 地球規模でもspanが不正値にならない() throws {
        let r = try #require(TrackGeometry.region(for: [pt(-90, -180), pt(90, 180), pt(0, 0)]))
        #expect(r.latDelta <= 180)
        #expect(r.lonDelta <= 360)
        #expect(abs(r.centerLat) <= 90)
        #expect(abs(r.centerLon) <= 180)
    }

    @Test func 有限でない座標は無視する() throws {
        let r = try #require(TrackGeometry.region(for: [pt(.nan, 10), pt(35, 139)]))
        #expect(r.latDelta == 0.01)
        #expect(TrackGeometry.region(for: [pt(.nan, .nan)]) == nil)
    }

    @Test func 範囲外とNaNの点はregionで無視する() throws {
        let r = try #require(TrackGeometry.region(for: [pt(95, 10), pt(35, 400), pt(1e308, 0), pt(.nan, 0), pt(35, 139)]))
        #expect(r.latDelta == 0.01)
        #expect(abs(r.centerLat - 35) < 1e-9)
        #expect(abs(r.centerLon - 139) < 1e-9)
    }

    @Test func 全点が不正ならregionはnil() {
        #expect(TrackGeometry.region(for: [pt(95, 0), pt(0, 400), pt(1e308, 1e308), pt(.nan, .nan)]) == nil)
    }

    @Test func 範囲外とNaNの点はdecimateで無視する() {
        let points = [pt(95, 0), pt(1, 1), pt(0, 400), pt(.nan, 0), pt(2, 2), pt(1e308, 0)]
        #expect(TrackGeometry.decimate(points) == [TrackCoordinate(lat: 1, lon: 1), TrackCoordinate(lat: 2, lon: 2)])
    }

    @Test func 全点が不正ならdecimateは空() {
        #expect(TrackGeometry.decimate([pt(95, 0), pt(0, 400), pt(.nan, 0), pt(1e308, 0)]).isEmpty)
    }

    @Test func 不正な点を除いても間引きの上限と順序と端点を守る() {
        // 3 点に 1 点を不正にした 30,000 点（有効 20,000 点）
        var points: [GpxPoint] = []
        for i in 0..<30_000 {
            points.append(i % 3 == 0 ? pt(95, 0) : pt(0, Double(i) / 30_000 * 100))
        }
        let valid = points.filter { TrackGeometry.isValid(lat: $0.lat, lon: $0.lon) }
        let result = TrackGeometry.decimate(points)
        #expect(result.count == TrackGeometry.defaultMaxPoints)
        #expect(result.first == TrackCoordinate(lat: valid.first!.lat, lon: valid.first!.lon))
        #expect(result.last == TrackCoordinate(lat: valid.last!.lat, lon: valid.last!.lon))
        for i in 1..<result.count { #expect(result[i].lon > result[i - 1].lon) }
        #expect(result.allSatisfy { $0.lat == 0 })
    }
}
