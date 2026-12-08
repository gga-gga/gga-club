//
//  ViewController+SpatialGuidance.swift
//  SUWARERU
//
//  立体音響案内（開始画面で選ぶ。GuidanceSettings 参照）。状況確認は通常案内と同じで、誘導中だけ変わる。
//
//  進む方向（経路の次に向かう点。席のすぐ近くでは空席そのもの）に音を置き、約30回/秒で向きに合わせて動かす。
//  向きを合わせてから進む2段階（GuidanceStep）は通常案内と同じ境目の角度を使う：
//   - 向きを変える段階：途切れた音「ぷっ、ぷっ」。ずれが大きいほど間隔が長く（180°で1.0秒）、
//     合うほど短くなる（12°で0.15秒）
//   - 進む段階（ずれ12°以内で入る）：連続音。歩いてよい。少しずれても（25°まで）連続音のまま、その方向に寄って聞こえる
//   - 進んでいる途中で25°を超えてずれたら、止まる合図（高→低の2音）を鳴らして、向きを変える段階に戻る
//   - 席のすぐ近く（到着の距離以内）では連続音を出さず、空席の方への途切れた音だけ（向きが合えば到着）
//
//  通常案内との違い：
//   - 方向と距離のくり返しの読み上げ、「正面です」「止まってください」の読み上げ、方向の振動はしない
//   - 大事な案内（誘導開始・埋まりました・到着・認識が不安定・空席なし）は音声で言い、話している間は音を止める
//   - 背面タップ2回の聞き直しは、通常案内と同じく音声で方向と距離を答える
//  イヤホンがつながっていなければ、通常案内で誘導する（スピーカーでは方向が分からないため）。
//
//  頭の向き：設定で「使う」にしていて対応イヤホンから受信できれば、音の聞こえ方だけ頭の向きに合わせる
//  （最初に受信したとき「頭は体と同じ方を向いている」とみなして合わせる）。向きが合っているかの判定は、
//  通常案内と同じく胸のスマートフォンの向きで行う。
//

import ARKit
import AVFoundation
import UIKit
import simd

/// 誘導1回分の立体音響案内の状態（メインスレッドで使う）
final class SpatialGuidanceSession {
    let player = SpatialGuidancePlayer()
    let headTracker = HeadOrientationTracker()
    let settings: SpatialGuidanceSettings
    /// 音を置く点（経路の次に向かう点、席のすぐ近くでは空席）。描画側の定期処理（0.4秒ごと）で更新する
    var aimPoint: simd_float3?
    /// 席のすぐ近くで、空席の方へ向きを変えてもらっている途中か
    var isFinalApproach = false
    /// 頭の向きを合わせたときの値（頭の向き・そのときの胸の正面）
    var headCalibration: (yaw: Double, forward: simd_float2)?
    var displayLink: CADisplayLink?

    init(settings: SpatialGuidanceSettings) {
        self.settings = settings
        player.rendering = settings.rendering
        player.tone = settings.tone
    }
}

extension ViewController {
    /// 途切れた音の間隔[秒]：向きが合う直前（12°）と、真後ろ（180°）
    static let spatialPulseIntervalNear: TimeInterval = 0.15
    static let spatialPulseIntervalFar: TimeInterval = 1.0

    /// 向きのずれ[deg]に応じた、途切れた音の間隔。ずれが小さいほど短い
    static func spatialPulseInterval(forYawDeg yawDeg: Float) -> TimeInterval {
        let enter = Double(guidanceAlignEnterDeg)
        let ratio = (Double(abs(yawDeg)) - enter) / (180 - enter)
        return spatialPulseIntervalNear + (spatialPulseIntervalFar - spatialPulseIntervalNear) * max(0, min(1, ratio))
    }

    /// イヤホン（有線・Bluetooth）がつながっているか
    static var isHeadphoneConnected: Bool {
        let headphonePorts: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { headphonePorts.contains($0.portType) }
    }

    // MARK: - 始める・終える

