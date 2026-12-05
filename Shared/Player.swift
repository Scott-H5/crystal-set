// Player.swift
//
// Everything to do with sound:
//   - Player: plays one stream at a time, tracks whether it's connecting,
//     playing, paused, stopped or failed, and runs the sleep timer.
//   - MetadataDelegate: picks up the show title some streams send.
//   - StreamResolver: opens playlist links (.pls, .m3u, .asx) to find the
//     actual stream inside them.
//
// The Player knows nothing about windows or buttons. The screens watch it
// and call its functions, such as play(_:), pause() and stop(). Both the Mac
// and iPhone versions use it; the few differences are marked `#if os(...)`.

// AVFoundation is Apple's audio and video toolkit; it provides AVPlayer,
// which does the actual streaming. Combine lets code watch values change.
// MediaPlayer connects to the keyboard's media keys and to Now Playing.
import AVFoundation
import Combine
import MediaPlayer
// For the logo's picture type on each platform (NSImage, UIImage).
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Player

/// Plays one internet radio stream at a time and reports what it is doing.
@MainActor
final class Player: ObservableObject {
    /// What the player is doing right now.
    ///
    /// `failed` carries a reason with it, such as "the stream could not be opened."
    enum State: Equatable {
        case stopped
        case connecting
        case playing
        case paused
        case failed(String)

        /// The words shown and spoken for each state.
        var description: String {
            switch self {
            case .stopped: return "Stopped"
            case .connecting: return "Connecting…"
            case .playing: return "Playing"
            case .paused: return "Paused"
            case .failed(let reason): return "Could not play: \(reason)"
            }
        }
    }

    // `private(set)` means other files can read these but only the Player can change them.
    @Published private(set) var state: State = .stopped {
        // On iPhone, stay awake in the background while a stream connects
        // (see stayAwakeWhileConnecting).
        didSet {
            #if os(iOS)
            stayAwakeWhileConnecting()
            #endif
        }
    }
    // The station playing (or last played), or nil.
    @Published private(set) var station: Station?
    /// Show or song title sent by the stream (ICY metadata), when available.
    @Published private(set) var streamTitle = ""
    /// The playing station's logo, for the Lock Screen and Control Center
    /// (Now Playing information). Nil until it loads, or if there isn't one.
    @Published private(set) var artwork: CGImage?
    // The volume setting, from 0 (silent) to 1 (full). 0.8 is 80%.
    // `didSet` passes every change straight on to the audio player.
    // On iPhone it starts at full, since the phone's volume buttons set the level.
    #if os(iOS)
    @Published var volume: Double = 1.0 {
        didSet { avPlayer.volume = Float(volume) }
    }
    #else
    @Published var volume: Double = 0.8 {
        didSet { avPlayer.volume = Float(volume) }
    }
    #endif

    // Apple's player object, which does the streaming.
    private let avPlayer = AVPlayer()
    // These keep "watchers" alive; when one is set to nil, its watching stops.
    private var statusObserver: AnyCancellable?
    private var itemObserver: AnyCancellable?
    private var metadataDelegate: MetadataDelegate?
    // The background job that opens a stream, so it can be cancelled.
    private var loadTask: Task<Void, Never>?
    // True after the person pauses (Pause button, Command-P, headphones,
    // lock screen). Lets interruption handling tell "you paused it" apart
    // from "a phone call paused it", since both leave `state` at `.paused`.
    private var pausedByUser = false

    // Automatic reconnecting (see connectionLost). When a station that was
    // playing drops, the Player waits a moment and connects again, waiting
    // a little longer after each failed try, then gives up.
    /// Seconds to wait before each try. Five tries, about 40 seconds in all,
    /// covers a Wi-Fi to cellular switch or a server restart.
    private static let reconnectDelays: [UInt64] = [1, 3, 5, 10, 20]
    // How many tries have been used since the stream last played steadily.
    private var reconnectAttempts = 0
    // The waiting-then-reconnecting job, so Pause or Stop can cancel it.
    private var reconnectTask: Task<Void, Never>?
    // True from a drop until sound comes back, so success says "Reconnected".
    private var isReconnecting = false
    // True once this station has played at all. A station that never
    // played is just a bad address, so it fails at once instead of retrying.
    private var hasPlayed = false
    // When sound last started. After a minute of steady play, a later drop
    // gets the full five tries again.
    private var playingSince: Date?
    // The "no sound for too long" watchdog (see watchForStall).
    private var stallTask: Task<Void, Never>?
    // While playing, notes the position every 5 seconds in the diagnostic log.
    private var sampleTask: Task<Void, Never>?
    // True while a stream is being opened. AVPlayer reports "paused" during
    // that time, which mustn't be mistaken for someone pausing it.
    private var isOpeningStream = false
    // Watch for the stream ending or erroring part way through.
    private var endObservers: [AnyCancellable] = []
    #if os(iOS)
    // Set when a phone call, Siri or an alarm cuts in while a station is on,
    // so it can start again when the interruption ends.
    private var resumeAfterInterruption = false
    // Keeps the interruption watcher alive (see watchForInterruptions).
    private var interruptionObserver: NSObjectProtocol?
    // The "still working" ticket held while a stream connects (see
    // stayAwakeWhileConnecting); .invalid when none is held.
    private var connectingTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    /// Plays the next station. Set by AppModel, which knows the lists; used
    /// when a headphone press arrives for a station that can't connect
    /// (see pressCanSkip).
    var skipToNextStation: (() -> Void)?

