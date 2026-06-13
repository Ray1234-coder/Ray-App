import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

@MainActor
final class SpotifyService: NSObject, ObservableObject {
    @Published var isConnected = false
    @Published var isLoading = false
    @Published var statusMessage = "Add a Spotify Client ID and use pacematch://spotify-callback in your Spotify app settings."
    @Published var librarySongs: [Song] = []
    @Published var nowPlaying: SpotifyNowPlaying?
    @Published var queueStatusMessage = "Start Spotify, then PaceMatch can add the best match to your queue."

    private let redirectURI = "pacematch://spotify-callback"
    private var accessToken: String?
    private var currentVerifier: String?
    private var authSession: ASWebAuthenticationSession?
    private let authContextProvider = AuthContextProvider()

    func connect(clientID: String, bpmLookupAPIKey: String, libraryScope: SpotifyLibraryScope) async {
        let cleanedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedClientID.isEmpty else {
            statusMessage = "Add your Spotify Client ID first."
            return
        }

        isLoading = true
        statusMessage = "Opening Spotify login..."

        do {
            let accessToken = try await authorize(clientID: cleanedClientID)
            self.accessToken = accessToken
            isConnected = true
            statusMessage = "Loading \(libraryScope.statusName)..."
            librarySongs = try await loadLibrarySongs(accessToken: accessToken, bpmLookupAPIKey: bpmLookupAPIKey, libraryScope: libraryScope)

            if librarySongs.isEmpty {
                statusMessage = "Connected, but no songs came back from Spotify."
            } else {
                let songsWithBPM = librarySongs.filter { $0.bpm != nil }.count
                statusMessage = "Loaded \(librarySongs.count) Spotify songs from \(libraryScope.statusName). Found BPM for \(songsWithBPM)."
            }
        } catch {
            statusMessage = "Spotify did not connect: \(error.localizedDescription)"
        }

        isLoading = false
    }

    private func authorize(clientID: String) async throws -> String {
        let verifier = PKCE.verifier()
        currentVerifier = verifier

        var components = URLComponents(string: "https://accounts.spotify.com/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(for: verifier)),
            URLQueryItem(name: "scope", value: "user-library-read playlist-read-private playlist-read-collaborative user-read-currently-playing user-read-playback-state user-modify-playback-state")
        ]

        guard let url = components.url else {
            throw SpotifyError.badURL
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            authSession = ASWebAuthenticationSession(url: url, callbackURLScheme: "pacematch") { callbackURL, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let callbackURL else {
                    continuation.resume(throwing: SpotifyError.missingCallback)
                    return
                }

                continuation.resume(returning: callbackURL)
            }

            authSession?.presentationContextProvider = authContextProvider
            authSession?.prefersEphemeralWebBrowserSession = true

            guard authSession?.start() == true else {
                continuation.resume(throwing: SpotifyError.loginCouldNotStart)
                return
            }
        }

        guard
            let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
            let code = callbackComponents.queryItems?.first(where: { $0.name == "code" })?.value
        else {
            throw SpotifyError.missingCode
        }

        return try await exchangeCodeForToken(code: code, clientID: clientID, verifier: verifier)
    }

    private func exchangeCodeForToken(code: String, clientID: String, verifier: String) async throws -> String {
        guard let url = URL(string: "https://accounts.spotify.com/api/token") else {
            throw SpotifyError.badURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let bodyItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "code_verifier", value: verifier)
        ]

