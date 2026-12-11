import Foundation
import AVFoundation
import Combine

/// Offline speech using the voices installed on the user's iPhone.
@MainActor
final class BookSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var finishedPage: Int?
    @Published var rate: Float = UserDefaults.standard.object(forKey: "bookSpeechRate") == nil
        ? AVSpeechUtteranceDefaultSpeechRate
        : min(0.65, max(0.35, UserDefaults.standard.float(forKey: "bookSpeechRate"))) {
        didSet { UserDefaults.standard.set(rate, forKey: "bookSpeechRate") }
    }
    @Published var voiceID: String = UserDefaults.standard.string(forKey: "bookSpeechVoice") ?? "" {
        didSet { UserDefaults.standard.set(voiceID, forKey: "bookSpeechVoice") }
    }
    var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "zh-CN" }
            .sorted {
                if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
                return $0.name < $1.name
            }
    }
    private var selectedVoice: AVSpeechSynthesisVoice? {
        if let chosen = voices.first(where: { $0.identifier == voiceID }) { return chosen }
        return voices.first ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }
    private let synthesizer = AVSpeechSynthesizer()
    private var activePage: Int?
    private var activeUtterance: AVSpeechUtterance?
    private var stopped = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func play(_ text: String, page: Int) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stopped = true
        synthesizer.stopSpeaking(at: .immediate)
        stopped = false
        finishedPage = nil
        activePage = page
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Foreground reading can still work when audio session configuration fails.
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = selectedVoice
        utterance.rate = rate
        activeUtterance = utterance
        synthesizer.speak(utterance)
        isSpeaking = true
        isPaused = false
    }

    func togglePause() {
        if isPaused {
            if synthesizer.continueSpeaking() { isPaused = false }
        } else if synthesizer.pauseSpeaking(at: .word) {
            isPaused = true
        }
    }

    func stop() {
        stopped = true
        activePage = nil
        activeUtterance = nil
        finishedPage = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.stopped, self.activeUtterance === utterance, let page = self.activePage else { return }
            self.isSpeaking = false
            self.isPaused = false
            self.activePage = nil
            self.activeUtterance = nil
            self.finishedPage = page
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if self.activeUtterance === utterance {
                self.activeUtterance = nil
                self.activePage = nil
                self.isSpeaking = false
                self.isPaused = false
            }
        }
    }
}
