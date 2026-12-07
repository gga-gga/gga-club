//
//  OGMCaptureExporter.swift
//  SUWARERU
//
//  検証用：誘導を始めた瞬間の OGM（占有格子地図）と、誘導の結果・指標を iPhone に保存する。
//  空席や空間をシステムがどう認識していたか、空席までどのくらいかかったかを、あとで確かめるためのもの。
//
//  流れ（1回の誘導につき1組）：
//   1. 誘導を始めた瞬間の地図を作り、まず書類フォルダに仮保存する（途中でアプリが落ちても残るように）
//   2. 誘導が終わったら、結果と指標を書き足して保存し直し、写真アプリにも保存する
//      - 完了：誘導開始 → 到着後の背面タップ3回（終了）までの時間＝完了時間
//      - 中断：誘導中に背面タップ3回を2度（中断）
//      - 確認に戻った：空席が見つからず、状況確認に戻った
//      - 未完了：上のどれでもなく誘導が終わった（画面を閉じた、次の誘導を始めた など）
//   3. 結果の一覧（results.csv）に1行足す
//
//  指標（OGMGuidanceMetrics）：
//   - 到着判定までの時間：誘導開始 → システムが到着と判定した（「到着しました」）まで。完了時間との差は、
//     到着後に席を探したり、操作に迷ったりした時間にあたる
//   - 聞き直しの回数：誘導中の背面タップ2回
//   - 案内先の切り替え：案内中の空席が埋まった・見失った回数（別の空席に切り替えた場合も、代わりが無かった場合も）
//   - 歩いた距離と開始時の経路の長さ：歩いた距離 ÷ 経路の長さ が 1 より大きいほど遠回りした。
//     開始時の経路は、見えている範囲の端までで止まることがある（遠い席では実際の道のりより短く出る）
//
//  保存するもの：
//   - 画像（PNG）：誘導画面の「OGM」表示と同じ2D地図に、時刻・結果・指標・開始時の状態を書き足したもの
//   - データ（JSON）：セルごとのスコア、座席の位置と種類、経路、点群、自分の位置と向き、床の高さ、結果、指標
//   - 一覧（CSV）：誘導ごとに、開始時刻・結果・秒数・指標・開始時の状態
//   保存先：写真アプリ（画像のみ、結果を書き足したもの）と、アプリの書類フォルダの OGMCaptures
//
//  Info.plist に必要なもの：
//   - 写真アプリへの保存：NSPhotoLibraryAddUsageDescription（無ければ写真アプリには保存しない。落ちない）
//   - 書類フォルダを「ファイル」アプリで見る：UIFileSharingEnabled と LSSupportsOpeningDocumentsInPlace を YES
//     （無くても保存はされる。Mac の Xcode の「Devices and Simulators」からアプリのデータごと取り出せる）
//

import UIKit
import simd

/// 保存する画像・データに書き添える、誘導開始時の情報（描画スレッドで作り、メインスレッドに渡す）
struct OGMCaptureInfo {
    /// 誘導開始から、案内先が決まるのを最大何秒待ってから地図を取るか
    static let waitForTargetSeconds: TimeInterval = 2.0

    let date: Date
    let planStatus: String
    let floorY: Float?
    let targetDistance: Float?
    /// 開始時の A* の経路の長さ[m]（経路が無ければ nil）
    let pathLength: Float?
    let availableSeatCount: Int
    let personCount: Int
    let trackingText: String
}

/// 誘導中の指標（メインスレッドで数える）
struct OGMGuidanceMetrics {
    /// 誘導開始から、最初に到着と判定するまで[秒]
    var arrivalSeconds: TimeInterval?
    /// 聞き直し（背面タップ2回）の回数
    var repeatCount = 0
    /// 案内先が埋まった／見失った回数
    var lostOccupied = 0
    var lostSight = 0
    /// 実際に歩いた距離[m]（誘導の終わりに GuidanceWalkMeter から入れる）
    var walkedMeters: Float = 0

    var targetChangeCount: Int { lostOccupied + lostSight }
}

/// 誘導中に実際に歩いた距離を、カメラ位置の移動から積み上げる（stateQueue で保護して使う）
struct GuidanceWalkMeter {
    /// これより小さい動きは積み上げない（立ち止まっているときの揺れを数えないため）
    static let minStepMeters: Float = 0.05
    /// 1周期（0.4秒）にこれより大きく動いたら、位置推定の飛びとみなして数えない
    static let maxStepMeters: Float = 1.5