    init() {
        #if os(iOS)
        // Tell iOS this app plays audio, so it keeps playing when the screen
        // locks or you switch apps, and isn't silenced by the ring/silent switch.
        // (Info.plist also lists "audio" under background modes.)
        //
        // `policy: .longFormAudio` is Apple's setting for radio, podcasts and
        // audiobooks, the same one Music and Podcasts use. It tells iOS this
        // is something you listen to for a long time. iOS then handles it
        // like those apps: the sound goes to the same output (AirPods, car,
        // AirPlay) and shares more smoothly with VoiceOver's speech when
        // ducking. With the general-audio default, swiping through the
        // Actions rotor gave a slight glitch in VoiceOver's speech; this
        // setting made it smaller. A faint glitch is left, but Triode does the
        // same with the same stations, so it's iOS's ducking, not this app.
        // Turning off VoiceOver's Audio Ducking removes it completely.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        watchForInterruptions()
        #endif
        avPlayer.volume = Float(volume)
        // Watch AVPlayer's own status (playing, waiting for data, paused) and
        // call timeControlChanged(_:) each time it changes.
        // `[weak self]` stops the watcher from keeping the Player alive forever.
        statusObserver = avPlayer.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                MainActor.assumeIsolated { self?.timeControlChanged(status) }
            }
        setUpRemoteCommands()
    }

    /// True when a station is connecting, playing, paused or failed (anything but stopped).
    var isActive: Bool { station != nil && state != .stopped }

    // MARK: Controls

    /// Starts playing a station.
    ///
    /// The stream opens in the background, so this returns straight away. The
    /// state goes to `.connecting`, then to `.playing` once sound arrives
    /// (see timeControlChanged), or to `.failed` if the stream can't be opened.
    func play(_ station: Station) {
        // A fresh start: forget any earlier pause, call or dropped stream.
        pausedByUser = false
        #if os(iOS)
        resumeAfterInterruption = false
        #endif
        reconnectAttempts = 0
        isReconnecting = false
        hasPlayed = false
        playingSince = nil
        connect(station, quietly: false)
        loadArtwork(for: station)
    }

    /// Fetches the station's logo (see Artwork.swift) and adds it to the Now
    /// Playing information once it arrives. A placeholder isn't sent:
    /// without a logo, the Lock Screen shows the app's icon instead.
    private func loadArtwork(for station: Station) {
        if self.station?.favicon != station.favicon || artwork == nil { artwork = nil }
        Task { [weak self] in
            let image = await ArtworkStore.shared.image(at: station.favicon)
            guard let self, self.station?.id == station.id else { return }
            self.artwork = image
            self.updateNowPlayingInfo()
        }
    }

    /// Opens a station's stream. Shared by play(_:) and automatic reconnecting.
    /// `quietly` skips the "Connecting to…" announcement and keeps the show
    /// title, so a reconnect doesn't chatter or blank the screen.
    private func connect(_ station: Station, quietly: Bool) {
        // Cancel any stream still being opened or waiting to reconnect,
        // and silence the current one.
        loadTask?.cancel()
        reconnectTask?.cancel()
        reconnectTask = nil
        // Fully close the old stream before opening the new one, as a stop
        // does (see releaseStream), rather than just pausing it.
        releaseStream()
        isOpeningStream = true
        self.station = station
        DiagnosticLog.note("connect \(station.name) (quietly: \(quietly))")
        if !quietly { streamTitle = "" }
        state = .connecting
        if !quietly { announce("Connecting to \(station.name)") }
        updateNowPlayingInfo()
        // Give up on this try if no sound arrives in 20 seconds.
        watchForStall(seconds: 20)

        loadTask = Task { [weak self] in
            // Turn a playlist link into the real stream address (see StreamResolver).
            let url = await StreamResolver.resolve(station.url)
            // While that ran, the person may have picked another station or
            // stopped; if so, give up on this one.
            guard let self, !Task.isCancelled, self.station?.id == station.id else { return }
            guard let url else {
                self.fail("the stream address is not valid.")
                return
            }
            self.start(url)
        }
    }

    func pause() {
        // Pressing Pause, even during a phone call, means "stay paused",
        // so cancel any plan to resume when the call ends.
        pausedByUser = true
        #if os(iOS)
        resumeAfterInterruption = false
        #endif
        guard state == .playing || state == .connecting else { return }
        // Also stop any stream being opened or reconnect waiting to happen,
        // so sound can't start again by itself after you pause.
        cancelBackgroundWork()
        avPlayer.pause()
        state = .paused
        // The sleep timer waits while the stream is paused (see startSleepTimer).
        announce(sleepTimerMinutes > 0 ? "Paused. Sleep timer paused" : "Paused")
        updateNowPlayingInfo()
    }

    /// Resumes a paused station, or replays a stopped or failed one.
    func resume() {
        guard let station else { return }
        switch state {
        case .paused:
            // A live stream that sat paused is stale; reconnect for the live feed.
            play(station)
        case .stopped, .failed:
            play(station)
        case .playing, .connecting:
            // Already going; nothing to do.
            break
        }
    }

    /// Reconnects to the current station, e.g. after the stream drops.
    /// Command-R.
    func reconnect() {
        guard let station else {
            announce("Nothing playing")
            return
        }
        play(station)
    }

    // Command-P, the Pause/Resume button, and the keyboard's play/pause key.
    func togglePause() {
        if state == .playing || state == .connecting { pause() } else { resume() }
    }

    /// Stops playback. Also turns off the sleep timer, since there's nothing left to stop.
    func stop() {
        let hadTimer = sleepTimerMinutes > 0
        cancelSleepTimer()
        let wasPlaying = station != nil
        stopPlayback()
        if wasPlaying { announce(hadTimer ? "Stopped. Sleep timer off" : "Stopped") }
    }

    // The part of stopping shared by stop() and the sleep timer. It speaks nothing.
    private func stopPlayback() {
        #if os(iOS)
        resumeAfterInterruption = false
        #endif
        cancelBackgroundWork()
        releaseStream()
        state = .stopped
        streamTitle = ""
        updateNowPlayingInfo()
    }

    /// Picks up a new name for the station playing, after it's renamed in Favorites.
    func stationRenamed(_ renamed: Station) {
        guard station?.id == renamed.id else { return }
        station = renamed
        updateNowPlayingInfo()
    }

    /// Speaks the current station, state, show title, and sleep timer for VoiceOver users.
    /// Command-I.
    func announceStatus() {
        var text: String
        if let station {
            text = "\(station.name). \(state.description)"
            if !streamTitle.isEmpty { text += ". \(streamTitle)" }
        } else {
            text = "Nothing playing"
        }
        if let sleepTimerDescription { text += ". \(sleepTimerDescription)" }
        // Wait a moment before speaking. On the Mac, when a menu shortcut
        // (Command-I) is pressed, VoiceOver says the menu item's name, "What's
        // Playing". Spoken right away, this announcement was cut off by it, so
        // nothing else was heard. Six-tenths of a second lets the name finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            announce(text)
        }
    }

    // MARK: Sleep timer

    /// Sleep timer lengths offered in menus, in minutes.
    /// Change this list to offer different choices; the menus update to match.
    static let sleepTimerChoices = [15, 30, 45, 60, 90]

    /// Length of the running sleep timer in minutes, or 0 when it's off.
    @Published private(set) var sleepTimerMinutes = 0
    /// Whole minutes left, rounded up. Changes at most once a minute, so
    /// VoiceOver isn't interrupted by a ticking countdown. Nil when off.
    @Published private(set) var sleepMinutesLeft: Int?
    /// The sound fades out over this many seconds before playback stops.
    var sleepFadeDuration: TimeInterval = 30
    /// The volume actually sent to the speakers (lower than `volume` during the fade).
    var outputVolume: Float { avPlayer.volume }

    // The background job that counts down, so it can be cancelled.
    private var sleepTask: Task<Void, Never>?

    /// "Sleep timer: 23 minutes left", "Sleep timer paused: 23 minutes left"
    /// while the stream is paused, or nil when the timer is off.
    var sleepTimerDescription: String? {
        guard let left = sleepMinutesLeft else { return nil }
        let label = state == .paused ? "Sleep timer paused" : "Sleep timer"
        return left == 1 ? "\(label): 1 minute left" : "\(label): \(left) minutes left"
    }

    /// Starts a sleep timer for the given minutes; 0 turns it off.
    func setSleepTimer(minutes: Int) {
        cancelSleepTimer()
        guard minutes > 0 else {
            announce("Sleep timer off")
            return
        }
        startSleepTimer(seconds: TimeInterval(minutes * 60), minutes: minutes)
        announce("Sleep timer set for \(minutes) minutes")
    }

    /// Steps through Off, 15, 30, 45, 60, 90 minutes, then back to Off.
    /// Command-T.
    func cycleSleepTimer() {
        // 0 stands for Off. `%` wraps the position back to 0 after the last choice.
        let all = [0] + Self.sleepTimerChoices
        let index = all.firstIndex(of: sleepTimerMinutes) ?? 0
        setSleepTimer(minutes: all[(index + 1) % all.count])
    }

    /// Starts a timer of any length in seconds. `minutes` is the menu choice it stands for.
    /// (Taking seconds lets a quick test use a timer of a few seconds.)
    func startSleepTimer(seconds: TimeInterval, minutes: Int) {
        cancelSleepTimer()
        sleepTimerMinutes = minutes
        // Seconds still to run. This counts down only while the stream isn't
        // paused, so pausing for ten minutes doesn't use up ten minutes of the
        // timer. (A fixed end time on the clock couldn't wait like that.)
        updateSleepMinutesLeft(seconds)

        // Check the clock four times a second rather than sleeping for the whole
        // length, so the timer stays right across Mac sleep and the fade is smooth.
        // Each check takes off the real time since the last one, unless paused.
        sleepTask = Task { [weak self] in
            var left = seconds
            var lastCheck = Date()
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                if self.state != .paused {
                    left -= now.timeIntervalSince(lastCheck)
                }
                lastCheck = now
                if left <= 0 {
                    self.finishSleepTimer()
                    return
                }
                self.updateSleepMinutesLeft(left)
                // In the last `sleepFadeDuration` seconds, lower the output in
                // step with the time left: half the time left, half the volume.
                // The `volume` setting itself is untouched.
                if left < self.sleepFadeDuration {
                    self.avPlayer.volume = Float(self.volume * left / self.sleepFadeDuration)
                }
                // Wait a quarter of a second (250 million nanoseconds).
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    // Updates the minutes-left value, but only when the whole number changes.
    private func updateSleepMinutesLeft(_ secondsLeft: TimeInterval) {
        let minutes = max(1, Int((secondsLeft / 60).rounded(.up)))
        if sleepMinutesLeft != minutes { sleepMinutesLeft = minutes }
    }

    // Turns the timer off and puts the output volume back to the setting.
    private func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerMinutes = 0
        sleepMinutesLeft = nil
        avPlayer.volume = Float(volume)
    }

    // Runs when the timer reaches zero.
    private func finishSleepTimer() {
        sleepTask = nil
        sleepTimerMinutes = 0
        sleepMinutesLeft = nil
        if station != nil, state != .stopped {
            stopPlayback()
            announce("Sleep timer ended. Stopped")
        } else {
            announce("Sleep timer ended")
        }
        // Back to normal volume, ready for the next time something plays.
        avPlayer.volume = Float(volume)
    }

    // MARK: Internals

    /// Hands a real stream address to AVPlayer and starts it.
    private func start(_ url: URL) {
        #if os(iOS)
        // Claim the iPhone's audio, pausing other apps' audio.
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        let item = AVPlayerItem(url: url)
        DiagnosticLog.note("start \(url.absoluteString)")

        // Listen for show titles sent by the stream.
        let delegate = MetadataDelegate { [weak self] title in
            guard let self, self.streamTitle != title else { return }
            self.streamTitle = title
            self.updateNowPlayingInfo()
        }
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        output.setDelegate(delegate, queue: .main)
        item.add(output)
        metadataDelegate = delegate

        // Watch for the stream failing, and report why. A station that has
        // played before is reconnected instead (see connectionLost).
        itemObserver = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                MainActor.assumeIsolated {
                    guard status == .failed, let self, let item, item === self.avPlayer.currentItem else { return }
                    self.connectionLost(item.error?.localizedDescription ?? "the stream could not be opened.")
                }
            }

        // A live stream never "ends", so reaching the end means the server
        // hung up. "Failed to play to end" means a network error part way.
        // The `===` checks ignore late notices from a stream already replaced.
        let center = NotificationCenter.default
        endObservers = [
            center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem else { return }
                        self.connectionLost("the station stopped sending audio.")
                    }
                },
            center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] note in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem else { return }
                        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                        self.connectionLost(error?.localizedDescription ?? "the connection was lost.")
                    }
                },
        ]

        // More diagnostic-log entries (see Shared/DiagnosticLog.swift). They
        // only add lines while the log is on: the buffer running dry or
        // refilling, stalls, and the stream's own access and error logs.
        endObservers += [
            item.publisher(for: \.isPlaybackBufferEmpty)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] empty in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem else { return }
                        DiagnosticLog.note("buffer \(empty ? "EMPTY" : "refilled") (\(self.playbackSnapshot()))")
                    }
                },
            center.publisher(for: AVPlayerItem.playbackStalledNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem else { return }
                        DiagnosticLog.note("stalled (\(self.playbackSnapshot()))")
                    }
                },
            center.publisher(for: AVPlayerItem.newAccessLogEntryNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem,
                              let event = item.accessLog()?.events.last else { return }
                        DiagnosticLog.note("access log: server \(event.serverAddress ?? "?"), stalls \(event.numberOfStalls), bitrate \(Int(event.observedBitrate))")
                    }
                },
            center.publisher(for: AVPlayerItem.newErrorLogEntryNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    MainActor.assumeIsolated {
                        guard let self, let item, item === self.avPlayer.currentItem,
                              let event = item.errorLog()?.events.last else { return }
                        DiagnosticLog.note("error log: \(event.errorComment ?? "no comment") (status \(event.errorStatusCode), domain \(event.errorDomain))")
                    }
                },
        ]

        avPlayer.replaceCurrentItem(with: item)
        avPlayer.play()
    }

    // Stops and reports a problem, such as a stream that won't open.
    private func fail(_ reason: String) {
        cancelBackgroundWork()
        releaseStream()
        state = .failed(reason)
        announce(state.description)
        updateNowPlayingInfo()
    }

    // Cancels the jobs that could start sound again on their own: opening a
    // stream, waiting to reconnect, and the stall watchdog.
    private func cancelBackgroundWork() {
        loadTask?.cancel()
        reconnectTask?.cancel()
        reconnectTask = nil
        stallTask?.cancel()
        stallTask = nil
        isOpeningStream = false
        isReconnecting = false
    }

    // Silences and lets go of the current stream, so it stops downloading.
    private func releaseStream() {
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        itemObserver = nil
        endObservers = []
        metadataDelegate = nil
    }

    // MARK: Reconnecting

    /// Starts a countdown; if the station is still connecting (no sound) when
    /// it runs out, the connection is treated as lost.
    ///
    /// Why it's needed: when the network goes away, AVPlayer often doesn't
    /// report an error at all. It just waits for more data, forever. This
    /// turns that endless wait into a reconnect.
    private func watchForStall(seconds: UInt64) {
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard let self, !Task.isCancelled, self.state == .connecting else { return }
            self.stallTask = nil
            self.connectionLost(self.hasPlayed
                ? "the stream stopped sending audio."
                : "the station did not respond.")
        }
    }

    /// Describes the playback position, for the diagnostic log: where the
    /// listening point is, and how far the stream has loaded ahead of it.
    private func playbackSnapshot() -> String {
        let position = avPlayer.currentTime().seconds
        let loaded = avPlayer.currentItem?.loadedTimeRanges.map { $0.timeRangeValue } ?? []
        let loadedTo = loaded.map { ($0.start + $0.duration).seconds }.max() ?? 0
        return String(format: "position %.1fs, loaded to %.1fs", position, loadedTo)
    }

    /// Called when the stream errors, ends, or goes silent too long.
    ///
    /// A station that never played fails straight away; it's probably a bad
    /// address, and retrying would only make you wait. A station that *was*
    /// playing gets up to five more tries, spaced out by reconnectDelays.
    /// Only the first drop is announced ("Connection lost. Reconnecting"), so
    /// VoiceOver isn't interrupted on every try; success says "Reconnected".
    private func connectionLost(_ reason: String) {
        DiagnosticLog.note("connection lost: \(reason) (\(playbackSnapshot()))")
        // Pause and Stop cancel reconnecting, so only a station that's meant
        // to be on (playing or connecting) is reconnected.
        guard let station, state == .playing || state == .connecting else { return }
        guard hasPlayed else {
            fail(reason)
            return
        }
        // A stream that played steadily for a minute has earned all five tries again.
        if let since = playingSince, Date().timeIntervalSince(since) > 60 {
            reconnectAttempts = 0
        }
        playingSince = nil
        guard reconnectAttempts < Self.reconnectDelays.count else {
            fail("lost the connection and could not reconnect.")
            return
        }
        let delay = Self.reconnectDelays[reconnectAttempts]
        if reconnectAttempts == 0 { announce("Connection lost. Reconnecting") }
        reconnectAttempts += 1

        // Drop the dead stream now and show Connecting while we wait.
        cancelBackgroundWork()
        releaseStream()
        isReconnecting = true
        state = .connecting
        updateNowPlayingInfo()

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            // Give up if Pause, Stop or another station came first.
            guard let self, !Task.isCancelled, self.station?.id == station.id else { return }
            self.reconnectTask = nil
            self.connect(station, quietly: true)
        }
    }

    // Called whenever AVPlayer's own status changes.
    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        DiagnosticLog.note("status \(status) (\(playbackSnapshot()))")
        switch status {
        case .playing:
            // Sound is coming out, so the stream is healthy: call off the watchdog.
            stallTask?.cancel()
            stallTask = nil
            isOpeningStream = false
            hasPlayed = true
            if DiagnosticLog.isOn {
                sampleTask?.cancel()
                sampleTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        guard !Task.isCancelled, let self,
                              self.avPlayer.timeControlStatus == .playing else { return }
                        DiagnosticLog.note("sample (\(self.playbackSnapshot()))")
                    }
                }
            }
            if state != .playing {
                let wasConnecting = state == .connecting
                state = .playing
                playingSince = Date()
                // Speak only when a connection succeeds, not after every brief
                // wait for more data. After a drop, say it came back.
                if isReconnecting {
                    isReconnecting = false
                    announce("Reconnected")
                } else if wasConnecting, let station {
                    announce("Playing \(station.name)")
                }
                updateNowPlayingInfo()
            }
        case .waitingToPlayAtSpecifiedRate:
            // The stream ran short of data and is waiting for more (buffering).
            // Usually that's a second or two; if it lasts 15, reconnect.
            if state == .playing {
                state = .connecting
                watchForStall(seconds: 15)
            }
        case .paused:
            // Something else paused the audio, such as a phone call, Siri,
            // another app starting to play, or headphones being unplugged.
            // (Crystal Set's own pause() changes `state` first, so this
            // doesn't affect it.) AVPlayer also says "paused" while a stream
            // is being opened or a reconnect is waiting; those are ignored.
            guard !isOpeningStream, reconnectTask == nil else { break }
            if state == .playing || state == .connecting {
                state = .paused
                updateNowPlayingInfo()
            }
        // Covers any status a future macOS or iOS might add.
        @unknown default:
            break
        }
    }

    // MARK: Staying awake while connecting (iPhone)

    #if os(iOS)
    /// Asks iOS for extra time in the background while a stream connects or
    /// reconnects, and gives it back once sound plays or the try ends.
    ///
    /// Why: iOS lets a radio app run in the background only while sound is
    /// coming out. While a stream is connecting there's no sound yet, so iOS
    /// could suspend the app part way. Then the 20-second "no answer" check
    /// never ran, the Lock Screen kept saying the station was playing, and
    /// AirPods' double and triple presses (Next and Previous) found an app
    /// that wasn't listening. A background task asks for up to about 30
    /// seconds more, enough to connect or to fail and say so.
    private func stayAwakeWhileConnecting() {
        if state == .connecting {
            guard connectingTask == .invalid else { return }
            connectingTask = UIApplication.shared.beginBackgroundTask(withName: "Connecting") { [weak self] in
                // Time's up: hand the ticket back, as iOS requires.
                MainActor.assumeIsolated { self?.endConnectingTask() }
            }
        } else {
            endConnectingTask()
        }
    }

    private func endConnectingTask() {
        guard connectingTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(connectingTask)
        connectingTask = .invalid
    }
    #endif

    // MARK: Interruptions (iPhone)

    #if os(iOS)
    /// Starts the station again after a phone call, FaceTime call, Siri or an
    /// alarm, the way the Music app does.
    ///
    /// How it works: iOS posts an "interruption" notice when the call starts
    /// and another when it ends. iOS has already paused the audio by then
    /// (timeControlChanged shows that as Paused), so all we do is remember,
    /// at the start, whether a station was on, then resume it at the end.
    ///
    /// iOS adds a "should resume" hint to the end notice. It leaves the hint
    /// off when another app took over the sound on purpose, such as you
    /// starting a podcast, and then Crystal Set stays paused. resume() opens
    /// the live feed again rather than picking up minutes-old audio.
    private func watchForInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // The notice's details come as a dictionary of numbers; these lines
            // turn them back into Apple's named values.
            let info = note.userInfo ?? [:]
            guard let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            MainActor.assumeIsolated {
                self?.interruption(type, shouldResume: shouldResume)
            }
        }
    }

    private func interruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            // `state` may already read Paused if iOS's pause arrived first;
            // pausedByUser tells that apart from you pressing Pause.
            resumeAfterInterruption = station != nil && !pausedByUser
                && (state == .playing || state == .connecting || state == .paused)
            // A call isn't a dropped stream: stop any reconnect or stream
            // being opened, so it doesn't try to play during the call.
            if state == .connecting {
                cancelBackgroundWork()
                avPlayer.pause()
                state = .paused
                updateNowPlayingInfo()
            }
        case .ended:
            guard resumeAfterInterruption else { return }
            resumeAfterInterruption = false
            if shouldResume { resume() }
        @unknown default:
            break
        }
    }
    #endif

    // MARK: Media keys and Now Playing

    // Lets the keyboard's media keys, headphones, and Control Center's Now
    // Playing control this player. Each "target" is the code to run for one
    // command; it hops to the main thread, since that's where the Player lives.
    private func setUpRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.pressCanSkip() else { return }
                self.togglePause()
            }
            return .success
        }
        center.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.pressCanSkip() else { return }
                self.resume()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        center.stopCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.stop() }
            return .success
        }
    }

    /// On iPhone, a headphone press (Play or Play/Pause) on a dead station
    /// moves on to the next station instead of retrying it. True if it did.
    ///
    /// Why: with the screen off and no sound playing, iOS passes AirPods
    /// presses to the app only as "Play": a logged test showed one Play for
    /// a single, double or triple press alike, so the app can't count them.
    /// Next and Previous never arrive, so you were stuck: each press just
    /// retried the dead station. (Triode behaves the same; it's iOS.) With
    /// the screen awake, or from the Lock Screen's buttons, Next and Previous
    /// work as usual.
    ///
    /// Not done: playing a moment of silence on connecting, to make iOS
    /// treat Crystal Set as playing. It sometimes let Next and Previous
    /// through, but not reliably, and skipping sometimes stopped working.
    /// The cost of leaving it out: if the first station you play since
    /// another app (such as Music) never answers, a press may start that
    /// app instead, since iOS still counts it as the one playing.
    ///
    /// "Dead" means it failed, or is still connecting and hasn't played yet:
    /// a press then skips right away, without waiting for the 20-second
    /// give-up (iOS may have paused the app before it could give up at all).
    /// A press while a station plays still pauses. The app's own buttons
    /// still retry; only headphones, the Lock Screen and Control Center go
    /// through here.
    private func pressCanSkip() -> Bool {
        #if os(iOS)
        guard let skipToNextStation else { return false }
        var failed = false
        if case .failed = state { failed = true }
        let stuck = state == .connecting && !hasPlayed
        guard failed || stuck else { return false }
        skipToNextStation()
        return true
        #else
        return false
        #endif
    }

    // Tells macOS what's playing, for Control Center's Now Playing.
    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let station, state != .stopped else {
            center.nowPlayingInfo = nil
            #if os(macOS)
            // Only the Mac needs to be told this; the iPhone works it out itself.
            center.playbackState = .stopped
            #endif
            return
        }
        // The title line says what's really happening, so the Lock Screen
        // (and VoiceOver reading it) never claims a dead station is playing.
        // Playing: the show title when there is one, else the station.
        let title: String
        switch state {
        case .connecting: title = "Connecting…"
        case .failed: title = "Not playing: the station isn't answering"
        case .paused: title = "Paused"
        default: title = streamTitle.isEmpty ? station.name : streamTitle
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            // The station, as the "artist" line.
            MPMediaItemPropertyArtist: station.name,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            // 1 = playing, 0 = not. The iPhone used to guess this, and could
            // show a Pause button for a station that had stopped.
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0,
        ]
        if state == .playing, !streamTitle.isEmpty { info[MPMediaItemPropertyAlbumTitle] = station.name }
        if let artwork {
            // Apple asks for the picture through a function, at whatever size
            // it needs; the logo is small already, so the same one is given.
            let size = CGSize(width: artwork.width, height: artwork.height)
            #if os(iOS)
            let picture = UIImage(cgImage: artwork)
            #else
            let picture = NSImage(cgImage: artwork, size: size)
            #endif
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: size) { _ in picture }
        }
        center.nowPlayingInfo = info
        #if os(macOS)
        center.playbackState = state == .playing ? .playing : .paused
        #endif
    }
}

