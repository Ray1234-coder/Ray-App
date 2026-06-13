import Foundation
import SwiftUI

struct ContentView: View {
    @AppStorage("spotifyClientID") private var spotifyClientID = ""
    @AppStorage("bpmLookupAPIKey") private var bpmLookupAPIKey = ""
    @AppStorage("spotifyLibraryScope") private var spotifyLibraryScopeRaw = SpotifyLibraryScope.likedAndPlaylists.rawValue
    @StateObject private var spotify = SpotifyService()
    @State private var heightInches = 68.0
    @State private var weightPounds = 155.0
    @State private var mileMinutes = 9.0
    @State private var mileSeconds = 0.0
    @State private var energy = Energy.steady
    @State private var isRunning = false
    @State private var elapsedSeconds = 0
    @State private var selectedMusicProvider: MusicProvider?
    @FocusState private var focusedField: ProfileField?

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var milePaceSeconds: Double {
        max(240, mileMinutes * 60 + mileSeconds)
    }

    private var distanceMiles: Double {
        Double(elapsedSeconds) / milePaceSeconds
    }

    private var estimatedCadence: Int {
        let mileTime = milePaceSeconds / 60
        let strideFeet = max(1.5, heightInches * 0.413 / 12.0)
        let stepsPerMile = 5280.0 / strideFeet
        return Int((stepsPerMile / mileTime).rounded())
    }

    private var matchedSongs: [Song] {
        Song.sample
            .filter { energy == .steady || $0.energy == energy || $0.energy == .steady }
            .sorted { $0.score(for: estimatedCadence) < $1.score(for: estimatedCadence) }
            .prefix(8)
            .map { $0 }
    }

    var body: some View {
        TabView {
            RunView(
                isRunning: $isRunning,
                elapsedSeconds: $elapsedSeconds,
                distanceMiles: distanceMiles,
                milePaceSeconds: milePaceSeconds,
                estimatedCadence: estimatedCadence
            )
            .tabItem {
                Label("Run", systemImage: "figure.run")
            }

            MusicView(
                selectedProvider: $selectedMusicProvider,
                targetBPM: estimatedCadence,
                fallbackSongs: matchedSongs,
                spotify: spotify
            )
            .tabItem {
                Label("Music", systemImage: "music.note.list")
            }

            ProfileView(
                heightInches: $heightInches,
                weightPounds: $weightPounds,
                mileMinutes: $mileMinutes,
                mileSeconds: $mileSeconds,
                energy: $energy,
                estimatedCadence: estimatedCadence,
                focusedField: $focusedField,
                selectedProvider: $selectedMusicProvider,
                spotifyClientID: $spotifyClientID,
                bpmLookupAPIKey: $bpmLookupAPIKey,
                spotifyLibraryScope: spotifyLibraryScope,
                setSpotifyLibraryScope: { spotifyLibraryScopeRaw = $0.rawValue },
                spotify: spotify
            )
            .tabItem {
                Label("Profile", systemImage: "person.crop.circle")
            }
        }
        .onReceive(timer) { _ in
            guard isRunning else { return }
            elapsedSeconds += 1
        }
    }

    private var spotifyLibraryScope: SpotifyLibraryScope {
        SpotifyLibraryScope(rawValue: spotifyLibraryScopeRaw) ?? .likedAndPlaylists
    }
}

