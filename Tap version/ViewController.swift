//  ViewController.swift
//  SUWARERU
//  Created by Sugitani on 2026/01/15.
//
//  空席ナビ画面の司令塔。ここにはライフサイクル、毎フレームの処理の順序、案内の開始・到着・終了だけを置き、
//  各機能の実体は以下に分けている:
//    Detection/     YOLOによる検出と空席判定、推論ループ
//    Localization/  画面上の点 → 3Dワールド座標
//    Tracking/      検出のトラック化（対応付け・寿命管理・案内対象の選択）
//    Guidance/      角度・距離の計算、音声、振動、空席なし監視、状況確認
//    UI/            BBox表示、3Dラベル、アクセシビリティ
//    OGM/           占有格子地図

import UIKit
import SceneKit
import ARKit
import AVFoundation

final class ViewController: UIViewController, ARSCNViewDelegate {

    // MARK: - IBOutlets
    // ボタンと到着パネルは廃止した（操作はすべて背面タップ。予備として VoiceOver のジェスチャ）
    @IBOutlet weak var sceneView: ARSCNView!
    @IBOutlet weak var debugTextView: UITextView!
    @IBOutlet weak var TextView: UITextView!

    // MARK: - 機能モジュール
    var seatDetector: SeatDetector!
    let seatTracker = SeatTracker()   // stateQueue で保護
    let directionHaptics = DirectionHapticsController()
    let speechOutput = SpeechOutput()
    let arrivalFeedback = UINotificationFeedbackGenerator()

    // MARK: - Scene / Display
    let autoLabelsRoot = SCNNode() // 自動ラベルの親ノード
    var bboxOverlay: BoundingBoxOverlayView!
    var pathVisualizer: PathVisualizer!   // デバッグ用：経路を床の上に表示（描画スレッドだけで触る）
    // デバッグ用：カメラ映像と OGM の2D地図の切り替え（ViewController+OGMMap）
    var ogmMapView: OGMMapView!
    let mapToggleButton = UIButton(type: .system)
    /// メインスレッドで切り替え、描画スレッドが「地図のデータを作るか」の判断に読む
    var isShowingOGMMap = false
    /// 検証用：誘導を開始した時刻。描画スレッドがこれを見て、その瞬間の OGM を保存する（stateQueue で保護）
    var ogmCaptureRequestedAt: TimeInterval?
    /// 検証用：誘導の開始時刻（完了時間の計測。メインスレッド）と、誘導開始時に取った地図（終了時に結果を書き足す）
    var guidanceStartedAt: TimeInterval?
    var guidanceStartedDate: Date?
    var pendingOGMCapture: (snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo)?
    /// 検証用：到着と判定した瞬間の地図と、そこまでに歩いた軌跡（メインスレッド。終了時に画像にする）
    var arrivalOGMCapture: (snapshot: OGMMapView.Snapshot, trail: GuidanceTrail, events: [OGMMapView.EventMarker])?
    /// 検証用：誘導中の出来事（聞き直し・「止まってください」・案内先の切り替え）と場所（メインスレッド）
    var guidanceEvents: [OGMMapView.EventMarker] = []
    /// 検証用：誘導中の指標（到着判定までの時間・聞き直し・案内先の切り替え。メインスレッド）
    var guidanceMetrics = OGMGuidanceMetrics()
    /// 検証用：誘導中に実際に歩いた距離（stateQueue で保護。描画スレッドが積み上げる）
    var guidanceWalk = GuidanceWalkMeter()
    var viewSize: CGSize = .zero // メインでのみ更新（BGからUIViewを触らない）
    var displayOrientation: UIInterfaceOrientation = .portrait // 同上（画面座標への変換に使う）

    var isGuidancePaused = true
    // 今の誘導の方向の伝え方（誘導開始時に、開始画面の選択とイヤホンの有無で決める。ViewController+SpatialGuidance）
    var guidanceMode: GuidanceMode = .speech
    // 検証用：結果に書く案内の種類と音の設定
    var guidanceModeRecord = GuidanceMode.speech.displayName
    // 立体音響案内の音（立体音響案内で誘導している間だけある）
    var spatialSession: SpatialGuidanceSession?

    // MARK: - CoreML / Vision
    let dispatchQueueML = DispatchQueue(label: "com.hw.dispatchqueueml")
    let stateQueue = DispatchQueue(label: "com.hw.statequeue")
    var isMLLoopRunning = false
    var lastMLTime: TimeInterval = 0
    let mlInterval: TimeInterval = 0.4

