//
//  SeatTracker.swift
//  SUWARERU
//
//  座席トラックの管理と、案内先の選択。
//
//   - 対応付け：座面の3D位置どうしの水平距離で行う（画面上の BBox の重なりは使わない）
//   - 確定：同じ位置で一定時間・一定回数観測されたトラックだけを読み上げ・案内の対象にする
//   - 位置：直近の観測の各軸中央値（作成時の1回に固定しない）
//   - 空席らしさ：空席として観測されたら +1、座面に人・物が重なって見えたら -3 のスコアを積む。
//     画面に映っていないときはスコアを変えない（振り返っただけで忘れない）。
//     重なって見えても、座面の中心の深度で座面そのものが見えていれば -3 にしない（席の奥・横の人や物、椅子の判定の誤り）
//   - 案内先：候補を一定時間集めてから最も近い空席を選び、埋まるか見失うまで固定する
//
//  すべての操作は呼び出し側で stateQueue に乗せること（推論スレッドと描画スレッドの両方から使う）。
//

import ARKit
import UIKit
import simd

enum SeatTrackingConfig {
    /// 新しい観測を既存トラックに対応付ける水平距離[m]。
    /// 同じ席が2つに分かれて出ることがあったため 0.25 → 0.30 に広げた（ロングシート1席分 約0.45m より小さく保つ）
    static let associationRadius: Float = 0.30
    /// 2つのトラックがこの水平距離より近ければ、同じ席が重複したものとみなして1つにまとめる[m]
    static let duplicateMergeRadius: Float = 0.30
    /// 座面の中心が「埋まっている」領域に入って見えても、その画素の深度が座面よりこれ以上手前なら、
    /// 席の手前にいる人や物に隠れているだけとみなして「埋まっている」とは数えない[m]
    /// （障害物をよけて進むとき、手前の人に席が隠れて「埋まりました」となっていたため）
    static let occlusionMarginMeters: Float = 0.4
    /// 座面の中心が画面の端からこの割合以内に映っているときは、「埋まっている」観測に数えない。
    /// 端では椅子や人・荷物が切れて写り、枠も判定も当てにならないため
    /// （席が画面から外れたあと、画角に戻りかけたときに「埋まりました」となっていた）
    static let occupiedEvidenceEdgeMargin: CGFloat = 0.05
    /// 座面の中心の画素で深度を測り、その点が座面からこの高さ以内なら「座面そのものが見えている」とみなして、
    /// 「埋まっている」観測に数えない[m]。座面の上に物があるとみなす高さ（SeatLocalizationConfig.clearanceMinHeight）と同じ。
    /// 案内中の席が、近づく途中で「埋まりました」となっていたため（席の奥に立つ人・隣の席の荷物の枠が中心に重なる、
    /// 椅子の座面の判定が肘掛け・傾きで失敗する、など。どれも座面の中心は空いて見えている）
    static let seatSurfaceVisibleTolerance: Float = 0.05
    /// 案内先のスコアを下げた出来事を、記録用に直近この件数だけ残す
    static let maxTargetScoreNotes = 6
    /// 位置の中央値を取る直近の観測数
    static let positionHistoryCount = 10
    /// 確定の条件：この回数以上、この秒数以上にわたって、この広がり以内で観測されること。
    /// 推論は 0.4 秒ごとなので、0.8 秒＝続けて3回の観測（以前の 1.0 秒だと4回目まで待つことになっていた）
    static let confirmationMinObservations = 3
    static let confirmationMinDuration: TimeInterval = 0.8
    static let confirmationMaxSpread: Float = 0.2
    /// 遠くから見ただけの席（近くで確かめていない）の広がりの条件。遠いと座面の中心の推定がばらつくため少し緩める
    static let confirmationMaxSpreadUnverified: Float = 0.3
    /// 空席らしさのスコア。空席として観測 +1、人・物が重なって観測 -3（埋まった方向に早く反応させる。安全側）
    static let emptyEvidence = 1
    static let occupiedEvidence = -3
    /// 空席として数える・新しく案内先に選ぶには、スコアがこれ以上必要（安全側：空席の観測が続いてはじめて空席）
    static let emptyScoreThreshold = 3
    /// 一度案内先にした席は、スコアがこれ以下になるまで案内を続ける。
    /// 「埋まっている」観測が1回だけ（一瞬の見間違い）では外れず、続けて2回あれば外れる（3 → 0 → -3）
    static let targetLossScore = -3
    static let scoreMax = 10
    static let scoreMin = -10
    /// この秒数だけ観測（空席・人あり）がなければ忘れる。確定前のものは早めに捨てる。
    /// 確定前を 3 → 8 秒に延ばした：状況確認で体を左右に回すと、席が画面にいるのは1回の通過で一瞬で、
    /// 次に戻ってくるまで3秒以上空くことが多く、通過のたびに観測が数え直しになって空席になれなかったため。
    /// 8秒あれば、左右に1往復する間の観測を合わせて確定できる（確定前の席は読み上げ・案内に使わないので安全側は変わらない）
    static let forgetConfirmedAfter: TimeInterval = 60
    static let forgetTentativeAfter: TimeInterval = 8
    /// 最初の案内先を選ぶ前に候補を集める秒数
    static let targetSelectionWindow: TimeInterval = 2.0
    /// 同時に持つトラックの上限
    static let maxTracks = 8
}

