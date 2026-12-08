//
//  OGMCaptureExporter.swift
//  SUWARERU
//
//  検証用：到着したときの OGM（占有格子地図）と、誘導の結果・指標を iPhone に保存する。
//  空席や空間をシステムがどう認識していたか、どう歩いて空席までどのくらいかかったかを、あとで確かめるためのもの。
//
//  画像に描くもの：到着したときの地図（セル・座席・自分の位置と向き）に、
//   - 誘導開始時に計算した経路（赤い破線）と、実際に歩いた軌跡（青い線）、スタート地点（白丸）を重ねる
//   - 軌跡の上に5秒ごとの点（10秒ごとに秒数）。点が詰まっている所＝ゆっくり歩いた・止まっていた
//   - 出来事の印：聞＝聞き直し（背面タップ2回）、止＝「止まってください」、替＝案内先の切り替え
//   - 点群（緑・赤の点）と、到着したときの経路は描かない
//   - 上の端に 1m の物差し。地図の上＝スタートから案内先の方向。全体が入るように縮尺を自動で合わせる
//  到着しないまま誘導が終わったときは、誘導開始時の地図に軌跡を重ねる
//
//  流れ（1回の誘導につき1組）：
//   1. 誘導を始めた瞬間の地図と経路を取っておき、書類フォルダに仮保存する（途中でアプリが落ちても残るように）
//   2. 到着と判定した瞬間の地図と、そこまでの軌跡を取り、仮保存し直す
//   3. 誘導が終わったら、結果と指標を書き足して保存し直し、写真アプリにも保存する
//      - 完了：誘導開始 → 到着後の背面タップ3回（終了）までの時間＝完了時間
//      - 中断：誘導中に背面タップ3回を2度（中断）
//      - 確認に戻った：空席が見つからず、状況確認に戻った
//      - 未完了：上のどれでもなく誘導が終わった（画面を閉じた、次の誘導を始めた など）
//   4. 結果の一覧（results.csv）に1行足す
//
//  指標（OGMGuidanceMetrics）：
//   - 到着判定までの時間：誘導開始 → システムが到着と判定した（「到着しました」）まで。完了時間との差は、
//     到着後に席を探したり、操作に迷ったりした時間にあたる
//   - 聞き直しの回数：誘導中の背面タップ2回
//   - 案内先の切り替え：案内中の空席が埋まった・見失った回数（別の空席に切り替えた場合も、代わりが無かった場合も）
//   - 歩いた距離と開始時の経路の長さ：歩いた距離 ÷ 経路の長さ が 1 より大きいほど遠回りした。
//     開始時の経路は、見えている範囲の端までで止まることがある（遠い席では実際の道のりより短く出る）
//   - 「止まってください」の回数：進んでいる途中で向きが大きくずれて、向きを変える段階に戻った回数
//   - 到着時の距離と向きのずれ：到着と判定した瞬間の、空席（座面の中心）までの距離と、空席が正面から
//     何度ずれていたか（右が +）。空席の方を向いて、手が届く位置で到着できたかを確かめる
//
//  保存するもの：
//   - 画像（PNG）：上に書いた地図に、時刻・結果・指標・開始時の状態を書き足したもの
//   - データ（JSON）：セルごとのスコア、座席の位置と種類、開始時の経路、歩いた軌跡、点群、自分の位置と向き、
//     床の高さ、結果、指標（mapMoment：地図が到着時のものか、開始時のものか）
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
    /// 案内の種類と音の設定（例：「立体音響案内（立体音響・倍音ビープ・頭の向き：使う）」）。メインスレッドで入れる
    var guidanceMode = ""
}

/// 誘導中に歩いた軌跡（水平面 x,z）と、各点の誘導開始からの秒数
struct GuidanceTrail {
    var points: [simd_float2] = []
    var seconds: [TimeInterval] = []
}

