//
//  SpatialGuidanceSettingsViewController.swift
//  SUWARERU
//
//  スタッフ用：立体音響案内の音の設定画面（開始画面の「音の設定」から開く）。
//  音デモと同じ項目（方向の付け方・音の種類・頭の向き）を選ぶと、すぐ端末に保存する。
//  「試しに鳴らす」のボタンで、誘導中に鳴る音をその場で聞ける（イヤホン・音量・左右の確認用）。
//

import UIKit

final class SpatialGuidanceSettingsViewController: UIViewController {
    private let player = SpatialGuidancePlayer()
    private var displayLink: CADisplayLink?

    private let renderingControl = UISegmentedControl(items: ["立体音響", "左右の音量だけ"])
    private let toneControl = UISegmentedControl(items: SpatialBeaconPlayer.Tone.allCases.map { $0.displayName })
    private let headSwitch = UISwitch()
    private let previewLabel = UILabel()

    /// 試しに鳴らす音：表示名、音の方向[deg]（右が +）、鳴らし方
    private enum Preview {
        case continuous
        case pulses(yawDeg: Float)
        case stopCue
    }

    private let previews: [(title: String, preview: Preview)] = [
        ("連続音（正面・向きが合っている）", .continuous),
        ("途切れた音（右90°）", .pulses(yawDeg: 90)),
        ("途切れた音（左30°・合いかけ）", .pulses(yawDeg: -30)),
        ("途切れた音（後ろ・右160°）", .pulses(yawDeg: 160)),
        ("止まる合図", .stopCue)
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        buildLayout()
        loadSettings()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applySettingsToPlayer()
        player.start()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        displayLink?.invalidate()
        displayLink = nil
        player.stop()
    }

    @objc private func tick() {
        player.tick(now: CACurrentMediaTime())
    }

    // MARK: - 設定

    private func loadSettings() {
        let settings = GuidanceSettingsStore.spatial
        renderingControl.selectedSegmentIndex = settings.rendering == .hrtf ? 0 : 1
        toneControl.selectedSegmentIndex = SpatialBeaconPlayer.Tone.allCases.firstIndex(of: settings.tone) ?? 0
        headSwitch.isOn = settings.usesHeadTracking
    }

    @objc private func settingsChanged() {
        var settings = SpatialGuidanceSettings()
        settings.rendering = renderingControl.selectedSegmentIndex == 0 ? .hrtf : .panning
        let tones = SpatialBeaconPlayer.Tone.allCases
        settings.tone = tones.indices.contains(toneControl.selectedSegmentIndex)
            ? tones[toneControl.selectedSegmentIndex] : .harmonicBeep
        settings.usesHeadTracking = headSwitch.isOn
        GuidanceSettingsStore.spatial = settings
        applySettingsToPlayer()
    }

    private func applySettingsToPlayer() {
        let settings = GuidanceSettingsStore.spatial
        player.rendering = settings.rendering
        player.tone = settings.tone
    }

    // MARK: - 試しに鳴らす

    @objc private func previewTapped(_ sender: UIButton) {
        guard previews.indices.contains(sender.tag) else { return }
        let item = previews[sender.tag]
        let now = CACurrentMediaTime()
        switch item.preview {
        case .continuous:
            player.setRelativeBearing(radians: 0)
            player.sound = .continuous
        case .pulses(let yawDeg):
            player.setRelativeBearing(radians: yawDeg * .pi / 180)
            player.sound = .pulses(interval: ViewController.spatialPulseInterval(forYawDeg: yawDeg))
        case .stopCue:
            player.sound = .silent
            player.playStopCue(now: now)
        }
        previewLabel.text = "鳴らしている音：\(item.title)"
    }

    @objc private func stopPreview() {
        player.sound = .silent
        previewLabel.text = "鳴らしている音：なし"
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    // MARK: - 画面の部品

    private func buildLayout() {
        let title = UILabel()
        title.text = "立体音響案内の音の設定"
        title.font = .boldSystemFont(ofSize: 20)

        let note = UILabel()
        note.text = "選ぶとすぐ保存されます。誘導中は、向きが合っていれば連続音、合っていなければ途切れた音"
            + "（合うほど間隔が短い）、進んでいる途中で大きくずれたら止まる合図が鳴ります。振動は使いません。"
            + "イヤホンをつないで確かめてください。"
        note.font = .systemFont(ofSize: 13)
        note.textColor = .secondaryLabel
        note.numberOfLines = 0

        renderingControl.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        toneControl.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        headSwitch.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)

        let headLabel = UILabel()
        headLabel.text = "頭の向きで音を鳴らす（対応イヤホン）"
        headLabel.font = .systemFont(ofSize: 15)
        headLabel.numberOfLines = 0
        let headRow = UIStackView(arrangedSubviews: [headLabel, headSwitch])
        headRow.spacing = 12
        headRow.alignment = .center

        let previewTitle = UILabel()
        previewTitle.text = "試しに鳴らす"
        previewTitle.font = .boldSystemFont(ofSize: 16)

        var previewButtons: [UIView] = []
        for (index, item) in previews.enumerated() {
            let button = makeButton(item.title)
            button.tag = index
            button.addTarget(self, action: #selector(previewTapped(_:)), for: .touchUpInside)
            previewButtons.append(button)
        }
        let stopButton = makeButton("止める")
        stopButton.addTarget(self, action: #selector(stopPreview), for: .touchUpInside)

        previewLabel.text = "鳴らしている音：なし"
        previewLabel.font = .systemFont(ofSize: 13)
        previewLabel.textColor = .secondaryLabel

        let closeButton = makeButton("閉じる")
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            title, note,
            sectionLabel("方向の付け方"), renderingControl,
            sectionLabel("音の種類"), toneControl,
            headRow,
            previewTitle
        ] + previewButtons + [stopButton, previewLabel, closeButton])
        stack.axis = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(20, after: headRow)
        stack.setCustomSpacing(20, after: previewLabel)

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    private func sectionLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .boldSystemFont(ofSize: 15)
        return label
    }

    private func makeButton(_ title: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 16)
        button.backgroundColor = UIColor.secondarySystemBackground
        button.layer.cornerRadius = 8
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return button
    }
}