struct Track {
    let id: UUID
    let label: String
    /// 座面の中心（直近の観測の各軸中央値）
    var worldPosition: simd_float3
    var recentObservations: [simd_float3]
    let firstObservedAt: TimeInterval
    /// 空席・人あり、いずれかの観測があった最後の時刻
    var lastEvidenceAt: TimeInterval
    var observationCount: Int
    var isConfirmed = false
    var emptinessScore: Int
    var arrivalAnnounced = false
    /// 近く（SeatLocalizationConfig.nearDistanceMeters 以内）で、厳しい判定の空席として観測されたことがあるか。
    /// まだなら遠くから見ただけの「仮の空席」なので、空席らしさのスコアを emptyScoreThreshold までに抑える。
    /// こうしておくと、近づいて物が見つかったとき（-3）すぐに案内先から外れる
    var isVerifiedNear = false

    /// 空席として数え、案内先の候補にしてよいか（空席の観測が続いている）
    var isEmpty: Bool { emptinessScore >= SeatTrackingConfig.emptyScoreThreshold }
    /// 案内中の席を案内し続けてよいか（埋まった証拠がまだ勝っていない）
    var isStillEmptyForTarget: Bool { emptinessScore > SeatTrackingConfig.targetLossScore }

    init(label: String, position: simd_float3, now: TimeInterval) {
        self.id = UUID()
        self.label = label
        self.worldPosition = position
        self.recentObservations = [position]
        self.firstObservedAt = now
        self.lastEvidenceAt = now
        self.observationCount = 1
        self.emptinessScore = SeatTrackingConfig.emptyEvidence
    }

    /// 空席として観測された（isNear：近くで厳しい判定を通った観測か）
    mutating func addEmptyObservation(_ position: simd_float3, isNear: Bool, now: TimeInterval) {
        if isNear { isVerifiedNear = true }
        recentObservations.append(position)
        if recentObservations.count > SeatTrackingConfig.positionHistoryCount {
            recentObservations.removeFirst(recentObservations.count - SeatTrackingConfig.positionHistoryCount)
        }
        worldPosition = Self.median(of: recentObservations)
        observationCount += 1
        applyEvidence(SeatTrackingConfig.emptyEvidence, now: now)

        if !isConfirmed,
           observationCount >= SeatTrackingConfig.confirmationMinObservations,
           now - firstObservedAt >= SeatTrackingConfig.confirmationMinDuration,
           horizontalSpread <= (isVerifiedNear ? SeatTrackingConfig.confirmationMaxSpread
                                               : SeatTrackingConfig.confirmationMaxSpreadUnverified) {
            isConfirmed = true
        }
    }