private struct RunView: View {
    @Binding var isRunning: Bool
    @Binding var elapsedSeconds: Int
    let distanceMiles: Double
    let milePaceSeconds: Double
    let estimatedCadence: Int

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    mapPanel
                    metricGrid
                    controls
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Run")
        }
    }

    private var mapPanel: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [Color.green.opacity(0.24), Color.blue.opacity(0.20), Color(.systemBackground)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "location.north.line.fill")
                    .font(.title2)
                    .foregroundStyle(.green)

                Text(isRunning ? "Running" : "Ready")
                    .font(.largeTitle.weight(.bold))

                Text("\(estimatedCadence) BPM target")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
        .frame(height: 230)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var metricGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            MetricTile(title: "Time", value: formattedTime(elapsedSeconds), symbol: "timer")
            MetricTile(title: "Distance", value: String(format: "%.2f mi", distanceMiles), symbol: "road.lanes")
            MetricTile(title: "Pace", value: formattedPace(milePaceSeconds), symbol: "speedometer")
            MetricTile(title: "Cadence", value: "\(estimatedCadence) spm", symbol: "metronome")
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Button {
                if elapsedSeconds == 0 {
                    isRunning = true
                } else {
                    isRunning.toggle()
                }
            } label: {
                Label(isRunning ? "Pause Run" : elapsedSeconds == 0 ? "Start Run" : "Resume Run", systemImage: isRunning ? "pause.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button {
                isRunning = false
                elapsedSeconds = 0
            } label: {
                Label("End Run", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(elapsedSeconds == 0)
        }
    }
}

private struct MusicView: View {
    @Binding var selectedProvider: MusicProvider?
    let targetBPM: Int
    let fallbackSongs: [Song]
    @ObservedObject var spotify: SpotifyService

    private var songs: [Song] {
        guard spotify.isConnected, !spotify.librarySongs.isEmpty else {
            return fallbackSongs
        }

        return spotify.librarySongs.sorted {
            $0.score(for: targetBPM) < $1.score(for: targetBPM)
        }
    }

