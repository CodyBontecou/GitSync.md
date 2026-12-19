import AVKit
import ImageIO
import SwiftUI
import UIKit

/// Plain-text What's New sheet driven by `CHANGELOG.md` (see `AppReleaseNotes`).
struct WhatsNewSheet: View {
    /// Versions to start with: the unseen ones on launch, or every version from Settings.
    let versions: [ChangelogVersion]
    /// True when `versions` is already the full history (hides "Full changelog").
    var isFullHistory = false
    var appName: String = AppReleaseNotes.appName
    var onContinue: () -> Void

    @AppStorage(WhatsNewMediaPreference.storageKey) private var mediaPreferenceRaw = WhatsNewMediaPreference.authorDefault.rawValue
    @State private var showingFullHistory = false
    @State private var collapsedVersions: Set<String> = []
    /// Per-item overrides from the "Show video" toggles, cleared when the Media switch flips.
    @State private var mediaOverrides: [String: Bool] = [:]

    private var shownVersions: [ChangelogVersion] {
        showingFullHistory ? AppReleaseNotes.allVersions : versions
    }

    private var mediaPreference: WhatsNewMediaPreference {
        WhatsNewMediaPreference(rawValue: mediaPreferenceRaw) ?? .authorDefault
    }

    private var hasMedia: Bool { shownVersions.contains { $0.hasMedia } }