        var components = URLComponents()
        components.queryItems = bodyItems
        request.httpBody = components.query?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response)

        let token = try JSONDecoder().decode(SpotifyTokenResponse.self, from: data)
        return token.accessToken
    }

    private func loadLibrarySongs(accessToken: String, bpmLookupAPIKey: String, libraryScope: SpotifyLibraryScope) async throws -> [Song] {
        var uniqueTracks: [String: SpotifyTrack] = [:]

        let savedTracks = try await loadSavedTracks(accessToken: accessToken)
        for track in savedTracks {
            if let id = track.id {
                uniqueTracks[id] = track
            }
        }

        if libraryScope.includesPlaylists {
            let playlistTracks = (try? await loadPlaylistTracks(accessToken: accessToken)) ?? []
            for track in playlistTracks {
                if let id = track.id {
                    uniqueTracks[id] = track
                }
            }
        }

        let tracks = Array(uniqueTracks.values).sorted { $0.name < $1.name }
        let resolver = GetSongBPMResolver(apiKey: bpmLookupAPIKey)

        var songs: [Song] = []
        for track in tracks {
            guard let id = track.id else { continue }
            let artist = track.artists.map(\.name).joined(separator: ", ")
            let bpm = await resolver.lookup(title: track.name, artist: track.artists.first?.name ?? artist)

            songs.append(Song(
                id: id,
                title: track.name,
                artist: artist,
                bpm: bpm,
                energy: Energy.energy(for: bpm)
            ))
        }

        return songs
    }

    private func loadSavedTracks(accessToken: String) async throws -> [SpotifyTrack] {
        var offset = 0
        var tracks: [SpotifyTrack] = []

        while true {
            guard let url = URL(string: "https://api.spotify.com/v1/me/tracks?limit=50&offset=\(offset)") else {
                throw SpotifyError.badURL
            }

            var request = URLRequest(url: url)
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response: response)

            let page = try JSONDecoder().decode(SpotifySavedTracksPage.self, from: data)
            tracks.append(contentsOf: page.items.map(\.track))

            guard page.next != nil, !page.items.isEmpty else { break }
            offset += page.items.count
        }

        return tracks
    }

    private func loadPlaylistTracks(accessToken: String) async throws -> [SpotifyTrack] {
        let playlists = try await loadPlaylists(accessToken: accessToken)
        var tracks: [SpotifyTrack] = []

        for playlist in playlists {
            var offset = 0

            while true {
                var components = URLComponents(string: "https://api.spotify.com/v1/playlists/\(playlist.id)/tracks")!
                components.queryItems = [
                    URLQueryItem(name: "limit", value: "100"),
                    URLQueryItem(name: "offset", value: "\(offset)"),
                    URLQueryItem(name: "fields", value: "items(track(id,name,artists(name))),next")
                ]

                guard let url = components.url else {
                    throw SpotifyError.badURL
                }

                var request = URLRequest(url: url)
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

                let (data, response) = try await URLSession.shared.data(for: request)
                try validate(response: response)

                let page = try JSONDecoder().decode(SpotifyPlaylistTracksPage.self, from: data)
                tracks.append(contentsOf: page.items.compactMap(\.track))

                guard page.next != nil, !page.items.isEmpty else { break }
                offset += page.items.count
            }
        }

        return tracks
    }

    private func loadPlaylists(accessToken: String) async throws -> [SpotifyPlaylist] {
        var offset = 0
        var playlists: [SpotifyPlaylist] = []

        while true {
            guard let url = URL(string: "https://api.spotify.com/v1/me/playlists?limit=50&offset=\(offset)") else {
                throw SpotifyError.badURL
            }

            var request = URLRequest(url: url)
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response: response)

            let page = try JSONDecoder().decode(SpotifyPlaylistsPage.self, from: data)
            playlists.append(contentsOf: page.items)

            guard page.next != nil, !page.items.isEmpty else { break }
            offset += page.items.count
        }

        return playlists
    }

    func refreshNowPlaying() async {
        guard let accessToken else {
            queueStatusMessage = "Connect Spotify before checking playback."
            return
        }

        do {
            nowPlaying = try await loadNowPlaying(accessToken: accessToken)
            if let nowPlaying {
                queueStatusMessage = "Playing \(nowPlaying.title) by \(nowPlaying.artist)"
            } else {
                queueStatusMessage = "No active Spotify song found."
            }
        } catch {
            queueStatusMessage = "Could not read Spotify playback: \(error.localizedDescription)"
        }
    }

    func queueBestMatch(targetBPM: Int) async {
        guard let accessToken else {
            queueStatusMessage = "Connect Spotify before queueing music."
            return
        }

        guard let song = librarySongs
            .filter({ $0.bpm != nil })
            .sorted(by: { $0.score(for: targetBPM) < $1.score(for: targetBPM) })
            .first
        else {
            queueStatusMessage = "No Spotify songs with BPM are ready yet."
            return
        }

        do {
            try await addToQueue(song: song, accessToken: accessToken)
            queueStatusMessage = "Queued \(song.title) for \(targetBPM) BPM."
        } catch {
            queueStatusMessage = "Could not queue song: \(error.localizedDescription)"
        }
    }

    private func loadNowPlaying(accessToken: String) async throws -> SpotifyNowPlaying? {
        guard let url = URL(string: "https://api.spotify.com/v1/me/player/currently-playing") else {
            throw SpotifyError.badURL
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 204 {
            return nil
        }

        try validate(response: response)

        let result = try JSONDecoder().decode(SpotifyCurrentlyPlayingResponse.self, from: data)
        guard let track = result.item else { return nil }
        return SpotifyNowPlaying(
            title: track.name,
            artist: track.artists.map(\.name).joined(separator: ", "),
            isPlaying: result.isPlaying,
            progressMilliseconds: result.progressMilliseconds
        )
    }

    private func addToQueue(song: Song, accessToken: String) async throws {
        var components = URLComponents(string: "https://api.spotify.com/v1/me/player/queue")!
        components.queryItems = [
            URLQueryItem(name: "uri", value: song.spotifyURI)
        ]

        guard let url = components.url else {
            throw SpotifyError.badURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (_, response) = try await URLSession.shared.data(for: request)
        try validate(response: response)
    }

    private func loadTempos(trackIDs: [String], accessToken: String) async throws -> [String: Int] {
        var tempos: [String: Int] = [:]
        let chunks = stride(from: 0, to: trackIDs.count, by: 100).map {
            Array(trackIDs[$0..<min($0 + 100, trackIDs.count)])
        }

        for chunk in chunks where !chunk.isEmpty {
            guard let url = URL(string: "https://api.spotify.com/v1/audio-features?ids=\(chunk.joined(separator: ","))") else {
                throw SpotifyError.badURL
            }

            var request = URLRequest(url: url)
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response: response)

            let page = try JSONDecoder().decode(SpotifyAudioFeaturesResponse.self, from: data)
            for feature in page.audioFeatures {
                if let id = feature?.id, let tempo = feature?.tempo {
                    tempos[id] = Int(tempo.rounded())
                }
            }
        }

        return tempos
    }

    private func validate(response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw SpotifyError.requestFailed(httpResponse.statusCode)
        }
    }
}

