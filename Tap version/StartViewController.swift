//  StartViewController.swift
//  SUWARERU
//  Created by Sugitani on 2026/01/15.
//
//  開始画面（待機画面）。ボタンは置かず、背面タップで操作する。
//   - 3回タップ：状況確認を始める（誘導画面へ）
//   - 2回タップ：使い方を読み上げる
//  背面タップを設定していない端末のための予備として、VoiceOver のジェスチャも受け付ける。
//   - マジックタップ（2本指でダブルタップ）＝3回タップと同じ
//   - エスケープ（2本指でZを描く）＝2回タップと同じ
//
//  スタッフ用（VoiceOver がオンの間は押せないので、参加者に渡す前に設定する）：
//   - 左下：誘導中の案内の種類（通常案内／立体音響案内）の切り替えと、立体音響案内の「音の設定」
//   - 右下：立体音響の体験（音デモ）


import UIKit

final class StartViewController: UIViewController, ShortcutActionHandling {

    private let speechOutput = SpeechOutput()
    private let modeControl = UISegmentedControl(items: [GuidanceMode.speech.displayName,
                                                         GuidanceMode.spatial.displayName])

    /// 誘導画面の storyboard ID（Main.storyboard の ViewController に設定済み）
    private static let navigationStoryboardID = "ViewController"

    override func viewDidLoad() {
        super.viewDidLoad()
        // 画面全体を1つの要素にする。説明文は空にして、画面が開いたときに VoiceOver に何も読ませない
        // （以前は使い方の説明を読ませていた。使い方は背面タップ2回でアプリが話す）。
        // 要素自体は残しておくので、マジックタップ・エスケープはこれまでどおり受け付ける
        view.isAccessibilityElement = true
        view.accessibilityLabel = ""
        let demoButton = configureSpatialAudioDemoButton()
        configureGuidanceModeControls(beside: demoButton)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        modeControl.selectedSegmentIndex = GuidanceSettingsStore.mode == .spatial ? 1 : 0
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // フォーカスをこの画面に移しておく（説明文が空なので何も読まれない）。
        // 誘導画面から戻ったときにフォーカスが行方不明になると、エスケープが効かないため
        UIAccessibility.post(notification: .screenChanged, argument: view)
        ShortcutActionCenter.shared.setHandler(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ShortcutActionCenter.shared.clearHandler(self)
        speechOutput.stop()
    }

    // MARK: - 背面タップ・VoiceOver のジェスチャ

    func handleShortcutAction(_ action: ShortcutAction) {
        guard isViewLoaded, view.window != nil else { return }
        switch action {
        case .primary:
            showNavigationScreen()
        case .secondary:
            speechOutput.stop()
            let utterance = speechOutput.makeUtterance(
                "空席ナビです。背面を3回タップすると、周囲の空席と混み具合の確認を始めます。"
            )
            // 背面タップへの応答なので効果音は鳴らさない（VoiceOver のタップ音と二重になるため）
            speechOutput.speak(utterance)
        }
    }

    override func accessibilityPerformMagicTap() -> Bool {
        handleShortcutAction(.primary)
        return true
    }

    override func accessibilityPerformEscape() -> Bool {
        handleShortcutAction(.secondary)
        return true
    }

    // MARK: - 立体音響の体験（試作）

    /// スタッフ用：立体音響の体験画面を開くボタンを右下に置く。
    /// 画面全体が VoiceOver の1つの要素なので、このボタンは VoiceOver には読まれない
    /// （VoiceOver がオンの間は押せないので、押すときだけ VoiceOver をオフにする）
    @discardableResult
    private func configureSpatialAudioDemoButton() -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle("音デモ", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        button.layer.cornerRadius = 8
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: #selector(showSpatialAudioDemo), for: .touchUpInside)
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            button.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            button.widthAnchor.constraint(equalToConstant: 84),
            button.heightAnchor.constraint(equalToConstant: 44)
        ])
        return button
    }

    @objc private func showSpatialAudioDemo() {
        guard presentedViewController == nil else { return }
        let demo = SpatialAudioDemoViewController()
        demo.modalPresentationStyle = .fullScreen
        present(demo, animated: true)
    }

    // MARK: - 案内の種類（スタッフ用）

    /// 左下に、案内の種類の切り替えと「音の設定」ボタンを置く。選んだ案内の種類は端末に保存する
    private func configureGuidanceModeControls(beside demoButton: UIView) {
        modeControl.selectedSegmentIndex = GuidanceSettingsStore.mode == .spatial ? 1 : 0
        modeControl.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        if #available(iOS 13.0, *) {
            modeControl.selectedSegmentTintColor = .white
        }
        modeControl.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
        modeControl.setTitleTextAttributes([.foregroundColor: UIColor.black], for: .selected)
        modeControl.addTarget(self, action: #selector(guidanceModeChanged), for: .valueChanged)
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(modeControl)

        let settingsButton = UIButton(type: .system)
        settingsButton.setTitle("音の設定", for: .normal)
        settingsButton.setTitleColor(.white, for: .normal)
        settingsButton.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        settingsButton.layer.cornerRadius = 8
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.addTarget(self, action: #selector(showSpatialGuidanceSettings), for: .touchUpInside)
        view.addSubview(settingsButton)

        NSLayoutConstraint.activate([
            modeControl.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            modeControl.trailingAnchor.constraint(lessThanOrEqualTo: demoButton.leadingAnchor, constant: -12),
            modeControl.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            modeControl.heightAnchor.constraint(equalToConstant: 44),
            settingsButton.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),
            settingsButton.bottomAnchor.constraint(equalTo: modeControl.topAnchor, constant: -10),
            settingsButton.widthAnchor.constraint(equalToConstant: 120),
            settingsButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    @objc private func guidanceModeChanged() {
        GuidanceSettingsStore.mode = modeControl.selectedSegmentIndex == 1 ? .spatial : .speech
    }

    @objc private func showSpatialGuidanceSettings() {
        guard presentedViewController == nil else { return }
        let settings = SpatialGuidanceSettingsViewController()
        settings.modalPresentationStyle = .fullScreen
        present(settings, animated: true)
    }

    /// 誘導画面を開く（以前は「案内を開始」ボタンの segue で開いていた）
    private func showNavigationScreen() {
        guard presentedViewController == nil,
              let navigation = storyboard?.instantiateViewController(withIdentifier: Self.navigationStoryboardID) else { return }
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
    }
}
