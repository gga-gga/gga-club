//
//  ViewController+Guidance.swift
//  SUWARERU
//
//  現在のカメラ姿勢を使った角度・距離、方向振動、空席なし監視、案内開始前の状況確認。
//

import ARKit
import AVFoundation
import UIKit
import simd

/// 案内先の方向と距離（描画スレッドで計算し、メインスレッドの読み上げ・振動に渡す）
struct TargetGuidance {
    let trackID: UUID
    /// 案内する方向の水平角度[deg]（右が +）。経路があれば次に向かう点、無ければ空席そのもの
    let yawDeg: Float
    /// 空席そのものの水平角度[deg]（デバッグ表示用）
    let seatYawDeg: Float
    /// 経路に沿って案内しているか（false＝経路が無く空席の方向を直接案内している）
    let followsPath: Bool
    /// 案内する方向の点（経路の次に向かう点、無ければ空席）。立体音響案内で音を置く
    let aimPoint: simd_float3
    /// 空席までの水平距離[m]
    let distance: Float
    /// 席のすぐ近くまで来たが、まだ空席の方を向いていない。経路ではなく空席そのものの方向を案内し、
    /// 進む案内はしない（向きが合えば到着になる）
    let isFinalApproach: Bool

    var isBehind: Bool { abs(yawDeg) >= 90 }

    init(target: Track, cameraTransform: simd_float4x4, steeringPoint: simd_float3?, isFinalApproach: Bool) {
        trackID = target.id
        self.isFinalApproach = isFinalApproach
        seatYawDeg = GuidanceMath.yawAngleDeg(to: target.worldPosition, cameraTransform: cameraTransform)
        if let steeringPoint, !isFinalApproach {
            yawDeg = GuidanceMath.yawAngleDeg(to: steeringPoint, cameraTransform: cameraTransform)
            followsPath = true
            aimPoint = steeringPoint
        } else {
            yawDeg = seatYawDeg
            followsPath = false
            aimPoint = target.worldPosition
        }
        let camera = cameraTransform.columns.3
        distance = simd_length(simd_float2(target.worldPosition.x - camera.x,
                                           target.worldPosition.z - camera.z))
    }
}

extension ViewController {
    // MARK: - 角度・距離（現在のカメラ姿勢基準）

    /// world座標Pに対する「水平（Yaw）角度」[deg]
    func yawAngleToCameraCenter(worldPos P: simd_float3) -> Float? {
        guard let frame = sceneView.session.currentFrame else { return nil }
        return GuidanceMath.yawAngleDeg(to: P, cameraTransform: frame.camera.transform)
    }

    // MARK: - 方向振動

    /// メインスレッドから呼ぶ。案内中で、到着パネル・終了処理中でないときだけ振動させる
    func updateDirectionHaptics(for guidance: TargetGuidance?) {
        // 立体音響案内では振動を使わない（音の効果だけを見るため）
        guard guidanceMode == .speech,
              !isGuidancePaused,
              !isFinishingNavigation,
              !isAwaitingArrivalDecision,
              let guidance else {
            directionHaptics.stop()
            return
        }
        directionHaptics.update(yawDeg: guidance.yawDeg)
    }

    // MARK: - 空席なし監視

    /// 1秒ごとに呼ばれて、空席がしばらく見つからないときにアナウンスする
    @objc func checkNoSeatState() {
        let now = CACurrentMediaTime()

        // 案内できる空席（確定済み・空席判定）が1つでもあるか？
        let hasSeat = stateQueue.sync { self.seatTracker.hasAvailableSeat }

        switch noSeatMonitor.tick(now: now, isGuidancePaused: isGuidancePaused, hasSeat: hasSeat) {
        case .firstWarning:
            speakNoSeatWarning()
        case .finalWarning:
            speakNoSeatAndRestartSituationCheck()
        case .idle:
            break
        }
    }

    // MARK: - 状況確認（案内開始前）

    /// - Parameter announcesStart: 開始時に「計測をしています」と読み上げるか
    ///   （床を確認できずにやり直すときは、やり直しの案内を先に読み上げているので読み上げない）
    /// 画面が開いた直後の最初の読み上げまでの秒数（VoiceOver がオフのとき）
    static let firstAnnouncementDelay: TimeInterval = 1.0
    /// 同上（VoiceOver がオンのとき）。VoiceOver が画面の説明（「空席ナビ」）を読み終えるのを待つ
    static let firstAnnouncementDelayWithVoiceOver: TimeInterval = 1.5

