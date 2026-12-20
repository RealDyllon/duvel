import SwiftUI

struct AppHomeView: View {
    @ObservedObject var player: Player
    @ObservedObject var recents: RecentMediaModel
    let onOpen: () -> Void
    let onOpenURL: () -> Void
    let onOpenWebDAV: () -> Void
    let onOpenRecent: (RecentMedia) -> Void
    let onResume: () -> Void

    var body: some View {
        if recents.homeRequested || !player.hasMedia {
            HomeView(
                model: recents,
                onOpen: onOpen,
                onOpenURL: onOpenURL,
                onOpenWebDAV: onOpenWebDAV,
                onOpenRecent: onOpenRecent,
                canResume: player.hasMedia,
                onResume: onResume
            )
            .transition(.opacity)
        }
    }
}

struct HomeView: View {
    @ObservedObject var model: RecentMediaModel
    let onOpen: () -> Void
    let onOpenURL: () -> Void
    let onOpenWebDAV: () -> Void
    let onOpenRecent: (RecentMedia) -> Void
    var canResume = false
    var onResume: () -> Void = {}

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    header
                        .padding(.bottom, 28)

                    if canResume {
                        action("Resume Movie", systemImage: "play.fill", prominent: true, action: onResume)
                            .accessibilityIdentifier("duvel.home.resume")
                            .padding(.bottom, 14)
                    }

                    HStack(spacing: 10) {
                        action("Open Movie", systemImage: "folder", prominent: !canResume, action: onOpen)
                        action("Open URL", systemImage: "link", action: onOpenURL)
                        action("WebDAV Browser", systemImage: "network", action: onOpenWebDAV)
                    }
                    .padding(.bottom, 38)

                    recentSection
                }
                .frame(maxWidth: 760)
                .padding(.horizontal, 32)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(background)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("duvel.home")
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(.white.opacity(0.1))
                }
                .padding(.bottom, 6)

            Text("Duvel")
                .font(.system(size: 42, weight: .semibold, design: .rounded))
                .tracking(-1)
            Text("Your movies, beautifully played.")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var recentSection: some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Recently Played")
                    .font(.headline)
                Spacer()
                if !model.items.isEmpty {
                    Button("Clear", role: .destructive, action: model.clear)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("duvel.home.clearRecents")
                }
            }

            if model.items.isEmpty {
                VStack(spacing: 7) {
                    Text("Nothing here yet")
                        .font(.callout.weight(.medium))
                    Text("Movies you open will appear here for easy access.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 25)
                .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, recent in
                        if index > 0 {
                            Divider()
                                .overlay(.white.opacity(0.08))
                                .padding(.leading, 48)
                        }
                        RecentMediaRow(recent: recent) { onOpenRecent(recent) }
                    }
                }
                .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.white.opacity(0.06))
                }
            }
        }
        .frame(maxWidth: 660)
    }

    private func action(
        _ title: String,
        systemImage: String,
        prominent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 15)
                .frame(height: 36)
        }
        .buttonStyle(HomeActionButtonStyle(prominent: prominent))
    }

    private var background: some View {
        ZStack {
            Color(red: 0.035, green: 0.038, blue: 0.047)
            RadialGradient(
                colors: [Color(red: 0.12, green: 0.16, blue: 0.24).opacity(0.38), .clear],
                center: .top,
                startRadius: 0,
                endRadius: 520
            )
        }
        .ignoresSafeArea()
    }
}

private struct RecentMediaRow: View {
    let recent: RecentMedia
    let action: () -> Void
    @State private var hovering = false

    private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: recent.isRemote ? "network" : "film")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 30)

                VStack(alignment: .leading, spacing: 3) {
                    Text(recent.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(recent.location) · \(Self.dateFormatter.localizedString(for: recent.playedAt, relativeTo: .now))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Image(systemName: "play.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(hovering ? 0.055 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Play \(recent.title)")
        .accessibilityHint(recent.location)
    }
}

private struct HomeActionButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(
                prominent ? Color.accentColor.opacity(configuration.isPressed ? 0.65 : 0.85) : Color.white.opacity(configuration.isPressed ? 0.16 : 0.09),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                if !prominent {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(.white.opacity(0.1))
                }
            }
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}
