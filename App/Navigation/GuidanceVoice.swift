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
    private let choice: VoiceChoice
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
        let choice = GuidanceVoice.current().choice
        self.choice = choice
        switch choice {
        case .systemSpokenContent: voice = nil
        case let .voice(id): voice = AVSpeechSynthesisVoice(identifier: id)
        case .systemDefault: voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        }
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    func speak(_ utterance: AVSpeechUtterance) {
        let spoken = AVSpeechUtterance(string: SpokenText.normalize(utterance.speechString))
        if choice == .systemSpokenContent { spoken.prefersAssistiveTechnologySettings = !Self.silent } else { spoken.voice = voice }
        if choice != .systemSpokenContent { spoken.rate = Self.rate }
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

    /// The user relies on Spoken Content when VoiceOver, Speak Screen or Speak Selection is on.
    static var usesAssistiveSettings: Bool {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSpeakScreenEnabled || UIAccessibility.isSpeakSelectionEnabled
    }

    static func current() -> (choice: VoiceChoice, suggestUpgrade: Bool) {
        let voices = candidates(), language = AVSpeechSynthesisVoice.currentLanguageCode(), assistive = usesAssistiveSettings
        return (VoiceChoice.pick(from: voices, language: language, usesAssistiveSettings: assistive),
                VoiceChoice.shouldSuggestUpgrade(from: voices, language: language, usesAssistiveSettings: assistive))
    }
}

/// One-time tip on the arrival card, never while driving. Closing it is permanent (TipKit's datastore).
struct VoiceUpgradeTip: Tip {
    var title: Text { Text("For a more natural voice") }
    var message: Text? { Text("Download an Enhanced or Premium voice in Settings › Accessibility › Spoken Content › Voices.") }
    var image: Image? { Image(systemName: "waveform") }

    /// Shown only when a better voice could be downloaded, and never to someone who dismissed the tip before it moved to TipKit.
    struct Card: View {
        @AppStorage("voiceTipDismissed", store: ExploreView.voiceStore) private var dismissedBefore = false
        private let suggest = GuidanceVoice.current().suggestUpgrade

        var body: some View {
            if suggest && !dismissedBefore { TipView(VoiceUpgradeTip()).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("voice-tip") }
        }
    }
}