    /// 誘導を始めるときに呼ぶ。開始画面で選んだ案内の種類で誘導する。
    /// - Returns: 立体音響案内を選んでいたが、イヤホンがつながっていないので通常案内にしたとき true
    func beginGuidanceMode() -> Bool {
        endSpatialGuidance()
        guard GuidanceSettingsStore.mode == .spatial else {
            guidanceMode = .speech
            guidanceModeRecord = GuidanceMode.speech.displayName
            return false
        }
        guard Self.isHeadphoneConnected else {
            guidanceMode = .speech
            guidanceModeRecord = "通常案内（立体音響案内を選んだが、イヤホンなし）"
            return true
        }

        let settings = GuidanceSettingsStore.spatial
        let session = SpatialGuidanceSession(settings: settings)
        session.player.start()
        if settings.usesHeadTracking {
            session.headTracker.start()
        }
        let link = CADisplayLink(target: self, selector: #selector(tickSpatialGuidance))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        session.displayLink = link
        spatialSession = session

        guidanceMode = .spatial
        guidanceModeRecord = "\(GuidanceMode.spatial.displayName)（\(settings.summary)）"
        directionHaptics.stop()
        return false
    }

    /// 立体音響案内の音を止めて片付ける（誘導の終わり・中断・状況確認に戻る・画面を離れるとき）
    func endSpatialGuidance() {
        guard let session = spatialSession else { return }
        session.displayLink?.invalidate()
        session.displayLink = nil
        session.player.stop()
        session.headTracker.stop()
        spatialSession = nil
    }

    /// 描画側の定期処理（0.4秒ごと）から、音を置く点を受け取る。案内先が無ければ nil（音を止める）
    func updateSpatialGuidance(_ guidance: TargetGuidance?) {
        guard let session = spatialSession else { return }
        session.aimPoint = guidance?.aimPoint
        session.isFinalApproach = guidance?.isFinalApproach ?? false
    }

    // MARK: - 約30回/秒の更新

    @objc func tickSpatialGuidance() {
        guard let session = spatialSession else { return }
        let now = CACurrentMediaTime()
        session.headTracker.tick(now: now)
        defer { session.player.tick(now: now) }

        guard !isGuidancePaused, !isFinishingNavigation, !isAwaitingArrivalDecision,
              let aimPoint = session.aimPoint,
              let transform = sceneView.session.currentFrame?.camera.transform,
              let forward = Self.flatForward(of: transform) else {
            session.player.sound = .silent
            return
        }
        let toAim = simd_float2(aimPoint.x - transform.columns.3.x, aimPoint.z - transform.columns.3.z)
        guard simd_length(toAim) > 0.05 else {
            session.player.sound = .silent
            return
        }
        let direction = simd_normalize(toAim)

        // 音を聞く向き：頭の向きを受信できていれば頭、なければ胸
        var listening = forward
        if session.settings.usesHeadTracking {
            if let headYaw = session.headTracker.currentYaw(now: now) {
                if session.headCalibration == nil {
                    session.headCalibration = (yaw: headYaw, forward: forward)
                }
                if let calibration = session.headCalibration {
                    let turn = Float(atan2(sin(headYaw - calibration.yaw), cos(headYaw - calibration.yaw)))
                    listening = cos(turn) * calibration.forward + sin(turn) * Self.rightOf(calibration.forward)
                }
            } else {
                // 途切れたら胸の向きで鳴らす。受信が戻ったら、その時点で合わせ直す
                session.headCalibration = nil
            }
        }
        session.player.setRelativeBearing(radians: Self.signedAngle(from: listening, to: direction))

        // 向きが合っているかは、胸（体）の正面から見た方向で決める（右が +）
        let yawDeg = Self.signedAngle(from: forward, to: direction) * 180 / .pi
        updateSpatialGuidanceStep(yawDeg: yawDeg, isFinalApproach: session.isFinalApproach, now: now)

        if speechOutput.isBusy {
            // 大事な案内を話している間は止める（重なると両方聞き取れない）
            session.player.sound = .silent
        } else if guidanceStep == .walking {
            session.player.sound = .continuous
        } else {
            session.player.sound = .pulses(interval: Self.spatialPulseInterval(forYawDeg: yawDeg))
        }
    }

    /// 向きを変える段階 ⇔ 進む段階を切り替える。進んでいる途中で大きくずれたら止まる合図を鳴らす
    private func updateSpatialGuidanceStep(yawDeg: Float, isFinalApproach: Bool, now: TimeInterval) {
        let absYaw = abs(yawDeg)
        if isFinalApproach {
            // 席のすぐ近くでは進ませない（向きが合えば到着になる）
            if guidanceStep == .walking {
                guidanceStep = .turning
                signalSpatialStop(now: now)
            }
            return
        }
        switch guidanceStep {
        case .turning:
            if absYaw <= Self.guidanceAlignEnterDeg {
                guidanceStep = .walking
            }
        case .walking:
            if absYaw > Self.guidanceAlignExitDeg {
                guidanceStep = .turning
                signalSpatialStop(now: now)
            }
        }
    }

    private func signalSpatialStop(now: TimeInterval) {
        spatialSession?.player.playStopCue(now: now)
        // 検証用：「止まって」の回数と場所を記録する（通常案内の「止まってください」と同じ扱い）
        noteGuidanceEvent(.stop)
    }

    // MARK: - 向きの計算（水平面。x = 世界座標の X、y = 世界座標の Z）

    /// カメラの正面の水平成分。真上・真下を向いていて決められないときは nil
    private static func flatForward(of transform: simd_float4x4) -> simd_float2? {
        let flat = simd_float2(-transform.columns.2.x, -transform.columns.2.z)
        guard simd_length(flat) > 0.2 else { return nil }
        return simd_normalize(flat)
    }

    /// 正面に対する右向き（GuidanceMath と同じ：正面 × 上）
    private static func rightOf(_ forward: simd_float2) -> simd_float2 {
        simd_float2(-forward.y, forward.x)
    }

    /// a から見た b の角度[ラジアン]。b が a の右にあれば +
    private static func signedAngle(from a: simd_float2, to b: simd_float2) -> Float {
        atan2(simd_dot(b, rightOf(a)), simd_dot(b, a))
    }
}