    mutating func applyEvidence(_ delta: Int, now: TimeInterval) {
        // 近くで確かめていない仮の空席は、空席と数えられるぎりぎりまでしかスコアを上げない
        let upperLimit = isVerifiedNear ? SeatTrackingConfig.scoreMax : SeatTrackingConfig.emptyScoreThreshold
        emptinessScore = min(upperLimit, max(SeatTrackingConfig.scoreMin, emptinessScore + delta))
        lastEvidenceAt = now
    }

    /// 直近の観測が中央値からどれだけ散らばっているか（最大の水平距離）
    private var horizontalSpread: Float {
        recentObservations.map {
            simd_length(simd_float2($0.x - worldPosition.x, $0.z - worldPosition.z))
        }.max() ?? 0
    }

    private static func median(of points: [simd_float3]) -> simd_float3 {
        func median(_ values: [Float]) -> Float {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        return simd_float3(median(points.map { $0.x }),
                           median(points.map { $0.y }),
                           median(points.map { $0.z }))
    }
}

/// 同じフレームで「埋まっている」と見た画面上の領域と、その理由（検証用の記録に使う）
struct OccupiedRegion {
    let rect: CGRect
    /// 例：「人(83%)」「荷物 backpack(55%)」「椅子：座面が平らでない(高さ差0.07)」
    let cause: String
}

/// 案内先の空席らしさを下げた出来事（検証用の記録）
struct TargetScoreNote {
    /// CACurrentMediaTime() の時刻
    let time: TimeInterval
    let text: String
}

/// 案内先を失った理由
enum TargetLossReason {
    /// 座面に人が重なって見えた（スコアが0以下になった）
    case occupied
    /// 長時間観測されず忘れた
    case lostSight
}

/// 案内先の変化
enum TargetEvent {
    case unchanged
    /// 最初の案内先が決まった
    case selected(Track)
    /// 案内先を失い、別の空席に切り替えた
    case switched(reason: TargetLossReason, to: Track)
    /// 案内先を失い、代わりの空席が無い
    case lost(reason: TargetLossReason)
}

final class SeatTracker {
    private(set) var tracks: [UUID: Track] = [:]
    private(set) var targetID: UUID?
    private var selectionWindowStart: TimeInterval?
    /// 今の案内先のスコアを下げた出来事（直近 maxTargetScoreNotes 件）。案内先を失ったら空にする
    private var targetScoreNotes: [TargetScoreNote] = []
    /// 直前に「埋まった」で失った案内先の記録。takeOccupiedLossNotes() で読み出すと空になる
    private var occupiedLossNotes: [TargetScoreNote] = []

    /// 直前に「埋まった」で失った案内先について、スコアを下げた出来事を読み出す（読んだら空にする）
    func takeOccupiedLossNotes() -> [TargetScoreNote] {
        defer { occupiedLossNotes = [] }
        return occupiedLossNotes
    }

    private func noteTargetScore(_ text: String, now: TimeInterval) {
        targetScoreNotes.append(TargetScoreNote(time: now, text: text))
        if targetScoreNotes.count > SeatTrackingConfig.maxTargetScoreNotes {
            targetScoreNotes.removeFirst(targetScoreNotes.count - SeatTrackingConfig.maxTargetScoreNotes)
        }
    }

    var target: Track? { targetID.flatMap { tracks[$0] } }
    var confirmedTracks: [Track] { tracks.values.filter { $0.isConfirmed } }
    /// 案内できる空席（確定済み・空席判定）が1つでもあるか
    var hasAvailableSeat: Bool { tracks.values.contains { $0.isConfirmed && $0.isEmpty } }
    /// 案内できる空席（確定済み・空席判定）の数。同じ席は3Dの位置で1つにまとまっているので重複しない
    var availableSeatCount: Int { availableSeats.count }
    /// 案内できる空席（確定済み・空席判定）
    var availableSeats: [Track] { tracks.values.filter { $0.isConfirmed && $0.isEmpty } }

