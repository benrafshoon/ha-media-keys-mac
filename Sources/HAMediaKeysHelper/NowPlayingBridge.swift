import AppKit
import AVFoundation
import Foundation
import HAMediaKeysCore
import MediaPlayer

private final class SendableImageBox: @unchecked Sendable {
    let image: NSImage
    init(_ image: NSImage) { self.image = image }
}

@MainActor
final class NowPlayingBridge {
    var onServiceCall: ((ServiceCall) -> Void)?
    var commandFilter = RemoteCommandFilter()
    var navigationBehavior = NavigationBehavior()

    private var origin: String = ""
    private var authToken: String = ""

    private static let pausePrimeNanoseconds: UInt64 = 300_000_000

    private var activeTarget: ActiveTarget?
    private var isSleeping = false
    private var sessionPrimed = false
    private var pausePrimeTask: Task<Void, Never>?
    private var lastActionTime: TimeInterval = 0

    private var currentArtworkURL: String = ""
    private var currentArtwork: MPMediaItemArtwork?
    private var artworkCache: [String: NSImage] = [:]
    private var artworkTask: Task<Void, Never>?

    private let silentWavData: Data
    private var pulsePlayer: AVAudioPlayer?
    private var pulseStopTask: Task<Void, Never>?

    init() {
        self.silentWavData = Self.makeSilentWavData(durationSec: 0.5, sampleRate: 8000)
        Self.registerRemoteCommands(bridge: self)
        setCommandsEnabled(false, canSeek: false)
    }

    func configure(origin: String, token: String) {
        self.origin = origin
        self.authToken = token
    }

    func prepareForSleep() {
        isSleeping = true
        cancelPausePrime()
        stopSilentPulse()
    }

    func resumeFromWake() {
        isSleeping = false
    }

