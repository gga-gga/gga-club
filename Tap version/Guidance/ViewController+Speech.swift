//
//  ViewController+Speech.swift
//  SUWARERU
//
//  何をいつ読み上げるか（空席の方向・距離、空席なし警告、到着、終了）。メインスレッドから呼ぶこと。
//  VoiceOver が有効でも、すべてアプリ自身の音声合成（SpeechOutput）で話す。
//  （VoiceOver のアナウンスに回すと、VoiceOver 自身の読み上げに途中で切られるため）
//
//  背面タップの案内は「3回＝決定・はい」「2回＝もう一度・いいえ」（ShortcutAction 参照）。
//

import AVFoundation
import UIKit
import simd

extension ViewController {
    /// 案内（方向と距離）の繰り返しの間隔：前の発話が「終わってから」この秒数あける。
    /// 以前は前の発話を「始めてから」3秒だったため、案内文（3秒以上かかる）がほぼ途切れず続いていた
    static let guidanceIntervalAfterSpeech: TimeInterval = 1.5
    /// この秒数より長く何も話していなかったら、方向の案内を丁寧な言い方に戻す
    static let guidanceFullSentenceAfterSilence: TimeInterval = 15.0

    /// いま話している内容やキューを全部止めて、新しいテキストを読み上げる
    /// - Parameter soundEffect: 話す前に効果音を鳴らすか。背面タップへの応答では false にする
    ///   （VoiceOver がオンだと、タップしたときに VoiceOver 自身の音が鳴るので、二重になって聞きづらい）。
    ///   タップなしで流れる案内（計測の結果、席が埋まった、到着など）では、注意を引くために鳴らす
    func interruptAndSpeak(text: String,
                           rate: Float = AVSpeechUtteranceDefaultSpeechRate * 1.1,
                           pitch: Float = 0.9,
                           volume: Float = 1.0,
                           soundEffect: Bool = true) {
        speechOutput.stop()
        // 方向の案内ではない大事な案内なので、向きが合ったなどの短い知らせでは割り込ませない
        isSpeakingGuidanceLine = false
        let utt = speechOutput.makeUtterance(text, rate: rate, pitch: pitch, volume: volume)
        if soundEffect {
            speechOutput.speakWithSFX(utt)
        } else {
            speechOutput.speak(utt)
        }
    }

    /// 案内先の方向と距離を読み上げる。何か話している間と、前の発話が終わってから
    /// guidanceIntervalAfterSpeech 経っていない間は何もしない
    func speak(guidance: TargetGuidance) {
        // 終了処理中／到着パネル表示中／状況確認中はナビ音声を出さない
        if isFinishingNavigation || isAwaitingArrivalDecision || isGuidancePaused {
            return
        }
        // 誘導開始の案内や「空席が埋まりました」などを話している間は割り込まない
        if speechOutput.isBusy { return }
        if speechOutput.secondsSinceLastSpeech < Self.guidanceIntervalAfterSpeech { return }

        // 初回（と、丁寧な言い方に戻す場面の直後）は丁寧に、2回目以降は短く言う。
        // しばらく何も話していなかったときも、聞き手が流れを見失っているかもしれないので丁寧に戻す
        if speechOutput.secondsSinceLastSpeech > Self.guidanceFullSentenceAfterSilence {
            needsFullGuidanceSentence = true
        }
        let short = !needsFullGuidanceSentence
        speechOutput.speak(speechOutput.makeUtterance(guidanceSentence(for: guidance, short: short)))
        isSpeakingGuidanceLine = true
        needsFullGuidanceSentence = false
    }

    /// 背面タップ（2回）で、今の方向と距離をすぐに読み上げる
    func speakGuidanceNow() {
        speechOutput.stop()
        if let guidance = latestGuidance {
            // 利用者が自分から確かめたい場面なので、丁寧な言い方で答える
            speechOutput.speak(speechOutput.makeUtterance(guidanceSentence(for: guidance, short: false)))
            isSpeakingGuidanceLine = true
        } else {
            isSpeakingGuidanceLine = false
            speechOutput.speak(speechOutput.makeUtterance("案内できる空席を探しています。"))
        }
    }

    // MARK: - 向きを合わせてから進む（GuidanceStep はファイルの最後）
    //
    //  「11時方向」と言われて向きを変えても、ぴったりは合わせにくく、少しずれたまま進んでしまう。
    //  するとまた方向の案内が変わり、進路がどんどん変わっていた。そこで案内を2つの段階に分ける：
    //   1. 向きを変える（turning）：まだ向きが合っていない。「左へ」「少し右へ」と、向きを変える側だけを言う
    //   2. 進む（walking）：向きが合った（±12°以内）。合った瞬間に「正面です。そのまま進んでください。」と言い、
    //      そのあとは「まっすぐ、残り2.3メートル」。少しずれたら（12〜25°）「少し左、残り…」と小さく直す
    //   進んでいる途中で大きくずれたら（25°超）、「止まってください。左へ向きを変えてください。」と言って 1 に戻る
    //  合う・外れるの境目を別にしてある（12° と 25°）のは、境目付近で段階が細かく切り替わらないようにするため。