    // ======= トラッキング =======
    var lastProcessTime: TimeInterval = 0
    // 直近の推論で1画面に映った人数（stateQueue で保護）
    var lastPersonCount: Int = 0
    // 確定済みトラックの3Dラベル（描画スレッドだけで触る）
    var trackNodes: [UUID: SCNNode] = [:]

    // ======= 音声案内（TTS）関連 =======
    // 背面タップ（2回）ですぐ読み上げるための、直近の案内先の方向と距離（メインスレッドで更新）
    var latestGuidance: TargetGuidance?
    // 次の方向の案内を、丁寧な言い方（初回の言い方）にするか。2回目以降は短い言い方にする
    var needsFullGuidanceSentence = true
    // 案内の段階：向きを変えている途中か、向きが合って進んでいるか（ViewController+Speech の「向きを合わせてから進む」）
    var guidanceStep: GuidanceStep = .turning
    // いま話しているのが方向の案内か（向きが合ったなどの短い知らせは、方向の案内にだけ割り込む）
    var isSpeakingGuidanceLine = false
    // 直前の案内が「席のすぐ近くで、空席の方へ向きを変える」案内だったか（メインスレッド。入った瞬間を知るため）
    var wasInFinalApproach = false
    // 誘導中の中断の確認：この時刻までにもう一度3回タップされたら中断する（ViewController+BackTap）
    var abortConfirmationDeadline: TimeInterval?
    // 到着後、「終了／続ける」の背面タップを待っているとき true
    var isAwaitingArrivalDecision = false
    // 選択を待つ間に案内を繰り返すためのタイマー
    var arrivalGuideRepeatTimer: Timer?
    // 何秒おきに繰り返すか
    let arrivalGuideRepeatInterval: TimeInterval = 10.0
    // 終了処理中（「お疲れ様でした」再生〜画面を閉じるまで）は true
    var isFinishingNavigation = false

    // [ARRIVAL] 到着とみなす案内先までの水平距離（m）。胸のスマートフォンから座面の中心まで。
    // 障害物を回り込めるようになり、席の近くまで安全に案内できるので 1.3 → 0.9 に縮めた
    // （0.9m なら座面の手前の縁まで約0.65m＝一歩ほどで手が届く）。
    // 経路の終点は「椅子のまわりの通れない範囲（0.30m）のすぐ外」で、座面の中心から約0.6〜0.7m なので、
    // これより小さくすると、経路の終わりまで歩いても到着にならないことがある
    let arrivalThresholdMeters: Float = 0.9
    // [ARRIVAL] 到着とみなすには、空席そのものがこの角度以内（ほぼ正面）に見えていること[deg]。
    // 到着したときに空席の方を向いているようにするため。0.9m 先で 15° ずれると横に約0.24m（座面の半分ほど）
    let arrivalFacingToleranceDeg: Float = 15
    // 席のすぐ近く（arrivalThresholdMeters 以内）に入ったら、経路ではなく空席そのものの方へ向きを変えてもらう。
    // 境目で案内が行き来しないよう、この距離だけ離れるまでは、その案内を続ける[m]
    let finalApproachExitMarginMeters: Float = 0.2
    // 席のすぐ近くで、空席の方へ向きを変えてもらっている途中か（stateQueue で読み書き）
    var isInFinalApproach = false
    var askExitOnArrivalEnabled: Bool = true

    // ======= 空席なし監視用（Timerベース） =======
    var noSeatTimer: Timer?
    var noSeatMonitor = NoSeatMonitor()

    // ======= 状況確認（案内開始前） =======
    var isSituationCheckInProgress = false
    var situationCheckTimer: Timer?
    var situationTally = SituationTally()
    /// 状況確認の長さ。位置推定が正常だった時間だけで数える（不安定な間は観測を使えないため）
    let situationCheckDuration: TimeInterval = 7.0
    /// 位置推定がずっと不安定でも、この秒数で状況確認を打ち切る
    let situationCheckMaxDuration: TimeInterval = 30.0
    var situationCheckStartedAt: TimeInterval = 0
    var situationCheckStableElapsed: TimeInterval = 0
    /// 開始の案内を言い終わるのを待っている間 true（その間は計測時間を数えない）
    var situationCheckAwaitsInstruction = false
    /// 開始の案内を話し始めたら true
    var situationCheckInstructionSpoken = false

