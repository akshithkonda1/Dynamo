import AppKit
import SwiftUI

/// How snappy transport button presses and track-swap animations feel.
/// Purely a motion/UI setting — never touches polling cadence or the
/// AppleScript queue, so picking "Instant" can't overload anything.
enum MediaPlaybackFeel: String, CaseIterable, Identifiable {
    case instant
    case snappy
    case relaxed

    static let storageKey = "dynamo.media.playbackFeel"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .instant: return "Instant"
        case .snappy: return "Snappy (Default)"
        case .relaxed: return "Relaxed"
        }
    }

    var subtitle: String {
        switch self {
        case .instant: return "Near-zero settle time — taps register as fast as the eye can follow. Good if any animation delay feels like lag."
        case .snappy: return "Dynamo's tuned default — quick but still feels like real motion."
        case .relaxed: return "Slower, calmer settle — eases each press instead of snapping."
        }
    }

    /// Multiplies the spring `response` (settle time) used by transport
    /// button presses and the play/pause icon swap. Clamped well above zero
    /// so SwiftUI always has a real, finite spring to animate — a literal
    /// 0-duration spring can pop/flicker instead of looking "instant."
    var responseScale: Double {
        switch self {
        case .instant: return 0.35
        case .snappy: return 1.0
        case .relaxed: return 2.4
        }
    }
}

/// Media controls widget. Talks only to `NowPlayingProvider` — never to a
/// concrete data source. Swapping mock ↔ real happens at construction time.
@MainActor
final class MediaControlsPlugin: ObservableObject, NotchWidgetPlugin, NotchAmbientProviding, NotchSneakPeekProviding, PlayerAppOpening, WidgetSettingsProviding {
    let id = "media"
    let displayName = "Media"
    let systemImage = "music.note"

    private static let motionArtworkKey = "dynamo.media.motionArtwork"

    var expandedContentHeight: CGFloat { NotchTheme.expandedContentBase }

    @Published private(set) var info: NowPlayingInfo = .empty
    @Published private(set) var playlists: [String] = []
    @Published var showPlaylistPicker = false
    @Published private(set) var isTrackLiked: Bool = false
    @Published private(set) var isLikeLoading: Bool = false
    /// When false, Apple Music covers stay static (no Album Motion).
    @Published var motionArtworkEnabled: Bool {
        didSet { UserDefaults.standard.set(motionArtworkEnabled, forKey: Self.motionArtworkKey) }
    }
    var onSneakPeek: ((NotchSneakPeek) -> Void)?

    private let provider: NowPlayingProvider
    private var lastTrackKey: String
    /// Suppress only the first synthetic update after launch (not real skips).
    private var suppressNextPeek = true
    /// After next/previous, poll briefly until the track key changes.
    private var skipProbeWorkItems: [DispatchWorkItem] = []
    /// After a play/pause tap, poll briefly to confirm (or correct) the
    /// optimistic flip below.
    private var playProbeWorkItems: [DispatchWorkItem] = []

    init(provider: NowPlayingProvider? = nil) {
        if UserDefaults.standard.object(forKey: Self.motionArtworkKey) == nil {
            motionArtworkEnabled = true
        } else {
            motionArtworkEnabled = UserDefaults.standard.bool(forKey: Self.motionArtworkKey)
        }
        let resolved = provider ?? MockNowPlayingProvider()
        self.provider = resolved
        self.info = resolved.current
        self.lastTrackKey = Self.trackKey(resolved.current)
        resolved.onChange = { [weak self] newValue in
            self?.handleInfoChange(newValue)
        }
    }