    func update(entries: [MediaKeysEntry], states: [String: EntityState]) {
        guard !isSleeping else { return }

        let previousTarget = activeTarget
        let picked = MediaKeysLogic.pickActiveEntry(entries: entries, states: states)

        guard let picked else {
            releaseSession()
            return
        }

        activeTarget = picked
        let canSeek = MediaKeysLogic.supportsSeek(picked.state)
        setCommandsEnabled(true, canSeek: canSeek)

        let isPlaying = picked.state.state == "playing"

        if isPlaying {
            cancelPausePrime()
            let startedPlaying = previousTarget?.state.state != "playing" || !sessionPrimed
            if startedPlaying {
                pulseSilentAudio(durationNanoseconds: 250_000_000)
            }
            sessionPrimed = true
            publishNowPlaying(for: picked.state, overridePlaybackState: .playing)
            return
        }

        // Target is paused.
        if sessionPrimed {
            publishNowPlaying(for: picked.state, overridePlaybackState: .paused)
            return
        }

        // Cold-start into paused: macOS mediaremoted only promotes a client to the
        // Now Playing bar after observing Playing, so briefly hold Playing before Paused.
        if pausePrimeTask == nil {
            pulseSilentAudio(durationNanoseconds: Self.pausePrimeNanoseconds)
            pausePrimeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.pausePrimeNanoseconds)
                guard let self, !Task.isCancelled else { return }
                self.pausePrimeTask = nil
                self.sessionPrimed = true
                self.stopSilentPulse()
                if let target = self.activeTarget, target.state.state == "paused" {
                    self.publishNowPlaying(for: target.state, overridePlaybackState: .paused)
                }
            }
        }
        publishNowPlaying(for: picked.state, overridePlaybackState: .playing)
    }

    func releaseSession() {
        activeTarget = nil
        sessionPrimed = false
        cancelPausePrime()
        stopSilentPulse()
        artworkTask?.cancel()
        artworkTask = nil
        currentArtworkURL = ""
        currentArtwork = nil

        setCommandsEnabled(false, canSeek: false)
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    private func cancelPausePrime() {
        pausePrimeTask?.cancel()
        pausePrimeTask = nil
    }

    // MARK: - Remote commands

    nonisolated private static func extractCommandMetadata(from event: MPRemoteCommandEvent) -> RemoteCommandMetadata {
        let selector = NSSelectorFromString("mediaRemoteOptions")
        guard event.responds(to: selector),
              let raw = event.perform(selector)?.takeUnretainedValue() as? [String: Any] else {
            return RemoteCommandMetadata()
        }
        return RemoteCommandMetadata(
            senderID: raw["kMRMediaRemoteOptionSenderID"] as? String,
            interfaceID: raw["kMRMediaRemoteOptionRemoteControlInterfaceIdentifier"] as? String,
            alwaysIgnoreDuringSharePlay: (raw["kMRMediaRemoteOptionAlwaysIgnoreDuringSharePlay"] as? NSNumber)?.boolValue ?? false
        )
    }

    nonisolated private static func registerRemoteCommands(bridge: NowPlayingBridge) {
        let center = MPRemoteCommandCenter.shared()

        func bind(
            _ command: MPRemoteCommand,
            action: @escaping @MainActor @Sendable (NowPlayingBridge, RemoteCommandMetadata) -> Void
        ) {
            command.addTarget { [weak bridge] event in
                let metadata = extractCommandMetadata(from: event)
                Task { @MainActor [weak bridge] in
                    guard let bridge,
                          !MediaKeysLogic.shouldIgnoreRemoteCommand(metadata: metadata, filter: bridge.commandFilter) else {
                        return
                    }
                    action(bridge, metadata)
                }
                return .success
            }
        }

        bind(center.playCommand) { bridge, metadata in
            guard let target = bridge.activeTarget else { return }
            let nextState = MediaKeysLogic.nextStateForPlayCommand(
                currentState: target.state.state,
                metadata: metadata
            )
            bridge.handlePlayPause(nextState: nextState)
        }
        bind(center.pauseCommand) { bridge, _ in
            bridge.handlePlayPause(nextState: "paused")
        }
        bind(center.togglePlayPauseCommand) { bridge, _ in
            guard let target = bridge.activeTarget else { return }
            bridge.handlePlayPause(nextState: target.state.state == "playing" ? "paused" : "playing")
        }
        bind(center.nextTrackCommand) { bridge, _ in
            bridge.handleNav(direction: 1)
        }
        bind(center.previousTrackCommand) { bridge, _ in
            bridge.handleNav(direction: -1)
        }

        center.changePlaybackPositionCommand.addTarget { [weak bridge] event in
            let seekTime = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor [weak bridge] in
                guard let seekTime else { return }
                bridge?.handleSeekTo(seekTime)
            }
            return .success
        }
    }

    private func setCommandsEnabled(_ enabled: Bool, canSeek: Bool) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = enabled
        center.pauseCommand.isEnabled = enabled
        center.togglePlayPauseCommand.isEnabled = enabled
        center.nextTrackCommand.isEnabled = enabled
        center.previousTrackCommand.isEnabled = enabled
        center.changePlaybackPositionCommand.isEnabled = enabled && canSeek
    }

    private func allowAction() -> Bool {
        guard !isSleeping else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastActionTime < 0.15 {
            return false
        }
        lastActionTime = now
        return true
    }

    private func handlePlayPause(nextState: String) {
        guard allowAction(), let target = activeTarget else { return }
        let call = MediaKeysLogic.resolvePlayPauseCall(
            entry: target.entry,
            state: target.state,
            nextState: nextState
        )
        onServiceCall?(call)

        // Optimistic Now Playing update so Control Center reflects the change immediately.
        cancelPausePrime()
        sessionPrimed = true
        var optimisticState = target.state
        let currentPos = MediaKeysLogic.computePositionState(target.state)
        optimisticState.state = nextState
        if currentPos.duration != nil {
            optimisticState.attributes["media_position"] = .number(currentPos.position)
            optimisticState.attributes["media_position_updated_at"] = .string(
                ISO8601DateFormatter().string(from: Date())
            )
        }
        activeTarget = ActiveTarget(entry: target.entry, state: optimisticState)
        publishNowPlaying(for: optimisticState)
    }

    private func handleNav(direction: Int) {
        guard allowAction(), let target = activeTarget else { return }
        guard let call = MediaKeysLogic.resolveNavCall(
            entry: target.entry,
            state: target.state,
            navigation: navigationBehavior,
            direction: direction
        ) else {
            return
        }
        onServiceCall?(call)
    }

    private func handleSeekTo(_ seekTime: Double) {
        guard allowAction(), let target = activeTarget else { return }
        guard MediaKeysLogic.supportsSeek(target.state) else { return }
        let clamped = max(0, seekTime)
        let call = ServiceCall(
            domain: "media_player",
            service: "media_seek",
            data: [
                "entity_id": .string(target.entry.entityId),
                "seek_position": .number(clamped),
            ]
        )
        onServiceCall?(call)
    }

    // MARK: - MPNowPlayingInfoCenter updates

    private func publishNowPlaying(
        for state: EntityState,
        overridePlaybackState: MPNowPlayingPlaybackState? = nil
    ) {
        let meta = MediaKeysLogic.buildMetadataFields(state, origin: origin)
        let pos = MediaKeysLogic.computePositionState(state)
        let effectiveState: MPNowPlayingPlaybackState
        if let overridePlaybackState {
            effectiveState = overridePlaybackState
        } else if pausePrimeTask != nil {
            effectiveState = .playing
        } else {
            effectiveState = state.state == "playing" ? .playing : .paused
        }

        if meta.artworkURL != currentArtworkURL {
            currentArtworkURL = meta.artworkURL
            if meta.artworkURL.isEmpty {
                artworkTask?.cancel()
                artworkTask = nil
                currentArtwork = nil
            } else if let cached = artworkCache[meta.artworkURL] {
                currentArtwork = Self.makeArtwork(from: cached)
            } else {
                currentArtwork = nil
                fetchArtwork(urlString: meta.artworkURL)
            }
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: meta.title,
            MPMediaItemPropertyArtist: meta.artist,
            MPNowPlayingInfoPropertyPlaybackRate: effectiveState == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]

        if let duration = pos.duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = pos.position
            info[MPNowPlayingInfoPropertyIsLiveStream] = false
        } else {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        }

        if let artwork = currentArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = effectiveState
    }

    private func fetchArtwork(urlString: String) {
        artworkTask?.cancel()
        guard let url = URL(string: urlString) else { return }
        let token = authToken
        let haOriginHost = URL(string: origin)?.host?.lowercased()

        artworkTask = Task { @MainActor [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            if let haOriginHost,
               url.host?.lowercased() == haOriginHost,
               !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }

            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let image = NSImage(data: data) else {
                return
            }

            guard let self, self.currentArtworkURL == urlString else { return }
            if self.artworkCache.count >= 20 {
                self.artworkCache.removeAll()
            }
            self.artworkCache[urlString] = image
            self.currentArtwork = Self.makeArtwork(from: image)
            if let target = self.activeTarget {
                self.publishNowPlaying(for: target.state)
            }
        }
    }

    nonisolated private static func makeArtwork(from image: NSImage) -> MPMediaItemArtwork {
        let box = SendableImageBox(image)
        return MPMediaItemArtwork(boundsSize: image.size) { _ in
            box.image
        }
    }

    // MARK: - Brief silent audio pulse for Now Playing focus

    private func pulseSilentAudio(durationNanoseconds: UInt64 = 250_000_000) {
        stopSilentPulse()
        do {
            let player = try AVAudioPlayer(data: silentWavData)
            player.volume = 0.0
            player.numberOfLoops = 0
            player.prepareToPlay()
            player.play()
            pulsePlayer = player
            pulseStopTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: durationNanoseconds)
                guard !Task.isCancelled else { return }
                self?.stopSilentPulse()
            }
        } catch {
            pulsePlayer = nil
        }
    }

    private func stopSilentPulse() {
        pulseStopTask?.cancel()
        pulseStopTask = nil
        pulsePlayer?.stop()
        pulsePlayer = nil
    }

    private static func makeSilentWavData(durationSec: Double, sampleRate: Int) -> Data {
        let numSamples = Int(durationSec * Double(sampleRate))
        let dataSize = UInt32(numSamples * 2)
        var data = Data(capacity: 44 + Int(dataSize))

        func appendASCII(_ s: String) {
            data.append(contentsOf: s.utf8)
        }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(UInt32(36) + dataSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // Mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        appendASCII("data")
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