    private var songSectionTitle: String {
        spotify.isConnected ? "Best Spotify matches" : "Sample matches"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    providerSection
                    rhythmSection
                    spotifyQueueSection
                    songSection
                    AttributionLink()
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Music")
        }
    }

    private var providerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Music")
                .font(.headline)

            HStack(spacing: 12) {
                ProviderButton(
                    title: "Spotify",
                    symbol: "dot.radiowaves.left.and.right",
                    isSelected: spotify.isConnected || selectedProvider == .spotify
                ) {
                    selectedProvider = .spotify
                }

                ProviderButton(
                    title: "Apple Music",
                    symbol: "music.note",
                    isSelected: selectedProvider == .appleMusic
                ) {
                    selectedProvider = .appleMusic
                }
            }

            if spotify.isConnected {
                Text("\(spotify.librarySongs.count) Spotify songs loaded")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Connect Spotify from Profile")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var rhythmSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text("Target cadence")
                    .font(.headline)
                Text("\(targetBPM) BPM")
                    .font(.system(size: 42, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }

            Spacer()

            Image(systemName: "waveform")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(.green)
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var spotifyQueueSection: some View {
        if spotify.isConnected {
            VStack(alignment: .leading, spacing: 12) {
                Text("Spotify queue")
                    .font(.headline)

                if let nowPlaying = spotify.nowPlaying {
                    HStack(spacing: 10) {
                        Image(systemName: nowPlaying.isPlaying ? "play.circle.fill" : "pause.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.green)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(nowPlaying.title)
                                .font(.subheadline.weight(.semibold))
                            Text(nowPlaying.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Text(spotify.queueStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button {
                        Task {
                            await spotify.refreshNowPlaying()
                        }
                    } label: {
                        Label("Now Playing", systemImage: "waveform")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        Task {
                            await spotify.queueBestMatch(targetBPM: targetBPM)
                        }
                    } label: {
                        Label("Queue Match", systemImage: "text.line.first.and.arrowtriangle.forward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var songSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(songSectionTitle)
                .font(.headline)

            ForEach(songs) { song in
                SongRow(song: song, targetBPM: targetBPM)
            }
        }
    }
}

private struct ProfileView: View {
    @Binding var heightInches: Double
    @Binding var weightPounds: Double
    @Binding var mileMinutes: Double
    @Binding var mileSeconds: Double
    @Binding var energy: Energy
    let estimatedCadence: Int
    var focusedField: FocusState<ProfileField?>.Binding
    @Binding var selectedProvider: MusicProvider?
    @Binding var spotifyClientID: String
    @Binding var bpmLookupAPIKey: String
    let spotifyLibraryScope: SpotifyLibraryScope
    let setSpotifyLibraryScope: (SpotifyLibraryScope) -> Void
    @ObservedObject var spotify: SpotifyService

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    profileSummary
                    spotifySection
                    measurements
                    pace
                    preferences
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Profile")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        focusedField.wrappedValue = nil
                    }
                }
            }
        }
    }

    private var spotifySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Spotify")
                    .font(.headline)

                Spacer()

                if spotify.isConnected {
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }

            TextField("Spotify Client ID", text: $spotifyClientID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused(focusedField, equals: .spotifyClientID)
                .font(.subheadline.monospaced())
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextField("GetSongBPM API Key", text: $bpmLookupAPIKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused(focusedField, equals: .bpmLookupAPIKey)
                .font(.subheadline.monospaced())
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                Text("Music source")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Music source", selection: Binding(
                    get: { spotifyLibraryScope },
                    set: { setSpotifyLibraryScope($0) }
                )) {
                    ForEach(SpotifyLibraryScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.segmented)

                Text(spotifyLibraryScope.helperText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                selectedProvider = .spotify
                Task {
                    await spotify.connect(clientID: spotifyClientID, bpmLookupAPIKey: bpmLookupAPIKey, libraryScope: spotifyLibraryScope)
                }
            } label: {
                Label(spotify.isLoading ? "Connecting..." : "Connect Spotify", systemImage: "dot.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(spotify.isLoading || spotifyClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if !spotify.statusMessage.isEmpty {
                Text(spotify.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            AttributionLink()
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var profileSummary: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text("Estimated cadence")
                    .font(.headline)
                Text("\(estimatedCadence) spm")
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }

            Spacer()

            Image(systemName: "figure.run.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(.green)
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var measurements: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Body")
                .font(.headline)

            HStack(spacing: 12) {
                NumberInput(title: "Height", value: $heightInches, suffix: "in", field: .height, focusedField: focusedField)
                NumberInput(title: "Weight", value: $weightPounds, suffix: "lb", field: .weight, focusedField: focusedField)
            }
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var pace: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Mile time")
                .font(.headline)

            HStack(spacing: 12) {
                NumberInput(title: "Minutes", value: $mileMinutes, suffix: "min", field: .minutes, focusedField: focusedField)
                NumberInput(title: "Seconds", value: $mileSeconds, suffix: "sec", field: .seconds, focusedField: focusedField)
            }
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Music energy")
                .font(.headline)

            Picker("Music energy", selection: $energy) {
                ForEach(Energy.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct AttributionLink: View {
    var body: some View {
        Link(destination: URL(string: "https://getsongbpm.com")!) {
            Text("BPM data from GetSongBPM.com")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .underline()
        }
        .accessibilityLabel("BPM data from GetSongBPM dot com")
    }
}

private struct MetricTile: View {
    let title: String
    let value: String
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.headline)
                .foregroundStyle(.green)

            Text(value)
                .font(.title3.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct ProviderButton: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.title2)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 78)
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .green : .primary)
    }
}

private struct SongRow: View {
    let song: Song
    let targetBPM: Int

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(song.energy.color)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.subheadline.weight(.semibold))
                Text(song.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if song.bpm == nil {
                Link(destination: song.bpmSearchURL) {
                    Image(systemName: "magnifyingglass")
                        .font(.headline)
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Search BPM online")
            } else {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(song.bpmText)
                        .font(.headline.monospacedDigit())
                    Text(song.matchText(for: targetBPM))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct NumberInput: View {
    let title: String
    @Binding var value: Double
    let suffix: String
    let field: ProfileField
    var focusedField: FocusState<ProfileField?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                TextField(title, value: $value, format: .number.precision(.fractionLength(0...1)))
                    .keyboardType(.decimalPad)
                    .focused(focusedField, equals: field)
                    .font(.headline.monospacedDigit())

                Text(suffix)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

private enum ProfileField: Hashable {
    case height
    case weight
    case minutes
    case seconds
    case spotifyClientID
    case bpmLookupAPIKey
}

private enum MusicProvider {
    case spotify
    case appleMusic
}

enum SpotifyLibraryScope: String, CaseIterable, Identifiable {
    case likedOnly = "Liked"
    case likedAndPlaylists = "Liked + Playlists"

    var id: String { rawValue }

    var includesPlaylists: Bool {
        self == .likedAndPlaylists
    }

    var statusName: String {
        switch self {
        case .likedOnly:
            "liked songs"
        case .likedAndPlaylists:
            "liked songs and playlists"
        }
    }

    var helperText: String {
        switch self {
        case .likedOnly:
            "Fastest scan. Uses saved Spotify songs."
        case .likedAndPlaylists:
            "Best matching pool. Scans saved songs and playlist tracks."
        }
    }
}

enum Energy: String, CaseIterable, Identifiable {
    case steady = "Steady"
    case lift = "Lift"
    case sprint = "Sprint"

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .steady:
            .blue
        case .lift:
            .green
        case .sprint:
            .orange
        }
    }
}

struct Song: Identifiable {
    let id: String
    let title: String
    let artist: String
    let bpm: Int?
    let energy: Energy

    init(id: String = UUID().uuidString, title: String, artist: String, bpm: Int?, energy: Energy) {
        self.id = id
        self.title = title
        self.artist = artist
        self.bpm = bpm
        self.energy = energy
    }

    var bpmText: String {
        guard let bpm else { return "--" }
        return "\(bpm)"
    }

    var bpmSearchURL: URL {
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: "\(title) \(artist) BPM")
        ]
        return components.url!
    }

    func score(for targetBPM: Int) -> Int {
        guard !matchCandidates.isEmpty else { return Int.max - 1 }
        return matchCandidates
            .map { abs($0 - targetBPM) }
            .min() ?? Int.max - 1
    }

    func matchText(for targetBPM: Int) -> String {
        let score = score(for: targetBPM)
        guard score < Int.max - 1 else { return energy.rawValue }
        return score == 0 ? "Exact" : "\(score) off"
    }

    private var matchCandidates: [Int] {
        guard let bpm else { return [] }
        return [bpm, bpm * 2, Int((Double(bpm) / 2.0).rounded())]
    }

    var spotifyURI: String {
        "spotify:track:\(id)"
    }

    static let sample = [
        Song(title: "Blinding Lights", artist: "The Weeknd", bpm: 171, energy: .sprint),
        Song(title: "Take On Me", artist: "a-ha", bpm: 169, energy: .sprint),
        Song(title: "Dog Days Are Over", artist: "Florence + The Machine", bpm: 150, energy: .lift),
        Song(title: "Mr. Brightside", artist: "The Killers", bpm: 148, energy: .lift),
        Song(title: "Can't Hold Us", artist: "Macklemore & Ryan Lewis", bpm: 146, energy: .lift),
        Song(title: "Shut Up and Dance", artist: "WALK THE MOON", bpm: 128, energy: .lift),
        Song(title: "Levels", artist: "Avicii", bpm: 126, energy: .lift),
        Song(title: "Levitating", artist: "Dua Lipa", bpm: 103, energy: .steady),
        Song(title: "Midnight City", artist: "M83", bpm: 105, energy: .steady),
        Song(title: "Good as Hell", artist: "Lizzo", bpm: 96, energy: .steady)
    ]
}

private func formattedTime(_ seconds: Int) -> String {
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    let seconds = seconds % 60

    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }

    return String(format: "%d:%02d", minutes, seconds)
}

private func formattedPace(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d /mi", total / 60, total % 60)
}