    /// 向きが合ったとみなす角度[deg]（これ以内になったら進む段階へ）
    static let guidanceAlignEnterDeg: Float = 12
    /// 進んでいる途中で、これを超えてずれたら向きを変える段階へ戻す[deg]
    static let guidanceAlignExitDeg: Float = 25

    /// 方向と距離の案内を出す前に毎回呼ぶ。段階を更新し、切り替わったらすぐに伝える
    func updateGuidanceStep(for guidance: TargetGuidance) {
        if isFinishingNavigation || isAwaitingArrivalDecision || isGuidancePaused { return }

        // 席のすぐ近く（到着の距離以内）なのに、まだ空席の方を向いていない：
        // 進む案内はやめて、空席の方へ向きを変えてもらう（向きが合えば到着になるので「正面です」は言わない）
        let enteredFinalApproach = guidance.isFinalApproach && !wasInFinalApproach
        wasInFinalApproach = guidance.isFinalApproach
        if guidance.isFinalApproach {
            if enteredFinalApproach { needsFullGuidanceSentence = true }
            if guidanceStep == .walking {
                guidanceStep = .turning
                // 検証用：「止まってください」の回数と場所を記録する
                noteGuidanceEvent(.stop)
                let side = Self.sidePhrase(guidance.yawDeg)
                speakGuidanceTransition(guidance.isBehind
                                        ? "止まってください。空席はすぐ後ろです。\(side)へ、ゆっくり向きを変えてください。"
                                        : "止まってください。空席はすぐ近くです。\(side)へ向きを変えてください。")
                needsFullGuidanceSentence = false
            }
            return
        }

        let absYaw = abs(guidance.yawDeg)
        switch guidanceStep {
        case .turning:
            guard absYaw <= Self.guidanceAlignEnterDeg else { return }
            guidanceStep = .walking
            speakGuidanceTransition("正面です。そのまま進んでください。")
        case .walking:
            guard absYaw > Self.guidanceAlignExitDeg else { return }
            guidanceStep = .turning
            // 検証用：「止まってください」の回数と場所を記録する
            noteGuidanceEvent(.stop)
            let side = Self.sidePhrase(guidance.yawDeg)
            speakGuidanceTransition(guidance.isBehind
                                    ? "止まってください。後ろです。\(side)へ向きを変えてください。"
                                    : "止まってください。\(side)へ向きを変えてください。")
        }
    }

    /// 段階が切り替わったことを、すぐに伝える。方向の案内を話している途中なら止めて話すが、
    /// 誘導開始や「空席が埋まりました」など、ほかの大事な案内の途中なら割り込まない（次の案内で伝わる）
    private func speakGuidanceTransition(_ text: String) {
        guard !speechOutput.isBusy || isSpeakingGuidanceLine else { return }
        speechOutput.stop()
        speechOutput.speak(speechOutput.makeUtterance(text))
        isSpeakingGuidanceLine = true
    }

    private static func sidePhrase(_ yawDeg: Float) -> String {
        yawDeg > 0 ? "右" : "左"
    }

