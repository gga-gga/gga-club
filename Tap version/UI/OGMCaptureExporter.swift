//
//  OGMCaptureExporter.swift
//  SUWARERU
//
//  検証用：誘導を始めた瞬間の OGM（占有格子地図）を iPhone に保存する。
//  空席や空間をシステムがどう認識していたかを、あとで確かめるためのもの。
//
//  保存するもの（1回の誘導開始につき1組）：
//   - 画像（PNG）：誘導画面の「OGM」表示と同じ2D地図に、時刻・空席の数・経路の状態・凡例を書き足したもの。
//     写真アプリ（カメラロール）と、アプリの書類フォルダの OGMCaptures に保存する
//   - データ（JSON）：セルごとのスコア、座席の位置と種類、経路、点群、自分の位置と向き、床の高さ。
//     アプリの書類フォルダの OGMCaptures に保存する
//
//  Info.plist に必要なもの：
//   - 写真アプリへの保存：NSPhotoLibraryAddUsageDescription（無ければ写真アプリには保存しない。落ちない）
//   - 書類フォルダを「ファイル」アプリで見る：UIFileSharingEnabled と LSSupportsOpeningDocumentsInPlace を YES
//     （無くても保存はされる。Mac の Xcode の「Devices and Simulators」からアプリのデータごと取り出せる）
//

import UIKit
import simd

/// 保存する画像・データに書き添える情報（描画スレッドで作り、メインスレッドに渡す）
struct OGMCaptureInfo {
    /// 誘導開始から、案内先が決まるのを最大何秒待ってから保存するか
    static let waitForTargetSeconds: TimeInterval = 2.0

    let date: Date
    let planStatus: String
    let floorY: Float?
    let targetDistance: Float?
    let availableSeatCount: Int
    let personCount: Int
    let trackingText: String
}

@MainActor
enum OGMCaptureExporter {
    /// 画像の大きさ[pt]（2倍の画素数で保存する）と縮尺。横約8.5m・前方約8.6mが入る
    private static let imageSize = CGSize(width: 600, height: 860)
    private static let pointsPerMeter: CGFloat = 70
    private static let headerHeight: CGFloat = 118

    /// 写真アプリに保存してよいか（Info.plist に利用目的が無いまま保存するとアプリが強制終了する）
    private static var canSaveToPhotos: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") != nil
    }

    /// 画像とデータを保存する（メインスレッドで呼ぶ）
    static func save(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) {
        let image = render(snapshot: snapshot, info: info)
        if canSaveToPhotos {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        }
        let png = image.pngData()
        let json = makeJSON(snapshot: snapshot, info: info)
        let baseName = "OGM_" + fileStamp(info.date)
        DispatchQueue.global(qos: .utility).async {
            do {
                let folder = try OGMCaptureExporter.captureFolder()
                if let png {
                    try png.write(to: folder.appendingPathComponent(baseName + ".png"))
                }
                try json.write(to: folder.appendingPathComponent(baseName + ".json"))
                print("OGM capture saved:", baseName)
            } catch {
                print("OGM capture save error:", error)
            }
        }
    }

    /// 書類フォルダの中の保存先（無ければ作る）
    nonisolated static func captureFolder() throws -> URL {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        let folder = documents.appendingPathComponent("OGMCaptures", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: - 画像

    private static func render(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) -> UIImage {
        let bounds = CGRect(origin: .zero, size: imageSize)
        // 画面に出しているものとは別の地図を、画像を作るためだけに作る（進行方向が上）
        let mapView = OGMMapView(frame: bounds)
        mapView.pointsPerMeter = pointsPerMeter
        mapView.update(snapshot)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            // 未観測の背景（地図の描画は背景を塗らない）
            UIColor.systemGray.setFill()
            context.fill(bounds)
            mapView.draw(bounds)
            drawHeader(info: info, snapshot: snapshot, width: imageSize.width, in: context.cgContext)
        }
    }

    private static func drawHeader(info: OGMCaptureInfo, snapshot: OGMMapView.Snapshot,
                                   width: CGFloat, in ctx: CGContext) {
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: headerHeight))

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "ja_JP")
        timeFormatter.dateFormat = "yyyy/MM/dd HH:mm:ss"

        var summary = "空席(確定) \(info.availableSeatCount)　人 \(info.personCount)　\(info.planStatus)"
        if let distance = info.targetDistance {
            summary += String(format: "　案内先まで %.2fm", distance)
        }
        if let floorY = info.floorY {
            summary += String(format: "　床 y=%.2f", floorY)
        }
        let lines = [
            ("誘導開始時の OGM　" + timeFormatter.string(from: info.date), UIFont.boldSystemFont(ofSize: 15)),
            (summary + "　追跡: " + info.trackingText, UIFont.systemFont(ofSize: 12)),
            ("セル：黒=占有 白=空き 灰=未観測　点：緑=walkable 赤=non-walkable", UIFont.systemFont(ofSize: 11)),
            ("丸：橙=案内先 白=空席 濃灰=埋まり　赤線=経路 水色=次に向かう点 緑=終点 青三角=自分", UIFont.systemFont(ofSize: 11))
        ]
        var y: CGFloat = 8
        for (text, font) in lines {
            let rect = CGRect(x: 10, y: y, width: width - 20, height: headerHeight - y)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let used = (text as NSString).boundingRect(with: rect.size, options: [.usesLineFragmentOrigin],
                                                       attributes: attributes, context: nil)
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin], attributes: attributes, context: nil)
            y += ceil(used.height) + 4
        }
    }

    // MARK: - データ

    private static func makeJSON(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) -> Data {
        func xyz(_ p: simd_float3) -> [String: Any] {
            ["x": Double(p.x), "y": Double(p.y), "z": Double(p.z)]
        }

        var root: [String: Any] = [
            "capturedAt": ISO8601DateFormatter().string(from: info.date),
            "planStatus": info.planStatus,
            "availableSeatCount": info.availableSeatCount,
            "personCount": info.personCount,
            "tracking": info.trackingText,
            "cellSize": Double(snapshot.cellSize),
            "note": "座標は ARKit の世界座標（m）。y が上。セルの中心は ((x+0.5)*cellSize, (z+0.5)*cellSize)。score が 0 以下なら占有"
        ]
        if let floorY = info.floorY { root["floorY"] = Double(floorY) }
        if let distance = info.targetDistance { root["targetDistance"] = Double(distance) }
        if let pose = snapshot.cameraPose {
            root["camera"] = ["x": Double(pose.positionXZ.x), "z": Double(pose.positionXZ.y),
                              "forwardX": Double(pose.forwardXZ.x), "forwardZ": Double(pose.forwardXZ.y)]
        }
        root["cells"] = snapshot.cells.map { coord, state -> [String: Any] in
            ["x": coord.x, "z": coord.z, "score": state.score, "occupied": state.isOccupied]
        }
        root["seats"] = snapshot.seats.map { seat -> [String: Any] in
            let kind: String
            switch seat.kind {
            case .target: kind = "target"
            case .empty: kind = "empty"
            case .occupied: kind = "occupied"
            }
            return ["x": Double(seat.positionXZ.x), "z": Double(seat.positionXZ.y), "kind": kind]
        }
        root["path"] = snapshot.path.map(xyz)
        if let steering = snapshot.steeringPoint { root["steeringPoint"] = xyz(steering) }
        root["rawPoints"] = snapshot.rawPoints.map { point -> [String: Any] in
            var entry = xyz(point.worldPosition)
            entry["walkable"] = point.walkability == .walkable
            return entry
        }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }
}
