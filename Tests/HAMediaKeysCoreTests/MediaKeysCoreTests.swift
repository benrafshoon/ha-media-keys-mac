import Foundation
import Testing
@testable import HAMediaKeysCore

@Test func pickActiveEntryPrefersPlayingThenMostRecentPaused() {
    let entries = [
        MediaKeysEntry(entityId: "media_player.a"),
        MediaKeysEntry(entityId: "media_player.b"),
        MediaKeysEntry(entityId: "media_player.c"),
    ]
    var states: [String: EntityState] = [
        "media_player.a": EntityState(state: "paused", lastUpdated: 100),
        "media_player.b": EntityState(state: "playing", lastUpdated: 50),
        "media_player.c": EntityState(state: "paused", lastUpdated: 200),
    ]

    #expect(MediaKeysLogic.pickActiveEntry(entries: entries, states: states)?.entry.entityId == "media_player.b")

    states["media_player.b"] = EntityState(state: "idle", lastUpdated: 300)
    #expect(MediaKeysLogic.pickActiveEntry(entries: entries, states: states)?.entry.entityId == "media_player.c")

    states["media_player.a"] = EntityState(state: "off", lastUpdated: 400)
    states["media_player.c"] = EntityState(state: "idle", lastUpdated: 400)
    #expect(MediaKeysLogic.pickActiveEntry(entries: entries, states: states) == nil)
}

@Test func computePositionStateInterpolatesAndHandlesLiveStreams() {
    let playing = EntityState(
        state: "playing",
        attributes: [
            "media_duration": .number(1200),
            "media_position": .number(100),
            "media_position_updated_at": .string("2026-12-25T10:00:00.500000+00:00"),
        ]
    )
    let nowSec = MediaKeysLogic.parseISO8601Seconds("2026-12-25T10:00:15.500000+00:00")!
    let posPlaying = MediaKeysLogic.computePositionState(playing, nowSec: nowSec)
    #expect(posPlaying == PositionState(duration: 1200, playbackRate: 1.0, position: 115))

    var paused = playing
    paused.state = "paused"
    let posPaused = MediaKeysLogic.computePositionState(paused, nowSec: nowSec)
    #expect(posPaused == PositionState(duration: 1200, playbackRate: 0.0, position: 100))

    let live = EntityState(state: "playing", attributes: [:])
    #expect(MediaKeysLogic.computePositionState(live, nowSec: nowSec) == PositionState(duration: nil, playbackRate: 1.0, position: 0))
}

@Test func computeRelativeSeekClampsBounds() {
    let state = EntityState(
        state: "paused",
        attributes: [
            "media_duration": .number(100),
            "media_position": .number(95),
        ]
    )
    #expect(MediaKeysLogic.computeRelativeSeek(state, deltaSec: 10) == 100)
    #expect(MediaKeysLogic.computeRelativeSeek(state, deltaSec: -120) == 0)
    #expect(MediaKeysLogic.computeRelativeSeek(state, deltaSec: -15) == 80)
}

@Test func buildMetadataFieldsDeduplicatesAndResolvesRelativeArtwork() {
    let state = EntityState(
        state: "playing",
        attributes: [
            "friendly_name": .string("Living Room TV"),
            "app_name": .string("Peacock TV"),
            "media_title": .string("Fez Dates Donna"),
            "media_series_title": .string("That '70s Show"),
            "entity_picture": .string("/api/media_player_proxy/media_player.tv?token=abc"),
        ]
    )
    let meta = MediaKeysLogic.buildMetadataFields(state, origin: "https://ha.example.com:8124/")
    #expect(meta == MetadataFields(
        title: "Fez Dates Donna",
        artist: "That '70s Show · Peacock TV · Living Room TV",
        artworkURL: "https://ha.example.com:8124/api/media_player_proxy/media_player.tv?token=abc"
    ))
}