    /// 次に案内先を選ぶとき、候補を集める待ち時間を省いて、その時点の最も近い空席をすぐ選ぶ。
    /// 状況確認で周囲を見回した後の案内開始時に使う（見回している間が候補を集める時間にあたるため）
    private var selectsImmediately = false

    func requestImmediateSelection() {
        selectsImmediately = true
    }

    /// 1回の推論結果を取り込む。座面の位置と「埋まっている」領域は、どちらも同じフレームのもの
    /// - Parameters:
    ///   - seatObservations: 空席として検出され、座面の位置が推定できたもの。
    ///     isNear は近くで厳しい判定を通った観測か（遠い椅子は「仮の空席」）
    ///   - occupiedRegions: 同じフレームで「埋まっている」と見た領域（画面座標）とその理由。
    ///     person・荷物などの BBox、荷物が載った椅子・座面に物があると判定した椅子の BBox
    func integrate(seatObservations: [(position: simd_float3, isNear: Bool)],
                   occupiedRegions: [OccupiedRegion],
                   label: String,
                   frame: ARFrame,
                   interfaceOrientation: UIInterfaceOrientation,
                   viewportSize: CGSize,
                   now: TimeInterval) {
        // 1) 埋まっている観測：画面に映っているトラックの座面中心が、埋まっている領域に入っていたら -3。
        //    画面上で重なっても、席の上にいるとは限らないので、座面の中心の深度で確かめる：
        //     - 席の手前にいる人や物に隠れているだけなら数えない
        //     - 座面そのものが見えていれば数えない（席の奥・横の人や物の枠が重なっただけ。椅子の判定の誤り）
        //    座面の中心が画面の端の近くに映っているときも数えない（端では枠も判定も当てにならない）
        if !occupiedRegions.isEmpty {
            for (id, track) in tracks {
                guard let screenPoint = Self.screenPointIfVisible(track.worldPosition,
                                                                  frame: frame,
                                                                  interfaceOrientation: interfaceOrientation,
                                                                  viewportSize: viewportSize) else { continue }
                let causes = occupiedRegions.filter { $0.rect.contains(screenPoint) }.map { $0.cause }
                guard !causes.isEmpty else { continue }
                if Self.isNearScreenEdge(screenPoint, viewportSize: viewportSize) { continue }
                let centerView = Self.viewOfSeatCenter(track.worldPosition, frame: frame)
                switch centerView {
                case .hiddenBehindSomething, .surfaceVisible:
                    continue
                case .somethingOnSeat, .unknown:
                    break
                }
                let before = track.emptinessScore
                tracks[id]?.applyEvidence(SeatTrackingConfig.occupiedEvidence, now: now)
                if id == targetID, let after = tracks[id]?.emptinessScore {
                    noteTargetScore("\(causes.joined(separator: "+")) \(centerView.noteText) \(before)→\(after)", now: now)
                }
            }
        }

        // 2) 空席の観測：最も近い既存トラックに対応付け、無ければ新しく作る
        var matched = Set<UUID>()
        for (position, isNear) in seatObservations {
            // 同じフレームで、すでに対応付けたトラックのすぐ近くの観測は、同じ席の重複した検出とみなして捨てる
            // （1つの椅子に枠が2つ出たときに、席が2つに分かれないように）
            let duplicatesMatched = matched.contains { id in
                guard let track = tracks[id] else { return false }
                return Self.horizontalDistance(track.worldPosition, position) <= SeatTrackingConfig.duplicateMergeRadius
            }
            if duplicatesMatched { continue }

            let nearest = tracks.values
                .filter { !matched.contains($0.id) }
                .map { (id: $0.id, distance: Self.horizontalDistance($0.worldPosition, position)) }
                .filter { $0.distance <= SeatTrackingConfig.associationRadius }
                .min { $0.distance < $1.distance }

            if let nearest {
                tracks[nearest.id]?.addEmptyObservation(position, isNear: isNear, now: now)
                matched.insert(nearest.id)
            } else if tracks.count < SeatTrackingConfig.maxTracks {
                var track = Track(label: label, position: position, now: now)
                track.isVerifiedNear = isNear
                tracks[track.id] = track
                matched.insert(track.id)
            }
        }

        // 3) 位置が近づいて重複したトラック（同じ席が2つに分かれたもの）を1つにまとめる
        mergeDuplicateTracks(now: now)
    }