private final class GetSongBPMResolver {
    private static let cacheStorageKey = "bpmLookupCacheV1"

    private let apiKey: String
    private var cache: [String: Int]
    private var remoteLookupCount = 0
    private let maxRemoteLookups = 200
    private let maxCacheEntries = 10_000

    init(apiKey: String) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if
            let data = UserDefaults.standard.data(forKey: Self.cacheStorageKey),
            let savedCache = try? JSONDecoder().decode([String: Int].self, from: data)
        {
            cache = savedCache
        } else {
            cache = [:]
        }
    }

    func lookup(title: String, artist: String) async -> Int? {
        let cacheKey = normalized("\(title) \(artist)")

        if let cached = cache[cacheKey] {
            return cached
        }

        if let known = KnownBPM.lookup(title: title, artist: artist) {
            store(bpm: known, for: cacheKey)
            return known
        }

        guard !apiKey.isEmpty, remoteLookupCount < maxRemoteLookups else {
            return nil
        }

        remoteLookupCount += 1

        do {
            let bpm = try await remoteLookup(title: title, artist: artist)
            if let bpm {
                store(bpm: bpm, for: cacheKey)
            }

            return bpm
        } catch {
            return nil
        }
    }

    private func store(bpm: Int, for cacheKey: String) {
        cache[cacheKey] = bpm

        while cache.count > maxCacheEntries, let key = cache.keys.first {
            cache.removeValue(forKey: key)
        }

        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: Self.cacheStorageKey)
        }
    }

    private func remoteLookup(title: String, artist: String) async throws -> Int? {
        var components = URLComponents(string: "https://api.getsongbpm.com/search/")!
        components.queryItems = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "type", value: "both"),
            URLQueryItem(name: "lookup", value: "song:\(title) artist:\(artist)"),
            URLQueryItem(name: "limit", value: "3")
        ]

        guard let url = components.url else {
            throw SpotifyError.badURL
        }

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "X-API-KEY")
        request.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response)

        let searchResponse = try JSONDecoder().decode(GetSongBPMSearchResponse.self, from: data)
        return bestMatch(from: searchResponse.search, title: title)?.tempo?.value
    }

    private func bestMatch(from results: [GetSongBPMSearchResult], title: String) -> GetSongBPMSearchResult? {
        let targetTitle = normalized(title)

        return results.first {
            guard let resultTitle = $0.title else { return false }
            let normalizedTitle = normalized(resultTitle)
            return normalizedTitle == targetTitle || normalizedTitle.contains(targetTitle) || targetTitle.contains(normalizedTitle)
        } ?? results.first
    }

    private func validate(response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw SpotifyError.requestFailed(httpResponse.statusCode)
        }
    }

    private func normalized(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .map { character in
                character.isLetter || character.isNumber ? character : " "
            }
            .reduce(into: "") { result, character in
                if character == " ", result.last == " " {
                    return
                }

                result.append(character)
            }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class AuthContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}