@Test func resolveNavCallSupportsAllModes() {
    let state = EntityState(
        state: "paused",
        attributes: [
            "media_duration": .number(100),
            "media_position": .number(50),
            "supported_features": .number(Double(MediaPlayerFeature.seek)),
        ]
    )

    let seekCall = MediaKeysLogic.resolveNavCall(
        entry: MediaKeysEntry(entityId: "media_player.tv", navMode: "seek_relative", seekStep: 15),
        state: state,
        direction: 1
    )
    #expect(seekCall == ServiceCall(
        domain: "media_player",
        service: "media_seek",
        data: ["entity_id": .string("media_player.tv"), "seek_position": .number(65)]
    ))

    let skipCall = MediaKeysLogic.resolveNavCall(
        entry: MediaKeysEntry(entityId: "media_player.tv", navMode: "track_skip"),
        state: state,
        direction: -1
    )
    #expect(skipCall == ServiceCall(
        domain: "media_player",
        service: "media_previous_track",
        data: ["entity_id": .string("media_player.tv")]
    ))

    let atvPlusCall = MediaKeysLogic.resolveNavCall(
        entry: MediaKeysEntry(
            entityId: "media_player.tv",
            navMode: "fast_forward_rewind",
            platform: "androidtv_remote_plus"
        ),
        state: state,
        direction: 1
    )
    #expect(atvPlusCall == ServiceCall(
        domain: "androidtv_remote_plus",
        service: "fast_forward",
        data: ["entity_id": .string("media_player.tv")]
    ))

    let remoteCall = MediaKeysLogic.resolveNavCall(
        entry: MediaKeysEntry(
            entityId: "media_player.tv",
            navMode: "fast_forward_rewind",
            platform: "androidtv_remote",
            remoteEntityId: "remote.tv"
        ),
        state: state,
        direction: -1
    )
    #expect(remoteCall == ServiceCall(
        domain: "remote",
        service: "send_command",
        data: ["entity_id": .string("remote.tv"), "command": .string("MEDIA_REWIND")]
    ))
}

@Test func resolvePlayPauseCallChecksSupportedFeatures() {
    let entry = MediaKeysEntry(entityId: "media_player.tv")
    let discreteState = EntityState(
        state: "playing",
        attributes: ["supported_features": .number(Double(MediaPlayerFeature.play | MediaPlayerFeature.pause))]
    )
    #expect(MediaKeysLogic.resolvePlayPauseCall(entry: entry, state: discreteState, nextState: "paused").service == "media_pause")
    #expect(MediaKeysLogic.resolvePlayPauseCall(entry: entry, state: discreteState, nextState: "playing").service == "media_play")

    let fallbackState = EntityState(state: "playing", attributes: ["supported_features": .number(0)])
    #expect(MediaKeysLogic.resolvePlayPauseCall(entry: entry, state: fallbackState, nextState: "paused").service == "media_play_pause")
    #expect(MediaKeysLogic.resolvePlayPauseCall(entry: entry, state: fallbackState, nextState: "playing").service == "media_play_pause")
}

@Test func applyEntityEventHandlesAddChangeRemove() {
    var states: [String: EntityState] = [:]

    MediaKeysLogic.applyEntityEvent(
        states: &states,
        event: [
            "a": .object([
                "media_player.tv": .object([
                    "s": .string("playing"),
                    "a": .object([
                        "media_title": .string("Pilot"),
                        "app_name": .string("Netflix"),
                    ]),
                    "lu": .number(100),
                ]),
            ]),
        ],
        nowSec: 100
    )
    #expect(states["media_player.tv"]?.state == "playing")
    #expect(states["media_player.tv"]?.attributes["media_title"]?.stringValue == "Pilot")

    MediaKeysLogic.applyEntityEvent(
        states: &states,
        event: [
            "c": .object([
                "media_player.tv": .object([
                    "+": .object([
                        "s": .string("paused"),
                        "a": .object(["media_position": .number(42)]),
                        "lu": .number(120),
                    ]),
                    "-": .object([
                        "a": .array([.string("app_name")]),
                    ]),
                ]),
            ]),
        ],
        nowSec: 120
    )
    #expect(states["media_player.tv"]?.state == "paused")
    #expect(states["media_player.tv"]?.attributes["media_position"]?.doubleValue == 42)
    #expect(states["media_player.tv"]?.attributes["app_name"] == nil)
    #expect(states["media_player.tv"]?.lastUpdated == 120)

    MediaKeysLogic.applyEntityEvent(
        states: &states,
        event: ["r": .array([.string("media_player.tv")])],
        nowSec: 130
    )
    #expect(states["media_player.tv"] == nil)
}