    private(set) var isRunning = false
    private(set) var meters: Float = 0
    private var lastPosition: simd_float2?

    mutating func start() {
        isRunning = true
        meters = 0
        lastPosition = nil
    }

    /// 止めて、歩いた距離を返す
    mutating func stop() -> Float {
        isRunning = false
        lastPosition = nil
        return meters
    }

    mutating func add(_ position: simd_float3) {
        guard isRunning else { return }
        let xz = simd_float2(position.x, position.z)
        guard let last = lastPosition else {
            lastPosition = xz
            return
        }
        let step = simd_length(xz - last)
        guard step >= Self.minStepMeters else { return }
        if step <= Self.maxStepMeters {
            meters += step
        }
        lastPosition = xz
    }
}

/// 誘導がどう終わったか
enum OGMCaptureOutcome {
    /// 到着後に背面タップ3回で終了した。秒数＝完了時間
    case completed(seconds: TimeInterval)
    /// 誘導中に中断した
    case aborted(seconds: TimeInterval)
    /// 空席が見つからず、状況確認に戻った
    case returnedToCheck(seconds: TimeInterval)
    /// それ以外で誘導が終わった
    case unfinished(seconds: TimeInterval)

    var seconds: TimeInterval {
        switch self {
        case .completed(let s), .aborted(let s), .returnedToCheck(let s), .unfinished(let s): return s
        }
    }

    /// 一覧やデータに書く短い名前
    var code: String {
        switch self {
        case .completed: return "completed"
        case .aborted: return "aborted"
        case .returnedToCheck: return "returned_to_check"
        case .unfinished: return "unfinished"
        }
    }

    /// 画像に書く文
    var headline: String {
        switch self {
        case .completed(let s): return String(format: "完了時間 %.1f秒（誘導開始 → 到着後の3回タップ）", s)
        case .aborted(let s): return String(format: "中断（誘導開始から %.1f秒）", s)
        case .returnedToCheck(let s): return String(format: "空席なしで状況確認に戻った（誘導開始から %.1f秒）", s)
        case .unfinished(let s): return String(format: "未完了（誘導開始から %.1f秒で終了）", s)
        }
    }
}

@MainActor
enum OGMCaptureExporter {
    /// 画像の大きさ[pt]（2倍の画素数で保存する）と縮尺。横約8.5m・前方約7mが入る
    private static let imageSize = CGSize(width: 600, height: 900)
    private static let pointsPerMeter: CGFloat = 70
    private static let headerHeight: CGFloat = 156