    /// Full history (from Settings, or after "Full changelog"): "GitSync.md" over
    /// "Changelog" with Done, like the other apps' changelog sheets. After an
    /// update: "GitSync.md updated" over "What's new" with Continue.
    private var isFullMode: Bool { isFullHistory || showingFullHistory }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(WhatsNewPalette.rule).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(shownVersions) { version in
                        versionView(version)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("whatsNew.list")
            Rectangle().fill(WhatsNewPalette.rule).frame(height: 1)
            footer
        }
        .background(WhatsNewPalette.background.ignoresSafeArea())
        .presentationDragIndicator(.visible)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("whatsNew.sheet")
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: isFullMode ? appName : String(localized: "\(appName) updated"))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(WhatsNewPalette.secondary)
                    .accessibilityIdentifier("whatsNew.subtitle")
                Text(isFullMode ? String(localized: "Changelog") : String(localized: "What's new"))
                    .font(.system(.title, design: .monospaced, weight: .bold))
                    .foregroundStyle(WhatsNewPalette.text)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("whatsNew.title")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if hasMedia {
                Toggle(isOn: mediaSwitchBinding) {
                    Text(String(localized: "Media"))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(WhatsNewPalette.secondary)
                }
                .toggleStyle(.switch)
                .tint(WhatsNewPalette.accentText)
                .fixedSize()
                .accessibilityLabel(String(localized: "Media"))
                .accessibilityHint(String(localized: "Shows or hides every video and image"))
                .accessibilityIdentifier("whatsNew.mediaSwitch")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 16)
    }

    private var mediaSwitchBinding: Binding<Bool> {
        Binding(
            get: {
                switch mediaPreference {
                case .show: true
                case .hide: false
                case .authorDefault:
                    shownVersions.contains { version in
                        version.sections.contains { $0.entries.contains { $0.media.map { !$0.collapsed } ?? false } }
                    }
                }
            },
            set: { isOn in
                mediaPreferenceRaw = (isOn ? WhatsNewMediaPreference.show : .hide).rawValue
                mediaOverrides = [:]
            }
        )
    }

    // MARK: Versions

    @ViewBuilder
    private func versionView(_ version: ChangelogVersion) -> some View {
        let isOpen = !collapsedVersions.contains(version.version)
        VStack(alignment: .leading, spacing: 14) {
            Button {
                if isOpen {
                    collapsedVersions.insert(version.version)
                } else {
                    collapsedVersions.remove(version.version)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: version.version)
                        .font(.system(.headline, design: .monospaced, weight: .bold))
                        .foregroundStyle(WhatsNewPalette.text)
                    if let date = version.displayDate {
                        Text(verbatim: date)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(WhatsNewPalette.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: isOpen ? "[-]" : "[+]")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(WhatsNewPalette.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(versionAccessibilityLabel(version))
            .accessibilityValue(isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
            .accessibilityHint(isOpen ? String(localized: "Collapse this version") : String(localized: "Expand this version"))
            .accessibilityIdentifier("whatsNew.version.\(version.version)")

            if isOpen {
                ForEach(Array(version.sections.enumerated()), id: \.offset) { sectionIndex, section in
                    sectionView(section, version: version, sectionIndex: sectionIndex)
                }
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private func versionAccessibilityLabel(_ version: ChangelogVersion) -> String {
        if let date = version.displayDate {
            return String(localized: "Version \(version.version), \(date)")
        }
        return String(localized: "Version \(version.version)")
    }

    private func sectionView(_ section: ChangelogSection, version: ChangelogVersion, sectionIndex: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: sectionLabel(section.kind).localizedUppercase)
                .font(.system(.caption, design: .monospaced, weight: .bold))
                .tracking(1)
                .foregroundStyle(WhatsNewPalette.color(for: section.kind))
                .accessibilityLabel(sectionLabel(section.kind))
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(section.entries.enumerated()), id: \.offset) { entryIndex, entry in
                    entryView(entry, key: "\(version.version).\(sectionIndex).\(entryIndex)")
                }
            }
        }
    }

    /// Section headings are app chrome, so they follow the app language; entries stay as written.
    private func sectionLabel(_ kind: ChangelogSection.Kind) -> String {
        switch kind {
        case .added: String(localized: "Added")
        case .changed: String(localized: "Changed")
        case .fixed: String(localized: "Fixed")
        case .removed: String(localized: "Removed")
        case .security: String(localized: "Security")
        case .other(let name): name
        }
    }

    private func mediaToggleLabel(_ media: ChangelogMedia, open: Bool) -> String {
        switch media.type {
        case .video:
            if open { return String(localized: "Hide video") }
            if let duration = media.duration { return String(localized: "Show video · \(duration)") }
            return String(localized: "Show video")
        case .gif:
            return open ? String(localized: "Hide GIF") : String(localized: "Show GIF")
        case .image:
            return open ? String(localized: "Hide image") : String(localized: "Show image")
        }
    }

    private func entryView(_ entry: ChangelogEntry, key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "-")
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(WhatsNewPalette.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: entry.text)
                    .font(.subheadline)
                    .lineSpacing(3)
                    .foregroundStyle(WhatsNewPalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let media = entry.media {
                    mediaView(media, key: key)
                }
            }
        }
    }

    // MARK: Media

    private func isMediaOpen(_ media: ChangelogMedia, key: String) -> Bool {
        if let override = mediaOverrides[key] { return override }
        switch mediaPreference {
        case .show: return true
        case .hide: return false
        case .authorDefault: return !media.collapsed
        }
    }

    @ViewBuilder
    private func mediaView(_ media: ChangelogMedia, key: String) -> some View {
        let open = isMediaOpen(media, key: key)
        let label = mediaToggleLabel(media, open: open)
        Button {
            mediaOverrides[key] = !open
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: open ? "v" : ">")
                    .accessibilityHidden(true)
                Text(verbatim: label)
            }
            .font(.system(.footnote, design: .monospaced, weight: .medium))
            .foregroundStyle(WhatsNewPalette.accentText)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(open ? String(localized: "Expanded") : String(localized: "Collapsed"))
        .accessibilityIdentifier("whatsNew.mediaToggle.\(key)")

        if open {
            WhatsNewMediaBox(media: media)
                .accessibilityIdentifier("whatsNew.media.\(key)")
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 6) {
            Button(action: onContinue) {
                Text(isFullMode ? String(localized: "Done") : String(localized: "Continue"))
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(WhatsNewPalette.accentFill)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("whatsNew.continue")

            // Hidden when the sheet already lists every version.
            if !isFullMode && versions.count < AppReleaseNotes.allVersions.count {
                Button {
                    collapsedVersions = []
                    showingFullHistory = true
                } label: {
                    Text(String(localized: "Full changelog"))
                        .font(.subheadline)
                        .foregroundStyle(WhatsNewPalette.accentText)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("whatsNew.fullChangelog")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

// MARK: - Preferences and palette

/// The viewer's Media switch. Unset follows each entry's author default
/// (`collapsed` flag); once flipped it overrides every item.
enum WhatsNewMediaPreference: String {
    case authorDefault = ""
    case show
    case hide

    static let storageKey = "whatsNew.mediaPreference"
}

enum WhatsNewPalette {
    static let background = Tide.card
    static let text = Tide.ink
    static let secondary = Tide.inkMid
    static let rule = Tide.line
    static let mediaWell = Tide.well
    /// App accent (Tide "behind" blue, `Color.brutalAccent`). Its dark variant
    /// (#7C95FF) is the lighter tint, so accent text keeps 4.5:1 on the dark sheet.
    static let accentText = Color.brutalAccent
    /// Button fill keeps the full-strength accent in both modes so white text stays legible.
    static let accentFill = Color(hex: 0x2D5BFF)
    static let fixed = Color(light: Color(hex: 0xB4500A), dark: Color(hex: 0xF0A35E))

    static func color(for kind: ChangelogSection.Kind) -> Color {
        switch kind {
        case .added: accentText
        case .fixed: fixed
        default: secondary
        }
    }
}

// MARK: - Media box

private struct WhatsNewMediaBox: View {
    let media: ChangelogMedia

    private var url: URL? { AppReleaseNotes.mediaURL(for: media.path) }
    private var aspect: Double { media.aspect ?? defaultAspect }
    private var defaultAspect: Double {
        if media.type == .image, let url, let image = UIImage(contentsOfFile: url.path), image.size.height > 0 {
            return image.size.width / image.size.height
        }
        return 16.0 / 9.0
    }

    private var badge: String {
        if media.type == .video, let duration = media.duration { return "VIDEO \(duration)" }
        return media.type.badge
    }

    var body: some View {
        // Spans the text column; only a tall (portrait) item is narrower, so it stays within 300pt high.
        let width = 300 * aspect
        content
            .frame(maxWidth: width)
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxHeight: 300)
            .background(WhatsNewPalette.mediaWell)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(WhatsNewPalette.rule, lineWidth: 1)
            )
            .overlay(alignment: .topLeading) {
                Text(verbatim: badge)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .tracking(0.4)
                    .foregroundStyle(WhatsNewPalette.background)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(WhatsNewPalette.text))
                    .padding(8)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            .padding(.top, 4)
            .padding(.bottom, 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(media.alt)
    }

    @ViewBuilder
    private var content: some View {
        if let url {
            switch media.type {
            case .video:
                if url.pathExtension.lowercased() == "gif" {
                    AnimatedGIFView(url: url)
                } else {
                    InlineVideoPlayer(url: url, alt: media.alt)
                }
            case .gif:
                if url.pathExtension.lowercased() == "gif" {
                    AnimatedGIFView(url: url)
                } else {
                    LoopingVideoView(url: url, alt: media.alt)
                }
            case .image:
                if let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(media.alt)
                } else {
                    missing
                }
            }
        } else {
            missing
        }
    }

    private var missing: some View {
        Text(verbatim: media.alt)
            .font(.caption)
            .foregroundStyle(WhatsNewPalette.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

/// Play control over a video frame: a dark translucent disc with a white glyph in
/// both modes, so it reads over light and dark frames alike.
private struct WhatsNewPlayGlyph: View {
    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.55)).frame(width: 52, height: 52)
            Image(systemName: "play.fill")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
                .offset(x: 2)
        }
    }
}

/// Inline video with a play control. Starts muted and paused; the first tap
/// plays it with sound, then the system controls take over.
private struct InlineVideoPlayer: View {
    let url: URL
    let alt: String
    @State private var player: AVPlayer?
    @State private var started = false

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            }
            if !started {
                Button {
                    guard let player else { return }
                    player.isMuted = false
                    player.seek(to: .zero)
                    player.play()
                    started = true
                } label: {
                    WhatsNewPlayGlyph()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Play video: \(alt)"))
                .accessibilityIdentifier("whatsNew.playVideo")
            }
        }
        .onAppear {
            if player == nil {
                let newPlayer = AVPlayer(url: url)
                newPlayer.isMuted = true
                newPlayer.preventsDisplaySleepDuringVideoPlayback = false
                player = newPlayer
            }
        }
        .onDisappear { player?.pause() }
    }
}