private enum SpotifyError: LocalizedError {
    case badURL
    case loginCouldNotStart
    case missingCallback
    case missingCode
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .badURL:
            "Spotify URL could not be created."
        case .loginCouldNotStart:
            "Spotify login could not start."
        case .missingCallback:
            "Spotify did not return to PaceMatch."
        case .missingCode:
            "Spotify did not include a login code."
        case .requestFailed(let code):
            "Spotify request failed with code \(code)."
        }
    }
}

private struct SpotifyTokenResponse: Decodable {
    let accessToken: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
    }
}

private struct SpotifySavedTracksPage: Decodable {
    let items: [SpotifySavedTrack]
    let next: String?
}

private struct SpotifySavedTrack: Decodable {
    let track: SpotifyTrack
}

private struct SpotifyTrack: Decodable {
    let id: String?
    let name: String
    let artists: [SpotifyArtist]
}

private struct SpotifyArtist: Decodable {
    let name: String
}

private struct SpotifyPlaylistsPage: Decodable {
    let items: [SpotifyPlaylist]
    let next: String?
}

private struct SpotifyPlaylist: Decodable {
    let id: String
}

private struct SpotifyPlaylistTracksPage: Decodable {
    let items: [SpotifyPlaylistTrack]
    let next: String?
}

private struct SpotifyPlaylistTrack: Decodable {
    let track: SpotifyTrack?
}

private struct SpotifyAudioFeaturesResponse: Decodable {
    let audioFeatures: [SpotifyAudioFeature?]

    private enum CodingKeys: String, CodingKey {
        case audioFeatures = "audio_features"
    }
}

private struct SpotifyAudioFeature: Decodable {
    let id: String?
    let tempo: Double?
}

struct SpotifyNowPlaying {
    let title: String
    let artist: String
    let isPlaying: Bool
    let progressMilliseconds: Int?
}

private struct SpotifyCurrentlyPlayingResponse: Decodable {
    let item: SpotifyTrack?
    let isPlaying: Bool
    let progressMilliseconds: Int?

    private enum CodingKeys: String, CodingKey {
        case item
        case isPlaying = "is_playing"
        case progressMilliseconds = "progress_ms"
    }
}

private struct GetSongBPMSearchResponse: Decodable {
    let search: [GetSongBPMSearchResult]
}

private struct GetSongBPMSearchResult: Decodable {
    let title: String?
    let tempo: FlexibleInt?
}

private struct FlexibleInt: Decodable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let int = try? container.decode(Int.self) {
            value = int
            return
        }

        if let double = try? container.decode(Double.self) {
            value = Int(double.rounded())
            return
        }

        let string = try container.decode(String.self)
        if let double = Double(string) {
            value = Int(double.rounded())
            return
        }

        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Tempo was not numeric.")
    }
}

private enum PKCE {
    static func verifier() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String((0..<64).compactMap { _ in characters.randomElement() })
    }

    static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private enum KnownBPM {
    static func lookup(title: String, artist: String) -> Int? {
        let key = normalized("\(title) \(artist)")
        return values.first { key.contains(normalized($0.key)) }?.value
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .map { character in
                character.isLetter || character.isNumber ? character : " "
            }
            .reduce(into: "") { result, character in
                if character == " ", result.last == " " {
                    return
                }

                result.append(character)
            }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let values: [String: Int] = [
        "starboy the weeknd": 186,
        "blinding lights the weeknd": 171,
        "one of the girls": 85,
        "runaway kanye west": 85,
        "god is kanye west": 105,
        "flashing lights kanye west": 90,
        "mas que nada jorge ben jor": 89,
        "oba la vem ela jorge ben jor": 99,
        "chove chuva jorge ben jor": 135,
        "talk to me bolden": 117,
        "golden huntr x": 123,
        "dawn in la bolden": 117,
        "take on me a-ha": 169,
        "dog days are over florence": 150,
        "mr. brightside the killers": 148,
        "cant hold us macklemore": 146,
        "shut up and dance walk the moon": 128,
        "levels avicii": 126,
        "levitating dua lipa": 103,
        "midnight city m83": 105,
        "good as hell lizzo": 96
    ]
}

extension Energy {
    static func energy(for bpm: Int?) -> Energy {
        guard let bpm else { return .steady }

        if bpm >= 155 {
            return .sprint
        }

        if bpm >= 120 {
            return .lift
        }

        return .steady
    }
}