    /// - Parameter announcementDelay: 開始の読み上げまでの秒数
    func startSituationCheckIfNeeded(announcesStart: Bool = true,
                                     announcementDelay: TimeInterval = ViewController.firstAnnouncementDelay) {
        guard isGuidancePaused else { return }
        guard !isSituationCheckInProgress else { return }

        stateQueue.sync {
            isSituationCheckInProgress = true
            situationTally.reset()
        }
        // 開始の案内を言い終わるまでは、計測時間を数えない（言い終わる前に結果が割り込んで、
        // 案内が途中で切れていたため）。案内なしで始めるときは、すぐに数え始める
        situationCheckAwaitsInstruction = announcesStart
        situationCheckInstructionSpoken = false
        if announcesStart {
            DispatchQueue.main.asyncAfter(deadline: .now() + announcementDelay) { [weak self] in
                // ポーチに入れて使うので、スマホではなく体ごと向きを変えてもらう。
                // 開始画面や結果の後の背面タップへの応答なので、効果音は鳴らさない
                self?.interruptAndSpeak(text: "周囲の空席と混み具合を確認します。体ごと、ゆっくり左右に向きを変えてください。",
                                        soundEffect: false)
                self?.situationCheckInstructionSpoken = true
            }
        }
        // 位置推定が正常だった時間だけを数え、situationCheckDuration に達したら終える
        situationCheckStartedAt = CACurrentMediaTime()
        situationCheckStableElapsed = 0
        situationCheckTimer?.invalidate()
        situationCheckTimer = Timer.scheduledTimer(withTimeInterval: Self.situationCheckTickInterval, repeats: true) { [weak self] _ in
            self?.tickSituationCheck()
        }
    }

    static let situationCheckTickInterval: TimeInterval = 0.25

    private func tickSituationCheck() {
        let timedOut = CACurrentMediaTime() - situationCheckStartedAt >= situationCheckMaxDuration

        // 開始の案内を言い終わってから数え始める
        if situationCheckAwaitsInstruction {
            if situationCheckInstructionSpoken && !speechOutput.isBusy {
                situationCheckAwaitsInstruction = false
            } else if !timedOut {
                return
            }
        }

        // 位置推定が正常で、かつ何も話していない時間だけを数える。
        // 話している途中で計測が終わると、結果の読み上げがその発話を途中で切ってしまうため
        let isNormal = stateQueue.sync { trackingQuality.isNormal }
        if isNormal && !speechOutput.isBusy {
            situationCheckStableElapsed += Self.situationCheckTickInterval
        }
        guard situationCheckStableElapsed >= situationCheckDuration || timedOut else { return }

        situationCheckTimer?.invalidate()
        situationCheckTimer = nil
        finishSituationCheck()
    }

    // MARK: - 位置推定が不安定なときの案内

    /// 位置推定が正常でない状態がこの秒数続いたら、ゆっくり動くよう伝える
    static let trackingUnstableNoticeDelay: TimeInterval = 5.0
    /// 不安定な状態が続く間は、この間隔で繰り返し伝える
    static let trackingUnstableNoticeRepeat: TimeInterval = 15.0

    /// メインスレッドから定期的に呼ぶ（renderer の0.4秒ごとの処理）
    func updateTrackingStabilityNotice(quality: ARTrackingQuality, now: TimeInterval) {
        if quality.isNormal {
            trackingUnstableSince = nil
            lastTrackingUnstableNoticeAt = nil
            return
        }
        let since = trackingUnstableSince ?? now
        trackingUnstableSince = since

        guard !isFinishingNavigation, !isAwaitingArrivalDecision else { return }
        guard now - since >= Self.trackingUnstableNoticeDelay else { return }
        if let last = lastTrackingUnstableNoticeAt, now - last < Self.trackingUnstableNoticeRepeat { return }
        // 他の案内を話している間は割り込まず、終わってから伝える
        guard !speechOutput.isBusy else { return }

        lastTrackingUnstableNoticeAt = now
        isSpeakingGuidanceLine = false
        speechOutput.speakWithSFX(speechOutput.makeUtterance("周囲の認識が不安定です。ゆっくり動いてください。"))
    }

