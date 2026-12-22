import Combine
import SwiftUI

/// The reading screen.
///
/// The player publishes a change for every sentence it reads, and more in
/// between (buffering, audio prepared ahead, the sleep countdown). Any view
/// that reads the player is rebuilt each time, and so is every menu inside
/// it. A menu rebuilt while it is open folds its submenus shut (the voice
/// list could not be opened while a book was playing) and on some systems
/// closes altogether. So this screen is split by how fast what each part
/// shows changes:
///
/// - `ReaderView` itself holds the toolbar with its menu, the sheets and
///   the page alert. It does not observe the player, so reading on never
///   rebuilds it.
/// - `ReaderPassage` and `ReaderControls` follow the reading and observe
///   the player.
/// - Each menu is its own small view that is handed only the values it
///   shows, and is left alone while those stay the same.
struct ReaderView: View {
    @EnvironmentObject private var model: AppModel

    /// The player, deliberately not observed here (see above). Read only
    /// for values that do not change while the book is open, and in actions.
    private var player: ReaderPlayer { model.player }

    /// The contents sheet, on the tab it should open at.
    @State private var contents: ContentsSheet.Tab?
    /// The bookmark being edited.
    @State private var editing: Bookmark?
    @State private var askingForPage = false
    @State private var pageText = ""
    /// Counts bookmarks made from this screen, to tap the phone for each.
    @State private var bookmarksMade = 0
    @State private var showingGuide = false

    var body: some View {
        VStack(spacing: 0) {
            ReaderPassage(bookmark: bookmark)
            StandInNotice()
            ReaderControls(
                showChapters: { contents = .chapters },
                askForPage: {
                    pageText = ""
                    askingForPage = true
                },
                bookmark: bookmark
            )
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
            // The controls sit on their own sheet over the page, so the
            // text scrolls away under a soft edge instead of a hard rule.
            .background {
                UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
                    .fill(Theme.card)
                    .shadow(color: Theme.shade.opacity(0.08), radius: 18, y: -6)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .background { PaperBackground() }
        .navigationTitle(player.book?.title ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    contents = player.chapters.isEmpty ? .bookmarks : .chapters
                } label: {
                    Label("Chapters and bookmarks", systemImage: "list.bullet")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                ArcPageButton()
            }
            ToolbarItem(placement: .primaryAction) {
                SettingsMenu(showGuide: { showingGuide = true })
            }
        }
        .sheet(item: $contents) { tab in
            ContentsSheet(tab: tab)
                .environmentObject(model)
                .environmentObject(player)
        }
        .sheet(item: $editing) { bookmark in
            BookmarkEditor(bookmark: bookmark)
                .environmentObject(model)
                .environmentObject(player)
        }
        // Read when she opens it (opening it rebuilds this view), so the
        // page count is the current one.
        .alert("Go to page", isPresented: $askingForPage) {
            TextField("1 to \(player.pagination.pageCount)", text: $pageText)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("Go") { goToTypedPage() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This book has \(player.pagination.pageCount) pages.")
        }
        .sheet(isPresented: $showingGuide) {
            GuideView()
        }
        .sensoryFeedback(.success, trigger: bookmarksMade)
        #if os(iOS)
        // Reading along: while the book plays on this screen the phone does
        // not dim and lock. Paused, finished or stopped by the sleep timer,
        // it locks after its usual time again.
        .onReceive(player.$state.map { $0 == .playing }.removeDuplicates()
            .combineLatest(model.$keepsScreenOn.removeDuplicates(), player.$isPreparing.removeDuplicates())) {
                playing, wanted, saving in
            // The natural voice can only save the book ahead while the app
            // is on screen, so on the charger the screen stays on for it.
            let savingNaturally = saving && NaturalVoice.isNatural(model.selectedVoice) && PowerSource.isPluggedIn
            UIApplication.shared.isIdleTimerDisabled = (playing && wanted) || savingNaturally
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        .onAppear {
            #if os(iOS)
            // Coming back from another tab: nothing changed, so nothing above fires.
            UIApplication.shared.isIdleTimerDisabled = player.state == .playing && model.keepsScreenOn
            #endif
            // The first book opened in this version starts with the tour.
            if !UserDefaults.standard.bool(forKey: GuideView.seenKey) { showingGuide = true }
        }
    }

    /// Bookmarks a sentence. One that is already part of a bookmark opens
    /// that bookmark instead, to change the quote, write a note or remove it.
    private func bookmark(_ index: Int) {
        if let existing = model.bookmark(containing: index) {
            editing = existing
        } else if model.addBookmark(at: index) != nil {
            bookmarksMade += 1
        }
    }

    private func goToTypedPage() {
        guard let page = Int(pageText.trimmingCharacters(in: .whitespaces)) else { return }
        player.seek(toPage: page)
    }

    /// "45 min", "1 hr 20 min", "3 hr".
    fileprivate static func duration(minutes: Int) -> String {
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "\(rest) min" }
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }
}

// MARK: - Text

/// A few sentences either side of the one being read. Tapping any of them
/// jumps there.
private struct ReaderPassage: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: ReaderPlayer

    let bookmark: (Int) -> Void

    private var visibleRange: Range<Int> {
        let count = player.sentences.count
        guard count > 0 else { return 0..<0 }
        let lower = max(0, player.currentIndex - 2)
        let upper = min(count, player.currentIndex + 7)
        return lower..<upper
    }

    var body: some View {
        // Every sentence that is part of a bookmarked quote.
        let bookmarked = Set(model.bookmarks.flatMap { Array($0.sentences) })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(visibleRange), id: \.self) { index in
                        let isBookmarked = bookmarked.contains(index)
                        SentenceRow(
                            index: index,
                            text: player.sentences[index],
                            isCurrent: index == player.currentIndex,
                            bookmarked: isBookmarked,
                            startsQuote: isBookmarked && model.bookmark(containing: index)?.sentenceIndex == index,
                            player: player,
                            bookmark: bookmark
                        )
                        .equatable()
                        .id(index)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                // A comfortable measure on a Mac or an iPad.
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: player.currentIndex) { _, newValue in
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
    }
}

/// One sentence. Tapping it reads from there; pressing and holding offers
/// to bookmark or copy it.
///
/// Only rebuilt when what it shows changes (it becomes or stops being the
/// one read, or is bookmarked), not for every sentence read elsewhere, so
/// its menu is not rebuilt under her finger.
private struct SentenceRow: View, Equatable {
    let index: Int
    let text: String
    let isCurrent: Bool
    let bookmarked: Bool
    let startsQuote: Bool
    let player: ReaderPlayer
    let bookmark: (Int) -> Void