@Test func webSocketAndOriginURLNormalization() {
    #expect(MediaKeysLogic.webSocketURL(from: "https://ha.example.com:8124/")?.absoluteString == "wss://ha.example.com:8124/api/websocket")
    #expect(MediaKeysLogic.webSocketURL(from: "http://homeassistant.local:8123")?.absoluteString == "ws://homeassistant.local:8123/api/websocket")
    #expect(MediaKeysLogic.webSocketURL(from: "ftp://bad.example.com") == nil)
    #expect(MediaKeysLogic.normalizeOrigin("https://ha.example.com:8124/lovelace/0") == "https://ha.example.com:8124")
}

@Test func resolveDashboardURLHandlesAnySchemeRelativeAndFallback() {
    #expect(
        MediaKeysLogic.resolveDashboardURL(
            dashboardURL: "web+homeassistant://dashboard-tv",
            baseURL: "https://ha.example.com:8124/"
        )?.absoluteString == "web+homeassistant://dashboard-tv"
    )
    #expect(
        MediaKeysLogic.resolveDashboardURL(
            dashboardURL: "homeassistant://navigate/dashboard-tv",
            baseURL: "https://ha.example.com:8124/"
        )?.absoluteString == "homeassistant://navigate/dashboard-tv"
    )
    #expect(
        MediaKeysLogic.resolveDashboardURL(
            dashboardURL: "/lovelace/tv",
            baseURL: "https://ha.example.com:8124/"
        )?.absoluteString == "https://ha.example.com:8124/lovelace/tv"
    )
    #expect(
        MediaKeysLogic.resolveDashboardURL(
            dashboardURL: "https://other.example.com/tv",
            baseURL: "https://ha.example.com:8124"
        )?.absoluteString == "https://other.example.com/tv"
    )
    #expect(
        MediaKeysLogic.resolveDashboardURL(
            dashboardURL: "",
            baseURL: "https://ha.example.com:8124"
        )?.absoluteString == "https://ha.example.com:8124"
    )
}

@Test func resolveEntriesPopulatesPlatformAndSiblingRemote() {
    let players = [
        PlayerConfig(entityId: "media_player.living_room_tv", navMode: "fast_forward_rewind", seekStep: 10),
        PlayerConfig(entityId: "media_player.bedroom_tv", navMode: "fast_forward_rewind", seekStep: 15),
        PlayerConfig(entityId: "media_player.yaml_only", navMode: "seek_relative", seekStep: 10),
    ]
    let registry = [
        RegistryEntity(entityId: "media_player.living_room_tv", platform: "androidtv_remote_plus", deviceId: "dev1"),
        RegistryEntity(entityId: "remote.living_room_tv", platform: "androidtv_remote_plus", deviceId: "dev1"),
        RegistryEntity(entityId: "media_player.bedroom_tv", platform: "androidtv_remote", deviceId: "dev2"),
        RegistryEntity(entityId: "remote.bedroom_tv", platform: "androidtv_remote", deviceId: "dev2"),
    ]
    let resolved = MediaKeysLogic.resolveEntries(players: players, registry: registry)
    #expect(resolved == [
        MediaKeysEntry(
            entityId: "media_player.living_room_tv",
            navMode: "fast_forward_rewind",
            seekStep: 10,
            platform: "androidtv_remote_plus",
            remoteEntityId: "remote.living_room_tv"
        ),
        MediaKeysEntry(
            entityId: "media_player.bedroom_tv",
            navMode: "fast_forward_rewind",
            seekStep: 15,
            platform: "androidtv_remote",
            remoteEntityId: "remote.bedroom_tv"
        ),
        MediaKeysEntry(
            entityId: "media_player.yaml_only",
            navMode: "seek_relative",
            seekStep: 10,
            platform: nil,
            remoteEntityId: nil
        ),
    ])
}

@Test func helperStatusRoundTripsThroughUserInfo() {
    let original = HelperStatus(
        state: "connected",
        entityCount: 2,
        errorMessage: nil,
        activePlayerName: "Living Room TV",
        activeMediaTitle: "Episode 1",
        activePlaybackState: "playing",
        hasSavedToken: true
    )
    let roundTripped = HelperStatus.from(userInfo: original.toUserInfo())
    #expect(roundTripped == original)
}