    // ======= ARKit の位置推定の状態 =======
    /// 最新の状態（描画スレッドで更新し、推論スレッド・メインスレッドから読むので stateQueue で保護する）
    var trackingQuality: ARTrackingQuality = .notAvailable
    /// 位置推定が不安定になり始めた時刻と、最後に「不安定です」と伝えた時刻（メインスレッドで使う）
    var trackingUnstableSince: TimeInterval?
    var lastTrackingUnstableNoticeAt: TimeInterval?

    // ======= 占有格子地図（OGM） =======
    let ogmEngine = OGMNavigationEngine()
    var lastOGMUpdateTime: TimeInterval = 0
    /// OGM が推定した床の高さ。座面の推定（推論スレッド）から読むので stateQueue で保護する
    var latestFloorY: Float?
    /// 歩いてきた場所のセル（経路計画で、未観測でも通れるとみなす。描画スレッドだけで触る）
    var walkedCells: Set<GridCoordinate> = []

    // MARK: - Life Cycle
    override func viewDidLoad() {
        super.viewDidLoad()

        sceneView.delegate = self
        sceneView.showsStatistics = true
        sceneView.autoenablesDefaultLighting = true
        sceneView.scene = SCNScene()
        sceneView.scene.rootNode.addChildNode(autoLabelsRoot)
        pathVisualizer = PathVisualizer(parent: sceneView.scene.rootNode)

        bboxOverlay = BoundingBoxOverlayView(frame: sceneView.bounds)
        bboxOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sceneView.addSubview(bboxOverlay)

        // Vision / CoreML セットアップ
        seatDetector = SeatDetector()
        configureDebugTextViews()
        setupOGMMapToggle()
        configureAccessibility()
        directionHaptics.prepare()
        arrivalFeedback.prepare()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // ここでサイズが有効
        self.viewSize = self.sceneView.bounds.size
        self.displayOrientation = currentInterfaceOrientation()
        // 連続推論ループ開始
        self.startCoreMLLoopIfNeeded()
        if isGuidancePaused {
            // VoiceOver がオンだと、画面が開いた直後に VoiceOver が画面の説明を読む。
            // それとアプリの最初の読み上げが重ならないよう、そのときだけ少し遅らせて話し始める
            let delay = UIAccessibility.isVoiceOverRunning
                ? ViewController.firstAnnouncementDelayWithVoiceOver
                : ViewController.firstAnnouncementDelay
            startSituationCheckIfNeeded(announcementDelay: delay)
        }
        // 背面タップはこの画面が表示されている間だけ受け取る（ViewController+BackTap）
        ShortcutActionCenter.shared.setHandler(self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]

        // LiDAR 深度を有効化（対応端末のみ）。生の深度（sceneDepth）と平滑化された深度
        // （smoothedSceneDepth）の両方を有効にする。OGM と座面の推定は生の深度を優先して使う
        // （平滑化された深度は物の輪郭で手前と奥が混ざった「実在しない点」が出やすいため）。
        // 以前は平滑化された深度だけを有効にしていたので、生の深度が無く、常に平滑化された方が使われていた。
        // シーン再構築（3Dメッシュ生成）は使っていない（OGM・座面の推定は深度を直接使う）ので有効にしない。
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }

        sceneView.session.run(config)

        // ポーチに入れて画面に触れない使い方なので、自動ロックで画面が消えないようにする
        // （画面が消えるとアプリが止まり、ARKit も止まって案内が途切れる）
        UIApplication.shared.isIdleTimerDisabled = true

        // 空席監視の状態リセット
        noSeatMonitor.reset()

        // Timer 開始（すでにあれば無効化して作り直し）
        noSeatTimer?.invalidate()
        noSeatTimer = Timer.scheduledTimer(timeInterval: 1.0,
                                           target: self,
                                           selector: #selector(checkNoSeatState),
                                           userInfo: nil,
                                           repeats: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ShortcutActionCenter.shared.clearHandler(self)

        // Timer 停止
        noSeatTimer?.invalidate()
        noSeatTimer = nil
        stopSituationCheck()
        isMLLoopRunning = false

        // 画面を離れるときは読み上げも止める
        stopAllTTS()

        // 自動ロックを元に戻す
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sceneView.session.pause()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        viewSize = sceneView.bounds.size // メインでキャッシュ
        displayOrientation = currentInterfaceOrientation()
    }

    private func currentInterfaceOrientation() -> UIInterfaceOrientation {
        view.window?.windowScene?.interfaceOrientation ?? .portrait
    }

