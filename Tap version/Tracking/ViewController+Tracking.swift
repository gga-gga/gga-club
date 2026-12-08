//
//  ViewController+Tracking.swift
//  SUWARERU
//
//  描画側の定期処理（約0.4秒ごと）：古いトラックを忘れる、案内先の更新、到着判定、3Dラベルの更新。
//  検出の取り込み（SeatTracker.integrate）は推論直後に ViewController+Detection で行っている。
//

import ARKit
import SceneKit
import UIKit
import simd

/// 1回の定期処理の結果（UI・音声・振動への反映は呼び出し側で行う）
struct TrackingStepResult {
    var targetEvent: TargetEvent = .unchanged
    /// 案内先が「埋まった」で外れたとき、そのスコアを下げた出来事（検証用の記録）
    var occupiedLossNotes: [TargetScoreNote] = []
    var target: Track?
    /// 確定済みのトラック（3Dラベル・一覧表示用）
    var confirmedTracks: [Track] = []
    var shouldBeginArrival = false
    /// 席のすぐ近くまで来たが、まだ空席の方を向いていない（経路ではなく空席の方へ向きを変えてもらう）
    var isFinalApproach = false
    /// 到着と判定したときの、空席までの水平距離[m]と、空席の向きのずれ[deg]（右が +）。検証用の記録
    var arrivalDistance: Float?
    var arrivalYawDeg: Float?
    /// 確定済みで空席と判定されている席の数（重複なし）
    var availableSeatCount = 0
    /// 直近の推論で1画面に映った人数と、状況確認中のその最大値
    var currentPersonCount = 0
    var maxPersonCount = 0
}

extension ViewController {
    func runTrackingStep(now: TimeInterval, cameraTransform: simd_float4x4) -> TrackingStepResult {
        let cameraPosition = simd_float3(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        return stateQueue.sync { () -> TrackingStepResult in
            var result = TrackingStepResult()

            seatTracker.prune(now: now)
            // 状況確認中は案内先を決めない（見回している途中で決めると、後から見つかった
            // より近い席が選ばれない）。案内開始時に、見回して集まった候補から最も近い席を選ぶ
            if !isGuidancePaused {
                result.targetEvent = seatTracker.updateTarget(from: cameraPosition, now: now)
                result.occupiedLossNotes = seatTracker.takeOccupiedLossNotes()
            }
            // 案内先が変わったら、席のすぐ近くの案内もやめる（新しい席までの距離で決め直す）
            if case .unchanged = result.targetEvent {} else { isInFinalApproach = false }

            // 到着判定は案内中の案内先だけ。一度到着したら同じ席では繰り返さない
            // （状況確認中に近くにいただけで「到着済み」にしてしまわないよう、案内中に限る）。
            // 到着したときに空席の方を向いているよう、近づいただけでなく、空席がほぼ正面に見えていることも条件にする。
            // 近いのに空席の方を向いていなければ、経路ではなく空席の方へ向きを変えてもらう（isFinalApproach）
            if !isGuidancePaused, let target = seatTracker.target, !target.arrivalAnnounced {
                let distance = horizontalDistance(from: cameraPosition, to: target)
                if distance <= arrivalThresholdMeters {
                    isInFinalApproach = true
                } else if distance > arrivalThresholdMeters + finalApproachExitMarginMeters {
                    isInFinalApproach = false
                }
                let seatYaw = GuidanceMath.yawAngleDeg(to: target.worldPosition, cameraTransform: cameraTransform)
                if distance <= arrivalThresholdMeters, abs(seatYaw) <= arrivalFacingToleranceDeg {
                    seatTracker.markArrivalAnnounced(target.id)
                    isInFinalApproach = false
                    result.arrivalDistance = distance
                    result.arrivalYawDeg = seatYaw
                    if askExitOnArrivalEnabled {
                        result.shouldBeginArrival = true
                    }
                }
            } else {
                isInFinalApproach = false
            }
            result.isFinalApproach = isInFinalApproach

            result.target = seatTracker.target
            result.confirmedTracks = seatTracker.confirmedTracks
            result.availableSeatCount = seatTracker.availableSeatCount
            result.currentPersonCount = lastPersonCount
            result.maxPersonCount = situationTally.maxPersonCount
            return result
        }
    }

    /// 確定済みトラックの3Dラベルを作成・移動・削除する（描画スレッドから呼ぶ）。
    /// 色：案内先＝オレンジ、その他の空席＝白、埋まっている席＝灰色
    func updateTrackNodes(confirmedTracks: [Track], targetID: UUID?) {
        let liveIDs = Set(confirmedTracks.map { $0.id })
        for (id, node) in trackNodes where !liveIDs.contains(id) {
            node.removeFromParentNode()
            trackNodes.removeValue(forKey: id)
        }

        for track in confirmedTracks {
            let node: SCNNode
            if let existing = trackNodes[track.id] {
                node = existing
            } else {
                node = LabelNodeFactory.makeBubbleNode(text: track.label)
                autoLabelsRoot.addChildNode(node)
                trackNodes[track.id] = node
            }
            node.simdPosition = track.worldPosition

            let color: UIColor
            if track.id == targetID {
                color = .orange
            } else if track.isEmpty {
                color = .white
            } else {
                color = .gray
            }
            LabelNodeFactory.setColor(color, of: node)
        }
    }

    /// 画面の一覧表示：確定済みの席を近い順に（★＝案内先）
    func trackListText(confirmedTracks: [Track], targetID: UUID?, cameraPosition: simd_float3) -> String {
        confirmedTracks
            .sorted { horizontalDistance(from: cameraPosition, to: $0) < horizontalDistance(from: cameraPosition, to: $1) }
            .prefix(3)
            .map { track -> String in
                let mark = track.id == targetID ? "★" : "  "
                // 「仮」＝遠くから見ただけで、まだ近くで座面を確かめていない空席
                let state = track.isEmpty ? (track.isVerifiedNear ? "空席" : "空席(仮)") : "埋まり"
                let yaw = yawAngleToCameraCenter(worldPos: track.worldPosition).map { String(format: "%+.0f°", $0) } ?? "-"
                let distance = String(format: "%.1fm", horizontalDistance(from: cameraPosition, to: track))
                return "\(mark)\(state) \(yaw) (\(distance))"
            }
            .joined(separator: "\n")
    }

    private func horizontalDistance(from cameraPosition: simd_float3, to track: Track) -> Float {
        simd_length(simd_float2(track.worldPosition.x - cameraPosition.x,
                                track.worldPosition.z - cameraPosition.z))
    }
}