/// 誘導中の指標（メインスレッドで数える）
struct OGMGuidanceMetrics {
    /// 誘導開始から、最初に到着と判定するまで[秒]
    var arrivalSeconds: TimeInterval?
    /// 到着と判定した瞬間の、空席までの水平距離[m]と、空席の向きのずれ[deg]（右が +）。最後の到着判定のもの
    var arrivalDistance: Float?
    var arrivalYawDeg: Float?
    /// 聞き直し（背面タップ2回）の回数
    var repeatCount = 0
    /// 「止まってください」の回数
    var stopCount = 0
    /// 案内先が埋まった／見失った回数
    var lostOccupied = 0
    var lostSight = 0
    /// 案内先が埋まったときの、スコアを下げた出来事（1回の「埋まった」につき1つ。例：「12.3秒 人(83%) 中心:座面+0.21m 5→2 / …」）
    var occupiedLossNotes: [String] = []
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
    /// 歩いた軌跡。積み上げた点だけを残す（立ち止まっているときの揺れは入らない）
    private(set) var trail = GuidanceTrail()
    private var startedAt: TimeInterval = 0
    private var lastPosition: simd_float2?

    mutating func start(now: TimeInterval) {
        isRunning = true
        meters = 0
        trail = GuidanceTrail()
        startedAt = now
        lastPosition = nil
    }

    /// 止めて、歩いた距離を返す
    mutating func stop() -> Float {
        isRunning = false
        lastPosition = nil
        return meters
    }

    mutating func add(_ position: simd_float3, now: TimeInterval) {
        guard isRunning else { return }
        let xz = simd_float2(position.x, position.z)
        guard let last = lastPosition else {
            lastPosition = xz
            appendTrail(xz, now: now)
            return
        }
        let step = simd_length(xz - last)
        guard step >= Self.minStepMeters else { return }
        if step <= Self.maxStepMeters {
            meters += step
        }
        lastPosition = xz
        appendTrail(xz, now: now)
    }

    private mutating func appendTrail(_ xz: simd_float2, now: TimeInterval) {
        trail.points.append(xz)
        trail.seconds.append(now - startedAt)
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
    /// 画像の大きさ[pt]（2倍の画素数で保存する）。縮尺は、全体が入るように画像ごとに決める（framing）
    private static let imageSize = CGSize(width: 600, height: 900)
    private static let headerHeight: CGFloat = 172
    /// 物差しの下地の高さ（地図は、ヘッダーと物差しの下の範囲に収める）
    private static let rulerHeight: CGFloat = 66
    /// 全体を入れるために縮尺を変える範囲[pt/m]と、地図の周りに残す余白[m]・最小の幅[m]
    private static let maxPointsPerMeter: CGFloat = 70
    private static let minPointsPerMeter: CGFloat = 25
    private static let framingMarginMeters: Float = 1.0
    private static let minimumSpanMeters: Float = 3.0

    /// 画像に描く地図が、いつの地図か
    enum MapMoment {
        /// 到着と判定した瞬間
        case arrival
        /// 誘導を始めた瞬間（まだ到着していない、または到着しないまま終わった）
        case start

        var code: String { self == .arrival ? "arrival" : "start" }
    }

    /// 写真アプリに保存してよいか（Info.plist に利用目的が無いまま保存するとアプリが強制終了する）
    private static var canSaveToPhotos: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") != nil
    }

    /// 画像に描く地図を作る：到着時の地図（無ければ開始時の地図）に、開始時の経路と歩いた軌跡を重ねる。
    /// 到着時・開始時の「その時点の経路」と次に向かう点は描かない（開始時の経路と紛らわしいため）
    static func composeSnapshot(start: OGMMapView.Snapshot, arrival: OGMMapView.Snapshot?,
                                trail: GuidanceTrail,
                                events: [OGMMapView.EventMarker]) -> (snapshot: OGMMapView.Snapshot, moment: MapMoment) {
        var snapshot = arrival ?? start
        snapshot.startPath = start.path
        snapshot.trail = trail.points
        snapshot.trailSeconds = trail.seconds
        snapshot.events = events
        snapshot.path = []
        snapshot.steeringPoint = nil
        return (snapshot, arrival == nil ? .start : .arrival)
    }

