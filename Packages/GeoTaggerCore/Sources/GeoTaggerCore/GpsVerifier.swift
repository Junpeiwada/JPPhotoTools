import Foundation
import ImageIO

/// 書き込み後の読み直し検証。
///
/// exiftool が成功を返しても、実際にファイルへ意図した値が入っているとは限らない
/// （途中で壊れた・別の処理が上書きした等）。そのため ImageIO で読み直し、依頼内容と照合する。
/// 照合に使うのは書き込んだタグだけ（高度が nil なら高度は照合しない。localRewrite が nil なら
/// 日時・オフセットは照合しない）。
public enum GpsVerifier {
    /// 緯度・経度の許容差（度）。exiftool は度分秒の有理数で書くため丸めが入る。
    /// 1e-5 度は約 1.1 m で、GPX の精度より十分小さく、取り違えは検出できる。
    public static let coordinateTolerance = 1e-5
    /// 高度の許容差（m）
    public static let altitudeTolerance = 0.05

    /// 一致なら nil、不一致なら画面に出せる日本語の理由を返す。
    public static func verify(_ request: GpsWriteRequest) -> String? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard
            let source = CGImageSourceCreateWithURL(request.url as CFURL, options as CFDictionary),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any]
        else {
            return "書き込み後に写真を読み直せませんでした"
        }
        return compare(request, properties: properties)
    }

    /// ImageIO のプロパティ辞書と依頼を照合する（ファイルを介さずテストできるよう分離）。
    static func compare(_ request: GpsWriteRequest, properties: [CFString: Any]) -> String? {
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]

        // 緯度（Ref を考慮した符号付き）
        guard let lat = signedCoordinate(gps, valueKey: kCGImagePropertyGPSLatitude,
                                         refKey: kCGImagePropertyGPSLatitudeRef, negativeRef: "S") else {
            return "書き込み後の読み直しで緯度を読み取れませんでした"
        }
        // 比較は「差 <= 許容差 でなければ不一致」の向きにする。NaN は常に不一致になる
        guard abs(lat - request.lat) <= coordinateTolerance else {
            return "書き込み後の読み直しで緯度が一致しませんでした（書いた値 \(request.lat)、読み直した値 \(lat)）"
        }

        // 経度。±180 度は同じ地点なので周回差で比べる
        guard let lon = signedCoordinate(gps, valueKey: kCGImagePropertyGPSLongitude,
                                         refKey: kCGImagePropertyGPSLongitudeRef, negativeRef: "W") else {
            return "書き込み後の読み直しで経度を読み取れませんでした"
        }
        let lonDiff = abs(lon - request.lon)
        guard lonDiff <= coordinateTolerance || abs(lonDiff - 360) <= coordinateTolerance else {
            return "書き込み後の読み直しで経度が一致しませんでした（書いた値 \(request.lon)、読み直した値 \(lon)）"
        }

        // 高度。ele が nil なら書いていないので照合しない
        if let ele = request.ele {
            guard let altRaw = (gps?[kCGImagePropertyGPSAltitude] as? NSNumber)?.doubleValue else {
                return "書き込み後の読み直しで高度を読み取れませんでした"
            }
            let altRef = (gps?[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue ?? 0
            let alt = altRef == 1 ? -abs(altRaw) : abs(altRaw)
            guard abs(alt - ele) <= altitudeTolerance else {
                return "書き込み後の読み直しで高度が一致しませんでした（書いた値 \(ele)、読み直した値 \(alt)）"
            }
        }

        // 日時・オフセット（書き換えた場合のみ）
        if let rewrite = request.localRewrite {
            let dto = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)?.trimmingCharacters(in: .whitespaces)
            if dto != rewrite.localDto {
                return "書き込み後の読み直しで撮影日時が一致しませんでした（書いた値 \(rewrite.localDto)、読み直した値 \(dto ?? "なし")）"
            }
            let offsets: [(String, CFString)] = [
                ("OffsetTimeOriginal", kCGImagePropertyExifOffsetTimeOriginal),
                ("OffsetTime", kCGImagePropertyExifOffsetTime),
                ("OffsetTimeDigitized", kCGImagePropertyExifOffsetTimeDigitized),
            ]
            for (name, key) in offsets {
                let value = (exif?[key] as? String)?.trimmingCharacters(in: .whitespaces)
                if value != rewrite.offsetStr {
                    return "書き込み後の読み直しで \(name) が一致しませんでした（書いた値 \(rewrite.offsetStr)、読み直した値 \(value ?? "なし")）"
                }
            }
        }
        return nil
    }

    /// ImageIO は緯度経度を正の値＋Ref（N/S/E/W）で返す。Ref が読めないときは nil（符号が決まらない）。
    private static func signedCoordinate(_ gps: [CFString: Any]?, valueKey: CFString, refKey: CFString, negativeRef: String) -> Double? {
        guard
            let raw = (gps?[valueKey] as? NSNumber)?.doubleValue,
            let ref = (gps?[refKey] as? String)?.uppercased(),
            !ref.isEmpty
        else { return nil }
        return ref == negativeRef ? -abs(raw) : abs(raw)
    }
}
