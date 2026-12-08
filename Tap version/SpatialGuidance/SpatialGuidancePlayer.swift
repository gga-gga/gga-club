//
//  SpatialGuidancePlayer.swift
//  SUWARERU
//
//  立体音響案内の音を鳴らす。進む方向（聞き手から見た方向）に音を置き、鳴り方で状態を伝える。
//   - 途切れた音（pulses）：向きが合っていない。「ぷっ、ぷっ」とくり返し、間隔は呼び出し側が決める
//   - 連続音（continuous）：向きが合っている。歩いてよい
//   - 止まる合図（playStopCue）：進んでいる途中で大きくずれた。高→低の2音で、ほかの音とはっきり分ける
//
//  音は音デモ（SpatialBeaconPlayer）と同じ3種類から選ぶ。途切れた音は音デモの音そのもの、
//  連続音は同じ高さ・成分の音をつなげたもの（聞き疲れしないよう小さめ）。
//  聞き手は原点にいて、いつも -Z の方向（正面）を向いているものとして扱う（右 = +X、正面 = -Z）。
//
//  メインスレッドだけで使うこと。
//

import AVFoundation
import Foundation

final class SpatialGuidancePlayer: @unchecked Sendable {
    enum Sound: Equatable {
        case silent
        /// 途切れた音を、この間隔[秒]でくり返す
        case pulses(interval: TimeInterval)
        case continuous
    }

    /// 音源までの距離[m]（いつもこの距離に置くので、距離による音量の変化は起きない）
    static let sourceDistance: Float = 2.0
    /// 連続音の平均の大きさ（RMS）。途切れた音（0.15）より小さめにして、聞き疲れしにくくする
    static let continuousRMS = 0.07
    /// 止まる合図の平均の大きさ（RMS）
    static let cueRMS = 0.18
    static let maxPeak = 0.9
    /// 連続音の出し入れを、1回の tick でこれだけ音量を変えて滑らかにする（30回/秒で約0.15秒）
    static let continuousFadeStep: Float = 0.2
    /// 止まる合図を鳴らしてから、ほかの音を止めておく秒数（合図をはっきり聞かせるため）
    static let cueHoldSeconds: TimeInterval = 0.7

    private let engine = AVAudioEngine()
    private let environment = AVAudioEnvironmentNode()
    private let pulsePlayer = AVAudioPlayerNode()
    private let continuousPlayer = AVAudioPlayerNode()
    private let cuePlayer = AVAudioPlayerNode()

    private var pulseBuffer: AVAudioPCMBuffer?
    private var continuousBuffer: AVAudioPCMBuffer?
    private var cueBuffer: AVAudioPCMBuffer?
    private var monoFormat: AVAudioFormat?
    private var isGraphReady = false
    private var wantsRunning = false
    private var lastPulseAt: TimeInterval = -.infinity
    private var holdUntil: TimeInterval = 0
    private var continuousVolume: Float = 0
    private var configurationObserver: NSObjectProtocol?

    var rendering: SpatialBeaconPlayer.Rendering = .hrtf {
        didSet { applyRendering() }
    }

    var tone: SpatialBeaconPlayer.Tone = .harmonicBeep {
        didSet {
            if tone != oldValue { rebuildSounds() }
        }
    }

    /// 今鳴らす音。tick ごとに反映する
    var sound: Sound = .silent

    init() {
        setUpGraph()
        // イヤホンをつないだ・外したときなどはエンジンが止まるので、動かし直す
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.wantsRunning else { return }
            self.start()
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    // MARK: - 準備

    private func setUpGraph() {
        engine.attach(environment)
        engine.attach(pulsePlayer)
        engine.attach(continuousPlayer)
        engine.attach(cuePlayer)

        var sampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        if sampleRate <= 0 { sampleRate = 44_100 }
        // 方向を付けられるのはモノラルの音だけなので、音源はモノラルにする
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            print("SpatialGuidancePlayer: audio format error")
            return
        }
        for player in [pulsePlayer, continuousPlayer, cuePlayer] {
            engine.connect(player, to: environment, format: mono)
        }
        engine.connect(environment, to: engine.mainMixerNode, format: stereo)
        environment.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environment.distanceAttenuationParameters.referenceDistance = Self.sourceDistance
        if #available(iOS 13.0, *) {
            environment.outputType = .headphones
        }
        let front = AVAudio3DPoint(x: 0, y: 0, z: -Self.sourceDistance)
        pulsePlayer.position = front
        continuousPlayer.position = front
        // 止まる合図は方向を持たせず、いつも正面から鳴らす
        cuePlayer.position = front
        continuousPlayer.volume = 0