    /// 記録中の地図を、書類フォルダに仮保存する（誘導開始時と到着時。メインスレッドで呼ぶ）
    static func saveDraft(start: OGMMapView.Snapshot, arrival: OGMMapView.Snapshot?,
                          trail: GuidanceTrail, events: [OGMMapView.EventMarker], info: OGMCaptureInfo) {
        let composed = composeSnapshot(start: start, arrival: arrival, trail: trail, events: events)
        writeFiles(snapshot: composed.snapshot, moment: composed.moment, info: info, outcome: nil, metrics: nil)
    }

    /// 誘導が終わったら、結果と指標を書き足して保存し直す。写真アプリにも保存し、一覧に1行足す
    static func saveFinal(start: OGMMapView.Snapshot, arrival: OGMMapView.Snapshot?, trail: GuidanceTrail,
                          events: [OGMMapView.EventMarker],
                          info: OGMCaptureInfo, outcome: OGMCaptureOutcome, metrics: OGMGuidanceMetrics) {
        let composed = composeSnapshot(start: start, arrival: arrival, trail: trail, events: events)
        let image = writeFiles(snapshot: composed.snapshot, moment: composed.moment, info: info,
                               outcome: outcome, metrics: metrics)
        if canSaveToPhotos {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        }
        appendResult(startedAt: info.date, outcome: outcome, metrics: metrics, info: info, guidanceMode: info.guidanceMode)
    }

