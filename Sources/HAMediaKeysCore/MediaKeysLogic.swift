import Foundation

public enum MediaPlayerFeature {
    public static let pause = 1
    public static let seek = 2
    public static let play = 16384
}

public enum MediaKeysLogic {
    /// Pick which configured media_player entry should own hardware media keys.
    /// Prefers a currently playing entry; otherwise picks the most recently updated paused entry.
    public static func pickActiveEntry(
        entries: [MediaKeysEntry],
        states: [String: EntityState]
    ) -> ActiveTarget? {
        var pausedCandidate: ActiveTarget?
        var pausedUpdatedAt: Double = -1

        for entry in entries {
            guard let st = states[entry.entityId] else { continue }
            if st.state == "playing" {
                return ActiveTarget(entry: entry, state: st)
            }
            if st.state == "paused" {
                if st.lastUpdated >= pausedUpdatedAt {
                    pausedUpdatedAt = st.lastUpdated
                    pausedCandidate = ActiveTarget(entry: entry, state: st)
                }
            }
        }
        return pausedCandidate
    }

    public static func supportsSeek(_ state: EntityState) -> Bool {
        (state.supportedFeatures & MediaPlayerFeature.seek) != 0
    }

    public static func parseISO8601Seconds(_ raw: String) -> Double? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date.timeIntervalSince1970
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: raw) {
            return date.timeIntervalSince1970
        }
        return nil
    }

    /// Compute playback position state from standard media_player attributes.
    /// Returns `duration == nil` when `media_duration` is unavailable or non-positive.
    public static func computePositionState(
        _ state: EntityState,
        nowSec: Double = Date().timeIntervalSince1970
    ) -> PositionState {
        let playbackRate = state.state == "playing" ? 1.0 : 0.0
        guard let duration = state.attributes["media_duration"]?.doubleValue,
              duration.isFinite,
              duration > 0 else {
            return PositionState(duration: nil, playbackRate: playbackRate, position: 0)
        }

        var position: Double = 0
        if let basePos = state.attributes["media_position"]?.doubleValue,
           basePos.isFinite,
           basePos >= 0 {
            var elapsed: Double = 0
            if state.state == "playing",
               let updatedStr = state.attributes["media_position_updated_at"]?.stringValue,
               let updatedSec = parseISO8601Seconds(updatedStr) {
                elapsed = max(0, nowSec - updatedSec)
            }
            position = min(duration, max(0, basePos + elapsed))
        }

        return PositionState(duration: duration, playbackRate: playbackRate, position: position)
    }

    /// Compute clamped target position (in seconds) for a relative seek delta.
    public static func computeRelativeSeek(
        _ state: EntityState,
        deltaSec: Double,
        nowSec: Double = Date().timeIntervalSince1970
    ) -> Double {
        let pos = computePositionState(state, nowSec: nowSec)
        let target = max(0, pos.position + deltaSec)
        if let duration = pos.duration {
            return min(duration, target)
        }
        return target
    }

    /// Resolve the Home Assistant service call for Play ("playing") or Pause ("paused").
    public static func resolvePlayPauseCall(
        entry: MediaKeysEntry,
        state: EntityState,
        nextState: String
    ) -> ServiceCall {
        let features = state.supportedFeatures
        let service: String
        if nextState == "playing" {
            service = (features & MediaPlayerFeature.play) != 0 ? "media_play" : "media_play_pause"
        } else {
            service = (features & MediaPlayerFeature.pause) != 0 ? "media_pause" : "media_play_pause"
        }
        return ServiceCall(
            domain: "media_player",
            service: service,
            data: ["entity_id": .string(entry.entityId)]
        )
    }

    /// Resolve the Home Assistant service call for Previous (-1) / Next (+1).
    /// Returns `nil` (no-op) when the selected mode is unsupported by the target player.
    public static func resolveNavCall(
        entry: MediaKeysEntry,
        state: EntityState,
        navigation: NavigationBehavior,
        direction: Int,
        nowSec: Double = Date().timeIntervalSince1970
    ) -> ServiceCall? {
        let dir = direction >= 0 ? 1 : -1
        switch navigation.mode {
        case .seekRelative:
            guard supportsSeek(state) else { return nil }
            let step = navigation.seekStep > 0 ? navigation.seekStep : 10
            let delta = Double(dir) * step
            return ServiceCall(
                domain: "media_player",
                service: "media_seek",
                data: [
                    "entity_id": .string(entry.entityId),
                    "seek_position": .number(computeRelativeSeek(state, deltaSec: delta, nowSec: nowSec)),
                ]
            )

        case .fastForwardRewind:
            guard let remoteId = entry.remoteEntityId, !remoteId.isEmpty else { return nil }
            return ServiceCall(
                domain: "remote",
                service: "send_command",
                data: [
                    "entity_id": .string(remoteId),
                    "command": .string(dir > 0 ? "MEDIA_FAST_FORWARD" : "MEDIA_REWIND"),
                ]
            )

        case .trackSkip:
            return ServiceCall(
                domain: "media_player",
                service: dir > 0 ? "media_next_track" : "media_previous_track",
                data: ["entity_id": .string(entry.entityId)]
            )
        }
    }

    /// Build title, artist, and resolved artwork URL from standard media_player attributes.
    public static func buildMetadataFields(
        _ state: EntityState,
        origin: String
    ) -> MetadataFields {
        let attrs = state.attributes
        let friendly = attrs["friendly_name"]?.stringValue ?? ""
        let appName = attrs["app_name"]?.stringValue ?? ""
        let mediaTitle = attrs["media_title"]?.stringValue ?? ""
        let secondary = attrs["media_series_title"]?.stringValue
            ?? attrs["media_artist"]?.stringValue
            ?? ""

        let title = [mediaTitle, appName, friendly].first { !$0.isEmpty } ?? "Media Player"

        var artistParts: [String] = []
        for part in [secondary, appName, friendly] where !part.isEmpty {
            if part != title && !artistParts.contains(part) {
                artistParts.append(part)
            }
        }
        let artist = !artistParts.isEmpty
            ? artistParts.joined(separator: " · ")
            : (!friendly.isEmpty ? friendly : "Home Assistant")

        let pic = attrs["entity_picture"]?.stringValue ?? ""
        let artworkURL: String
        if pic.isEmpty {
            artworkURL = ""
        } else if pic.lowercased().hasPrefix("http://") || pic.lowercased().hasPrefix("https://") {
            artworkURL = pic
        } else {
            let trimmedOrigin = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
            let path = pic.hasPrefix("/") ? pic : "/\(pic)"
            artworkURL = "\(trimmedOrigin)\(path)"
        }

        return MetadataFields(title: title, artist: artist, artworkURL: artworkURL)
    }

    /// Apply a Home Assistant `subscribe_entities` event payload (`a`, `c`, `r`) in place.
    public static func applyEntityEvent(
        states: inout [String: EntityState],
        event: [String: JSONValue],
        nowSec: Double = Date().timeIntervalSince1970
    ) {
        if let added = event["a"]?.objectValue {
            for (entityId, rawVal) in added {
                guard let obj = rawVal.objectValue else { continue }
                let s = obj["s"]?.stringValue ?? ""
                let attrs = obj["a"]?.objectValue ?? [:]
                let lu = obj["lu"]?.doubleValue ?? obj["lc"]?.doubleValue ?? nowSec
                states[entityId] = EntityState(state: s, attributes: attrs, lastUpdated: lu)
            }
        }

        if let changed = event["c"]?.objectValue {
            for (entityId, rawDiff) in changed {
                guard let diff = rawDiff.objectValue else { continue }
                var current = states[entityId] ?? EntityState(state: "", attributes: [:], lastUpdated: nowSec)
                if let plus = diff["+"]?.objectValue {
                    if let s = plus["s"]?.stringValue {
                        current.state = s
                    }
                    if let addedAttrs = plus["a"]?.objectValue {
                        for (k, v) in addedAttrs {
                            current.attributes[k] = v
                        }
                    }
                    if let lu = plus["lu"]?.doubleValue {
                        current.lastUpdated = lu
                    } else if let lc = plus["lc"]?.doubleValue {
                        current.lastUpdated = lc
                    } else if plus["s"] != nil {
                        current.lastUpdated = nowSec
                    }
                }
                if let minus = diff["-"]?.objectValue,
                   let removedAttrs = minus["a"]?.arrayValue {
                    for keyVal in removedAttrs {
                        if let key = keyVal.stringValue {
                            current.attributes.removeValue(forKey: key)
                        }
                    }
                }
                states[entityId] = current
            }
        }

        if let removed = event["r"]?.arrayValue {
            for idVal in removed {
                if let entityId = idVal.stringValue {
                    states.removeValue(forKey: entityId)
                }
            }
        }
    }

    /// Resolve locally configured player entity IDs against Home Assistant's entity registry
    /// (`config/entity_registry/list_for_display`) to populate sibling `remote_entity_id`.
    public static func resolveEntries(
        players: [String],
        registry: [RegistryEntity]
    ) -> [MediaKeysEntry] {
        var deviceByEntityId: [String: String] = [:]
        var remoteByDeviceId: [String: String] = [:]

        for item in registry {
            guard let deviceId = item.deviceId, !deviceId.isEmpty else { continue }
            deviceByEntityId[item.entityId] = deviceId
            if item.entityId.hasPrefix("remote."), remoteByDeviceId[deviceId] == nil {
                remoteByDeviceId[deviceId] = item.entityId
            }
        }

        return players.map { entityId in
            let siblingRemote = deviceByEntityId[entityId].flatMap { remoteByDeviceId[$0] }
            return MediaKeysEntry(entityId: entityId, remoteEntityId: siblingRemote)
        }
    }

    /// Resolve the URL to open when clicking the Now Playing entry.
    /// Accepts any fully qualified URI with a scheme (e.g. `https://...`, `web+homeassistant://...`,
    /// `homeassistant://...`) verbatim; resolves relative paths (e.g. `/dashboard-tv`) against
    /// `baseURL`; falls back to `baseURL` when empty.
    public static func resolveDashboardURL(dashboardURL: String, baseURL: String) -> URL? {
        let trimmedDash = dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDash.isEmpty {
            if let comps = URLComponents(string: trimmedDash),
               let scheme = comps.scheme,
               !scheme.isEmpty,
               let url = comps.url {
                return url
            }
            if let origin = normalizeOrigin(baseURL) {
                let path = trimmedDash.hasPrefix("/") ? trimmedDash : "/\(trimmedDash)"
                return URL(string: "\(origin)\(path)")
            }
        }
        return parseHTTPURLComponents(baseURL)?.url
    }

    /// Normalize a user-supplied Home Assistant base URL into a canonical HTTP(S) origin string.
    public static func normalizeOrigin(_ raw: String) -> String? {
        guard var components = parseHTTPURLComponents(raw) else { return nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.string
    }

    /// Convert a Home Assistant HTTP(S) base URL into its `/api/websocket` WS(S) URL.
    public static func webSocketURL(from rawBaseURL: String) -> URL? {
        guard var components = parseHTTPURLComponents(rawBaseURL) else { return nil }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/api/websocket"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Decide whether an incoming macOS remote media command should be ignored based on
    /// its MediaRemote metadata and user filter settings. Empty metadata fails open.
    public static func shouldIgnoreRemoteCommand(
        metadata: RemoteCommandMetadata,
        filter: RemoteCommandFilter
    ) -> Bool {
        if filter.ignoreAirPodsEarDetection, metadata.alwaysIgnoreDuringSharePlay {
            return true
        }
        if filter.ignoreBluetoothControls, metadata.isBluetoothControl {
            return true
        }
        return false
    }

    /// Resolve the target playback state for an explicit `playCommand`.
    /// Bluetooth AVRCP headphones (such as AirPods stem press) send `Play` on every press
    /// when no macOS A2DP audio stream is active, so toggle to `"paused"` when already playing.
    public static func nextStateForPlayCommand(
        currentState: String,
        metadata: RemoteCommandMetadata
    ) -> String {
        if metadata.isBluetoothControl, currentState == "playing" {
            return "paused"
        }
        return "playing"
    }

    private static func parseHTTPURLComponents(_ raw: String) -> URLComponents? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        components.scheme = scheme
        return components
    }
}