        monoFormat = mono
        rebuildSounds()
        applyRendering()
        isGraphReady = true
    }

    private func applyRendering() {
        for player in [pulsePlayer, continuousPlayer, cuePlayer] {
            switch rendering {
            case .hrtf: player.renderingAlgorithm = .HRTFHQ
            case .panning: player.renderingAlgorithm = .equalPowerPanning
            }
            if #available(iOS 13.0, *) {
                player.sourceMode = .spatializeIfMono
            }
        }
    }

    private func rebuildSounds() {
        guard let format = monoFormat else { return }
        pulseBuffer = SpatialBeaconPlayer.makePing(tone: tone, aligned: false, format: format)
        continuousBuffer = Self.makeContinuous(tone: tone, format: format)
        cueBuffer = Self.makeStopCue(format: format)
        // 連続音は、つなげた音をくり返し流し続け、音量で出し入れする。音を作り直したら流し直す
        if wantsRunning {
            restartContinuousLoop()
        }
    }

    private func restartContinuousLoop() {
        continuousPlayer.stop()
        guard let continuousBuffer else { return }
        continuousPlayer.scheduleBuffer(continuousBuffer, at: nil, options: [.loops], completionHandler: nil)
        continuousPlayer.play()
    }

    // MARK: - 操作

    func start() {
        guard isGraphReady else { return }
        wantsRunning = true
        do {
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            if !pulsePlayer.isPlaying { pulsePlayer.play() }
            if !cuePlayer.isPlaying { cuePlayer.play() }
            if !continuousPlayer.isPlaying { restartContinuousLoop() }
        } catch {
            print("SpatialGuidancePlayer: engine start error:", error)
        }
    }

    func stop() {
        wantsRunning = false
        sound = .silent
        continuousVolume = 0
        continuousPlayer.volume = 0
        pulsePlayer.stop()
        continuousPlayer.stop()
        cuePlayer.stop()
        engine.stop()
    }

    /// 聞き手の正面から見た、進む方向（右が +、左が −、単位はラジアン）
    func setRelativeBearing(radians: Float) {
        let position = AVAudio3DPoint(x: sin(radians) * Self.sourceDistance,
                                      y: 0,
                                      z: -cos(radians) * Self.sourceDistance)
        pulsePlayer.position = position
        continuousPlayer.position = position
    }

    /// 止まる合図を鳴らす。しばらくほかの音を止めて、合図をはっきり聞かせる
    func playStopCue(now: TimeInterval) {
        guard wantsRunning, let cueBuffer else { return }
        cuePlayer.scheduleBuffer(cueBuffer, at: nil, options: [], completionHandler: nil)
        holdUntil = now + Self.cueHoldSeconds
        continuousVolume = 0
        continuousPlayer.volume = 0
    }

    /// 画面の更新ごと（約30回/秒）に呼ぶ。sound に合わせて、途切れた音を鳴らし、連続音を出し入れする
    func tick(now: TimeInterval) {
        guard wantsRunning else { return }
        let isHeld = now < holdUntil

        let targetVolume: Float = (sound == .continuous && !isHeld) ? 1 : 0
        if continuousVolume < targetVolume {
            continuousVolume = min(targetVolume, continuousVolume + Self.continuousFadeStep)
        } else if continuousVolume > targetVolume {
            continuousVolume = max(targetVolume, continuousVolume - Self.continuousFadeStep)
        }
        continuousPlayer.volume = continuousVolume

        if case .pulses(let interval) = sound, !isHeld, now - lastPulseAt >= interval, let pulseBuffer {
            pulsePlayer.scheduleBuffer(pulseBuffer, at: nil, options: [], completionHandler: nil)
            lastPulseAt = now
        }
    }

    // MARK: - 音を作る

    /// 連続音：途切れた音と同じ高さ・成分の音を1秒分作る。周波数が整数[Hz]なので1秒でちょうど元に戻り、
    /// くり返しても継ぎ目でプツッとならない
    private static func makeContinuous(tone: SpatialBeaconPlayer.Tone, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        switch tone {
        case .beep:
            return makeBuffer(format: format, duration: 1.0, rms: continuousRMS) { time in
                sin(2 * Double.pi * 1000 * time)
            }
        case .harmonicBeep:
            let fundamental: Double = 500
            let upperLimit = min(8000, format.sampleRate / 2 - 1000)
            let harmonicCount = max(1, Int(upperLimit / fundamental))
            return makeBuffer(format: format, duration: 1.0, rms: continuousRMS) { time in
                var value = 0.0
                for n in 1...harmonicCount {
                    value += sin(2 * Double.pi * fundamental * Double(n) * time) / Double(n)
                }
                return value
            }
        case .noisePulse:
            return makeBuffer(format: format, duration: 1.0, rms: continuousRMS) { _ in
                Double.random(in: -1...1)
            }
        }
    }

    /// 止まる合図：高い音（1320Hz・0.12秒）→ 低い音（660Hz・0.22秒）。角ばった音色（奇数倍音）にして、
    /// 案内の音とはっきり分ける
    private static func makeStopCue(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let segments: [(start: Double, length: Double, frequency: Double)] = [
            (0.00, 0.12, 1320),
            (0.17, 0.22, 660)
        ]
        let attack = 0.003, release = 0.015
        return makeBuffer(format: format, duration: 0.40, rms: cueRMS) { time in
            for segment in segments where time >= segment.start && time < segment.start + segment.length {
                let local = time - segment.start
                let envelope = max(0, min(1.0, local / attack, (segment.length - local) / release))
                var value = 0.0
                for n in stride(from: 1, through: 7, by: 2) {
                    value += sin(2 * Double.pi * segment.frequency * Double(n) * local) / Double(n)
                }
                return envelope * value
            }
            return 0
        }
    }

    /// 波形から音を作り、平均の大きさ（RMS）を rms にそろえる（音のない所はそろえる計算に入れない）
    private static func makeBuffer(format: AVAudioFormat, duration: Double, rms targetRMS: Double,
                                   waveform: (Double) -> Double) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(format.sampleRate * duration)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frameCount

        let count = Int(frameCount)
        var values = [Double](repeating: 0, count: count)
        var sumOfSquares = 0.0
        var soundingCount = 0
        var peak = 0.0
        for index in 0..<count {
            let value = waveform(Double(index) / format.sampleRate)
            values[index] = value
            if value != 0 {
                sumOfSquares += value * value
                soundingCount += 1
            }
            peak = max(peak, abs(value))
        }
        guard soundingCount > 0, peak > 0 else { return nil }
        let rms = (sumOfSquares / Double(soundingCount)).squareRoot()
        var scale = targetRMS / rms
        if peak * scale > maxPeak { scale = maxPeak / peak }
        for index in 0..<count {
            samples[index] = Float(values[index] * scale)
        }
        return buffer
    }
}