    /// 写真アプリに保存してよいか（Info.plist に利用目的が無いまま保存するとアプリが強制終了する）
    private static var canSaveToPhotos: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") != nil
    }

    /// 誘導を始めた瞬間の地図を、書類フォルダに仮保存する（メインスレッドで呼ぶ）
    static func saveDraft(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) {
        writeFiles(snapshot: snapshot, info: info, outcome: nil, metrics: nil)
    }

    /// 誘導が終わったら、結果と指標を書き足して保存し直す。写真アプリにも保存し、一覧に1行足す
    static func saveFinal(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo,
                          outcome: OGMCaptureOutcome, metrics: OGMGuidanceMetrics) {
        let image = writeFiles(snapshot: snapshot, info: info, outcome: outcome, metrics: metrics)
        if canSaveToPhotos {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        }
        appendResult(startedAt: info.date, outcome: outcome, metrics: metrics, info: info)
    }

    /// 一覧に1行足す（地図を取る前に誘導が終わったときは info が nil）
    static func appendResult(startedAt: Date, outcome: OGMCaptureOutcome,
                             metrics: OGMGuidanceMetrics, info: OGMCaptureInfo?) {
        func meters(_ value: Float?) -> String { value.map { String(format: "%.2f", $0) } ?? "" }
        let ratio = detourRatio(walked: metrics.walkedMeters, path: info?.pathLength)
        let cells: [String] = [
            fileStamp(startedAt),
            outcome.code,
            String(format: "%.1f", outcome.seconds),
            metrics.arrivalSeconds.map { String(format: "%.1f", $0) } ?? "",
            String(metrics.repeatCount),
            String(metrics.targetChangeCount),
            String(metrics.lostOccupied),
            String(metrics.lostSight),
            meters(metrics.walkedMeters),
            meters(info?.pathLength),
            ratio.map { String(format: "%.2f", $0) } ?? "",
            info.map { String($0.availableSeatCount) } ?? "",
            info.map { String($0.personCount) } ?? "",
            meters(info?.targetDistance),
            info?.planStatus ?? "",
            info == nil ? "" : "OGM_" + fileStamp(startedAt) + ".png"
        ]
        let line = cells.map { $0.replacingOccurrences(of: ",", with: " ") }.joined(separator: ",") + "\n"
        DispatchQueue.global(qos: .utility).async {
            do {
                try OGMCaptureExporter.appendLine(line)
            } catch {
                print("OGM result append error:", error)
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

    /// results.csv に1行足す。新しく作るときは見出し行を付ける（Excel で文字化けしないよう BOM 付き）
    nonisolated private static func appendLine(_ line: String) throws {
        let url = try captureFolder().appendingPathComponent("results.csv")
        let header = "\u{FEFF}開始時刻,結果,秒,到着判定までの秒,聞き直し,案内先の切り替え,うち埋まった,うち見失った,"
            + "歩いた距離(m),開始時の経路(m),歩いた距離÷経路,空席(確定),人,案内先までの距離(m),経路の状態,画像\n"
        // 小さいファイルなので、読み込んで1行足して書き戻す
        var data = (try? Data(contentsOf: url)) ?? Data(header.utf8)
        data.append(Data(line.utf8))
        try data.write(to: url, options: .atomic)
    }

    /// 歩いた距離 ÷ 開始時の経路の長さ（経路が無い・短すぎるときは nil）
    private static func detourRatio(walked: Float, path: Float?) -> Float? {
        guard let path, path >= 0.3 else { return nil }
        return walked / path
    }

    /// 画像とデータを書類フォルダに書く（同じ誘導なら同じファイル名で上書きする）。作った画像を返す
    @discardableResult
    private static func writeFiles(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo,
                                   outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> UIImage {
        let image = render(snapshot: snapshot, info: info, outcome: outcome, metrics: metrics)
        let png = image.pngData()
        let json = makeJSON(snapshot: snapshot, info: info, outcome: outcome, metrics: metrics)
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
        return image
    }

    // MARK: - 画像

    private static func render(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo,
                               outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> UIImage {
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
            drawHeader(info: info, outcome: outcome, metrics: metrics,
                       width: imageSize.width, in: context.cgContext)
        }
    }

    private static func drawHeader(info: OGMCaptureInfo, outcome: OGMCaptureOutcome?,
                                   metrics: OGMGuidanceMetrics?, width: CGFloat, in ctx: CGContext) {
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: headerHeight))

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "ja_JP")
        timeFormatter.dateFormat = "yyyy/MM/dd HH:mm:ss"

        var lines: [(String, UIFont, UIColor)] = [
            ("誘導開始時の OGM　" + timeFormatter.string(from: info.date), .boldSystemFont(ofSize: 15), .white)
        ]
        if let outcome {
            let color: UIColor
            if case .completed = outcome { color = .systemYellow } else { color = .white }
            lines.append((outcome.headline, .boldSystemFont(ofSize: 17), color))
        } else {
            lines.append(("結果：記録中（誘導が終わると書き足す）", .boldSystemFont(ofSize: 17), .white))
        }
        if let metrics {
            let arrival = metrics.arrivalSeconds.map { String(format: "到着判定 %.1f秒", $0) } ?? "到着判定 なし"
            lines.append(("\(arrival)　聞き直し \(metrics.repeatCount)回　案内先の切り替え \(metrics.targetChangeCount)回"
                          + "（埋まった \(metrics.lostOccupied)・見失った \(metrics.lostSight)）",
                          .systemFont(ofSize: 13), .white))
            var walk = String(format: "歩いた距離 %.2fm", metrics.walkedMeters)
            if let path = info.pathLength {
                walk += String(format: "　開始時の経路 %.2fm", path)
                if let ratio = detourRatio(walked: metrics.walkedMeters, path: path) {
                    walk += String(format: "（%.2f倍）", ratio)
                }
            } else {
                walk += "　開始時の経路 なし"
            }
            lines.append((walk, .systemFont(ofSize: 13), .white))
        }
        var start = "開始時：空席(確定) \(info.availableSeatCount)　人 \(info.personCount)　\(info.planStatus)"
        if let distance = info.targetDistance {
            start += String(format: "　案内先まで %.2fm", distance)
        }
        if let floorY = info.floorY {
            start += String(format: "　床 y=%.2f", floorY)
        }
        lines.append((start + "　追跡: " + info.trackingText, .systemFont(ofSize: 11), .white))

        var y: CGFloat = 8
        for (text, font, color) in lines {
            let rect = CGRect(x: 10, y: y, width: width - 20, height: headerHeight - y)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let used = (text as NSString).boundingRect(with: rect.size, options: [.usesLineFragmentOrigin],
                                                       attributes: attributes, context: nil)
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin], attributes: attributes, context: nil)
            y += ceil(used.height) + 4
        }
    }

    // MARK: - データ

    private static func makeJSON(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo,
                                 outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> Data {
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
        if let outcome {
            root["outcome"] = outcome.code
            root["elapsedSeconds"] = outcome.seconds
        } else {
            root["outcome"] = "in_progress"
        }
        if let metrics {
            var entry: [String: Any] = [
                "repeatCount": metrics.repeatCount,
                "targetChangeCount": metrics.targetChangeCount,
                "lostOccupied": metrics.lostOccupied,
                "lostSight": metrics.lostSight,
                "walkedMeters": Double(metrics.walkedMeters)
            ]
            if let arrival = metrics.arrivalSeconds { entry["arrivalSeconds"] = arrival }
            if let ratio = detourRatio(walked: metrics.walkedMeters, path: info.pathLength) {
                entry["walkedOverPath"] = Double(ratio)
            }
            root["metrics"] = entry
        }
        if let pathLength = info.pathLength { root["startPathLength"] = Double(pathLength) }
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

// MARK: - 誘導の開始と終わりの記録（ViewController から呼ぶ。メインスレッド）

extension ViewController {
    /// 誘導を始めたときに呼ぶ。前の誘導の記録が残っていれば「未完了」として閉じてから始める
    func beginGuidanceRecord() {
        recordGuidanceEnd { .unfinished(seconds: $0) }
        guidanceStartedAt = CACurrentMediaTime()
        guidanceStartedDate = Date()
        guidanceMetrics = OGMGuidanceMetrics()
        stateQueue.sync {
            ogmCaptureRequestedAt = CACurrentMediaTime()
            guidanceWalk.start()
        }
    }

    /// 描画スレッドで取った地図を受け取る。誘導がもう終わっていれば捨てる
    func receiveOGMCapture(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) {
        guard guidanceStartedAt != nil else { return }
        pendingOGMCapture = (snapshot, info)
        OGMCaptureExporter.saveDraft(snapshot: snapshot, info: info)
    }

    /// システムが到着と判定したときに呼ぶ。最初の到着判定までの時間だけを記録する
    func noteGuidanceArrival() {
        guard let startedAt = guidanceStartedAt, guidanceMetrics.arrivalSeconds == nil else { return }
        guidanceMetrics.arrivalSeconds = CACurrentMediaTime() - startedAt
    }

    /// 案内先を失った（埋まった・見失った）回数を数える
    func noteGuidanceTargetEvent(_ event: TargetEvent) {
        guard guidanceStartedAt != nil else { return }
        let reason: TargetLossReason
        switch event {
        case .switched(let lossReason, _), .lost(let lossReason):
            reason = lossReason
        case .unchanged, .selected:
            return
        }
        switch reason {
        case .occupied: guidanceMetrics.lostOccupied += 1
        case .lostSight: guidanceMetrics.lostSight += 1
        }
    }

    /// 誘導が終わったときに呼ぶ（誘導中でなければ何もしない）。結果と指標を書き足して保存する
    func recordGuidanceEnd(_ makeOutcome: (TimeInterval) -> OGMCaptureOutcome) {
        guard let startedAt = guidanceStartedAt else { return }
        let outcome = makeOutcome(CACurrentMediaTime() - startedAt)
        let startedDate = guidanceStartedDate ?? Date()
        guidanceStartedAt = nil
        guidanceStartedDate = nil
        var metrics = guidanceMetrics
        metrics.walkedMeters = stateQueue.sync { () -> Float in
            ogmCaptureRequestedAt = nil
            return guidanceWalk.stop()
        }
        if let capture = pendingOGMCapture {
            pendingOGMCapture = nil
            OGMCaptureExporter.saveFinal(snapshot: capture.snapshot, info: capture.info,
                                         outcome: outcome, metrics: metrics)
        } else {
            OGMCaptureExporter.appendResult(startedAt: startedDate, outcome: outcome, metrics: metrics, info: nil)
        }
    }
}