    /// 状況確認の終了：結果を読み上げる。床を一度も推定できていなければ、空席の有無を判断できない
    /// （座面の推定に床の高さが必要なため、空席があっても0席になる）ので、「空席なし」とは言わずにやり直す
    ///
    /// 結果の方向（「2時方向」「右側に2席」）は、計算した瞬間に向いている方向が基準になる。見回している途中で
    /// 計算すると、どちらを向いていたときの方向か利用者に分からず、言い終わるまでの間にも向きが変わってしまう。
    /// そこで、まず「止まってください。」と言い、言い終わって体の向きが落ち着いてから計算して読み上げる。
    /// その間は計測中のまま扱う（背面タップ2回は「計測中です」、3回は何もしない）
    private func finishSituationCheck() {
        // 床を一度も推定できていなければ、止まってもらわずにやり直す
        let floorKnown = stateQueue.sync { latestFloorY != nil }
        guard floorKnown else {
            restartSituationCheckWithoutFloor()
            return
        }

        interruptAndSpeak(text: "止まってください。", soundEffect: true)
        let stopRequestedAt = CACurrentMediaTime()
        situationCheckTimer?.invalidate()
        situationCheckTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            // 発話が始まる前に「話し終わった」と見なさないよう、少し待ってから見る
            guard CACurrentMediaTime() - stopRequestedAt >= Self.situationStopMinimumWait,
                  !self.speechOutput.isBusy,
                  self.speechOutput.secondsSinceLastSpeech >= Self.situationResultSettleDelay else { return }
            timer.invalidate()
            self.situationCheckTimer = nil
            self.speakSituationResultAfterStop()
        }
    }

    /// 「止まってください。」を言い終わってから、結果の方向を計算するまでに待つ秒数（体の向きが落ち着くまで）
    static let situationResultSettleDelay: TimeInterval = 0.5
    /// 「止まってください。」と言ってから、話し終わったかを見始めるまでの最短の秒数
    static let situationStopMinimumWait: TimeInterval = 0.3

    /// 止まってもらったあと：今向いている方向を基準に結果を作って読み上げる
    private func speakSituationResultAfterStop() {
        stateQueue.sync {
            isSituationCheckInProgress = false
        }
        guard let result = makeSituationResult() else {
            restartSituationCheckWithoutFloor()
            return
        }
        // 直前の「止まってください。」に効果音を付けているので、結果には付けない
        speakSituationResult(result, soundEffect: false)
    }

    /// 床を確認できなかったので、空席を数えずに状況確認をやり直す
    private func restartSituationCheckWithoutFloor() {
        stateQueue.sync {
            isSituationCheckInProgress = false
        }
        interruptAndSpeak(
            text: "周囲の床を確認できなかったため、空席を数えられませんでした。もう一度確認します。少し離れた床が見えるように、ゆっくり周囲を見回してください。",
            rate: AVSpeechUtteranceDefaultSpeechRate * 1.1,
            pitch: 0.9,
            volume: 1.0
        )
        startSituationCheckIfNeeded(announcesStart: false)
    }

    /// 状況確認の結果を、今の空席と今向いている方向から作る。床を一度も推定できていなければ nil
    /// （座面の推定に床の高さが必要なため、空席があっても0席になってしまう）
    func makeSituationResult() -> (text: String, seatCount: Int)? {
        let data = stateQueue.sync { () -> (floorKnown: Bool, seats: [simd_float3], crowd: CrowdLevel) in
            (latestFloorY != nil, seatTracker.availableSeats.map { $0.worldPosition }, situationTally.crowdLevel)
        }
        guard data.floorKnown else { return nil }

        var bearings: [SeatBearing] = []
        if let cameraTransform = sceneView.session.currentFrame?.camera.transform {
            let camera = cameraTransform.columns.3
            bearings = data.seats.map { seat in
                SeatBearing(yawDeg: GuidanceMath.yawAngleDeg(to: seat, cameraTransform: cameraTransform),
                            distance: simd_length(simd_float2(seat.x - camera.x, seat.z - camera.z)))
            }
        }
        let text = SituationSummary.text(seatCount: data.seats.count, bearings: bearings, crowd: data.crowd)
        return (text, data.seats.count)
    }

    /// 結果と、次に何ができるかを読み上げる（背面タップ：ViewController+BackTap）。
    /// 空席が無いときは誘導を始められないので、やり直し方だけを伝える
    /// - Parameter soundEffect: 計測の終了で自動で流れるときは true、背面タップで聞き直すときは false
    func speakSituationResult(_ result: (text: String, seatCount: Int), soundEffect: Bool) {
        let prompt = result.seatCount > 0
            ? "誘導を開始するには背面を3回、結果をもう一度聞くには2回タップしてください。"
            : "もう一度確認するには、背面を2回タップしてください。"
        interruptAndSpeak(text: result.text + prompt, soundEffect: soundEffect)
    }

    /// 背面タップ2回：結果をもう一度聞く。方向は今向いている方向を基準に作り直す
    func repeatSituationResult() {
        guard let result = makeSituationResult() else { return }
        speakSituationResult(result, soundEffect: false)
    }

    /// 誘導を止めて、状況確認からやり直す（誘導中に空席が見つからない状態が続いたとき）
    func returnToSituationCheck() {
        // 検証用：誘導中に空席が見つからず確認に戻ったなら、そのように記録する（誘導中でなければ何もしない）
        recordGuidanceEnd { .returnedToCheck(seconds: $0) }
        endSpatialGuidance()
        isGuidancePaused = true
        abortConfirmationDeadline = nil
        noSeatMonitor.reset()
        directionHaptics.stop()
        startSituationCheckIfNeeded(announcesStart: false)
    }

    func stopSituationCheck() {
        situationCheckTimer?.invalidate()
        situationCheckTimer = nil
        stateQueue.sync {
            isSituationCheckInProgress = false
        }
    }
}