// MARK: - Stream metadata

/// Receives ICY "StreamTitle" metadata from Shoutcast and Icecast streams.
///
/// Many internet radio servers send the current show or song title alongside
/// the audio. AVPlayer passes it to a "delegate" object like this one; it
/// hands each title to the `onTitle` code it was given.
private final class MetadataDelegate: NSObject, AVPlayerItemMetadataOutputPushDelegate {
    // The code to run with each new title (a "closure": code stored like a value).
    private let onTitle: @MainActor (String) -> Void

    init(onTitle: @escaping @MainActor (String) -> Void) {
        self.onTitle = onTitle
    }

    // AVPlayer calls this whenever the stream sends new metadata.
    func metadataOutput(_ output: AVPlayerItemMetadataOutput,
                        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                        from track: AVPlayerItemTrack?) {
        // Prefer an item marked as the title; otherwise take the first item.
        guard let item = groups.first?.items.first(where: { $0.commonKey == .commonKeyTitle })
                ?? groups.first?.items.first else { return }
        let onTitle = self.onTitle
        Task { @MainActor in
            guard let value = try? await item.load(.stringValue) else { return }
            // The title comes from the radio station's server; keep it to a
            // sensible length for the screen and for VoiceOver.
            let title = TextLimit.trimmed(value)
            if !title.isEmpty { onTitle(title) }
        }
    }
}

