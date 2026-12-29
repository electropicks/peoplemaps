import AVFoundation
import SwiftUI
import TipKit
import UIKit
import PeoplemapsCore
@preconcurrency import FerrostarCore

/// Ferrostar's observer owns muting and audio ducking (`.voicePrompt`); this sits under it as the synthesizer, so what
/// gets spoken is the normalised text, in the best installed voice, at a slightly calmer pace. A new instruction cuts off
/// a stale one rather than queueing behind it.
final class GuidanceSpeaker: SpeechSynthesizer {
    private let synthesizer: AVSpeechSynthesizer
    /// The user's Read & Speak voice and rate win, but the system applies them only while an assistive technology is running;
    /// `voice` and `rate` are what it uses otherwise.
    private let prefersUserSettings: Bool
    /// Looked up once. The lookup waits on the speech service, and `speak` runs on Swift's shared threads: a lookup for every
    /// instruction, with the service slow to answer, held them all and stalled the rest of the app.
    private let voice: AVSpeechSynthesisVoice?

    /// Slightly under the default rate (0.5), with a short breath before each phrase.
    static let rate: Float = 0.47
    static let preDelay: TimeInterval = 0.15

    /// The simulator plays through the Mac's speakers, so there it speaks at volume 0 unless launched with `--speak-aloud`.
    /// UI tests are always silent.
    static let silent: Bool = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        #if targetEnvironment(simulator)
        if !arguments.contains("--speak-aloud") { return true }
        #endif
        return arguments.contains("--ui-testing")
        #else
        return false
        #endif
    }()

    init(synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer()) {
        self.synthesizer = synthesizer
        prefersUserSettings = GuidanceVoice.usesAssistiveSettings
        switch GuidanceVoice.best() {
        case .systemSpokenContent: voice = nil
        case let .voice(id): voice = AVSpeechSynthesisVoice(identifier: id)
        case .systemDefault: voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        }
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    func speak(_ utterance: AVSpeechUtterance) {
        let spoken = AVSpeechUtterance(string: SpokenText.normalize(utterance.speechString))
        spoken.voice = voice; spoken.rate = Self.rate
        spoken.prefersAssistiveTechnologySettings = prefersUserSettings && !Self.silent
        spoken.preUtteranceDelay = Self.preDelay
        if Self.silent { spoken.volume = 0 }
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        synthesizer.speak(spoken)
    }

    @discardableResult
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { synthesizer.stopSpeaking(at: boundary) }
}

enum GuidanceVoice {
    static func candidates() -> [VoiceCandidate] {
        AVSpeechSynthesisVoice.speechVoices().map {
            VoiceCandidate(identifier: $0.identifier, language: $0.language,
                           quality: $0.quality == .premium ? .premium : $0.quality == .enhanced ? .enhanced : .standard)
        }
    }

    /// The user relies on Read & Speak settings when VoiceOver, Speak Screen or Speak Selection is on.
    static var usesAssistiveSettings: Bool {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSpeakScreenEnabled || UIAccessibility.isSpeakSelectionEnabled
    }

    /// The best installed voice, whatever the accessibility settings.
    static func best() -> VoiceChoice {
        VoiceChoice.pick(from: candidates(), language: AVSpeechSynthesisVoice.currentLanguageCode(), usesAssistiveSettings: false)
    }

    static var suggestUpgrade: Bool {
        VoiceChoice.shouldSuggestUpgrade(from: candidates(), language: AVSpeechSynthesisVoice.currentLanguageCode(), usesAssistiveSettings: usesAssistiveSettings)
    }
}

/// One-time tip on the arrival card, never while driving. Closing it is permanent (TipKit's datastore).
struct VoiceUpgradeTip: Tip {
    var title: Text { Text("For a more natural voice") }
    var message: Text? { Text("Download an Enhanced or Premium voice in Settings › Accessibility › Read & Speak › Voices.") }
    var image: Image? { Image(systemName: "waveform") }

    /// Shown only when a better voice could be downloaded, and never to someone who dismissed the tip before it moved to TipKit.
    struct Card: View {
        @AppStorage("voiceTipDismissed", store: ExploreView.voiceStore) private var dismissedBefore = false
        private let suggest = GuidanceVoice.suggestUpgrade

        var body: some View {
            if suggest && !dismissedBefore { TipView(VoiceUpgradeTip()).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("voice-tip") }
        }
    }
}
