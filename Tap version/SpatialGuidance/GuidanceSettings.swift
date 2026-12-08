//
//  GuidanceSettings.swift
//  SUWARERU
//
//  誘導中の方向の伝え方（案内の種類）と、立体音響案内の音の設定。開始画面で選び、端末に保存する
//  （次にアプリを開いても残る）。状況確認はどちらの案内でも同じで、変わるのは誘導中だけ。
//
//   - 通常案内：これまでどおり、方向と距離を音声で読み上げ、方向を振動で伝える
//   - 立体音響案内：進む方向に音を置く（ViewController+SpatialGuidance）。振動は使わない
//       向きが合っている間は連続音（歩いてよい）、合っていない間は「ぷっ、ぷっ」と途切れた音で、
//       向きが合うほど間隔が短くなる。進んでいる途中で大きくずれたら、止まる合図の音を鳴らす
//

import Foundation

/// 誘導中の方向の伝え方
enum GuidanceMode: String {
    /// 通常案内（音声と振動）
    case speech
    /// 立体音響案内（音の方向と鳴り方）
    case spatial

    var displayName: String {
        switch self {
        case .speech: return "通常案内"
        case .spatial: return "立体音響案内"
        }
    }
}

/// 立体音響案内の音の設定（音デモと同じ項目）
struct SpatialGuidanceSettings {
    var rendering: SpatialBeaconPlayer.Rendering = .hrtf
    var tone: SpatialBeaconPlayer.Tone = .harmonicBeep
    /// 対応イヤホンの頭の向きで音を鳴らすか（受信できなければ胸の向きで鳴らす）
    var usesHeadTracking = true

    /// 記録・画面に書く短い説明（例：「立体音響・倍音ビープ・頭の向き：使う」）
    var summary: String {
        let renderingText = rendering == .hrtf ? "立体音響" : "左右の音量だけ"
        return "\(renderingText)・\(tone.displayName)・頭の向き：\(usesHeadTracking ? "使う" : "使わない")"
    }
}

/// 案内の種類と音の設定を、端末に保存する（UserDefaults）
enum GuidanceSettingsStore {
    private static let modeKey = "guidanceMode"
    private static let renderingKey = "spatialGuidance.rendering"
    private static let toneKey = "spatialGuidance.tone"
    private static let headKey = "spatialGuidance.usesHeadTracking"

    static var mode: GuidanceMode {
        get { UserDefaults.standard.string(forKey: modeKey).flatMap(GuidanceMode.init(rawValue:)) ?? .speech }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }

    static var spatial: SpatialGuidanceSettings {
        get {
            let defaults = UserDefaults.standard
            var settings = SpatialGuidanceSettings()
            if let rendering = defaults.string(forKey: renderingKey) {
                settings.rendering = rendering == "panning" ? .panning : .hrtf
            }
            if let tone = defaults.string(forKey: toneKey) {
                switch tone {
                case "beep": settings.tone = .beep
                case "noisePulse": settings.tone = .noisePulse
                default: settings.tone = .harmonicBeep
                }
            }
            if defaults.object(forKey: headKey) != nil {
                settings.usesHeadTracking = defaults.bool(forKey: headKey)
            }
            return settings
        }
        set {
            let defaults = UserDefaults.standard
            defaults.set(newValue.rendering == .panning ? "panning" : "hrtf", forKey: renderingKey)
            let tone: String
            switch newValue.tone {
            case .beep: tone = "beep"
            case .harmonicBeep: tone = "harmonicBeep"
            case .noisePulse: tone = "noisePulse"
            }
            defaults.set(tone, forKey: toneKey)
            defaults.set(newValue.usesHeadTracking, forKey: headKey)
        }
    }
}
