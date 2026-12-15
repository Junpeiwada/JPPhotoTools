import Foundation

/// 地図描画用の座標（MapKit に依存しないため Core 側の独自型）。
public struct TrackCoordinate: Sendable, Equatable {
    public let lat: Double
    public let lon: Double

    public init(lat: Double, lon: Double) {
        self.lat = lat
        self.lon = lon
    }
}

/// 軌跡全体を収める表示範囲（中心と幅）。MKCoordinateRegion に変換できる値域に収めてある。
public struct TrackRegion: Sendable, Equatable {
    public let centerLat: Double
    public let centerLon: Double
    public let latDelta: Double
    public let lonDelta: Double

    public init(centerLat: Double, centerLon: Double, latDelta: Double, lonDelta: Double) {
        self.centerLat = centerLat
        self.centerLon = centerLon
        self.latDelta = latDelta
        self.lonDelta = lonDelta
    }
}

/// 軌跡の間引きと表示範囲の計算（純粋関数）。マッチングは全点で行い、ここは描画専用。
public enum TrackGeometry {
    /// 描画する軌跡の最大点数。
    public static let defaultMaxPoints = 5000

    /// 描画・表示範囲に使える座標か（有限で |lat| <= 90、|lon| <= 180）。MapKit が例外を投げる値を除く条件を 1 か所にまとめる。
    public static func isValid(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && abs(lat) <= 90 && abs(lon) <= 180
    }

    /// 不正な座標を除いたうえで、有効点数が maxPoints を超えるときだけ等間隔に間引く。
    /// 先頭と末尾（有効点のうち）は必ず残す。
    public static func decimate(_ points: [GpxPoint], maxPoints: Int = defaultMaxPoints) -> [TrackCoordinate] {
        // 全点コピーを避けるため、まず有効点数だけを数える
        var validCount = 0
        for p in points where isValid(lat: p.lat, lon: p.lon) { validCount += 1 }
        guard validCount > 0 else { return [] }

        guard validCount > maxPoints, maxPoints >= 2 else {
            var all: [TrackCoordinate] = []
            all.reserveCapacity(validCount)
            for p in points where isValid(lat: p.lat, lon: p.lon) {
                all.append(TrackCoordinate(lat: p.lat, lon: p.lon))
            }
            return all
        }

        var result: [TrackCoordinate] = []
        result.reserveCapacity(maxPoints)
        let last = validCount - 1
        var nextOutput = 0   // 次に取り出す出力番号
        var validIndex = 0   // 有効点の通し番号
        for p in points where isValid(lat: p.lat, lon: p.lon) {
            // 整数演算で目標の通し番号を求める（Double の誤差で末尾を超えないように）。
            // validCount > maxPoints なので目標は単調増加で重複しない
            let target = Int((Int64(nextOutput) * Int64(last)) / Int64(maxPoints - 1))
            if validIndex == target {
                result.append(TrackCoordinate(lat: p.lat, lon: p.lon))
                nextOutput += 1
                if nextOutput == maxPoints { break }
            }
            validIndex += 1
        }
        return result
    }

    /// 全点を収める表示範囲。不正な座標（isValid を満たさない点）は無視し、有効な点が無ければ nil。
    /// - 余白としてスパンを 1.3 倍・最小 0.01 度にする
    /// - 180 度子午線をまたぐ軌跡は、負の経度を +360 して連続な数直線上で求める
    /// - 緯度 180 度・経度 360 度を超える不正な span にならないよう抑える（MKCoordinateRegion が例外を投げるため）
    public static func region(for points: [GpxPoint]) -> TrackRegion? {
        var minLat = Double.infinity, maxLat = -Double.infinity
        var minLon = Double.infinity, maxLon = -Double.infinity
        var found = false
        for p in points where isValid(lat: p.lat, lon: p.lon) {
            found = true
            minLat = min(minLat, p.lat); maxLat = max(maxLat, p.lat)
            minLon = min(minLon, p.lon); maxLon = max(maxLon, p.lon)
        }
        guard found else { return nil }

        // 経度の単純な min/max は 180 度子午線をまたぐ軌跡（例: 日本→米国）で破綻する。
        // 素な span が 180 度を超える場合は太平洋越えとみなし、負の経度を +360 して取り直す。
        if maxLon - minLon > 180 {
            minLon = Double.infinity
            maxLon = -Double.infinity
            for p in points where isValid(lat: p.lat, lon: p.lon) {
                let lon = p.lon < 0 ? p.lon + 360 : p.lon
                minLon = min(minLon, lon); maxLon = max(maxLon, lon)
            }
        }
        var centerLon = (minLon + maxLon) / 2
        if centerLon > 180 { centerLon -= 360 }
        centerLon = min(max(centerLon, -180), 180)
        let centerLat = min(max((minLat + maxLat) / 2, -90), 90)

        return TrackRegion(
            centerLat: centerLat,
            centerLon: centerLon,
            latDelta: min(max((maxLat - minLat) * 1.3, 0.01), 180),
            lonDelta: min(max((maxLon - minLon) * 1.3, 0.01), 360)
        )
    }
}