/// A short muted clip shown like a GIF: loops on its own unless Reduce Motion
/// is on, in which case it waits for a tap on the play control.
private struct LoopingVideoView: View {
    let url: URL
    let alt: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPlaying = false

    var body: some View {
        ZStack {
            LoopingPlayerLayerView(url: url, isPlaying: isPlaying)
            if !isPlaying {
                Button { isPlaying = true } label: {
                    WhatsNewPlayGlyph()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Play: \(alt)"))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if isPlaying { isPlaying = false } }
        .onAppear { isPlaying = !reduceMotion }
    }
}

private struct LoopingPlayerLayerView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var looper: AVPlayerLooper?
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if isPlaying { view.playerLayer.player?.play() } else { view.playerLayer.player?.pause() }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.playerLayer.player?.pause()
    }
}

/// A real `.gif`, animated with UIKit; the first frame only under Reduce Motion.
private struct AnimatedGIFView: UIViewRepresentable {
    let url: URL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.image = Self.image(at: url, animated: !reduceMotion)
    }

    private static func image(at url: URL, animated: Bool) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        if !animated || count == 1 {
            return CGImageSourceCreateImageAtIndex(source, 0, nil).map { UIImage(cgImage: $0) }
        }
        var frames: [UIImage] = []
        var duration: Double = 0
        for index in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(UIImage(cgImage: frame))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += max(delay, 0.02)
        }
        return UIImage.animatedImage(with: frames, duration: duration)
    }
}

// MARK: - Presentation

/// Shows What's New once after an update, on the home screen. Dismissing it
/// (Continue or swipe) records the running version as seen.
struct WhatsNewLaunchModifier: ViewModifier {
    let hasExistingAppData: Bool
    @State private var launchVersions: [ChangelogVersion] = []
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onAppear(perform: evaluate)
            .onChange(of: hasExistingAppData) { _, _ in evaluate() }
            .sheet(isPresented: $isPresented, onDismiss: { AppReleaseNotes.markCurrentVersionAsSeen() }) {
                WhatsNewSheet(versions: launchVersions) {
                    isPresented = false
                }
            }
    }

    private func evaluate() {
        guard !isPresented else { return }
        let versions = AppReleaseNotes.versionsForHomePage(hasExistingAppData: hasExistingAppData)
        guard !versions.isEmpty else { return }
        launchVersions = versions
        isPresented = true
    }
}

extension View {
    func whatsNewOnLaunch(hasExistingAppData: Bool) -> some View {
        modifier(WhatsNewLaunchModifier(hasExistingAppData: hasExistingAppData))
    }
}