// MARK: - Playlist resolution

/// AVPlayer can't open .pls, .m3u (non-HLS), or .asx playlist files, which many
/// stations publish. This fetches the playlist and returns the first stream in it.
///
/// A playlist file is a short text file listing stream addresses, for example:
///   [playlist]
///   File1=http://example.com:8000/stream
enum StreamResolver {
    /// Returns the address to play: the stream inside a playlist, or the
    /// address itself if it isn't a playlist. Nil if the address isn't valid.
    static func resolve(_ address: String) async -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only web addresses (http or https) can be played.
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }

        // Not a playlist? Play the address as it is.
        let ext = url.pathExtension.lowercased()
        guard ["pls", "m3u", "asx"].contains(ext) else { return url }

        // Download the playlist and read it as text.
        //
        // It's read a piece at a time and abandoned after 200 KB or 15
        // seconds, whichever comes first. Why not just download it: some
        // servers answer a ".m3u" or ".pls" address with the audio stream
        // itself, which never ends. A plain download would keep filling
        // memory for as long as the stream runs. (A real playlist is a few
        // hundred bytes.)
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("CrystalSet/1.0", forHTTPHeaderField: "User-Agent")
        guard let data = await download(request, limit: Self.playlistSizeLimit),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return url }

        // If no stream is found inside, try the original address anyway.
        return firstStream(in: text) ?? url
    }

    /// The most a playlist file may be. Real ones are a few hundred bytes.
    static let playlistSizeLimit = 200_000

    /// Downloads at most `limit` bytes, giving up after 15 seconds in all.
    /// Returns nil if it's bigger than that (so not a playlist), or fails.
    /// (Also used for station logos; see Artwork.swift.)
    static func download(_ request: URLRequest, limit: Int) async -> Data? {
        let started = Date()
        guard let (bytes, _) = try? await URLSession.shared.bytes(for: request) else { return nil }
        // Stop the download however this function ends.
        defer { bytes.task.cancel() }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit || Date().timeIntervalSince(started) > 15 { return nil }
            }
        } catch {
            return nil
        }
        return data
    }

    /// Asks a stream for its station name, or returns nil if it doesn't say.
    ///
    /// Shoutcast and Icecast servers send the name in an "icy-name" header
    /// at the start of the stream. This reads just the headers, then hangs
    /// up, so no audio is downloaded.
    static func stationName(at url: URL) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("CrystalSet/1.0", forHTTPHeaderField: "User-Agent")
        // Asks the server for its "ICY" station details.
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        // `bytes(for:)` returns as soon as the headers arrive, before the audio.
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request) else { return nil }
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse,
              let name = http.value(forHTTPHeaderField: "icy-name")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              // Some servers send a placeholder instead of a real name.
              !name.isEmpty, name.lowercased() != "unspecified name", name.lowercased() != "no name"
        else { return nil }
        // The name comes from whatever server you pasted; keep it to a
        // sensible length for the list and for VoiceOver (see TextLimit).
        return TextLimit.trimmed(name)
    }

    /// Finds the first web address in a playlist's text, reading it line by line.
    static func firstStream(in playlist: String) -> URL? {
        for rawLine in playlist.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // .pls: File1=http://...
            if let eq = line.firstIndex(of: "="), line.lowercased().hasPrefix("file") {
                line = String(line[line.index(after: eq)...])
            }
            // .asx: <ref href="http://..." />
            if line.lowercased().contains("href=\"") {
                let parts = line.components(separatedBy: "\"")
                if let candidate = parts.first(where: { $0.lowercased().hasPrefix("http") }) {
                    line = candidate
                }
            }
            // .m3u lines are plain addresses, so they need no special handling.
            // Only http and https addresses count (not, say, "httpx:" or a
            // file on the device).
            if let url = URL(string: line), let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }
}

// MARK: - Text from outside the app

/// Keeps text from outside the app (stream titles, station names from a
/// server or an imported file) to a sensible length.
///
/// Why: that text comes from servers and files anyone could write. A title
/// thousands of characters long wouldn't harm anything, but VoiceOver would
/// read all of it and it would swamp the screen. 200 characters is far
/// longer than any real show or station name.
enum TextLimit {
    static let maxLength = 200

    static func trimmed(_ text: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count > maxLength else { return clean }
        return String(clean.prefix(maxLength)) + "…"
    }
}