    /// 水平距離が duplicateMergeRadius 以内の2つのトラックを1つにまとめる。
    /// 残すのは、案内先 → 確定済み → 先に見つけた方、の順。空席らしさは低い方に合わせる（安全側）。
    /// ただし案内先にまとめるときは、案内先のスコアをそのまま使う：近づく途中で座面の位置の推定が動くと、
    /// 隣の席（人が座っていて低いスコア）や、隣の席と混ざってできた重複のトラックがまとめられ、
    /// 案内先のスコアが一度に下がって「埋まりました」となっていたため。
    /// 案内先そのものが埋まったかは、案内先に対する「埋まっている」観測で判断する
    private func mergeDuplicateTracks(now: TimeInterval) {
        func priority(_ track: Track) -> (Int, Int, TimeInterval) {
            (track.id == targetID ? 0 : 1, track.isConfirmed ? 0 : 1, track.firstObservedAt)
        }
        var merged = true
        while merged {
            merged = false
            let ordered = tracks.values.sorted { priority($0) < priority($1) }
            search: for i in 0..<ordered.count {
                for j in (i + 1)..<ordered.count
                where Self.horizontalDistance(ordered[i].worldPosition, ordered[j].worldPosition)
                    <= SeatTrackingConfig.duplicateMergeRadius {
                    let keepID = ordered[i].id
                    let removed = ordered[j]
                    guard var kept = tracks[keepID] else { continue }
                    if keepID == targetID {
                        // 以前のまとめ方ならスコアが下がっていたときだけ記録する
                        if removed.emptinessScore < kept.emptinessScore {
                            noteTargetScore("重複をまとめた(相手のスコア\(removed.emptinessScore)は使わない) \(kept.emptinessScore)", now: now)
                        }
                    } else {
                        kept.emptinessScore = min(kept.emptinessScore, removed.emptinessScore)
                    }
                    kept.isVerifiedNear = kept.isVerifiedNear || removed.isVerifiedNear
                    kept.isConfirmed = kept.isConfirmed || removed.isConfirmed
                    kept.observationCount += removed.observationCount
                    kept.lastEvidenceAt = max(kept.lastEvidenceAt, removed.lastEvidenceAt)
                    kept.arrivalAnnounced = kept.arrivalAnnounced || removed.arrivalAnnounced
                    tracks[keepID] = kept
                    tracks[removed.id] = nil
                    merged = true
                    break search
                }
            }
        }
    }

    /// 画面上の点が、画面の端から occupiedEvidenceEdgeMargin 以内にあるか
    private static func isNearScreenEdge(_ point: CGPoint, viewportSize: CGSize) -> Bool {
        let marginX = viewportSize.width * SeatTrackingConfig.occupiedEvidenceEdgeMargin
        let marginY = viewportSize.height * SeatTrackingConfig.occupiedEvidenceEdgeMargin
        return point.x < marginX || point.x > viewportSize.width - marginX
            || point.y < marginY || point.y > viewportSize.height - marginY
    }

