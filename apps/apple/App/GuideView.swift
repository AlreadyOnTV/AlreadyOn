import AlreadyOnCore
import AVFoundation
import SwiftUI
import UIKit

// Refreshes and program changes preserve channel identity so rows remain
// focusable on the Siri Remote as the schedule advances.
struct GuideView: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timeZone) private var timeZone
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var guideDate = Date()
    @State private var clockChanges = 0
    @FocusState private var focusedChannel: Int64?
    #if os(tvOS)
    @Namespace private var guideFocus
    @FocusState private var profileFocused: Bool
    @FocusState private var previewFocused: Bool
    @FocusState private var settingsFocused: Bool
    @FocusState private var retryFocused: Bool
    @State private var appliedInitialFocus = false
    #endif
    @State private var showingSettings = false

    private struct ClockInputs: Equatable {
        let revision: Int
        let clockChanges: Int
        let visible: Bool
    }

    var body: some View {
        ScrollViewReader { scroll in
            Group {
                #if os(iOS)
                phoneGuide(scroll)
                    .sheet(isPresented: $showingSettings) {
                        PhoneSettings(model: model, playback: playback)
                    }
                #else
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if let channel = model.selectedChannel {
                        featured(channel, at: guideDate)
                    } else if model.resumeState != .ready {
                        // An empty or off-air guide has no preview to host Retry.
                        ViewerFeedback(model: model, playback: playback)
                    }
                    guideTitle
                    ScrollView {
                        lineup(scroll).padding(.horizontal, 18).padding(.vertical, 10)
                    }
                    .onExitCommand {
                        profileFocused = true
                    }
                }
                .frame(maxWidth: 1600)
                .frame(maxWidth: .infinity)
                .focusScope(guideFocus)
                .task {
                    await Task.yield()
                    guard !Task.isCancelled, !appliedInitialFocus else { return }
                    appliedInitialFocus = true
                    restoreFocus(in: scroll)
                }
                .onChange(of: model.resumeState) { _, state in
                    if state == .ready { restoreFocus(in: scroll) }
                }
                .onChange(of: playback.state) { previous, current in
                    if case .failed = previous, current == .tuning {
                        restoreFocus(in: scroll)
                    }
                }
                .fullScreenCover(isPresented: $showingSettings, onDismiss: {
                    if model.stage == .guide { settingsFocused = true }
                }) {
                    TVSettings(model: model, playback: playback)
                }
                #endif
            }
            .background(ViewerPalette.background.ignoresSafeArea())
            .fullScreenCover(isPresented: $model.showPlayer, onDismiss: {
                model.playerDidClose()
                #if os(tvOS)
                restoreFocus(in: scroll)
                #endif
            }) {
                PlayerView(model: model, playback: playback)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            clockChanges += 1
        }
        .task(id: ClockInputs(revision: model.scheduleRevision, clockChanges: clockChanges,
                              visible: scenePhase == .active && !model.showPlayer)) {
            guard scenePhase == .active, !model.showPlayer else { return }
            // Share one wall-clock sample across the preview, clock and rows.
            // Re-read it after a delayed wake instead of replaying missed ticks.
            while !Task.isCancelled {
                let now = Date()
                guideDate = now
                let next = GuideClock.nextUpdate(after: now, channels: model.channels)
                do { try await Task.sleep(for: .seconds(next.timeIntervalSince(now))) }
                catch { return }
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

    private var guideTitle: some View {
        HStack {
            Text("Channel Guide").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            Text(clockLabel(guideDate))
                .font(.headline.monospacedDigit())
                .lineLimit(1)
                .accessibilityIdentifier("guideClock")
        }
    }

    @ViewBuilder
    private func lineup(_ scroll: ScrollViewProxy) -> some View {
        if model.channels.isEmpty {
            Text("There are no scheduled channels for this profile.")
                .foregroundStyle(ViewerPalette.quiet)
            Button("Refresh Guide") { Task { await model.refreshGuide() } }
                .buttonStyle(.bordered)
        } else {
            guide(at: guideDate, in: scroll)
        }
    }

    #if os(iOS)
    // Keep the preview reachable when browsing deep into a lineup. Let the
    // entire page scroll instead when large text needs the extra space.
    private func phoneGuide(_ proxy: ScrollViewProxy) -> some View {
        GeometryReader { bounds in
            let wide = bounds.size.width > bounds.size.height
            let flowing = typeSize >= .xxLarge || bounds.size.height < (wide ? 320 : 620)
            VStack(alignment: .leading, spacing: 12) {
                if !flowing { header }
                if flowing {
                    phoneRows(proxy, includeHeader: true)
                } else if wide {
                    HStack(alignment: .top, spacing: 18) {
                        if let channel = model.selectedChannel {
                            ScrollView {
                                preview(on: channel, at: guideDate)
                                programDetails(for: channel, at: guideDate)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(width: bounds.size.width * 0.39)
                        }
                        phoneRows(proxy, includeHeader: false)
                    }
                } else {
                    if let channel = model.selectedChannel {
                        preview(on: channel, at: guideDate)
                            .frame(maxHeight: bounds.size.height * 0.28)
                        programDetails(for: channel, at: guideDate)
                    }
                    phoneRows(proxy, includeHeader: false)
                }
            }
            .padding(.horizontal, Self.inset)
            .padding(.top, 8)
        }
    }

    private func phoneRows(_ proxy: ScrollViewProxy, includeHeader: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if includeHeader {
                    header
                    if let channel = model.selectedChannel { featured(channel, at: guideDate) }
                }
                guideTitle
                lineup(proxy)
            }
            .padding(.bottom, 16)
        }
        .refreshable { await model.refreshGuide() }
        // Reveal the selected ID on entry and return only. Background
        // guide updates must never drag a browsing viewer back to it.
        .task(id: model.showPlayer) {
            guard !model.showPlayer, let id = model.selectedChannelID else { return }
            await Task.yield()
            guard !Task.isCancelled, id == model.selectedChannelID else { return }
            proxy.scrollTo(id, anchor: .center)
        }
    }
    #endif

    private var header: some View {
        #if os(iOS)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                BrandHeader()
                Spacer(minLength: 0)
                profileControls.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 8) {
                BrandHeader()
                profileControls
            }
        }
        #else
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                BrandHeader()
                BuildStamp()
            }
            Spacer(minLength: 0)
            profileControls
        }
        #endif
    }

    private var profileControls: some View {
        HStack(spacing: 8) {
            Button { Task { await model.changeProfile() } } label: {
                Label(model.profile?.name ?? "Profiles", systemImage: "person.crop.circle")
                    .lineLimit(stackedRows ? 2 : 1)
                    #if os(iOS)
                    .frame(minHeight: 32)
                    #endif
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Change profile")
            .accessibilityValue(Text(model.profile?.name ?? ""))
            .accessibilityIdentifier("changeProfile")
            #if os(tvOS)
            .focused($profileFocused)
            Button { showingSettings = true } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.bordered)
            .padding(.leading, 20)
            .focused($settingsFocused)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("viewerSettings")
            #else
            Button { showingSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("viewerSettings")
            #endif
        }
    }

    @ViewBuilder
    private func featured(_ channel: GuideChannel, at date: Date) -> some View {
        #if os(tvOS)
        HStack(alignment: .center, spacing: 48) {
            preview(on: channel, at: date)
                .frame(maxWidth: 490)
            programDetails(for: channel, at: date)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 18) {
                preview(on: channel, at: date)
                    .frame(width: 310)
                programDetails(for: channel, at: date)
                    .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 14) {
                preview(on: channel, at: date)
                programDetails(for: channel, at: date)
            }
        }
        #endif
    }

    private func preview(on channel: GuideChannel, at date: Date) -> some View {
        ZStack {
            Button { model.watch(channel) } label: {
                ZStack(alignment: .bottomTrailing) {
                    VideoSurface(player: model.showPlayer ? nil : playback.player)
                        .overlay(alignment: .bottom) {
                            if !model.showPlayer { PlaybackCaption(text: playback.caption) }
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
            #if os(tvOS)
            .focused($previewFocused)
            #endif
            .disabled(model.resumeState != .ready || channel.currentAiring(at: date) == nil)
            if !model.showPlayer {
                #if os(tvOS)
                ViewerFeedback(model: model, playback: playback, retryFocus: $retryFocused)
                #else
                ViewerFeedback(model: model, playback: playback)
                #endif
            }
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
                .accessibilityIdentifier(!model.showPlayer && playback.state == .playing ? "playbackReady" : "currentProgram")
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

    private var stackedRows: Bool {
        #if os(iOS)
        typeSize >= .xxLarge
        #else
        false
        #endif
    }

    private func guide(at date: Date, in scroll: ScrollViewProxy) -> some View {
        #if os(tvOS)
        // Register every remote focus target before restoring a distant
        // selection. A lazy stack can omit the entire next live region.
        VStack(alignment: .leading, spacing: 7) { guideRows(at: date, in: scroll) }
        #else
        LazyVStack(alignment: .leading, spacing: 7) { guideRows(at: date, in: scroll) }
        #endif
    }

    @ViewBuilder
    private func guideRows(at date: Date, in scroll: ScrollViewProxy) -> some View {
        if !stackedRows {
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
        }

        ForEach(model.channels) { channel in
            channelRow(channel, at: date)
                #if os(tvOS)
                .onMoveCommand { direction in
                    moveFocus(direction, from: channel.id, in: scroll)
                }
                #endif
                .id(channel.id)
        }
    }

    private func channelRow(_ channel: GuideChannel, at date: Date) -> some View {
        let current = channel.currentAiring(at: date)
        let upcoming = channel.upcomingAirings(after: date).first
        let label = "\(channel.number), \(channel.name), \(current?.displayTitle ?? "Off air")"
        let focused = focusedChannel == channel.id
        let selected = model.selectedChannelID == channel.id
        let layout = stackedRows ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                 : AnyLayout(HStackLayout(spacing: 14))
        return Button { model.watch(channel) } label: {
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.number.formatted(.number.grouping(.never)))
                        .font(.subheadline.monospacedDigit().weight(.bold))
                        .foregroundStyle(ViewerPalette.blue)
                    Text(channel.name).font(.caption).lineLimit(stackedRows ? nil : 1)
                }
                .frame(width: stackedRows ? nil : Self.channelWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(current?.displayTitle ?? "Off air").font(.headline).lineLimit(stackedRows ? nil : 1)
                    #if os(iOS)
                    if let current {
                        let elapsed = date.timeIntervalSince(current.startsAt)
                        let duration = current.endsAt.timeIntervalSince(current.startsAt)
                        ProgressView(value: elapsed, total: duration)
                            .accessibilityHidden(true)
                    }
                    if let upcoming {
                        Text("Next • \(clockLabel(upcoming.startsAt)) \(upcoming.displayTitle)")
                            .font(.caption)
                            .lineLimit(stackedRows ? nil : 1)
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
                    Text(upcoming?.displayTitle ?? "—").font(.headline).lineLimit(stackedRows ? nil : 1)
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
        .prefersDefaultFocus(selected && current != nil, in: guideFocus)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("channel-\(channel.id)")
        .accessibilityLabel(label + (upcoming.map { ", up next, \($0.displayTitle)" } ?? ""))
        .disabled(model.resumeState != .ready || current == nil)
    }

    private func clockLabel(_ date: Date) -> String {
        model.profile?.guideClockLabel(date, timeZone: timeZone) ?? ""
    }

    #if os(tvOS)
    private func restoreFocus(in scroll: ScrollViewProxy) {
        guard !model.showPlayer, !showingSettings, model.resumeState == .ready else { return }
        if case .failed = playback.state { return }
        guard let channel = model.channels.playableChannel(from: model.selectedChannelID, step: 0, at: Date()) else { return }
        reveal(channel.id, in: scroll)
    }

    // Browsing does not tune or wrap. Up from the first live row returns
    // to the preview even when disabled channels precede that row.
    private func moveFocus(_ direction: MoveCommandDirection, from id: Int64, in scroll: ScrollViewProxy) {
        guard let index = model.channels.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        switch direction {
        case .up:
            if let prior = model.channels[..<index].last(where: { $0.currentAiring(at: now) != nil }) {
                reveal(prior.id, in: scroll)
            } else if case .failed = playback.state {
                retryFocused = true
            } else if model.selectedChannel?.currentAiring(at: now) != nil {
                previewFocused = true
            } else {
                profileFocused = true
            }
        case .down:
            if let next = model.channels.dropFirst(index + 1).first(where: { $0.currentAiring(at: now) != nil }) {
                reveal(next.id, in: scroll)
            }
        default: break
        }
    }

    private func reveal(_ id: Int64, in scroll: ScrollViewProxy) {
        scroll.scrollTo(id, anchor: .center)
        Task { @MainActor in
            await Task.yield()
            guard !model.showPlayer, !showingSettings, model.resumeState == .ready else { return }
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

    #if os(iOS)
    private static let inset: CGFloat = 20
    #endif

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
