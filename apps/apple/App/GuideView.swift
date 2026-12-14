import AlreadyOnCore
import AVFoundation
import SwiftUI

// Refreshes and program changes preserve channel identity so rows remain
// focusable on the Siri Remote as the schedule advances.
struct GuideView: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @FocusState private var focusedChannel: Int64?
    #if os(tvOS)
    @Namespace private var guideFocus
    #endif

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    header
                    if let channel = model.selectedChannel {
                        TimelineView(.periodic(from: .now, by: 15)) { timeline in
                            featured(channel, at: timeline.date)
                        }
                    }
                    Text("Channel Guide").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if model.channels.isEmpty {
                        Text("There are no scheduled channels for this profile.")
                            .foregroundStyle(ViewerPalette.quiet)
                        Button("Refresh Guide") { Task { await model.refreshGuide() } }
                            .buttonStyle(.bordered)
                    } else {
                        TimelineView(.periodic(from: .now, by: 15)) { timeline in
                            guide(at: timeline.date)
                        }
                    }
                }
                .padding(.horizontal, Self.inset)
                .padding(.vertical, Self.spacing)
                .frame(maxWidth: 1600)
                .frame(maxWidth: .infinity)
                #if os(tvOS)
                .focusScope(guideFocus)
                #endif
            }
            .background(ViewerPalette.background.ignoresSafeArea())
            #if os(iOS)
            .refreshable { await model.refreshGuide() }
            #endif
            .onAppear {
                #if os(tvOS)
                restoreFocus(in: scroll)
                #endif
            }
            .fullScreenCover(isPresented: $model.showPlayer, onDismiss: {
                model.playerDidClose()
                #if os(tvOS)
                restoreFocus(in: scroll)
                #endif
            }) {
                PlayerView(model: model, playback: playback)
            }
        }
        .task(id: model.profile?.id) {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                await model.refreshGuide()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                BrandHeader()
                BuildStamp()
            }
            Spacer(minLength: 0)
            Button { Task { await model.changeProfile() } } label: {
                Label(model.profile?.name ?? "Profiles", systemImage: "person.crop.circle")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Change profile")
            .accessibilityIdentifier("changeProfile")
        }
    }

    @ViewBuilder
    private func featured(_ channel: GuideChannel, at date: Date) -> some View {
        #if os(tvOS)
        HStack(alignment: .center, spacing: 48) {
            preview(on: channel)
                .frame(maxWidth: 490)
            programDetails(for: channel, at: date)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 18) {
                preview(on: channel)
                    .frame(width: 310)
                programDetails(for: channel, at: date)
                    .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 14) {
                preview(on: channel)
                programDetails(for: channel, at: date)
            }
        }
        #endif
    }

    private func preview(on channel: GuideChannel) -> some View {
        ZStack {
            Button { model.watch(channel) } label: {
                ZStack(alignment: .bottomTrailing) {
                    VideoSurface(player: model.showPlayer ? nil : playback.player)
                        .overlay(alignment: .bottom) {
                            PlaybackCaption(text: playback.caption)
                        }
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 9))
                        .padding(10)
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open player for \(channel.name)")
            .accessibilityIdentifier("openPlayer")
            PlaybackFeedback(state: playback.state, paused: model.isPaused, retry: playback.retry)
        }
    }

    private func programDetails(for channel: GuideChannel, at date: Date) -> some View {
        let airing = channel.currentAiring(at: date)
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(channel.number)  \(channel.name)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ViewerPalette.blue)
            Text(airing?.displayTitle ?? "No program airing")
                .font(.title.bold())
                .lineLimit(2)
                .accessibilityIdentifier(playback.state == .playing ? "playbackReady" : "currentProgram")
            if let airing {
                let episode = airing.title == airing.displayTitle ? nil : airing.title
                let duration = "\(clockLabel(airing.startsAt)) – \(clockLabel(airing.endsAt))"
                Text([episode, duration, airing.contentRating].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.subheadline)
                    .foregroundStyle(ViewerPalette.quiet)
                    .lineLimit(2)
                if let overview = airing.overview, !overview.isEmpty {
                    Text(overview).foregroundStyle(ViewerPalette.quiet).lineLimit(2)
                }
            }
        }
    }

    private func guide(at date: Date) -> some View {
        LazyVStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 14) {
                Text("Channel").frame(width: Self.channelWidth, alignment: .leading)
                Text("On Now").frame(maxWidth: .infinity, alignment: .leading)
                #if os(tvOS)
                Text("Up Next").frame(maxWidth: .infinity, alignment: .leading)
                #endif
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(ViewerPalette.quiet)
            .padding(.horizontal, Self.rowPadding)
            .accessibilityHidden(true)

            ForEach(model.channels) { channel in
                channelRow(channel, at: date)
                    .id(channel.id)
            }
        }
    }

    private func channelRow(_ channel: GuideChannel, at date: Date) -> some View {
        let current = channel.currentAiring(at: date)
        let upcoming = channel.upcomingAirings(after: date).first
        let focused = focusedChannel == channel.id
        let selected = model.selectedChannelID == channel.id
        return Button { model.watch(channel) } label: {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.number.formatted(.number.grouping(.never)))
                        .font(.subheadline.monospacedDigit().weight(.bold))
                        .foregroundStyle(ViewerPalette.blue)
                    Text(channel.name).font(.caption).lineLimit(1)
                }
                .frame(width: Self.channelWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(current?.displayTitle ?? "Off air").font(.headline).lineLimit(1)
                    #if os(iOS)
                    if let upcoming {
                        Text("Next • \(clockLabel(upcoming.startsAt)) \(upcoming.displayTitle)")
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(ViewerPalette.quiet)
                    }
                    #else
                    if let current {
                        Text("\(clockLabel(current.startsAt)) – \(clockLabel(current.endsAt))")
                            .font(.caption)
                            .foregroundStyle(ViewerPalette.quiet)
                    }
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(tvOS)
                VStack(alignment: .leading, spacing: 3) {
                    Text(upcoming?.displayTitle ?? "—").font(.headline).lineLimit(1)
                    if let upcoming {
                        Text(clockLabel(upcoming.startsAt)).font(.caption).foregroundStyle(ViewerPalette.quiet)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #endif
            }
            .padding(.horizontal, Self.rowPadding)
            .padding(.vertical, Self.rowPadding / 2)
            .frame(minHeight: Self.rowHeight)
            .background(focused ? ViewerPalette.raised : ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(ViewerPalette.blue.opacity(focused ? 1 : selected ? 0.5 : 0), lineWidth: focused ? 3 : 1)
            }
        }
        .buttonStyle(.plain)
        .focused($focusedChannel, equals: channel.id)
        #if os(tvOS)
        .prefersDefaultFocus(selected || (model.selectedChannelID == nil && channel.id == model.channels.first?.id), in: guideFocus)
        #endif
        .accessibilityIdentifier("channel-\(channel.id)")
        .accessibilityLabel("\(channel.number), \(channel.name), \(current?.displayTitle ?? "Off air")")
        .disabled(current == nil)
    }

    private func clockLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        switch model.profile?.guideTimeFormat {
        case "24h": formatter.dateFormat = "HH:mm"
        case "12h-padded": formatter.dateFormat = "hh:mm a"
        case "12h": formatter.dateFormat = "h:mm a"
        default: formatter.timeStyle = .short
        }
        return formatter.string(from: date)
    }

    #if os(tvOS)
    private func restoreFocus(in scroll: ScrollViewProxy) {
        guard let id = model.selectedChannelID ?? model.channels.first?.id else { return }
        // Lazy rows must be on screen before tvOS can give one remote focus.
        scroll.scrollTo(id, anchor: .center)
        Task { @MainActor in
            await Task.yield()
            guard !model.showPlayer, model.selectedChannelID == id else { return }
            focusedChannel = id
        }
    }
    #endif

    private static var channelWidth: CGFloat {
        #if os(tvOS)
        164
        #else
        84
        #endif
    }

    private static var inset: CGFloat {
        #if os(tvOS)
        60
        #else
        20
        #endif
    }

    private static var spacing: CGFloat {
        #if os(tvOS)
        28
        #else
        20
        #endif
    }

    private static var rowPadding: CGFloat {
        #if os(tvOS)
        26
        #else
        12
        #endif
    }

    private static var rowHeight: CGFloat {
        #if os(tvOS)
        88
        #else
        64
        #endif
    }
}