    /// 案内の読み上げ文（段階によって変わる）。後ろ（90°以上）のときは振動を止めているので、言葉で後ろだと伝える
    ///  向きを変える段階：
    ///   - 丁寧：「11時方向です。左へ向きを変えてください。」（30°未満は「少し左へ向きを変えてください。」）
    ///   - 短い：「左へ」「少し左へ」
    ///  進む段階：
    ///   - 丁寧：「そのまま進んでください、空席まで残り2.3メートル」
    ///   - 短い：「まっすぐ、残り2.3メートル」。少しずれていたら「少し左、残り2.3メートル」
    /// - Parameter short: 2回目以降の短い言い方にするか
    private func guidanceSentence(for guidance: TargetGuidance, short: Bool) -> String {
        let absYaw = abs(guidance.yawDeg)
        let side = Self.sidePhrase(guidance.yawDeg)
        let distance = GuidanceMath.distancePhrase(fromMeters: guidance.distance)

        // 席のすぐ近く：進む案内はせず、空席そのものの方へ向きを変えてもらう（向きが合えば到着）
        if guidance.isFinalApproach {
            if guidance.isBehind {
                return short ? "後ろです、\(side)へ" : "空席はすぐ後ろです。\(side)へ、ゆっくり向きを変えてください。"
            }
            if absYaw < 30 {
                return short ? "少し\(side)へ" : "空席はすぐ近くです。少し\(side)へ向きを変えてください。"
            }
            let direction = GuidanceMath.directionPhrase(fromYawDeg: guidance.yawDeg) ?? ""
            return short ? "\(side)へ" : "空席は\(direction)、すぐ近くです。\(side)へ向きを変えてください。"
        }

        switch guidanceStep {
        case .turning:
            if guidance.isBehind {
                return short ? "後ろです、\(side)へ" : "後ろです。\(side)へ、ゆっくり向きを変えてください。"
            }
            if absYaw < 30 {
                return short ? "少し\(side)へ" : "少し\(side)へ向きを変えてください。"
            }
            let direction = GuidanceMath.directionPhrase(fromYawDeg: guidance.yawDeg) ?? ""
            return short ? "\(side)へ" : "\(direction)です。\(side)へ向きを変えてください。"
        case .walking:
            if absYaw <= Self.guidanceAlignEnterDeg {
                return short ? "まっすぐ、\(distance)" : "そのまま進んでください、空席まで\(distance)"
            }
            return short ? "少し\(side)、\(distance)" : "少し\(side)へ寄りながら進んでください、空席まで\(distance)"
        }
    }

    /// 誘導開始の案内（背面タップへの応答なので効果音なし）。言い終わってから方向の案内が始まる。
    /// 操作の説明（2回で聞き直し・3回で中断）は長くなるので言わない（利用ガイドで事前に伝える）
    /// - Parameter fellBackToSpeech: 立体音響案内を選んでいたが、イヤホンが無いので通常案内にしたか
    func speakGuidanceStart(fellBackToSpeech: Bool = false) {
        let prefix = fellBackToSpeech ? "イヤホンが接続されていないため、通常案内で誘導します。" : ""
        interruptAndSpeak(text: prefix + "空席への誘導を開始します。", soundEffect: false)
    }

    /// 案内先を失った・切り替えたことを、理由と合わせて伝える
    func announceTargetEvent(_ event: TargetEvent) {
        if isFinishingNavigation || isAwaitingArrivalDecision || isGuidancePaused { return }

        let text: String
        switch event {
        case .switched(let reason, _):
            // 案内先が変わったので、次の方向の案内は丁寧な言い方に戻し、向きを合わせるところからやり直す
            needsFullGuidanceSentence = true
            guidanceStep = .turning
            text = "\(targetLossPhrase(reason))別の空席を案内します。"
        case .lost(let reason):
            text = targetLossPhrase(reason)
        case .selected, .unchanged:
            return
        }
        interruptAndSpeak(text: text)
    }

    private func targetLossPhrase(_ reason: TargetLossReason) -> String {
        switch reason {
        case .occupied: return "案内中の空席が埋まりました。"
        case .lostSight: return "案内中の空席を見失いました。"
        }
    }

    /// 誘導中に案内できる空席がない状態が続いたとき（1回目）
    func speakNoSeatWarning() {
        if isAwaitingArrivalDecision || isGuidancePaused { return }
        interruptAndSpeak(text: "案内できる空席が見つかりません。体の向きをゆっくり変えて、周囲を確認してください。")
    }

    /// 誘導中に案内できる空席がない状態がさらに続いたとき：開始画面へ戻らず、状況確認からやり直す
    func speakNoSeatAndRestartSituationCheck() {
        if isAwaitingArrivalDecision || isGuidancePaused { return }
        interruptAndSpeak(text: "空席が見つかりませんでした。状況確認からやり直します。体ごと、ゆっくり左右に向きを変えてください。")
        returnToSituationCheck()
    }

    func speakArrivalGuide() {
        if isGuidancePaused { return }
        // 到着は空席の方を向いたときだけ判定するので、正面に空席があることも伝える
        interruptAndSpeak(text: "空席に到着しました。正面が空席です。ナビを終了するには背面を3回、案内を続けるには背面を2回タップしてください。")
    }

    /// 到着時の終了（背面タップへの応答なので効果音なし）
    func speakFinishGreeting() {
        interruptAndSpeak(text: "お疲れ様でした。", soundEffect: false)
    }

    func stopAllTTS() {
        // ただちに読み上げを止める（キューと、効果音のあとに予約された発話も含めて）
        speechOutput.stop()
    }
}

/// 方向の案内の段階（「向きを合わせてから進む」。ViewController+Speech の説明を参照）
enum GuidanceStep {
    /// 向きを変えている途中（まだ向きが合っていない）
    case turning
    /// 向きが合って、進んでいる
    case walking
}