    /// 一覧に1行足す（地図を取る前に誘導が終わったときは info が nil）
    static func appendResult(startedAt: Date, outcome: OGMCaptureOutcome,
                             metrics: OGMGuidanceMetrics, info: OGMCaptureInfo?, guidanceMode: String) {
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
            info == nil ? "" : "OGM_" + fileStamp(startedAt) + ".png",
            String(metrics.stopCount),
            meters(metrics.arrivalDistance),
            metrics.arrivalYawDeg.map { String(format: "%+.0f", $0) } ?? "",
            guidanceMode,
            metrics.occupiedLossNotes.joined(separator: " || ")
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
            + "歩いた距離(m),開始時の経路(m),歩いた距離÷経路,空席(確定),人,案内先までの距離(m),経路の状態,画像,"
            + "止まっての回数,到着時の距離(m),到着時の向きのずれ(度・右が+),案内の種類,埋まった理由\n"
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
    private static func writeFiles(snapshot: OGMMapView.Snapshot, moment: MapMoment, info: OGMCaptureInfo,
                                   outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> UIImage {
        let image = render(snapshot: snapshot, moment: moment, info: info, outcome: outcome, metrics: metrics)
        let png = image.pngData()
        let json = makeJSON(snapshot: snapshot, moment: moment, info: info, outcome: outcome, metrics: metrics)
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

    private static func render(snapshot: OGMMapView.Snapshot, moment: MapMoment, info: OGMCaptureInfo,
                               outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> UIImage {
        let bounds = CGRect(origin: .zero, size: imageSize)
        // 画面に出しているものとは別の地図を、画像を作るためだけに作る。
        // 点群は描かず、スタート・軌跡・経路・案内先が全部入る向き・縮尺に合わせる
        let mapView = OGMMapView(frame: bounds)
        mapView.showsRawPoints = false
        let mapRect = CGRect(x: 0, y: headerHeight + rulerHeight,
                             width: imageSize.width, height: imageSize.height - headerHeight - rulerHeight)
        if let fit = framing(for: snapshot, in: mapRect) {
            mapView.framing = fit.framing
            mapView.pointsPerMeter = fit.pointsPerMeter
        } else {
            mapView.pointsPerMeter = maxPointsPerMeter
        }
        mapView.scaleBarTop = headerHeight
        mapView.scaleBarNote = "地図の上＝スタートから案内先の方向　赤の破線＝開始時の経路　青＝歩いた軌跡（白い点＝5秒ごと）\n"
            + "聞＝聞き直し　止＝「止まってください」　替＝案内先の切り替え"
        mapView.update(snapshot)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            // 未観測の背景（地図の描画は背景を塗らない）
            UIColor.systemGray.setFill()
            context.fill(bounds)
            mapView.draw(bounds)
            drawHeader(moment: moment, info: info, outcome: outcome, metrics: metrics,
                       width: imageSize.width, in: context.cgContext)
        }
    }

    /// 地図の向きと縮尺を決める：上＝スタートから案内先の方向。スタート・軌跡・開始時の経路・案内先・
    /// 今の位置が、余白を付けて mapRect に収まるようにする（狭すぎるときは minimumSpanMeters まで広げる）
    private static func framing(for snapshot: OGMMapView.Snapshot,
                                in mapRect: CGRect) -> (framing: OGMMapView.Framing, pointsPerMeter: CGFloat)? {
        guard let pose = snapshot.cameraPose else { return nil }
        let startPath = snapshot.startPath.map { simd_float2($0.x, $0.z) }
        let target = snapshot.seats.first { $0.kind == .target }?.positionXZ
        let start = snapshot.trail.first ?? startPath.first ?? pose.positionXZ

        var forward = pose.forwardXZ
        if let goal = target ?? startPath.last, simd_length(goal - start) > 0.3 {
            forward = simd_normalize(goal - start)
        }
        let right = simd_float2(-forward.y, forward.x)

        var points = [start, pose.positionXZ] + snapshot.trail + startPath
        if let target { points.append(target) }
        let along = points.map { simd_dot($0 - start, forward) }
        let across = points.map { simd_dot($0 - start, right) }
        guard var minF = along.min(), var maxF = along.max(),
              var minR = across.min(), var maxR = across.max() else { return nil }
        minF -= framingMarginMeters; maxF += framingMarginMeters
        minR -= framingMarginMeters; maxR += framingMarginMeters
        let spanF = max(maxF - minF, minimumSpanMeters)
        let spanR = max(maxR - minR, minimumSpanMeters)

        let fitted = min(maxPointsPerMeter, mapRect.width / CGFloat(spanR), mapRect.height / CGFloat(spanF))
        let center = start + forward * ((minF + maxF) / 2) + right * ((minR + maxR) / 2)
        return (OGMMapView.Framing(centerXZ: center, forwardXZ: forward,
                                   screenCenter: CGPoint(x: mapRect.midX, y: mapRect.midY)),
                max(minPointsPerMeter, fitted))
    }

    private static func drawHeader(moment: MapMoment, info: OGMCaptureInfo, outcome: OGMCaptureOutcome?,
                                   metrics: OGMGuidanceMetrics?, width: CGFloat, in ctx: CGContext) {
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: headerHeight))

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "ja_JP")
        timeFormatter.dateFormat = "yyyy/MM/dd HH:mm:ss"

        let title: String
        switch moment {
        case .arrival: title = "到着時の OGM"
        case .start: title = outcome == nil ? "誘導開始時の OGM" : "誘導開始時の OGM（到着しなかった）"
        }
        var lines: [(String, UIFont, UIColor)] = [
            (title + "　誘導開始 " + timeFormatter.string(from: info.date), .boldSystemFont(ofSize: 15), .white)
        ]
        if let outcome {
            let color: UIColor
            if case .completed = outcome { color = .systemYellow } else { color = .white }
            lines.append((outcome.headline, .boldSystemFont(ofSize: 17), color))
        } else {
            lines.append(("結果：記録中（誘導が終わると書き足す）", .boldSystemFont(ofSize: 17), .white))
        }
        if let metrics {
            var arrival = metrics.arrivalSeconds.map { String(format: "到着判定 %.1f秒", $0) } ?? "到着判定 なし"
            if let distance = metrics.arrivalDistance, let yaw = metrics.arrivalYawDeg {
                arrival += String(format: "（空席まで %.2fm・向きのずれ %@%.0f°）",
                                  distance, yaw >= 0 ? "右" : "左", abs(yaw))
            }
            lines.append((arrival, .systemFont(ofSize: 13), .white))
            lines.append(("聞き直し \(metrics.repeatCount)回　止まって \(metrics.stopCount)回　"
                          + "案内先の切り替え \(metrics.targetChangeCount)回"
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
        if !info.guidanceMode.isEmpty {
            lines.append(("案内：" + info.guidanceMode, .boldSystemFont(ofSize: 12), .white))
        }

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

    private static func makeJSON(snapshot: OGMMapView.Snapshot, moment: MapMoment, info: OGMCaptureInfo,
                                 outcome: OGMCaptureOutcome?, metrics: OGMGuidanceMetrics?) -> Data {
        func xyz(_ p: simd_float3) -> [String: Any] {
            ["x": Double(p.x), "y": Double(p.y), "z": Double(p.z)]
        }

        var root: [String: Any] = [
            "capturedAt": ISO8601DateFormatter().string(from: info.date),
            "mapMoment": moment.code,
            "planStatus": info.planStatus,
            "availableSeatCount": info.availableSeatCount,
            "personCount": info.personCount,
            "tracking": info.trackingText,
            "guidanceMode": info.guidanceMode,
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
            entry["stopCount"] = metrics.stopCount
            if let distance = metrics.arrivalDistance { entry["arrivalDistance"] = Double(distance) }
            if let yaw = metrics.arrivalYawDeg { entry["arrivalYawDeg"] = Double(yaw) }
            entry["occupiedLossNotes"] = metrics.occupiedLossNotes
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
        root["startPath"] = snapshot.startPath.map(xyz)
        root["trail"] = snapshot.trail.indices.map { i -> [String: Any] in
            var entry: [String: Any] = ["x": Double(snapshot.trail[i].x), "z": Double(snapshot.trail[i].y)]
            if i < snapshot.trailSeconds.count { entry["t"] = snapshot.trailSeconds[i] }
            return entry
        }
        root["events"] = snapshot.events.map { event -> [String: Any] in
            let kind: String
            switch event.kind {
            case .repeatRequest: kind = "repeat"
            case .stop: kind = "stop"
            case .targetChange: kind = "target_change"
            }
            var entry: [String: Any] = ["x": Double(event.positionXZ.x), "z": Double(event.positionXZ.y),
                                        "t": event.seconds, "kind": kind]
            if !event.note.isEmpty { entry["note"] = event.note }
            return entry
        }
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
        guidanceEvents = []
        arrivalOGMCapture = nil
        stateQueue.sync {
            ogmCaptureRequestedAt = CACurrentMediaTime()
            guidanceWalk.start(now: CACurrentMediaTime())
        }
    }

    /// 描画スレッドで取った、誘導開始時の地図（と経路）を受け取る。誘導がもう終わっていれば捨てる
    func receiveOGMCapture(snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo) {
        guard guidanceStartedAt != nil else { return }
        var info = info
        info.guidanceMode = guidanceModeRecord
        pendingOGMCapture = (snapshot, info)
        OGMCaptureExporter.saveDraft(start: snapshot, arrival: nil, trail: GuidanceTrail(), events: [], info: info)
    }

    /// 到着と判定した瞬間の地図と、そこまでの軌跡・出来事を受け取る（到着し直したら新しい方で置き換える）
    func receiveArrivalOGM(snapshot: OGMMapView.Snapshot, trail: GuidanceTrail) {
        guard guidanceStartedAt != nil else { return }
        arrivalOGMCapture = (snapshot, trail, guidanceEvents)
        if let start = pendingOGMCapture {
            OGMCaptureExporter.saveDraft(start: start.snapshot, arrival: snapshot, trail: trail,
                                         events: guidanceEvents, info: start.info)
        }
    }

    /// システムが到着と判定したときに呼ぶ。到着判定までの時間は最初の到着だけ、
    /// 到着時の距離と向きのずれは最後の到着のもの（保存する地図と合わせる）を記録する
    func noteGuidanceArrival(distance: Float?, yawDeg: Float?) {
        guard let startedAt = guidanceStartedAt else { return }
        if guidanceMetrics.arrivalSeconds == nil {
            guidanceMetrics.arrivalSeconds = CACurrentMediaTime() - startedAt
        }
        guidanceMetrics.arrivalDistance = distance
        guidanceMetrics.arrivalYawDeg = yawDeg
    }

    /// 誘導中の出来事を、今いる場所と一緒に記録する（画像の印にする）。誘導中でなければ何もしない
    func noteGuidanceEvent(_ kind: OGMMapView.EventMarker.Kind, note: String = "") {
        guard let startedAt = guidanceStartedAt else { return }
        switch kind {
        case .repeatRequest: guidanceMetrics.repeatCount += 1
        case .stop: guidanceMetrics.stopCount += 1
        case .targetChange: break // 回数は noteGuidanceTargetEvent で理由ごとに数える
        }
        guard let transform = sceneView.session.currentFrame?.camera.transform else { return }
        guidanceEvents.append(OGMMapView.EventMarker(positionXZ: simd_float2(transform.columns.3.x, transform.columns.3.z),
                                                     kind: kind,
                                                     seconds: CACurrentMediaTime() - startedAt,
                                                     note: note))
    }

    /// 案内先を失った（埋まった・見失った）回数を数える。
    /// 埋まったときは、案内先のスコアを下げた出来事（何の枠が重なり、座面の中心に何が見えたか）も残す
    func noteGuidanceTargetEvent(_ event: TargetEvent, occupiedLossNotes: [TargetScoreNote]) {
        guard let startedAt = guidanceStartedAt else { return }
        let reason: TargetLossReason
        switch event {
        case .switched(let lossReason, _), .lost(let lossReason):
            reason = lossReason
        case .unchanged, .selected:
            return
        }
        var note = ""
        switch reason {
        case .occupied:
            guidanceMetrics.lostOccupied += 1
            note = occupiedLossNotes.isEmpty
                ? "記録なし"
                : occupiedLossNotes.map { String(format: "%.1f秒 ", $0.time - startedAt) + $0.text }
                    .joined(separator: " / ")
            guidanceMetrics.occupiedLossNotes.append(note)
            print("案内先が埋まった:", note)
        case .lostSight:
            guidanceMetrics.lostSight += 1
        }
        noteGuidanceEvent(.targetChange, note: note)
    }

    /// 誘導が終わったときに呼ぶ（誘導中でなければ何もしない）。結果と指標を書き足して保存する
    func recordGuidanceEnd(_ makeOutcome: (TimeInterval) -> OGMCaptureOutcome) {
        guard let startedAt = guidanceStartedAt else { return }
        let outcome = makeOutcome(CACurrentMediaTime() - startedAt)
        let startedDate = guidanceStartedDate ?? Date()
        guidanceStartedAt = nil
        guidanceStartedDate = nil
        var metrics = guidanceMetrics
        let walk = stateQueue.sync { () -> (meters: Float, trail: GuidanceTrail) in
            ogmCaptureRequestedAt = nil
            let trail = guidanceWalk.trail
            return (guidanceWalk.stop(), trail)
        }
        metrics.walkedMeters = walk.meters
        let arrival = arrivalOGMCapture
        arrivalOGMCapture = nil
        if let capture = pendingOGMCapture {
            pendingOGMCapture = nil
            // 到着していれば、到着した瞬間までの軌跡（地図の自分の位置と合わせる）。していなければ終わりまで
            OGMCaptureExporter.saveFinal(start: capture.snapshot, arrival: arrival?.snapshot,
                                         trail: arrival?.trail ?? walk.trail,
                                         events: arrival?.events ?? guidanceEvents,
                                         info: capture.info, outcome: outcome, metrics: metrics)
        } else {
            OGMCaptureExporter.appendResult(startedAt: startedDate, outcome: outcome, metrics: metrics, info: nil,
                                            guidanceMode: guidanceModeRecord)
        }
    }
}
