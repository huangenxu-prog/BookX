import Foundation
import AVFoundation
import Combine
import MediaPlayer

/// Kept separate from BookSpeech's session state so sentence changes only
/// invalidate visible page text, not the library or reader navigation.
@MainActor
final class SpeechHighlight: ObservableObject {
    @Published private(set) var range: NSRange?
    func update(_ value: NSRange?) {
        if range != value { range = value }
    }
}

/// Owns a reading session independently of SwiftUI rendering. The page array is
/// immutable for a session and shares storage with the reader.
@MainActor
final class BookSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSessionActive = false
    @Published private(set) var isPaused = false
    @Published private(set) var activePage: Int?
    @Published private(set) var sleepMinutes = 0
    let highlight = SpeechHighlight()
    private var sentenceRanges: [NSRange] = []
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
    private var activeUtterance: AVSpeechUtterance?
    private var pages: [ReadingPage] = []
    private var bookID: UUID?
    private var title = ""
    private var author = ""
    private var onPage: ((Int) -> Void)?
    private var utteranceOffset = 0
    private var spokenOffset = 0
    private var lastSaved = Date.distantPast
    private var sleepDeadline: Date?
    private var sleepTask: Task<Void, Never>?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    override init() {
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
    }

    private static func bookmarkKey(_ id: UUID) -> String { "bookSpeechOffset." + id.uuidString }
    static func bookmark(for id: UUID) -> Int? {
        UserDefaults.standard.object(forKey: bookmarkKey(id)) as? Int
    }
    static func clearBookmark(for id: UUID) {
        UserDefaults.standard.removeObject(forKey: bookmarkKey(id))
    }

    func start(pages: [ReadingPage], at page: Int, bookID: UUID, title: String,
               author: String, resumeOffset: Int?, onPage: @escaping (Int) -> Void) {
        guard pages.indices.contains(page) else { return }
        stop()
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
        } catch { return }
        self.pages = pages
        self.bookID = bookID
        self.title = title
        self.author = author
        self.onPage = onPage
        isSessionActive = true
        installRemoteControls()
        observeAudio()
        begin(at: page, offset: resumeOffset, paused: false)
    }

    func seek(to page: Int) {
        guard isSessionActive, pages.indices.contains(page), page != activePage else { return }
        begin(at: page, offset: nil, paused: isPaused)
    }

    private func begin(at page: Int, offset: Int?, paused: Bool) {
        guard isSessionActive else { return }
        if expired { stop(); return }
        // Invalidate before stopping so late cancellation callbacks cannot affect the next page.
        activeUtterance = nil
        highlight.update(nil)
        sentenceRanges = []
        synthesizer.stopSpeaking(at: .immediate)
        var index = page
        var requested = offset
        while pages.indices.contains(index) {
            let entry = pages[index]
            let local = SpeechPosition.localOffset(in: entry, absolute: requested)
            let suffix = (entry.text as NSString).substring(from: local)
            if !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                activePage = index
                sentenceRanges = SpeechPosition.sentences(in: entry.text).map {
                    NSRange(location: entry.offset + $0.location, length: $0.length)
                }
                spokenOffset = entry.offset + local
                utteranceOffset = spokenOffset
                isPaused = paused
                persist(force: true)
                onPage?(index)
                if !paused { speak(suffix) }
                publishNowPlaying()
                return
            }
            index += 1
            requested = nil
        }
        stop()
    }

    private func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = selectedVoice
        utterance.rate = rate
        activeUtterance = utterance
        synthesizer.speak(utterance)
    }

    func togglePause() { if isPaused { resume() } else { pause() } }

    func pause() {
        guard isSessionActive, !isPaused else { return }
        if synthesizer.pauseSpeaking(at: .word) {
            isPaused = true
            persist(force: true)
            publishNowPlaying()
        }
    }

    func resume() {
        guard isSessionActive, isPaused, let page = activePage else { return }
        if expired { stop(); return }
        do { try AVAudioSession.sharedInstance().setActive(true) } catch { return }
        if activeUtterance != nil && synthesizer.continueSpeaking() {
            isPaused = false
            publishNowPlaying()
        } else {
            begin(at: page, offset: spokenOffset, paused: false)
        }
    }

    func setSleep(minutes: Int) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepMinutes = isSessionActive ? max(0, minutes) : 0
        sleepDeadline = sleepMinutes > 0 ? Date().addingTimeInterval(Double(sleepMinutes) * 60) : nil
        guard let deadline = sleepDeadline else { return }
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000)) }
            catch { return }
            guard let self, !Task.isCancelled, self.sleepDeadline == deadline else { return }
            self.stop()
        }
    }

    private var expired: Bool { sleepDeadline.map { $0 <= Date() } ?? false }

    private func persist(force: Bool = false) {
        guard let id = bookID, force || Date().timeIntervalSince(lastSaved) >= 5 else { return }
        UserDefaults.standard.set(spokenOffset, forKey: Self.bookmarkKey(id))
        lastSaved = Date()
    }

    func flushBookmark() { persist(force: true) }

    func stop() {
        guard isSessionActive else { return }
        persist(force: true)
        activeUtterance = nil
        isSessionActive = false
        isPaused = false
        activePage = nil
        highlight.update(nil)
        sentenceRanges = []
        synthesizer.stopSpeaking(at: .immediate)
        setSleep(minutes: 0)
        onPage = nil
        pages = []
        bookID = nil
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
        if let observer = interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = routeObserver { NotificationCenter.default.removeObserver(observer) }
        interruptionObserver = nil
        routeObserver = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func installRemoteControls() {
        let center = MPRemoteCommandCenter.shared()
        func register(_ command: MPRemoteCommand, action: @escaping @MainActor (BookSpeech) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                Task { @MainActor in if let self, self.isSessionActive { action(self) } }
                return .success
            }
            remoteTargets.append((command, target))
        }
        register(center.playCommand) { $0.resume() }
        register(center.pauseCommand) { $0.pause() }
        register(center.togglePlayPauseCommand) { $0.togglePause() }
        register(center.stopCommand) { $0.stop() }
    }

    private func publishNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: true
        ]
    }

    private func observeAudio() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            // Stop and checkpoint rather than unexpectedly resuming after a phone call.
            Task { @MainActor in self?.stop() }
        }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor in self?.pause() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.isSessionActive, self.activeUtterance === utterance else { return }
            self.spokenOffset = self.utteranceOffset + characterRange.location
            self.highlight.update(self.sentenceRanges.first {
                NSLocationInRange(self.spokenOffset, $0)
            })
            self.persist()
            if self.expired { self.stop() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.isSessionActive, self.activeUtterance === utterance,
                  let page = self.activePage else { return }
            self.activeUtterance = nil
            // At the end keep the last spoken position rather than a one-past-end
            // bookmark that would incorrectly resume at the start of the last page.
            if self.pages.indices.contains(page + 1) {
                self.spokenOffset = self.pages[page].offset + self.pages[page].text.utf16.count
                self.begin(at: page + 1, offset: nil, paused: self.isPaused)
            } else {
                self.stop()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.stop()
        }
    }
}
