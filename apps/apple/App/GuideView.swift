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
    @State private var browsingTime: Date?
    @State private var browsedTimelineStart: Date?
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
                    .fullScreenCover(isPresented: $showingSettings) {
                        PhoneSettings(model: model, playback: playback)
                    }
                #else
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if let channel = model.selectedChannel {
                        featured(channel, at: guideDate)
                    } else if model.resumeState != .ready {
                        // An empty or off-air guide has no preview to host Retry.
                        ViewerFeedback(model: model, playback: playback)
                    }
                    tvGuide(in: scroll)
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

    @ViewBuilder
    private var emptyLineup: some View {
        Text("There are no scheduled channels for this profile.")
            .foregroundStyle(ViewerPalette.quiet)
        Button("Refresh Guide") { Task { await model.refreshGuide() } }
            .buttonStyle(.bordered)
    }

    #if os(iOS)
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

    private func phoneGuide(_ proxy: ScrollViewProxy) -> some View {
        GeometryReader { bounds in
            let wide = bounds.size.width > bounds.size.height
            let flowing = stackedRows || bounds.size.height < 300
            VStack(alignment: .leading, spacing: 4) {
                if flowing {
                    phoneRows(proxy, includeHeader: true)
                } else {
                    header
                    if wide, model.selectedChannel != nil {
                        HStack(alignment: .top, spacing: 8) {
                            phonePreview.frame(width: bounds.size.width * 0.36)
                            phoneRows(proxy, includeHeader: false)
                        }
                    } else {
                        if model.selectedChannel != nil {
                            phonePreview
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

    private var phonePreview: some View {
        PlayerView(model: model, playback: playback, inline: true,
                   allowsAutomaticPictureInPicture: !showingSettings && !profileMenuPresented)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(model.showPlayer)
    }

    private func phoneRows(_ proxy: ScrollViewProxy, includeHeader: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if includeHeader {
                    header
                    if model.selectedChannel != nil { phonePreview }
                }
                if model.channels.isEmpty || stackedRows {
                    guideTitle
                    if model.channels.isEmpty {
                        emptyLineup
                    } else {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(model.channels) { channel in
                                phoneStackedRow(channel, at: guideDate).id(channel.id)
                            }
                        }
                    }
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
                            // A schedule tap selects the live preview while the timeline stays in place.
                            Button { model.watch(channel, fullscreen: false) } label: {
                                timelineTrack(channel, timeline: timeline, width: width,
                                              scale: Self.phonePointsPerSecond)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Schedule for \(channel.name)")
                            .accessibilityIdentifier("schedule-channel-\(channel.id)")
                            .disabled(model.resumeState != .ready || channel.currentAiring(at: guideDate) == nil)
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
        return Button { model.watch(channel, fullscreen: false) } label: {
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
            BrandHeader()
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

    #if os(tvOS)
    private func featured(_ channel: GuideChannel, at date: Date) -> some View {
        let focusedRow = model.channels.first { $0.id == focusedChannel }
        let live = channel.currentAiring(at: date)
        let airing = focusedRow.flatMap { browsedAiring(in: $0) } ?? live
        let browsing = (focusedRow?.id ?? channel.id) != channel.id || airing?.id != live?.id
        return HStack(alignment: .center, spacing: 30) {
            preview(on: channel, at: date)
                .frame(width: 490)
            programDetails(for: focusedRow ?? channel, airing: airing, browsing: browsing)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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
            .focused($previewFocused)
            .disabled(model.resumeState != .ready || channel.currentAiring(at: date) == nil)
            if !model.showPlayer {
                ViewerFeedback(model: model, playback: playback, retryFocus: $retryFocused)
            }
        }
    }

    private func programDetails(for channel: GuideChannel, airing: GuideAiring?, browsing: Bool) -> some View {
        let titleID = browsing ? "guideFocusedProgram"
            : !model.showPlayer && playback.state == .playing ? "playbackReady" : "currentProgram"
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(channel.number)  \(channel.name)")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(ViewerPalette.blue)
                .lineLimit(1)
            Text(airing?.displayTitle ?? "No program airing")
                .font(.system(size: 40, weight: .bold))
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .accessibilityIdentifier(titleID)
            if let airing {
                let episode = airing.title == airing.displayTitle ? nil : airing.title
                let duration = "\(clockLabel(airing.startsAt)) – \(clockLabel(airing.endsAt))"
                Text([episode, duration, airing.contentRating].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 23))
                    .foregroundStyle(ViewerPalette.quiet)
                    .lineLimit(2)
                if let overview = airing.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 21))
                        .foregroundStyle(ViewerPalette.quiet)
                        .lineLimit(2)
                }
            }
        }
    }
    #endif

    #if os(iOS)
    private var stackedRows: Bool { typeSize >= .xxLarge }

    private func phoneStackedRow(_ channel: GuideChannel, at date: Date) -> some View {
        let current = channel.currentAiring(at: date)
        let upcoming = channel.upcomingAirings(after: date).first
        let focused = focusedChannel == channel.id
        let selected = model.selectedChannelID == channel.id
        let layout = stackedRows ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                 : AnyLayout(HStackLayout(spacing: 14))
        return Button {
            model.watch(channel, fullscreen: false)
        } label: {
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
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("channel-\(channel.id)")
        .accessibilityLabel(rowLabel(channel, current: current, upcoming: upcoming))
        .disabled(model.resumeState != .ready || current == nil)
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
    #endif

    private func rowLabel(_ channel: GuideChannel, current: GuideAiring?, upcoming: GuideAiring?) -> String {
        let label = "\(channel.number), \(channel.name), \(current?.displayTitle ?? "Off air")"
        return label + (upcoming.map { ", up next, \($0.displayTitle)" } ?? "")
    }

    private func clockLabel(_ date: Date) -> String {
        model.profile?.guideClockLabel(date, timeZone: timeZone) ?? ""
    }

    #if os(tvOS)
    private func tvGuide(in scroll: ScrollViewProxy) -> some View {
        GeometryReader { bounds in
            let timeline = tvTimeline
            let width = max(1, bounds.size.width - Self.channelWidth - Self.guideGap)
            let scale = width / CGFloat(timeline.duration)
            VStack(alignment: .leading, spacing: Self.guideGap) {
                HStack(spacing: Self.guideGap) {
                    Text(clockLabel(guideDate))
                        .font(.system(size: 21, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .padding(.leading, 10)
                        .frame(width: Self.channelWidth, height: Self.rulerHeight, alignment: .leading)
                        .background(ViewerPalette.raised)
                        .accessibilityIdentifier("guideClock")
                    tvRuler(timeline, width: width, scale: scale)
                }
                ScrollView {
                    if model.channels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) { emptyLineup }.padding(12)
                    } else {
                        // Attach distant rows before restoring Siri Remote focus.
                        VStack(alignment: .leading, spacing: Self.guideGap) {
                            ForEach(model.channels) { channel in
                                tvChannelRow(channel, timeline: timeline, width: width, scale: scale)
                                    .onMoveCommand { moveFocus($0, from: channel.id, in: scroll) }
                                    .id(channel.id)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onExitCommand { profileFocused = true }
            }
        }
        .onChange(of: focusedChannel) { _, _ in revealFocusedAiring() }
        .onChange(of: model.scheduleRevision) { _, _ in revealFocusedAiring() }
    }

    private func tvRuler(_ timeline: GuideTimeline, width: CGFloat, scale: CGFloat) -> some View {
        let ticks = timeline.ticks(in: timeZone)
        return ZStack(alignment: .topLeading) {
            ViewerPalette.raised
            ForEach(ticks, id: \.self) { time in
                let offset = CGFloat(timeline.offset(of: time)) * scale
                HStack(spacing: 6) {
                    Rectangle().fill(ViewerPalette.quiet.opacity(0.35)).frame(width: 1)
                    Text(clockLabel(time))
                        .font(.system(size: 20).monospacedDigit())
                        .foregroundStyle(ViewerPalette.quiet)
                        .lineLimit(1)
                }
                .frame(width: min(width - offset, 30 * 60 * scale), alignment: .leading)
                .offset(x: offset)
            }
            if timeline.start <= guideDate, timeline.offset(of: guideDate) < timeline.duration {
                Rectangle()
                    .fill(ViewerPalette.blue)
                    .frame(width: 2, height: 8)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .offset(x: CGFloat(timeline.offset(of: guideDate)) * scale)
            }
        }
        .frame(width: width, height: Self.rulerHeight)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(ticks.map(clockLabel).joined(separator: ", ")))
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("guideTimeline")
    }

    private func tvChannelRow(_ channel: GuideChannel, timeline: GuideTimeline, width: CGFloat, scale: CGFloat) -> some View {
        let current = channel.currentAiring(at: guideDate)
        let upcoming = channel.upcomingAirings(after: guideDate).first
        let selection = focusedChannel == channel.id ? browsedAiring(in: channel) : nil
        let selected = model.selectedChannelID == channel.id
        return Button { model.watch(channel) } label: {
            HStack(spacing: Self.guideGap) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(channel.number.formatted(.number.grouping(.never)))
                        .font(.system(size: 25, weight: .bold).monospacedDigit())
                        .foregroundStyle(ViewerPalette.blue)
                    Text(channel.name)
                        .font(.system(size: 17))
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .frame(width: Self.channelWidth, height: Self.rowHeight, alignment: .leading)
                .background(ViewerPalette.raised, in: RoundedRectangle(cornerRadius: 6))
                ZStack(alignment: .topLeading) {
                    ViewerPalette.raised.opacity(0.42)
                    ForEach(timeline.segments(for: channel), id: \.airing.id) { segment in
                        let offset = CGFloat(segment.offset) * scale
                        let available = min(width - offset, CGFloat(segment.duration) * scale)
                        let cellWidth = available - min(Self.guideGap, available * 0.12)
                        if cellWidth > 0 {
                            tvProgramCell(segment.airing, width: cellWidth,
                                          live: current?.id == segment.airing.id,
                                          focused: selection?.id == segment.airing.id)
                                .offset(x: offset)
                        }
                    }
                }
                .frame(width: width, height: Self.rowHeight)
                .clipped()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TVGuideRowButtonStyle())
        .focusEffectDisabled()
        .focused($focusedChannel, equals: channel.id)
        .prefersDefaultFocus(selected && current != nil, in: guideFocus)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("channel-\(channel.id)")
        .accessibilityLabel(rowLabel(channel, current: current, upcoming: upcoming))
        .accessibilityValue(Text(selection?.displayTitle ?? ""))
        .disabled(model.resumeState != .ready || current == nil)
    }

    private func tvProgramCell(_ airing: GuideAiring, width: CGFloat, live: Bool, focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let past = airing.endsAt <= guideDate
        return shape
            .fill(live ? ViewerPalette.blue.opacity(0.29) : past ? ViewerPalette.surface.opacity(0.8) : ViewerPalette.surface)
            .frame(width: width, height: Self.rowHeight)
            .overlay(alignment: .leading) {
                if width >= 32 {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(clockLabel(airing.startsAt)) – \(clockLabel(airing.endsAt))")
                            .font(.system(size: 17, weight: .medium).monospacedDigit())
                        Text(airing.displayTitle)
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(past ? ViewerPalette.quiet : Color.white)
                        if airing.title != airing.displayTitle {
                            Text(airing.title).font(.system(size: 17))
                        }
                    }
                    .foregroundStyle(ViewerPalette.quiet)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 7)
                }
            }
            .clipShape(shape)
            .overlay {
                if focused { shape.strokeBorder(Color.red, lineWidth: 2) }
            }
    }

    private var liveTimelineStart: Date { GuideTimeline.alignedStart(at: guideDate, in: timeZone) }

    private var tvTimeline: GuideTimeline {
        let liveStart = liveTimelineStart
        return GuideTimeline(start: max(liveStart, browsedTimelineStart ?? liveStart), duration: 2 * 60 * 60)
    }

    private func browsedAiring(in channel: GuideChannel) -> GuideAiring? {
        let time = max(browsingTime ?? guideDate, guideDate)
        return channel.currentAiring(at: time)
            ?? channel.airings.first { $0.startsAt >= time }
            ?? channel.airings.last { $0.endsAt > guideDate }
    }

    private func revealAiring(_ airing: GuideAiring) {
        let timeline = tvTimeline
        // Move the shared ruler only when the block is outside the two-hour view.
        if airing.endsAt <= timeline.start || airing.startsAt >= timeline.start.addingTimeInterval(timeline.duration) {
            browsedTimelineStart = GuideTimeline.alignedStart(at: airing.startsAt, in: timeZone)
        }
    }

    private func revealFocusedAiring() {
        guard let channel = model.channels.first(where: { $0.id == focusedChannel }),
              let airing = browsedAiring(in: channel)
        else { return }
        revealAiring(airing)
    }

    private func restoreFocus(in scroll: ScrollViewProxy) {
        guard !model.showPlayer, !showingSettings, model.resumeState == .ready else { return }
        if case .failed = playback.state { return }
        let now = Date()
        guard let channel = model.channels.playableChannel(from: model.selectedChannelID, step: 0, at: now) else { return }
        guideDate = now
        browsingTime = nil
        browsedTimelineStart = nil
        reveal(channel, in: scroll, centered: true)
    }

    // One focus target per row keeps remote navigation independent of cell width.
    // Left and right change the program without tuning, while vertical movement
    // follows the same time across live channels.
    private func moveFocus(_ direction: MoveCommandDirection, from id: Int64, in scroll: ScrollViewProxy) {
        guard let index = model.channels.firstIndex(where: { $0.id == id }) else { return }
        switch direction {
        case .up:
            if let prior = model.channels[..<index].last(where: { $0.currentAiring(at: guideDate) != nil }) {
                reveal(prior, in: scroll)
            } else if case .failed = playback.state {
                retryFocused = true
            } else if model.selectedChannel?.currentAiring(at: guideDate) != nil {
                previewFocused = true
            } else {
                profileFocused = true
            }
        case .down:
            if let next = model.channels.dropFirst(index + 1).first(where: { $0.currentAiring(at: guideDate) != nil }) {
                reveal(next, in: scroll)
            }
        case .left, .right:
            let channel = model.channels[index]
            guard let airing = browsedAiring(in: channel),
                  let currentIndex = channel.airings.firstIndex(where: { $0.id == airing.id })
            else { return }
            let nextIndex = currentIndex + (direction == .right ? 1 : -1)
            guard channel.airings.indices.contains(nextIndex), channel.airings[nextIndex].endsAt > guideDate else { return }
            let next = channel.airings[nextIndex]
            if next.startsAt <= guideDate {
                browsingTime = nil
                browsedTimelineStart = nil
            } else {
                browsingTime = next.startsAt
            }
            revealAiring(next)
        @unknown default: break
        }
    }

    private func reveal(_ channel: GuideChannel, in scroll: ScrollViewProxy, centered: Bool = false) {
        scroll.scrollTo(channel.id, anchor: centered ? .center : nil)
        Task { @MainActor in
            await Task.yield()
            guard !model.showPlayer, !showingSettings, model.resumeState == .ready else { return }
            focusedChannel = channel.id
        }
    }
    #endif

    #if os(tvOS)
    private static let channelWidth: CGFloat = 166
    private static let guideGap: CGFloat = 4
    private static let rowHeight: CGFloat = 74
    private static let rulerHeight: CGFloat = 32
    #else
    private static let channelWidth: CGFloat = 84
    private static let guideGap: CGFloat = 3
    private static let rowHeight: CGFloat = 64
    private static let rulerHeight: CGFloat = 32
    private static let rowPadding: CGFloat = 12
    private static let phonePointsPerSecond: CGFloat = 0.1
    #endif
}

#if os(tvOS)
private struct TVGuideRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        // Keep system button activation and accessibility while painting focus on the airing.
        configuration.label
    }
}
#endif