    /// 座面の中心の画素で深度を測って分かったこと
    private enum SeatCenterView {
        /// 座面より occlusionMarginMeters 以上手前に別の物（人・荷物など）があり、座面が隠れている
        case hiddenBehindSomething
        /// 座面そのもの（座面から seatSurfaceVisibleTolerance 以内の高さ）が見えている
        case surfaceVisible(heightAboveSeat: Float)
        /// 座面の上に何かがある（見えた点が座面より高い）
        case somethingOnSeat(heightAboveSeat: Float)
        /// 深度が取れない・中心が画像の外
        case unknown

        /// 記録用の短い説明
        var noteText: String {
            switch self {
            case .hiddenBehindSomething: return "中心:手前に物"
            case .surfaceVisible(let height): return String(format: "中心:座面%+.2fm", height)
            case .somethingOnSeat(let height): return String(format: "中心:座面%+.2fm", height)
            case .unknown: return "中心:深度なし"
            }
        }
    }

    /// 座面の中心を深度マップに投影し、周り 5×5 の中央値の深度から、そこに何が見えているかを調べる。
    /// 測った深度が座面までの深度より occlusionMarginMeters 以上手前なら「手前に物」。
    /// そうでなければ、測った点の高さを座面の高さと比べて「座面が見えている」か「座面の上に何かある」か。
    /// 深度が取れないときは unknown（呼び出し側は、これまでどおり「埋まっている」として数える。安全側）
    private static func viewOfSeatCenter(_ point: simd_float3, frame: ARFrame) -> SeatCenterView {
        guard let depthData = frame.sceneDepth ?? frame.smoothedSceneDepth else { return .unknown }
        let cameraPoint = simd_inverse(frame.camera.transform) * simd_float4(point.x, point.y, point.z, 1)
        let expectedDepth = -cameraPoint.z
        guard expectedDepth > 0.1 else { return .unknown }

        let depthMap = depthData.depthMap
        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let imageW = Float(CVPixelBufferGetWidth(frame.capturedImage))
        let imageH = Float(CVPixelBufferGetHeight(frame.capturedImage))
        guard imageW > 0, imageH > 0 else { return .unknown }
        // 座面の点群を作るときの逆投影（DepthPointCloudExtractor と同じ）の逆向き
        let intr = frame.camera.intrinsics
        let sx = Float(width) / imageW
        let sy = Float(height) / imageH
        let u = Int((cameraPoint.x / expectedDepth * intr.columns.0.x * sx + intr.columns.2.x * sx).rounded())
        let v = Int((-cameraPoint.y / expectedDepth * intr.columns.1.y * sy + intr.columns.2.y * sy).rounded())
        guard u >= 0, u < width, v >= 0, v < height else { return .unknown }

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return .unknown }
        let rowStride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.size
        let buffer = base.assumingMemoryBound(to: Float32.self)

        // 1画素だけだと端の値に振られるので、周り 5×5 の中央値を使う
        var samples: [Float] = []
        for dy in -2...2 {
            for dx in -2...2 {
                let x = u + dx, y = v + dy
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let d = buffer[y * rowStride + x]
                if d.isFinite, d > 0 { samples.append(d) }
            }
        }
        guard !samples.isEmpty else { return .unknown }
        let measured = samples.sorted()[samples.count / 2]
        if measured < expectedDepth - SeatTrackingConfig.occlusionMarginMeters {
            return .hiddenBehindSomething
        }
        // 座面の中心へ向かう同じ視線の上で、測った深度の位置にある点（深度マップは視線方向ではなくカメラの奥行き）
        let scale = measured / expectedDepth
        let seenCamera = simd_float4(cameraPoint.x * scale, cameraPoint.y * scale, cameraPoint.z * scale, 1)
        let seenWorld = frame.camera.transform * seenCamera
        let heightAboveSeat = seenWorld.y - point.y
        if heightAboveSeat <= SeatTrackingConfig.seatSurfaceVisibleTolerance {
            return .surfaceVisible(heightAboveSeat: heightAboveSeat)
        }
        return .somethingOnSeat(heightAboveSeat: heightAboveSeat)
    }