    static func == (a: SentenceRow, b: SentenceRow) -> Bool {
        a.index == b.index && a.text == b.text && a.isCurrent == b.isCurrent
            && a.bookmarked == b.bookmarked && a.startsQuote == b.startsQuote
    }

    var body: some View {
        // Every sentence is set the same, so the page holds still as the
        // reading moves down it. The one being spoken is in full ink on a
        // wash of blush; the rest step back.
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(Theme.reading)
                .lineSpacing(5)
                .foregroundStyle(isCurrent ? Theme.ink : Theme.inkFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
            if bookmarked {
                // The quote's first sentence carries the bookmark. The rest
                // of a longer quote gets a quiet rule in the same place.
                Image(systemName: "bookmark.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.berry)
                    .opacity(startsQuote ? 1 : 0)
                    .overlay {
                        if !startsQuote {
                            Capsule().fill(Theme.berry.opacity(0.45)).frame(width: 2)
                        }
                    }
                    .accessibilityLabel("Bookmarked")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.blush.opacity(isCurrent ? 0.75 : 0))
        }
        .animation(.easeInOut(duration: 0.3), value: isCurrent)
        .contentShape(Rectangle())
        .onTapGesture { player.seek(to: index) }
        .contextMenu {
            Button {
                bookmark(index)
            } label: {
                Label(bookmarked ? "Edit bookmark" : "Bookmark", systemImage: "bookmark")
            }
            Button {
                Clipboard.copy(text)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            Button {
                player.seek(to: index)
            } label: {
                Label("Read from here", systemImage: "play")
            }
        }
    }
}

// MARK: - Controls

/// Everything under the text: where she is, the transport, and the row of
/// speed, sleep timer and bookmark. Follows the reading.
private struct ReaderControls: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: ReaderPlayer

    let showChapters: () -> Void
    let askForPage: () -> Void
    let bookmark: (Int) -> Void

    /// Non-nil only while the progress slider is being dragged.
    @State private var scrubValue: Double?

    var body: some View {
        VStack(spacing: 10) {
            sleepReturn
            chapterRow
            progress
            statusLine
            transport
            accessories
        }
    }

    /// The sentence the controls describe: where the slider is being
    /// dragged to, or else the one being read.
    private var shownIndex: Int {
        let last = max(0, player.sentences.count - 1)
        return min(last, max(0, scrubValue.map { Int($0.rounded()) } ?? player.currentIndex))
    }

    /// After the sleep timer has stopped the book: a way back to where she
    /// was when she set it, which is the last thing she is sure she heard.
    @ViewBuilder
    private var sleepReturn: some View {
        if let point = player.sleepReturnPoint {
            HStack(spacing: 10) {
                Image(systemName: "moon.zzz.fill")
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sleep timer ended")
                        .font(.footnote.weight(.semibold))
                    Text("You set it on page \(player.pagination.page(of: point)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Go back") {
                    withAnimation { player.returnToSleepPoint() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    withAnimation { player.dismissSleepReturnPoint() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Dismiss")
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 8)
            .background(Theme.blush.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .transition(.opacity)
        }
    }

    /// The chapter being read and how much of it is left. Tapping it lists
    /// them all. While the slider is dragged it follows the slider, so she
    /// can see which chapter she would land in.
    @ViewBuilder
    private var chapterRow: some View {
        if let index = Chapter.index(containing: shownIndex, in: player.chapters) {
            Button {
                showChapters()
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.chapters[index].title)
                            .font(Theme.title(.headline))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(pagesLeft(inChapter: index))
                            .font(.caption)
                            .foregroundStyle(Theme.inkSoft)
                            .monospacedDigit()
                    }
                    Spacer()
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.inkSoft)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chapter: \(player.chapters[index].title). \(pagesLeft(inChapter: index)). Show chapters")
        }
    }

    /// "12 pages left in this chapter".
    private func pagesLeft(inChapter index: Int) -> String {
        let end = index + 1 < player.chapters.count ? player.chapters[index + 1].start : player.sentences.count
        let left = player.pagination.page(of: max(0, end - 1)) - player.pagination.page(of: shownIndex)
        switch left {
        case ...0: return "Last page of this chapter"
        case 1: return "1 page left in this chapter"
        default: return "\(left) pages left in this chapter"
        }
    }

    private var progress: some View {
        let last = Double(max(player.sentences.count - 1, 1))
        let pages = player.pagination.pageCount
        return VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { min(last, max(0, scrubValue ?? Double(player.currentIndex))) },
                    set: { scrubValue = $0 }
                ),
                in: 0...last,
                onEditingChanged: { editing in
                    if !editing, let target = scrubValue {
                        player.seek(to: Int(target.rounded()))
                        scrubValue = nil
                    }
                }
            )
            .accessibilityLabel("Position in book")
            .accessibilityValue("Page \(player.pagination.page(of: shownIndex)) of \(pages)")
            HStack {
                Text("\(Int((Double(shownIndex) / last * 100).rounded()))%")
                Spacer()
                // Only the label follows the reading. The alert it opens
                // belongs to the screen, which reading on does not rebuild.
                Button {
                    askForPage()
                } label: {
                    Text("Page \(player.pagination.page(of: shownIndex)) of \(pages)")
                        // A caption is a small target; give the finger more room
                        // without moving anything.
                        .padding(.vertical, 10)
                        .padding(.leading, 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .accessibilityHint("Go to a page")
            }
            .font(.caption)
            .foregroundStyle(Theme.inkSoft)
            .monospacedDigit()
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        Group {
            if let error = player.lastError {
                Text(error).foregroundStyle(.red)
            } else {
                switch model.voiceState {
                case .loading(let progress, let message):
                    Text("\(message) \(Int((min(1, max(0, progress)) * 100).rounded()))%")
                case .failed:
                    Button("The voice couldn't load. Tap to try again.") {
                        Task { await model.prepareVoice() }
                    }
                case .notLoaded, .ready:
                    if player.isBuffering {
                        Text("Preparing the next sentence")
                    } else if player.state == .finished {
                        Text("End of book")
                    } else if player.isPreparing {
                        Label(preparingText, systemImage: "bolt.fill")
                    } else {
                        // Keeps the layout from jumping when a status appears.
                        Text(" ")
                    }
                }
            }
        }
        .font(.caption)
        .foregroundStyle(Theme.inkSoft)
        .lineLimit(2)
        .multilineTextAlignment(.center)
    }

    /// "Getting ahead while charging · 1 hr 20 min ready".
    private var preparingText: String {
        let ready = player.preparedMinutes
        return ready > 0
            ? "Getting ahead while charging \u{00B7} \(ReaderView.duration(minutes: ready)) ready"
            : "Getting ahead while charging"
    }

    private var transport: some View {
        HStack(spacing: 10) {
            if !player.chapters.isEmpty {
                transportButton("backward.end.fill", "Previous chapter") { player.skipChapter(by: -1) }
            }
            transportButton("backward.fill", "Back one sentence") { player.skip(by: -1) }

            PlayButton(playing: player.state == .playing) {
                Task { await model.togglePlayback() }
            }
            // Space bar on a Mac or an iPad keyboard.
            .keyboardShortcut(.space, modifiers: [])
            .padding(.horizontal, 10)

            transportButton("forward.fill", "Forward one sentence") { player.skip(by: 1) }
            if !player.chapters.isEmpty {
                transportButton("forward.end.fill", "Next chapter") { player.skipChapter(by: 1) }
            }
        }
    }

    private func transportButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Theme.ink)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(label)
    }

    // MARK: Speed, sleep timer, bookmark

    /// The row under the transport: how fast, when to stop, and keep this line.
    /// The two menus are handed only what they show, so a new sentence
    /// leaves them alone.
    private var accessories: some View {
        HStack(spacing: 0) {
            SpeedMenu(rate: model.rate, model: model)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
            SleepMenu(
                timer: player.sleepTimer,
                minutesLeft: player.sleepMinutesLeft,
                hasChapters: !player.chapters.isEmpty,
                player: player
            )
            .equatable()
            .frame(maxWidth: .infinity)
            bookmarkButton
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.subheadline.weight(.medium))
    }

    private var bookmarkButton: some View {
        let bookmarked = model.bookmark(containing: player.currentIndex) != nil
        return Button {
            bookmark(player.currentIndex)
        } label: {
            Image(systemName: bookmarked ? "bookmark.fill" : "bookmark")
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(bookmarked ? "Edit bookmark" : "Bookmark this line")
    }
}

// MARK: - Menus

/// How fast she listens. Rebuilt only when the speed changes.
private struct SpeedMenu: View, Equatable {
    let rate: Double
    /// Where a new speed goes. Not compared: it is always the same model.
    let model: AppModel

    static func == (a: SpeedMenu, b: SpeedMenu) -> Bool { a.rate == b.rate }

    var body: some View {
        Menu {
            Picker("Speed", selection: Binding(get: { rate }, set: { model.rate = $0 })) {
                ForEach(AppModel.rateChoices, id: \.self) { choice in
                    Text(Self.label(choice)).tag(choice)
                }
            }
        } label: {
            Text(Self.label(rate))
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Speed, \(Self.label(rate))")
    }

    private static func label(_ value: Double) -> String {
        let text = value == value.rounded() ? String(format: "%.0f", value) : String(format: "%g", value)
        return "\(text)\u{00D7}"
    }
}

/// When to stop reading. Rebuilt only when the timer is set or cleared, or
/// its minutes left tick down, which is once a minute at most.
private struct SleepMenu: View, Equatable {
    let timer: ReaderPlayer.SleepTimer?
    let minutesLeft: Int?
    let hasChapters: Bool
    /// Where a choice goes. Not compared: it is always the same player.
    let player: ReaderPlayer

    static func == (a: SleepMenu, b: SleepMenu) -> Bool {
        a.timer == b.timer && a.minutesLeft == b.minutesLeft && a.hasChapters == b.hasChapters
    }

    var body: some View {
        Menu {
            // A menu lists its items from the bottom up on an iPhone when it
            // opens upward, so "Off" is written last to sit nearest the thumb.
            Section("Stop reading") {
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    choice("After \(minutes) minutes", .minutes(minutes))
                }
                if hasChapters {
                    choice("When the chapter ends", .endOfChapter)
                }
            }
            if timer != nil {
                Button(role: .destructive) {
                    player.setSleepTimer(nil)
                } label: {
                    Label("Turn off sleep timer", systemImage: "xmark")
                }
            }
        } label: {
            Label(label, systemImage: timer == nil ? "moon" : "moon.fill")
                .monospacedDigit()
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(timer == nil ? "Sleep timer" : "Sleep timer, \(label)")
    }

    private func choice(_ title: String, _ value: ReaderPlayer.SleepTimer) -> some View {
        Button {
            player.setSleepTimer(value)
        } label: {
            if timer == value {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var label: String {
        switch timer {
        case .minutes: return "\(minutesLeft ?? 0) min"
        case .endOfChapter: return "Chapter end"
        case nil: return "Sleep"
        }
    }
}

/// The voice, getting ahead while charging, and the guide, in the toolbar.
///
/// It lives in `ReaderView`'s toolbar, which reading on does not rebuild.
/// Of the player it needs only how much audio is ready, and takes just that
/// value, so a new sentence does not fold the voice list shut while she is
/// choosing.
private struct SettingsMenu: View {
    @EnvironmentObject private var model: AppModel
    let showGuide: () -> Void

    /// Minutes of audio prepared ahead, followed on its own.
    @State private var preparedMinutes = 0

    var body: some View {
        Menu {
            if !model.voices.isEmpty {
                Picker("Voice", selection: $model.selectedVoice) {
                    // The natural voices work differently, so they are
                    // named apart from the rest.
                    if model.voices.contains(where: \.isNatural) {
                        Section(NaturalVoice.engine == .neural
                            ? "Rosewater \u{00B7} works anywhere" : "Natural voices (LFM3) \u{00B7} fastest while ArcVoice is open") {
                            ForEach(model.voices.filter(\.isNatural), id: \.id) { voice in
                                Text(voice.label).tag(voice.id)
                            }
                        }
                    }
                    Section(model.voices.contains(where: \.isNatural) ? "Classic voices \u{00B7} work anywhere" : "Voices") {
                        ForEach(model.voices.filter { !$0.isNatural }, id: \.id) { voice in
                            Text(voice.label).tag(voice.id)
                        }
                    }
                }
                .pickerStyle(.menu)
            }
            switch model.naturalVoice {
            case .offered, .failed:
                Button {
                    Task { await model.getNaturalVoice() }
                } label: {
                    Label("\(NaturalVoice.needsUpdate ? "Update" : "Get") \(NaturalVoice.name) (\(NaturalVoice.leftToDownload))", systemImage: "arrow.down.circle")
                }
            case .downloading(let progress):
                Text("Downloading \(NaturalVoice.name): \(Int(progress * 100))%")
            case .measuring:
                Text("Testing \(NaturalVoice.name) on this device")
            case .ready, .tooSlow:
                Button(role: .destructive) {
                    Task { await model.removeNaturalVoice() }
                } label: {
                    Label("Remove \(NaturalVoice.name) (frees \(NaturalVoice.downloadSize))", systemImage: "trash")
                }
            case .unavailable:
                EmptyView()
            }

            // Rendering the voice is what uses the battery. Done on the
            // charger, listening later costs about what a podcast does.
            Section("Battery") {
                Toggle(isOn: $model.preparesAhead) {
                    Label("Get ahead while charging", systemImage: "bolt")
                }
                if model.preparesAhead, preparedMinutes > 0 {
                    Text(NaturalVoice.isNatural(model.selectedVoice)
                        ? "\(ReaderView.duration(minutes: preparedMinutes)) saved for listening with the phone locked"
                        : "\(ReaderView.duration(minutes: preparedMinutes)) ready for listening on battery")
                }
            }

            #if os(iOS)
            Section("Screen") {
                Toggle(isOn: $model.keepsScreenOn) {
                    Label("Keep screen on while playing", systemImage: "sun.max")
                }
            }
            #endif

            Button {
                showGuide()
            } label: {
                Label("How ArcVoice works", systemImage: "questionmark.circle")
            }
        } label: {
            Label("Voice, battery and screen", systemImage: "slider.horizontal.3")
        }
        .onReceive(model.player.$preparedMinutes.removeDuplicates()) { preparedMinutes = $0 }
    }
}

/// Says that the book was read in the default voice for a while, and why.
/// It stays until she closes it: by the time she is looking at the screen,
/// the natural voice is already back.
private struct StandInNotice: View {
    @EnvironmentObject private var model: AppModel
    @State private var showing: ReaderPlayer.StandInReason?

    private func title(_ reason: ReaderPlayer.StandInReason) -> String {
        switch reason {
        case .offScreen: return "Juniper read for a while"
        case .gettingReady: return "Getting \(NaturalVoice.name) ready"
        case .gaveUp: return "\(NaturalVoice.nameAtStart) couldn't start"
        }
    }

    private func text(_ reason: ReaderPlayer.StandInReason) -> String {
        switch reason {
        case .offScreen:
            return NaturalVoice.engine == .neural
                ? "With the phone locked, \(NaturalVoice.name) could not go on, so Juniper read instead of stopping the book."
                : "With the phone locked, the natural voice could not keep up, and what it had saved ran out. Rather than stop the book, it carried on in Juniper. Leave ArcVoice open on the charger to save a whole book ahead."
        case .gettingReady:
            return "This can take a couple of minutes after an update. Juniper reads until then, and \(NaturalVoice.name) takes over by itself. Keep ArcVoice open if you can."
        case .gaveUp:
            return "Something went wrong while getting it ready on this phone. Juniper is reading, and your place is safe."
        }
    }

    var body: some View {
        Group {
            if let showing {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: showing == .gettingReady ? "hourglass" : "waveform.badge.exclamationmark")
                        .foregroundStyle(Theme.berry)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title(showing))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                        Text(text(showing))
                            .font(.caption)
                            .foregroundStyle(Theme.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                        if showing == .gaveUp {
                            Button("Try again") { model.retryNaturalVoice() }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.berry)
                                .buttonStyle(.plain)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        model.player.dismissStandInNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.inkFaint)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                .padding(14)
                .card(radius: Theme.controlRadius + 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: showing)
        .onReceive(model.player.$standInNotice.removeDuplicates()) { showing = $0 }
    }
}

/// From the book being read to its ARC page: dates, tropes, the review
/// draft. A book not tracked yet can be from here. Its own view, so the
/// reader does not follow the tracker.
private struct ArcPageButton: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var tracker: TrackerStore
    @EnvironmentObject private var nav: TrackerNavigation

    @State private var book: Book?
    @State private var asking = false

    var body: some View {
        let arc = book.flatMap { tracker.data.entry(forBook: $0) }
        Button {
            guard let book else { return }
            if let arc {
                TrackerLinks.show(arc, for: book, tracker: tracker, nav: nav)
            } else {
                asking = true
            }
        } label: {
            Label(arc == nil ? "Track as an ARC" : "ARC page", systemImage: "checklist")
        }
        .confirmationDialog("Track this book as an ARC?", isPresented: $asking, titleVisibility: .visible) {
            Button("Track as an ARC") {
                if let book { TrackerLinks.track(book, tracker: tracker, nav: nav) }
            }
        } message: {
            Text("Its ARC page keeps the release and review dates, tropes, hashtags and your review. Reading carries on.")
        }
        .onReceive(model.player.$book) { book = $0 }
    }
}
