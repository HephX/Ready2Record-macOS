import AVFoundation

@MainActor
final class PlayerModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var errorMessage: String?

    @Published private(set) var video: AVPlayer?
    private var videoStatus: NSKeyValueObservation?
    private var player: AVAudioPlayer?
    private var timer: Timer?

    /// Beendet die laufende Wiedergabe und lädt die Datei (ohne zu starten).
    func load(_ url: URL?) {
        stop()
        videoStatus = nil
        video = nil
        player = nil
        currentTime = 0
        duration = 0
        errorMessage = nil
        guard let url else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "Die Datei existiert nicht mehr."; return
        }
        if url.pathExtension.lowercased() == "mp4" {
            let item = AVPlayerItem(url: url)
            let video = AVPlayer(playerItem: item)
            self.video = video
            videoStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard self?.video?.currentItem === item else { return }
                    if item.status == .failed { self?.errorMessage = "Die Aufnahme kann nicht abgespielt werden." }
                    if item.duration.seconds.isFinite { self?.duration = item.duration.seconds }
                }
            }
            return
        }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            guard p.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
            player = p
            duration = p.duration
        } catch {
            errorMessage = "Die Aufnahme kann nicht abgespielt werden."
        }
    }

    func togglePlay() {
        guard let player else { return }
        if isPlaying { player.pause(); stopTimer(); isPlaying = false; return }
        if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }
        guard player.play() else { errorMessage = "Die Wiedergabe konnte nicht gestartet werden."; return }
        errorMessage = nil
        isPlaying = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.currentTime = self?.player?.currentTime ?? 0 }
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(time, 0), player.duration)
        currentTime = player.currentTime
    }

    func stop() {
        video?.pause()
        player?.stop()
        stopTimer()
        isPlaying = false
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = self.duration
            if !flag { self.errorMessage = "Die Wiedergabe wurde unterbrochen." }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            self.stop()
            self.errorMessage = "Die Aufnahme kann nicht abgespielt werden."
        }
    }
}