    // MARK: - Per-frame placement & tracking
    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        // OGMは検出/トラッキングの間引き（下の0.4s）とは独立に、仕様書通り約10fpsで更新する
        self.updateOGMIfNeeded(time: time)

        // 0.4秒ごとに更新
        if time - self.lastProcessTime < 0.4 { return }
        self.lastProcessTime = time

        guard let frame = sceneView.session.currentFrame else { return }
        let m = frame.camera.transform
        let cameraPosition = simd_float3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        // 検証用：誘導中に実際に歩いた距離を積み上げる（誘導中でなければ何もしない）
        stateQueue.sync { self.guidanceWalk.add(cameraPosition, now: CACurrentMediaTime()) }

        // ここ（描画スレッド）では計算だけを行い、読み上げ・振動・画面表示はメインスレッドで行う
        // トラックの時刻は推論側と同じ時計（CACurrentMediaTime）で扱う
        let step = runTrackingStep(now: CACurrentMediaTime(), cameraTransform: m)
        updateTrackNodes(confirmedTracks: step.confirmedTracks, targetID: step.target?.id)

        // 案内先までの経路（OGM と同じ描画スレッドで計画する）。読み上げ・振動は経路の「次に向かう点」の方向。
        // 席のすぐ近くでは、経路ではなく空席そのものの方向（向きを合わせれば到着）
        let plan = planPath(toward: step.target, cameraTransform: m)
        pathVisualizer.update(path: plan.path, steeringPoint: plan.steeringPoint)
        let guidance = step.target.map {
            TargetGuidance(target: $0, cameraTransform: m, steeringPoint: plan.steeringPoint,
                           isFinalApproach: step.isFinalApproach)
        }
        // OGM の地図を表示しているときだけ、地図の描画データを作る
        let mapSnapshot: OGMMapView.Snapshot? = isShowingOGMMap
            ? makeOGMMapSnapshot(cameraTransform: m, plan: plan,
                                 confirmedTracks: step.confirmedTracks, targetID: step.target?.id)
            : nil

        // ARKit の位置推定の状態（実車での検証用に表示し、不安定が続けば読み上げで伝える）
        let trackingQuality = ARTrackingQuality(frame.camera.trackingState)

