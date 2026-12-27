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
    #if os(iOS)
    @State private var timelineStart: Date?
    @State private var profileMenuPresented = false
    @State private var guideIsWide = false
    @State private var playerPresentationActive = false
    @State private var waitForPortrait = false
    #endif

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
                #else
                playerPresentationActive = false
                waitForPortrait = guideIsWide
                guideDate = Date()
                timelineStart = GuideTimeline.alignedStart(at: guideDate, in: timeZone)
                if let id = model.selectedChannelID { scroll.scrollTo(id, anchor: .top) }
                #endif
            }) {
                PlayerView(model: model, playback: playback)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            clockChanges += 1
            #if os(iOS)
            timelineStart = GuideTimeline.alignedStart(at: Date(), in: timeZone)
            #endif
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
    private func phoneGuide(_ proxy: ScrollViewProxy) -> some View {
        GeometryReader { bounds in
            let wide = bounds.size.width > bounds.size.height
            let flowing = stackedRows || bounds.size.height < 300
            VStack(alignment: .leading, spacing: 4) {
                if flowing {
                    phoneRows(proxy, includeHeader: true)
                } else {
                    header
                    if wide, let channel = model.selectedChannel {
                        HStack(alignment: .top, spacing: 8) {
                            phonePreview(channel).frame(width: bounds.size.width * 0.36)
                            phoneRows(proxy, includeHeader: false)
                        }
                    } else {
                        if let channel = model.selectedChannel {
                            phonePreview(channel)
                                .frame(maxHeight: bounds.size.height * 0.35)
                        }
                        phoneRows(proxy, includeHeader: false)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .onChange(of: model.showPlayer) { _, showing in
                if showing { playerPresentationActive = true }
            }
            .onChange(of: wide, initial: true) { wasLandscape, landscape in
                let rotatedIntoLandscape = landscape && !wasLandscape
                guideIsWide = landscape
                if !landscape {
                    waitForPortrait = false
                    return
                }
                // Fullscreen can rotate the underlying guide. Handle only an
                // uncovered guide's own portrait-to-landscape transition.
                guard rotatedIntoLandscape, !waitForPortrait, !playerPresentationActive,
                      !model.showPlayer, !showingSettings, !profileMenuPresented,
                      scenePhase == .active, model.stage == .guide, !model.isBusy,
                      model.resumeState == .ready, let channel = model.selectedChannel
                else { return }
                model.watch(channel)
            }
        }
    }

    private func phonePreview(_ channel: GuideChannel) -> some View {
        preview(on: channel, at: guideDate)
            .overlay(alignment: .bottomLeading) {
                Text(channel.currentAiring(at: guideDate)?.displayTitle ?? "No program airing")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .padding(6)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                    .padding(8)
                    .padding(.trailing, 42)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier(!model.showPlayer && playback.state == .playing ? "playbackReady" : "currentProgram")
            }
    }

    private func phoneRows(_ proxy: ScrollViewProxy, includeHeader: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if includeHeader {
                    header
                    if let channel = model.selectedChannel { featured(channel, at: guideDate) }
                }
                if model.channels.isEmpty || stackedRows {
                    guideTitle
                    lineup(proxy)
                } else {
                    phoneTimeline
                }
            }
            .padding(.bottom, 16)
        }
        .refreshable { await model.refreshGuide() }
        // Restore the selected row on entry and fullscreen return. Ordinary
        // schedule updates must not drag a browsing viewer out of position.
        .task(id: model.showPlayer) {
            guard !model.showPlayer, let id = model.selectedChannelID else { return }
            await Task.yield()
            guard !Task.isCancelled, id == model.selectedChannelID else { return }
            proxy.scrollTo(id, anchor: .top)
        }
    }

    private var phoneTimeline: some View {
        let timeline = GuideTimeline(start: timelineStart ?? GuideTimeline.alignedStart(at: guideDate, in: timeZone))
        let width = CGFloat(timeline.duration) * Self.phonePointsPerSecond
        return HStack(alignment: .top, spacing: Self.guideGap) {
            VStack(alignment: .leading, spacing: Self.guideGap) {
                Text(clockLabel(guideDate))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .frame(height: Self.rulerHeight)
                    .background(ViewerPalette.raised)
                    .accessibilityIdentifier("guideClock")
                ForEach(model.channels) { channel in
                    phoneChannelLabel(channel).id(channel.id)
                }
            }
            .frame(width: Self.channelWidth)

            ScrollViewReader { timelineScroll in
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: Self.guideGap) {
                        timelineRuler(timeline, width: width, scale: Self.phonePointsPerSecond)
                            .overlay(alignment: .leading) {
                                Color.clear.frame(width: 1).id("guide-origin")
                            }
                        ForEach(model.channels) { channel in
                            timelineTrack(channel, timeline: timeline, width: width,
                                          scale: Self.phonePointsPerSecond)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if model.resumeState == .ready && channel.currentAiring(at: guideDate) != nil {
                                        model.watch(channel)
                                    }
                                }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity)
                .task(id: model.showPlayer) {
                    guard !model.showPlayer else { return }
                    if timelineStart == nil { timelineStart = GuideTimeline.alignedStart(at: guideDate, in: timeZone) }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    timelineScroll.scrollTo("guide-origin", anchor: .leading)
                }
            }
        }
    }

    private func phoneChannelLabel(_ channel: GuideChannel) -> some View {
        let current = channel.currentAiring(at: guideDate)
        let upcoming = channel.upcomingAirings(after: guideDate).first
        let selected = model.selectedChannelID == channel.id
        return Button { model.watch(channel) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(channel.number.formatted(.number.grouping(.never)))
                    .font(.title3.monospacedDigit())
                Text(channel.name)
                    .font(.caption)
                    .foregroundStyle(ViewerPalette.quiet)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .frame(height: Self.rowHeight, alignment: .leading)
            .background(selected ? ViewerPalette.raised : ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("channel-\(channel.id)")
        .accessibilityLabel(rowLabel(channel, current: current, upcoming: upcoming))
        .disabled(model.resumeState != .ready || current == nil)
    }
    #endif

    private var header: some View {
        #if os(iOS)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                BrandHeader()
                Spacer(minLength: 0)
                phoneProfileMenu
            }
            VStack(alignment: .leading, spacing: 6) {
                BrandHeader()
                phoneProfileMenu
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 12))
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

    #if os(iOS)
    private var phoneProfileMenu: some View {
        PhoneProfileMenu(model: model, onSettings: { showingSettings = true },
                         onPresentationChange: { profileMenuPresented = $0 })
    }
    #endif

    #if os(tvOS)
    private var profileControls: some View {
        HStack(spacing: 8) {
            Button { Task { await model.changeProfile() } } label: {
                Label(model.profile?.name ?? "Profiles", systemImage: "person.crop.circle")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Change profile")
            .accessibilityValue(Text(model.profile?.name ?? ""))
            .accessibilityIdentifier("changeProfile")
            .focused($profileFocused)

            Button { showingSettings = true } label: {
                Image(systemName: "gearshape").font(.title3)
            }
            .buttonStyle(.bordered)
            .padding(.leading, 20)
            .focused($settingsFocused)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("viewerSettings")
        }
    }
    #endif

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
        #if os(tvOS)
        GeometryReader { bounds in
            let width = max(1, bounds.size.width - Self.channelWidth - 14)
            let timeline = tvTimeline(at: date)
            HStack(spacing: 14) {
                Text("Channel")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ViewerPalette.quiet)
                    .frame(width: Self.channelWidth, alignment: .leading)
                timelineRuler(timeline, width: width, scale: width / CGFloat(timeline.duration))
            }
        }
        .frame(height: Self.rulerHeight)
        .padding(.horizontal, Self.rowPadding)
        .accessibilityHidden(true)
        #endif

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
                #if os(tvOS)
                GeometryReader { bounds in
                    let timeline = tvTimeline(at: date)
                    timelineTrack(channel, timeline: timeline, width: bounds.size.width,
                                  scale: bounds.size.width / CGFloat(timeline.duration))
                }
                .frame(height: Self.rowHeight)
                #else
                VStack(alignment: .leading, spacing: 3) {
                    Text(current?.displayTitle ?? "Off air").font(.headline).lineLimit(stackedRows ? nil : 1)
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
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #endif
            }
            .padding(.horizontal, Self.rowPadding)
            #if os(iOS)
            .padding(.vertical, Self.rowPadding / 2)
            #endif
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
        .accessibilityLabel(rowLabel(channel, current: current, upcoming: upcoming))
        .disabled(model.resumeState != .ready || current == nil)
    }

    private func rowLabel(_ channel: GuideChannel, current: GuideAiring?, upcoming: GuideAiring?) -> String {
        let label = "\(channel.number), \(channel.name), \(current?.displayTitle ?? "Off air")"
        return label + (upcoming.map { ", up next, \($0.displayTitle)" } ?? "")
    }

    private func timelineRuler(_ timeline: GuideTimeline, width: CGFloat, scale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ViewerPalette.raised
            ForEach(timeline.ticks(in: timeZone), id: \.self) { time in
                Text(clockLabel(time))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ViewerPalette.quiet)
                    .lineLimit(1)
                    .fixedSize()
                    .offset(x: CGFloat(timeline.offset(of: time)) * scale + 4, y: 6)
            }
        }
        .frame(width: width, height: Self.rulerHeight)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ViewerPalette.blue)
                .frame(width: 1, height: 9)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .offset(x: CGFloat(timeline.offset(of: guideDate)) * scale)
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private func timelineTrack(_ channel: GuideChannel, timeline: GuideTimeline,
                               width: CGFloat, scale: CGFloat) -> some View {
        let live = channel.currentAiring(at: guideDate)
        let selected = model.selectedChannelID == channel.id
        return ZStack(alignment: .topLeading) {
            ViewerPalette.raised.opacity(0.42)
            ForEach(timeline.segments(for: channel), id: \.airing.id) { segment in
                let current = live?.id == segment.airing.id
                let offset = CGFloat(segment.offset) * scale
                let cellWidth = min(width - offset, CGFloat(segment.duration) * scale)
                if cellWidth > 0 {
                    programCell(segment.airing, current: current, selected: current && selected)
                        .frame(width: cellWidth - min(Self.guideGap, cellWidth * 0.12),
                               height: Self.rowHeight, alignment: .leading)
                        .clipped()
                        .offset(x: offset)
                }
            }
        }
        .frame(width: width, height: Self.rowHeight)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private func programCell(_ airing: GuideAiring, current: Bool, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(clockLabel(airing.startsAt)) – \(clockLabel(airing.endsAt))")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(current ? .primary : ViewerPalette.quiet)
            Text(airing.displayTitle)
                .font(.subheadline.weight(.medium))
            if airing.title != airing.displayTitle {
                Text(airing.title)
                    .font(.caption2)
                    .foregroundStyle(ViewerPalette.quiet)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(current ? ViewerPalette.blue.opacity(0.29) : ViewerPalette.surface,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 8).strokeBorder(ViewerPalette.blue, lineWidth: 2)
            }
        }
    }

    private func clockLabel(_ date: Date) -> String {
        model.profile?.guideClockLabel(date, timeZone: timeZone) ?? ""
    }

    #if os(tvOS)
    private func tvTimeline(at date: Date) -> GuideTimeline {
        GuideTimeline(start: GuideTimeline.alignedStart(at: date, in: timeZone), duration: 2 * 60 * 60)
    }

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

    private static let guideGap: CGFloat = 3
    private static let rulerHeight: CGFloat = 32
    #if os(iOS)
    private static let phonePointsPerSecond: CGFloat = 0.1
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