    /// 長く観測されていないトラックを忘れる
    func prune(now: TimeInterval) {
        tracks = tracks.filter { _, track in
            let limit = track.isConfirmed
                ? SeatTrackingConfig.forgetConfirmedAfter
                : SeatTrackingConfig.forgetTentativeAfter
            return now - track.lastEvidenceAt <= limit
        }
    }

    /// 案内先を更新する。今の案内先が有効な間は変えない
    func updateTarget(from cameraPosition: simd_float3, now: TimeInterval) -> TargetEvent {
        guard let id = targetID else {
            return selectReplacement(lossReason: nil, cameraPosition: cameraPosition, now: now)
        }
        if let current = tracks[id], current.isStillEmptyForTarget { return .unchanged }

        // 案内先を失った：忘れた（prune で消えた）か、埋まった（スコアが0以下）か
        let reason: TargetLossReason = tracks[id] == nil ? .lostSight : .occupied
        occupiedLossNotes = reason == .occupied ? targetScoreNotes : []
        targetScoreNotes = []
        targetID = nil
        return selectReplacement(lossReason: reason, cameraPosition: cameraPosition, now: now)
    }

    func markArrivalAnnounced(_ id: UUID) {
        tracks[id]?.arrivalAnnounced = true
    }

    private func selectReplacement(lossReason: TargetLossReason?,
                                   cameraPosition: simd_float3,
                                   now: TimeInterval) -> TargetEvent {
        let candidates = tracks.values.filter { $0.isConfirmed && $0.isEmpty }
        let nearest = candidates.min {
            Self.horizontalDistance($0.worldPosition, cameraPosition) < Self.horizontalDistance($1.worldPosition, cameraPosition)
        }

        // 案内中の席を失った直後：候補はすでに集まっているので待たずに乗り換える
        if let lossReason {
            selectionWindowStart = nil
            guard let nearest else { return .lost(reason: lossReason) }
            targetID = nearest.id
            return .switched(reason: lossReason, to: nearest)
        }

        // 最初の案内先：候補が現れてから一定時間集めてから選ぶ
        guard let nearest else {
            selectionWindowStart = nil
            // 案内開始時に候補が無かった場合は、以降は通常どおり候補を集めてから選ぶ
            selectsImmediately = false
            return .unchanged
        }
        if selectsImmediately {
            selectsImmediately = false
            selectionWindowStart = nil
            targetID = nearest.id
            return .selected(nearest)
        }
        guard let windowStart = selectionWindowStart else {
            selectionWindowStart = now
            return .unchanged
        }
        guard now - windowStart >= SeatTrackingConfig.targetSelectionWindow else { return .unchanged }
        selectionWindowStart = nil
        targetID = nearest.id
        return .selected(nearest)
    }

    private static func horizontalDistance(_ a: simd_float3, _ b: simd_float3) -> Float {
        simd_length(simd_float2(a.x - b.x, a.z - b.z))
    }

    /// 点がカメラの前方・有効距離内にあり画面内に映るなら、その画面座標を返す
    private static func screenPointIfVisible(_ point: simd_float3,
                                             frame: ARFrame,
                                             interfaceOrientation: UIInterfaceOrientation,
                                             viewportSize: CGSize) -> CGPoint? {
        let m = frame.camera.transform
        let cameraPosition = simd_float3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let forward = -simd_float3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        let offset = point - cameraPosition
        guard simd_dot(offset, forward) > 0.1 else { return nil }
        guard horizontalDistance(point, cameraPosition) <= OGMConfig.maxValidRangeMeters else { return nil }
        let screenPoint = frame.camera.projectPoint(point, orientation: interfaceOrientation, viewportSize: viewportSize)
        guard CGRect(origin: .zero, size: viewportSize).contains(screenPoint) else { return nil }
        return screenPoint
    }
}