        // 検証用：誘導を始めた瞬間の OGM を保存する。案内先が決まった最初の周期（経路も入る）、
        // 決まらないまま OGMCaptureInfo.waitForTargetSeconds たったらその時点の地図を保存する
        var ogmCapture: (snapshot: OGMMapView.Snapshot, info: OGMCaptureInfo)?
        if let requestedAt = stateQueue.sync(execute: { self.ogmCaptureRequestedAt }),
           step.target != nil || CACurrentMediaTime() - requestedAt >= OGMCaptureInfo.waitForTargetSeconds {
            stateQueue.sync { self.ogmCaptureRequestedAt = nil }
            let captureSnapshot = mapSnapshot ?? makeOGMMapSnapshot(cameraTransform: m, plan: plan,
                                                                    confirmedTracks: step.confirmedTracks,
                                                                    targetID: step.target?.id)
            let info = OGMCaptureInfo(date: Date(),
                                      planStatus: plan.statusText,
                                      floorY: ogmEngine.floorY,
                                      targetDistance: guidance?.distance,
                                      pathLength: plan.status == .success ? plan.pathLength : nil,
                                      availableSeatCount: step.availableSeatCount,
                                      personCount: step.currentPersonCount,
                                      trackingText: trackingQuality.debugText)
            ogmCapture = (captureSnapshot, info)
        }
        // 検証用：到着と判定した瞬間の地図と、そこまでに歩いた軌跡（保存する画像はこの地図にする）
        var arrivalCapture: (snapshot: OGMMapView.Snapshot, trail: GuidanceTrail)?
        if step.shouldBeginArrival {
            let arrivalSnapshot = mapSnapshot ?? makeOGMMapSnapshot(cameraTransform: m, plan: plan,
                                                                    confirmedTracks: step.confirmedTracks,
                                                                    targetID: step.target?.id)
            arrivalCapture = (arrivalSnapshot, stateQueue.sync { self.guidanceWalk.trail })
        }
        let planLine = Self.planDebugLine(plan: plan, guidance: guidance) + " | 追跡:" + trackingQuality.debugText
        let statusSummary = "状況確認中\n空席(確定): \(step.availableSeatCount)  人: \(step.currentPersonCount)（最大\(step.maxPersonCount)）\n\(planLine)"
        let trackList = trackListText(confirmedTracks: step.confirmedTracks,
                                      targetID: step.target?.id,
                                      cameraPosition: cameraPosition) + "\n" + planLine
        DispatchQueue.main.async {
            if let ogmCapture = ogmCapture {
                self.receiveOGMCapture(snapshot: ogmCapture.snapshot, info: ogmCapture.info)
            }
            if self.isGuidancePaused {
                self.TextView.text = statusSummary
                self.TextView.accessibilityValue = statusSummary
            } else {
                self.TextView.text = trackList
                self.TextView.accessibilityValue = trackList
            }
            if step.shouldBeginArrival {
                // 検証用：到着した瞬間の地図を取っておき、到着判定までの時間を記録する（最初の到着判定だけ）
                if let arrivalCapture = arrivalCapture {
                    self.receiveArrivalOGM(snapshot: arrivalCapture.snapshot, trail: arrivalCapture.trail)
                }
                self.noteGuidanceArrival(distance: step.arrivalDistance, yawDeg: step.arrivalYawDeg)
                self.beginArrivalDecision()
            }
            self.latestGuidance = guidance
            if let mapSnapshot = mapSnapshot {
                self.ogmMapView.update(mapSnapshot)
            }
            self.updateTrackingStabilityNotice(quality: trackingQuality, now: CACurrentMediaTime())
            // 到着した周期は振動も方向の案内も出さない（到着の知らせを優先する。
            // beginArrivalDecision は isAwaitingArrivalDecision を次の周回で立てるので、ここで止めておく）
            self.updateDirectionHaptics(for: step.shouldBeginArrival ? nil : guidance)
            // 立体音響案内：音を置く点を渡す（到着した周期は止める）。通常案内なら何もしない
            self.updateSpatialGuidance(step.shouldBeginArrival ? nil : guidance)

            guard !self.isGuidancePaused else { return }
            // 検証用：案内先を失った（埋まった・見失った）回数を数える
            self.noteGuidanceTargetEvent(step.targetEvent, occupiedLossNotes: step.occupiedLossNotes)
            self.announceTargetEvent(step.targetEvent)
            // 案内先が変わったことを伝えた直後は、その発話を優先する（次の周期から案内先を読み上げる）
            switch step.targetEvent {
            case .unchanged, .selected:
                // 立体音響案内では、方向は音で伝える（約30回/秒の更新。ViewController+SpatialGuidance）
                if let guidance, !step.shouldBeginArrival, self.guidanceMode == .speech {
                    // 向きが合った・外れたら、まずそれを伝える（向きを合わせてから進む案内）
                    self.updateGuidanceStep(for: guidance)
                    self.speak(guidance: guidance)
                }
            case .switched, .lost:
                break
            }
        }
    }

    /// デバッグ表示：経路計画の状態と、案内している方向（進む方向）と空席そのものの方向
    private static func planDebugLine(plan: PathPlan, guidance: TargetGuidance?) -> String {
        guard let guidance else { return plan.statusText }
        let seat = String(format: "空席%+.0f°", guidance.seatYawDeg)
        if guidance.followsPath {
            return "\(plan.statusText) | 進む\(String(format: "%+.0f°", guidance.yawDeg)) \(seat)"
        }
        // 経路が無い（失敗・短すぎる）ときは空席の方向を直接案内している
        return "\(plan.statusText)（空席の方向で案内）| \(seat)"
    }

    // MARK: - 案内開始・中断・終了
    func prepareForExit() {
        // 検証用：誘導の途中で画面を離れるなら「未完了」として記録する（終了・中断で記録済みなら何もしない）
        recordGuidanceEnd { .unfinished(seconds: $0) }
        endSpatialGuidance()

        // 終了処理中
        isFinishingNavigation = true

        // 到着時の選択待ちなら解除
        isAwaitingArrivalDecision = false

        // 繰り返しタイマー停止
        arrivalGuideRepeatTimer?.invalidate()
        arrivalGuideRepeatTimer = nil
        noSeatTimer?.invalidate()
        noSeatTimer = nil
        stopSituationCheck()
        directionHaptics.stop()

        isMLLoopRunning = false

        // 音声を即停止
        speechOutput.stop()

        // ARセッション停止
        sceneView.session.pause()
    }

    /// デバッグ表示の2つのテキスト欄は表示専用にする。UITextView は初期設定では編集できるので、
    /// 画面に触れるとキーボードが出てしまっていた。触れても何も起きないようにする
    private func configureDebugTextViews() {
        for textView in [debugTextView, TextView] {
            textView?.isEditable = false
            textView?.isSelectable = false
            textView?.isUserInteractionEnabled = false
        }
    }

    // MARK: - VoiceOver のジェスチャ（背面タップの予備。ViewController+BackTap 参照）
    // extension では override できない場合があるので、クラス本体に置く

    override func accessibilityPerformMagicTap() -> Bool {
        handleShortcutAction(.primary)
        return true
    }

    override func accessibilityPerformEscape() -> Bool {
        handleShortcutAction(.secondary)
        return true
    }

    /// 開始画面へ戻る（誘導画面は開始画面から全画面で表示されている）
    func transitionToStartViewController() {
        dismiss(animated: true, completion: nil)
    }

    /// 到着時に「続ける」を選んだ
    func continueAfterArrival() {
        isAwaitingArrivalDecision = false
        // 到着のあと案内を続けるときは、次の方向の案内を丁寧な言い方に戻し、向きを合わせるところから始める
        needsFullGuidanceSentence = true
        guidanceStep = .turning
        arrivalGuideRepeatTimer?.invalidate()
        arrivalGuideRepeatTimer = nil
    }

    /// 到着時に「終了」を選んだ
    func finishAtArrival() {
        // 検証用：誘導開始からここ（到着後の背面タップ3回）までを完了時間として記録する
        recordGuidanceEnd { .completed(seconds: $0) }
        endSpatialGuidance()

        // 終了処理中フラグON（この間は他の案内は一切禁止）
        isFinishingNavigation = true
        isAwaitingArrivalDecision = false
        arrivalGuideRepeatTimer?.invalidate()
        arrivalGuideRepeatTimer = nil

        // 「お疲れ様でした。」を読み上げ（それまでの音声は止めてから話す）
        speakFinishGreeting()

        // 読み上げが終わるタイミングでナビ終了処理
        let delay: TimeInterval = 2.2   // 実際の長さに合わせて調整
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.prepareForExit()
            self.transitionToStartViewController()
        }
    }

    /// 誘導を開始する（状況確認の結果の後、背面タップ3回）
    func startGuidance() {
        // 誘導の最初の方向の案内は、丁寧な言い方にし、向きを合わせるところから始める
        needsFullGuidanceSentence = true
        guidanceStep = .turning
        // 状況確認で見回している間が候補を集める時間にあたるので、待たずに最も近い空席を選ばせる
        stateQueue.sync {
            seatTracker.requestImmediateSelection()
        }
        // 検証用：完了時間の計測を始め、誘導を始めた瞬間の OGM を保存させる（OGMCaptureExporter）
        beginGuidanceRecord()
        // 開始画面で選んだ案内の種類で誘導する（立体音響案内でイヤホンが無ければ通常案内にする）
        let fellBackToSpeech = beginGuidanceMode()
        isGuidancePaused = false
        abortConfirmationDeadline = nil
        stopSituationCheck()

        noSeatMonitor.startCounting(at: CACurrentMediaTime())

        // 開始の案内を先に話す。方向の案内は、これを言い終わってから始まる（speak(guidance:) が待つ）。
        // 以前は 1.5秒遅れて話していたため、先に始まった方向の案内を途中で止めていた
        speakGuidanceStart(fellBackToSpeech: fellBackToSpeech)
    }

    /// 到着：振動で知らせ、「終了（3回）／続ける（2回）」の選択を背面タップで待つ
    func beginArrivalDecision() {
        DispatchQueue.main.async {
            self.isAwaitingArrivalDecision = true
            self.arrivalFeedback.notificationOccurred(.success)

            let arrivalGuideDelay: TimeInterval = 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + arrivalGuideDelay) { [weak self] in
                self?.speakArrivalGuide()
            }

            // すでにタイマーが動いていたら止める
            self.arrivalGuideRepeatTimer?.invalidate()

            // 10秒おきに繰り返し案内するタイマーをスタート
            self.arrivalGuideRepeatTimer = Timer.scheduledTimer(
                withTimeInterval: self.arrivalGuideRepeatInterval,
                repeats: true
            ) { [weak self] _ in
                guard let self = self else { return }

                // すでに選択済みなら何もしない
                guard self.isAwaitingArrivalDecision else { return }

                // すでに何かしゃべっている最中ならスキップ（キューに溜めない）
                if self.speechOutput.isBusy { return }

                // 再度、選び方を案内する
                self.speakArrivalGuide()
            }
        }
    }
}