    func start() {
        suppressNextPeek = true
        provider.start()
        info = provider.current
        lastTrackKey = Self.trackKey(info)
        MediaPeekPulse.shared.sync(from: info)
        refreshPlaylists()
        if #available(macOS 12.0, *) {
            Task { await MusicKitBridge.shared.syncFromSystem() }
        }
    }

    func stop() {
        cancelSkipProbe()
        cancelPlayProbe()
        provider.stop()
    }

    private func handleInfoChange(_ newValue: NowPlayingInfo) {
        let previous = info
        info = newValue
        MediaPeekPulse.shared.sync(from: newValue)

        let key = Self.trackKey(newValue)
        let previousKey = lastTrackKey
        let isNewTrack = key != previousKey

        // Always remember the latest identity so skip-probes compare correctly.
        lastTrackKey = key

        // First post-launch snapshot only — never suppress a real track change after that.
        if suppressNextPeek {
            suppressNextPeek = false
            // If launch already has a playing track, don't peek until the user skips.
            return
        }

        guard !newValue.title.isEmpty,
              newValue.title != NowPlayingInfo.empty.title
        else { return }

        if isNewTrack {
            // Reset like state; check library async once MusicKit catalog ID arrives.
            isTrackLiked = false
            if let catalogID = newValue.musicKitCatalogID, #available(macOS 12.0, *) {
                Task { @MainActor in
                    self.isTrackLiked = await MusicKitBridge.shared.isInLibrary(catalogID: catalogID)
                }
            }
            // Forward *or* backward skip, auto-advance, playlist jump — always peek.
            presentTrackPeek(newValue)
            return
        }

        // Same track: only refresh peek when cover art arrives after the title did.
        let artArrived = previous.artworkData == nil && newValue.artworkData != nil
        if artArrived {
            presentTrackPeek(newValue)
        }
    }

    private func presentTrackPeek(_ info: NowPlayingInfo) {
        let subtitle: String
        if !info.artist.isEmpty, !info.album.isEmpty {
            subtitle = "\(info.artist) · \(info.album)"
        } else if !info.artist.isEmpty {
            subtitle = info.artist
        } else {
            subtitle = info.album
        }
        onSneakPeek?(NotchSneakPeek(
            systemImage: "music.note",
            title: info.title,
            subtitle: subtitle,
            urgency: .normal,
            artworkData: info.artworkData,
            detail: info.playlistName ?? "",
            style: .media,
            category: "media"
        ))
    }

    private static func trackKey(_ info: NowPlayingInfo) -> String {
        // Include playlist when known so “same song, different context” still peeks.
        "\(info.title)\u{1}\(info.artist)\u{1}\(info.album)\u{1}\(info.playlistName ?? "")"
    }

    func expandedView() -> AnyView {
        AnyView(ExpandedMediaView(plugin: self))
    }

    func settingsView() -> AnyView {
        AnyView(MediaControlsSettingsView(plugin: self))
    }

    /// Flips the icon immediately (optimistic) so the tap feels instant
    /// regardless of how long Music/Spotify/MediaRemote actually takes to
    /// confirm, then verifies — and self-corrects — with a fast probe.
    func togglePlayPause() {
        let expected = !info.isPlaying
        info.isPlaying = expected
        provider.togglePlayPause()
        probePlayState(expected: expected)
    }

    func nextTrack() {
        provider.nextTrack()
        // MediaRemote/AppleScript often lag; actively probe for the new track.
        probeForTrackChange(reason: "next")
    }

    func previousTrack() {
        provider.previousTrack()
        probeForTrackChange(reason: "previous")
    }

    /// After skip, re-check now-playing a few times so peek always fires
    /// even if the provider’s first onChange is delayed or empty.
    private func probeForTrackChange(reason: String) {
        cancelSkipProbe()
        let baseline = lastTrackKey
        // Staggered probes — front-loaded so skip feels instant.
        let delays: [TimeInterval] = [0.06, 0.16, 0.32, 0.55, 0.9, 1.4]
        for delay in delays {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // Provider may have already pushed onChange; if not, force a path
                // through handleInfoChange with whatever is current now.
                let current = self.provider.current
                let key = Self.trackKey(current)
                if key != baseline, !current.title.isEmpty,
                   current.title != NowPlayingInfo.empty.title {
                    self.handleInfoChange(current)
                    self.cancelSkipProbe()
                } else if key == baseline {
                    // Nudge: re-assign onChange path with same object if fields updated
                    // (e.g. title filled in after empty).
                    self.handleInfoChange(current)
                }
            }
            skipProbeWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelSkipProbe() {
        for item in skipProbeWorkItems { item.cancel() }
        skipProbeWorkItems.removeAll()
    }

    /// Confirms the optimistic play/pause flip against reality, fast.
    /// Unlike the skip probe above, this only ever touches `info` once the
    /// real state actually matches what we expect (or, on the very last
    /// tick, accepts whatever is real) — never on every tick — so it can't
    /// stomp the instant flip back to stale state while Music/Spotify is
    /// still catching up.
    private func probePlayState(expected: Bool) {
        cancelPlayProbe()
        let delays: [TimeInterval] = [0.05, 0.12, 0.25, 0.45, 0.75, 1.2]
        for (index, delay) in delays.enumerated() {
            let isLastTick = index == delays.count - 1
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let current = self.provider.current
                if current.isPlaying == expected {
                    self.handleInfoChange(current)
                    self.cancelPlayProbe()
                } else if isLastTick {
                    // Command didn't take (e.g. nothing was actually playing) —
                    // trust reality over the optimistic guess.
                    self.handleInfoChange(current)
                }
            }
            playProbeWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelPlayProbe() {
        for item in playProbeWorkItems { item.cancel() }
        playProbeWorkItems.removeAll()
    }

    /// Open Music / Spotify and reveal the current track / playlist context.
    func openConnectedApp() {
        provider.openConnectedApp()
    }

    /// Tray re-tap → jump to the connected player app.
    func openPlayerApp() {
        openConnectedApp()
    }

    func refreshPlaylists() {
        playlists = provider.availablePlaylists()
    }

    func playPlaylist(_ name: String) {
        provider.playPlaylist(named: name)
        showPlaylistPicker = false
    }

    func seek(to elapsed: TimeInterval) {
        provider.seek(to: elapsed)
    }

    func toggleShuffle() { provider.toggleShuffle() }
    func toggleRepeat() { provider.toggleRepeat() }

    func toggleLike() {
        guard let catalogID = info.musicKitCatalogID else { return }
        guard #available(macOS 12.0, *) else { return }
        isLikeLoading = true
        Task { @MainActor in
            let liked = await MusicKitBridge.shared.toggleLike(catalogID: catalogID)
            isTrackLiked = liked
            isLikeLoading = false
        }
    }

    // MARK: - NotchAmbientProviding

    var isAmbientActive: Bool { info.isPlaying }
    var ambientPriority: Int { 100 }
    func ambientView() -> AnyView { AnyView(AmbientMediaView(plugin: self)) }
}

// MARK: - Ambient (collapsed)

private struct AmbientMediaView: View {
    @ObservedObject var plugin: MediaControlsPlugin
    @ObservedObject private var meeting = MeetingMode.shared
    @ObservedObject private var pulse = MediaPeekPulse.shared

    private var dimmed: Bool { meeting.shouldDimMediaAmbient() }

    var body: some View {
        HStack(spacing: 7) {
            artThumb
                .onTapGesture { plugin.openConnectedApp() }
                .help("Open \(playerLabel)")
            VStack(alignment: .leading, spacing: 0) {
                if !plugin.info.title.isEmpty, plugin.info.title != NowPlayingInfo.empty.title {
                    Text(plugin.info.title)
                        .font(NotchTheme.micro.weight(.semibold))
                        .foregroundStyle(NotchTheme.textPrimary)
                        .lineLimit(1)
                }
                if !plugin.info.artist.isEmpty {
                    Text(plugin.info.artist)
                        .font(NotchTheme.micro)
                        .foregroundStyle(NotchTheme.textTertiary)
                        .lineLimit(1)
                }
                if let remainingLabel {
                    Text(remainingLabel)
                        .font(NotchTheme.micro.monospacedDigit())
                        .foregroundStyle(NotchTheme.textQuaternary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 128, alignment: .leading)
            Spacer(minLength: 0)
            if !dimmed {
                MusicBarsView(
                    isPlaying: plugin.info.isPlaying,
                    barCount: 5,
                    maxHeight: 14,
                    color: pulse.palette.primary.mixed(with: pulse.palette.accent, t: 0.45)
                        .boosted(saturation: 1.4).color.opacity(0.95)
                )
                    .fixedSize()
                if let dev = AudioOutputController.shared.devices.first(where: { $0.id == AudioOutputController.shared.selectedID }),
                   !dev.name.localizedCaseInsensitiveContains("built-in"),
                   !dev.name.localizedCaseInsensitiveContains("speakers") {
                    Text(dev.name)
                        .font(.system(size: 7.5))
                        .foregroundStyle(NotchTheme.textQuaternary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, NotchTheme.ambientInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(dimmed ? 0.42 : 1)
    }

    private var remainingLabel: String? {
        let info = plugin.info
        guard info.duration > 1, info.elapsed >= 0 else { return nil }
        let left = max(0, Int((info.duration - info.elapsed).rounded()))
        let m = left / 60
        let s = left % 60
        return String(format: "-%d:%02d", m, s)
    }

    private var playerLabel: String {
        switch plugin.info.sourceApp {
        case .spotify: return "Spotify"
        case .music, .other, .none: return "Music"
        }
    }

    @ViewBuilder
    private var artThumb: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let duration = plugin.info.duration
        let elapsed = plugin.info.elapsed
        let showRing = duration > 1 && elapsed >= 0
        let fraction = showRing ? min(1, max(0, elapsed / duration)) : 0

        ZStack {
            if showRing {
                let ringColor = pulse.palette.primary.color
                Circle()
                    .stroke(ringColor.opacity(0.18), lineWidth: 1.5)
                    .frame(width: 22, height: 22)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(ringColor.opacity(0.80),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: 22, height: 22)
                    .rotationEffect(.degrees(-90))
            }
            if let data = plugin.info.artworkData, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(1, contentMode: .fill)
                    .frame(width: 18, height: 18)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                    .contentShape(shape)
            } else {
                shape
                    .fill(NotchTheme.chipFill)
                    .frame(width: 18, height: 18)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(NotchTheme.textSecondary)
                    )
                    .contentShape(shape)
            }
        }
        .frame(width: 22, height: 22)
    }
}

// MARK: - Expanded

private struct ExpandedMediaView: View {
    @ObservedObject var plugin: MediaControlsPlugin
    @ObservedObject private var volume = SystemVolumeController.shared
    @ObservedObject private var amplify = MediaAmplifyController.shared
    @ObservedObject private var focus = FocusController.shared
    @ObservedObject private var permissions = PermissionsStore.shared
    @ObservedObject private var musicKit = MusicKitBridge.shared
    /// Local scrub value while the user is dragging the timeline.
    @State private var scrubElapsed: Double?
    @State private var displayElapsed: Double = 0
    @State private var lastTick: Date = .now
    private var hasTrack: Bool {
        let title = plugin.info.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return plugin.info.isPlaying
            || (!title.isEmpty && title != NowPlayingInfo.empty.title)
            || !plugin.info.artist.isEmpty
            || !plugin.info.album.isEmpty
    }

    private var effectiveElapsed: Double {
        if let scrubElapsed { return scrubElapsed }
        return displayElapsed
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width > 40 ? geo.size.width : NotchGeometry.expandedWidthFallback
            let metrics = NotchWidgetCardLayout.mediaMetrics(width: width)
            // One plate: art left, copy + progress + centered transport.
            VStack(alignment: .leading, spacing: 8) {
                mediaAccessBanner
                HStack(alignment: .center, spacing: NotchTheme.spaceMD) {
                    artwork(size: metrics.artSize)
                        .notchAppear()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                if hasTrack {
                                    MarqueeText(
                                        text: plugin.info.title,
                                        font: .system(size: metrics.titleSize, weight: .semibold),
                                        foreground: NotchTheme.textPrimary,
                                        speed: 32
                                    )
                                    .frame(height: 22)
                                    .onTapGesture { plugin.openConnectedApp() }
                                    MarqueeText(
                                        text: subtitle,
                                        font: NotchTheme.caption,
                                        foreground: NotchTheme.textSecondary,
                                        speed: 28
                                    )
                                    .frame(height: 16)
                                } else {
                                    Text("Play a song in Music")
                                        .font(NotchTheme.body.weight(.semibold))
                                        .foregroundStyle(NotchTheme.textPrimary)
                                    Text("Title, artist, and skip land here. Allow access below if this stays empty.")
                                        .font(NotchTheme.micro)
                                        .foregroundStyle(NotchTheme.textTertiary)
                                }
                            }
                            Spacer(minLength: 0)
                            appBadge
                        }

                        if hasTrack {
                            timelineBar
                        }

                        transportRow(
                            playDiameter: metrics.playDiameter,
                            sideDiameter: metrics.sideDiameter,
                            auxDiameter: metrics.auxDiameter
                        )
                        compactVolumeRow
                    }
                    .notchAppear(delay: 0.04)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear {
            plugin.refreshPlaylists()
            SystemVolumeController.shared.start()
            SystemVolumeController.shared.refreshFromSystem()
            AudioOutputController.shared.refresh()
            if permissions.isGranted(.automationMusic) || permissions.isGranted(.automationSpotify) {
                AppleScriptMedia.shared.refreshInBackground()
            }
            Task { await MusicKitBridge.shared.syncFromSystem() }
            displayElapsed = plugin.info.elapsed
            lastTick = .now
        }
        .onChange(of: plugin.info.elapsed) { newValue in
            // Don't yank the knob while the user is scrubbing.
            guard scrubElapsed == nil else { return }
            // Accept remote updates that jump more than a small delta (seek / new track).
            if abs(newValue - displayElapsed) > 1.25 || !plugin.info.isPlaying {
                displayElapsed = newValue
            }
            lastTick = .now
        }
        .onChange(of: plugin.info.title) { _ in
            displayElapsed = plugin.info.elapsed
            scrubElapsed = nil
            lastTick = .now
        }
        // ~4 Hz scrubber for instantaneous progress without 60 Hz main-thread cost.
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { now in
            guard scrubElapsed == nil, plugin.info.isPlaying, plugin.info.duration > 0 else {
                lastTick = now
                return
            }
            let dt = now.timeIntervalSince(lastTick)
            lastTick = now
            let next = min(plugin.info.duration, displayElapsed + dt)
            displayElapsed = next
        }
    }

    @ViewBuilder
    private var mediaAccessBanner: some View {
        let needMusicKit = !musicKit.isAuthorized
        let needMusicApp = permissions.status(for: .automationMusic) != .granted
        if needMusicKit || needMusicApp {
            HStack(spacing: 8) {
                if needMusicKit {
                    Button("Allow Apple Music") {
                        Task { await permissions.requestAccess(.musicKit) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                if needMusicApp {
                    Button("Allow Music app") {
                        Task { await permissions.requestAccess(.automationMusic) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
    }

    private var playerAppName: String {
        switch plugin.info.sourceApp {
        case .spotify: return "Spotify"
        case .music, .other, .none: return "Music"
        }
    }

    private var subtitle: String {
        if hasTrack {
            return NotchWidgetCardLayout.mediaSubtitle(artist: plugin.info.artist, album: plugin.info.album)
        }
        return "Play something and it'll show up here."
    }

    /// Small player badge — top-right of the spec card.
    private var appBadge: some View {
        Image(systemName: playerAppName == "Spotify" ? "music.note.list" : "music.note.house")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(NotchTheme.textSecondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(NotchTheme.chipFill))
            .contentShape(Circle())
            .onTapGesture { plugin.openConnectedApp() }
            .help("Open \(playerAppName)")
            .accessibilityLabel("Open \(playerAppName)")
    }

    /// Scrubbable playback position — album-accent tint (purposeful, not chrome).
    private var timelineBar: some View {
        let duration = max(plugin.info.duration, 0)
        let canSeek = duration > 0.5 && hasTrack
        let accent = MediaPeekPulse.shared.palette.accent.boosted(saturation: 1.35).color
        return VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: {
                        canSeek ? min(effectiveElapsed, duration) : 0
                    },
                    set: { newValue in
                        scrubElapsed = newValue
                        displayElapsed = newValue
                    }
                ),
                in: 0...max(duration, 0.001),
                onEditingChanged: { editing in
                    if editing {
                        scrubElapsed = effectiveElapsed
                    } else if let value = scrubElapsed {
                        plugin.seek(to: value)
                        displayElapsed = value
                        scrubElapsed = nil
                        lastTick = .now
                    }
                }
            )
            .controlSize(.mini)
            .disabled(!canSeek)
            .opacity(canSeek ? 1 : 0.35)
            .tint(accent.opacity(0.9))
            .animation(NotchTheme.contentSpring, value: MediaPeekPulse.shared.trackKey)

            HStack {
                Text(NotchWidgetCardLayout.formatTime(effectiveElapsed))
                    .font(NotchTheme.micro.monospacedDigit())
                    .foregroundStyle(NotchTheme.textTertiary)
                Spacer(minLength: 0)
                Text(NotchWidgetCardLayout.remainingLabel(elapsed: effectiveElapsed, duration: duration))
                    .font(NotchTheme.micro.monospacedDigit())
                    .foregroundStyle(NotchTheme.textQuaternary)
            }
        }
    }

    /// Amplify icon button — **green glow when on**, **red glow when off**.
    /// Always clickable (Meeting only *auto-pauses* Amplify; user can re-enable).
    /// Uses transport button style so first click fires on the nonactivating notch panel.
    private var amplifyIconButton: some View {
        let on = amplify.isEnabled
        let inMeeting = focus.isMeetingActive
        let green = Color(red: 0.18, green: 0.95, blue: 0.45)
        let red = Color(red: 1.0, green: 0.28, blue: 0.32)
        let glow = on ? green : red
        return Button {
            // Always allow explicit toggle — Meeting Mode only auto-offs on *enter*.
            amplify.toggle()
        } label: {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(glow)
                .symbolRenderingMode(.hierarchical)
                .shadow(color: glow.opacity(0.95), radius: on ? 7 : 5)
                .shadow(color: glow.opacity(0.45), radius: on ? 12 : 8)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(AmplifyToggleButtonStyle(on: on, glow: glow))
        .help(
            on
                ? "Amplify \(amplify.profile.title) on — tap to turn off\(inMeeting ? " · Meeting Mode" : "")\(amplify.activePresetName.map { " · \($0)" } ?? "")"
                : (inMeeting
                   ? "Amplify off (auto-paused for Meeting) — tap to turn on"
                   : "Amplify off — tap to turn on")
        )
        .accessibilityLabel(on ? "Amplify \(amplify.profile.title) on" : "Amplify off")
        .accessibilityHint("Toggles local Symphony EQ")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            ForEach(MediaAmplifyProfile.allCases) { profile in
                Button {
                    amplify.profile = profile
                    if !amplify.isEnabled {
                        amplify.isEnabled = true
                    }
                } label: {
                    if amplify.profile == profile {
                        Label("\(profile.title) — \(profile.subtitle)", systemImage: "checkmark")
                    } else {
                        Text("\(profile.title) — \(profile.subtitle)")
                    }
                }
            }
            Divider()
            Button(on ? "Turn Amplify Off" : "Turn Amplify On") {
                amplify.toggle()
            }
            Button("Cycle profile") {
                amplify.cycleProfile()
                if !amplify.isEnabled {
                    amplify.isEnabled = true
                }
            }
        }
        .onChange(of: plugin.info.sourceApp) { newValue in
            // Prefer tapping the active player (Music / Spotify) for Atmos/Spatial feeds.
            switch newValue {
            case .music: amplify.preferredPlayerBundleID = "com.apple.Music"
            case .spotify: amplify.preferredPlayerBundleID = "com.spotify.client"
            default: break
            }
            amplify.reapplyForSource()
        }
        .onChange(of: plugin.info.title) { _ in
            amplify.reapplyForTrack(
                title: plugin.info.title,
                artist: plugin.info.artist,
                album: plugin.info.album,
                genre: plugin.info.genre,
                playlist: plugin.info.playlistName,
                sourceApp: plugin.info.sourceApp
            )
        }
    }

    /// One-line volume on the player card — no second page.
    private var compactVolumeRow: some View {
        HStack(spacing: 8) {
            Button {
                volume.toggleMute()
            } label: {
                Image(systemName: volumeIcon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(NotchTheme.textSecondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(volume.isMuted ? "Unmute" : "Mute")

            Slider(
                value: Binding(
                    get: { Double(volume.isMuted ? 0 : volume.level) },
                    set: { volume.setLevel(Float($0)) }
                ),
                in: 0...1
            )
            .controlSize(.mini)
            .tint(Color.white.opacity(0.9))
            .help("Change Mac system volume")

            Text(volume.isMuted ? "Mute" : "\(volume.percent)%")
                .font(NotchTheme.micro.weight(.semibold).monospacedDigit())
                .foregroundStyle(NotchTheme.textPrimary)
                .frame(minWidth: 32, alignment: .trailing)
            OutputDeviceMenu()
        }
    }

    private var volumeIcon: String {
        if volume.isMuted || volume.level <= 0.001 { return "speaker.slash.fill" }
        if volume.level < 0.33 { return "speaker.wave.1.fill" }
        if volume.level < 0.66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    @ViewBuilder
    private var playlistRow: some View {
        if hasTrack || !plugin.playlists.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NotchTheme.textQuaternary)
                MarqueeText(
                    text: plugin.info.playlistName ?? "No playlist",
                    font: NotchTheme.micro,
                    foreground: NotchTheme.textTertiary,
                    speed: 24
                )
                .frame(height: 14)
                Spacer(minLength: 0)
                if !plugin.playlists.isEmpty {
                    Menu {
                        ForEach(plugin.playlists, id: \.self) { name in
                            Button(name) { plugin.playPlaylist(name) }
                        }
                    } label: {
                        Text("Switch")
                            .font(NotchTheme.micro.weight(.semibold))
                            .foregroundStyle(NotchTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(NotchTheme.chipFill))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Play a different Music playlist")
                }
            }
            .onTapGesture {
                plugin.openConnectedApp()
            }
        }
    }

    @ViewBuilder
    private func artwork(size: CGFloat) -> some View {
        AlbumCoverHost(
            plugin: plugin,
            size: size,
            playerAppName: playerAppName
        )
    }

    // transport helpers continue below

    private func transportRow(
        playDiameter: CGFloat,
        sideDiameter: CGFloat,
        auxDiameter: CGFloat
    ) -> some View {
        let playIcon: CGFloat = playDiameter * 0.38
        let sideIcon: CGFloat = sideDiameter * 0.38
        let auxIcon: CGFloat = auxDiameter * 0.36
        return HStack(spacing: 0) {
            // Centered primary cluster
            HStack(spacing: 8) {
                transportButton(
                    "shuffle",
                    accessibility: "Shuffle",
                    size: auxIcon,
                    diameter: auxDiameter,
                    role: plugin.info.isShuffling ? .active : .secondary
                ) { plugin.toggleShuffle() }

                transportButton(
                    "backward.fill",
                    accessibility: "Previous",
                    size: sideIcon,
                    diameter: sideDiameter,
                    role: .secondary
                ) { plugin.previousTrack() }

                transportButton(
                    plugin.info.isPlaying ? "pause.fill" : "play.fill",
                    accessibility: plugin.info.isPlaying ? "Pause" : "Play",
                    size: playIcon,
                    diameter: playDiameter,
                    role: .play
                ) { plugin.togglePlayPause() }

                transportButton(
                    "forward.fill",
                    accessibility: "Next",
                    size: sideIcon,
                    diameter: sideDiameter,
                    role: .secondary
                ) { plugin.nextTrack() }

                transportButton(
                    plugin.info.repeatMode == .one ? "repeat.1" : "repeat",
                    accessibility: "Repeat",
                    size: auxIcon,
                    diameter: auxDiameter,
                    role: plugin.info.repeatMode != .none ? .active : .secondary
                ) { plugin.toggleRepeat() }
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 6) {
                amplifyIconButton

                // Like / Add to Library — only when MusicKit has a catalog ID
                Button {
                    plugin.toggleLike()
                } label: {
                    Group {
                        if plugin.isLikeLoading {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Image(systemName: plugin.isTrackLiked ? "heart.fill" : "heart")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(
                                    plugin.isTrackLiked
                                        ? Color(red: 1, green: 0.28, blue: 0.42)
                                        : NotchTheme.textSecondary
                                )
                        }
                    }
                    .frame(width: auxDiameter, height: auxDiameter)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(plugin.isTrackLiked ? 0.12 : 0.06))
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(plugin.info.musicKitCatalogID == nil || plugin.isLikeLoading)
                .opacity(plugin.info.musicKitCatalogID == nil ? 0 : 1)
                .help(plugin.isTrackLiked ? "In Library" : "Add to Library")
            }
        }
        .padding(.vertical, 2)
    }

    private func transportButton(
        _ systemName: String,
        accessibility: String,
        size: CGFloat,
        diameter: CGFloat,
        role: MediaTransportRole = .secondary,
        action: @escaping () -> Void
    ) -> some View {
        // Real `Button` + transport style so first-clicks fire on the nonactivating panel.
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: role == .play ? .bold : .semibold))
                .foregroundStyle(role.foreground)
                .symbolRenderingMode(.hierarchical)
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
        }
        .buttonStyle(MediaTransportButtonStyle(diameter: diameter, role: role))
        .help(accessibility)
        .accessibilityLabel(accessibility)
    }
}

// MARK: - Transport button chrome

private enum MediaTransportRole {
    case play
    case active
    case secondary

    var foreground: Color {
        switch self {
        case .play: return Color.black.opacity(0.88)
        case .active: return NotchTheme.textPrimary
        case .secondary: return NotchTheme.textSecondary
        }
    }
}

/// Amplify on/off chrome — always-visible fill so first-click hits on the nonactivating panel.
private struct AmplifyToggleButtonStyle: ButtonStyle {
    var on: Bool
    var glow: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(glow.opacity(on ? (configuration.isPressed ? 0.28 : 0.20) : (configuration.isPressed ? 0.22 : 0.14)))
                    .overlay(Circle().strokeBorder(glow.opacity(0.40), lineWidth: 0.8))
            )
            .scaleEffect(configuration.isPressed ? 0.88 : 1.0)
            .animation(.spring(response: 0.16, dampingFraction: 0.78), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

/// Media-only control chrome: always-visible fill, stronger play, snappy press.
private struct MediaTransportButtonStyle: ButtonStyle {
    var diameter: CGFloat
    var role: MediaTransportRole
    @AppStorage(MediaPlaybackFeel.storageKey) private var feelRaw = MediaPlaybackFeel.snappy.rawValue

    func makeBody(configuration: Configuration) -> some View {
        let feel = MediaPlaybackFeel(rawValue: feelRaw) ?? .snappy
        configuration.label
            .background(
                Circle()
                    .fill(fillColor(pressed: configuration.isPressed))
                    .overlay(
                        Circle()
                            .strokeBorder(strokeColor, lineWidth: role == .play ? 0 : 0.6)
                    )
                    .shadow(
                        color: role == .play
                            ? Color.white.opacity(0.28)
                            : (role == .active ? Color.white.opacity(0.12) : .clear),
                        radius: role == .play ? 8 : 3,
                        y: role == .play ? 2 : 1
                    )
            )
            .scaleEffect(configuration.isPressed ? 0.90 : 1.0)
            .animation(
                .spring(response: 0.18 * feel.responseScale, dampingFraction: 0.78),
                value: configuration.isPressed
            )
            .contentShape(Circle())
    }

    private func fillColor(pressed: Bool) -> Color {
        switch role {
        case .play:
            return pressed ? Color.white.opacity(0.78) : Color.white.opacity(0.94)
        case .active:
            return pressed ? NotchTheme.chipFillActive : Color.white.opacity(0.16)
        case .secondary:
            return pressed ? Color.white.opacity(0.14) : Color.white.opacity(0.08)
        }
    }

    private var strokeColor: Color {
        switch role {
        case .play: return Color.clear
        case .active: return Color.white.opacity(0.22)
        case .secondary: return Color.white.opacity(0.10)
        }
    }
}

// MARK: - Output device menu

private struct OutputDeviceMenu: View {
    @ObservedObject private var outputs = AudioOutputController.shared

    var body: some View {
        Menu {
            ForEach(outputs.devices) { device in
                Button {
                    outputs.select(id: device.id)
                } label: {
                    HStack {
                        Text(device.name)
                        if device.id == outputs.selectedID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "hifispeaker.fill")
                    .font(.system(size: 9, weight: .semibold))
                Text(currentName)
                    .font(NotchTheme.micro)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(NotchTheme.textQuaternary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .help("Choose audio output")
        .onAppear { outputs.refresh() }
    }

    private var currentName: String {
        if let id = outputs.selectedID,
           let match = outputs.devices.first(where: { $0.id == id }) {
            return match.name
        }
        return SystemVolumeController.shared.deviceName ?? "Output"
    }
}

// MARK: - Settings

private struct MediaControlsSettingsView: View {
    @ObservedObject var plugin: MediaControlsPlugin
    @ObservedObject private var amplify = MediaAmplifyController.shared
    @ObservedObject private var meeting = MeetingMode.shared
    @AppStorage(MediaPlaybackFeel.storageKey) private var playbackFeelRaw = MediaPlaybackFeel.snappy.rawValue

    private var playbackFeel: MediaPlaybackFeel {
        MediaPlaybackFeel(rawValue: playbackFeelRaw) ?? .snappy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Transport feel")
                .font(.subheadline.weight(.semibold))
            Picker("Transport feel", selection: $playbackFeelRaw) {
                ForEach(MediaPlaybackFeel.allCases) { feel in
                    Text(feel.label).tag(feel.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Text(playbackFeel.subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Play, pause, previous, and next always respond the instant you tap — this only tunes how the button's own motion feels while that happens.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Toggle("Amplify (Symphony EQ)", isOn: $amplify.isEnabled)
            Picker("Profile", selection: $amplify.profile) {
                ForEach(MediaAmplifyProfile.allCases) { profile in
                    Text(profile.title).tag(profile)
                }
            }
            .disabled(!amplify.isEnabled)
            Text(amplify.profile.subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Toggle("Animated Apple Music artwork", isOn: $plugin.motionArtworkEnabled)
            Toggle("Dim media ambient in meetings", isOn: $meeting.dimMediaAmbient)
        }
    }
}
