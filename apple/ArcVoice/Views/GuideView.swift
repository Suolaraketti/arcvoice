import SwiftUI

/// A short tour of the reader: every button, drawn as it looks on the
/// screen, with what it does. Shown the first time a book is opened, and
/// again from the menu whenever she wants it.
struct GuideView: View {

    /// Set once the guide has been seen, so it only opens by itself once.
    static let seenKey = "hasSeenReaderGuide"

    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    private struct Item: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    private struct Page: Identifiable {
        let title: String
        let lead: String
        let items: [Item]
        var id: String { title }
    }

    private let pages: [Page] = [
        Page(
            title: "Listening",
            lead: "The big button reads to you. Everything around it moves you through the book.",
            items: [
                Item(symbol: "play.circle.fill", title: "Play and pause",
                     detail: "Picks up exactly where you stopped. The lock screen and your AirPods can pause and play too."),
                Item(symbol: "gobackward", title: "Back a sentence",
                     detail: "Missed something? Each tap goes back one sentence. The arrow on the other side skips one ahead."),
                Item(symbol: "hand.tap", title: "Tap any line",
                     detail: "Tap a sentence on the page and reading starts from there."),
            ]),
        Page(
            title: "Finding your place",
            lead: "Four ways to get anywhere in the book.",
            items: [
                Item(symbol: "forward.end.fill", title: "Chapter buttons",
                     detail: "The outer arrows jump to the next chapter, or back to the start of this one."),
                Item(symbol: "list.bullet", title: "Chapter list",
                     detail: "Every chapter with the page it starts on. Type in the search box to find one by name."),
                Item(symbol: "book.pages", title: "Go to a page",
                     detail: "Tap the page number under the slider and type the page you want."),
                Item(symbol: "slider.horizontal.below.rectangle", title: "The slider",
                     detail: "Drag it to move through the whole book. The chapter and page update as you drag."),
            ]),
        Page(
            title: "Make it yours",
            lead: "How it sounds, and when it stops.",
            items: [
                Item(symbol: "speedometer", title: "Speed",
                     detail: "Bottom left. From 0.8\u{00D7} to 2\u{00D7}. The voice really speaks faster, so it stays clear."),
                Item(symbol: "slider.horizontal.3", title: "Voice",
                     detail: "Top right. Choose who reads to you."),
                Item(symbol: "moon.fill", title: "Sleep timer",
                     detail: "Stops after 15 to 60 minutes of listening, or at the end of the chapter. If you drifted off first, it offers the way back to where you set it."),
            ]),
        Page(
            title: "Keep the good lines",
            lead: "For the sentences you want in your review.",
            items: [
                Item(symbol: "bookmark.fill", title: "Bookmark",
                     detail: "Bottom right. Keeps the line being read. Tap it again to make the quote longer or add a note."),
                Item(symbol: "hand.tap", title: "Press and hold a line",
                     detail: "Bookmark or copy any sentence on the page, not just the one being read."),
                Item(symbol: "square.and.arrow.up", title: "Share them all",
                     detail: "Your bookmarks sit beside the chapter list. Share every quote and note at once when you sit down to write."),
            ]),
        Page(
            title: "Easy on the battery",
            lead: "Making the voice is the hard work. ArcVoice does it while you charge.",
            items: [
                Item(symbol: "bolt.fill", title: "Getting ahead while charging",
                     detail: "When your phone is plugged in, ArcVoice reads up to three hours ahead and saves the audio. Listening later uses far less battery."),
                Item(symbol: "internaldrive", title: "It looks after itself",
                     detail: "Audio you have already heard is cleared away, and you can turn this off under Voice at the top right."),
                Item(symbol: "questionmark.circle", title: "This guide",
                     detail: "You can open it again from the same menu at any time."),
            ]),
    ]

    private var isLast: Bool { page == pages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(isLast ? "Done" : "Skip") { dismiss() }
                    .font(.body.weight(.medium))
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            #if os(iOS)
            TabView(selection: $page) {
                ForEach(Array(pages.enumerated()), id: \.offset) { number, content in
                    pageView(content).tag(number)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            #else
            pageView(pages[page])
                .frame(maxHeight: .infinity)
            #endif

            dots
                .padding(.bottom, 16)

            Button {
                if isLast {
                    dismiss()
                } else {
                    withAnimation { page += 1 }
                }
            } label: {
                Text(isLast ? "Start listening" : "Next")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        #if os(macOS)
        .frame(width: 460, height: 600)
        #endif
        .onDisappear {
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        }
    }

    private func pageView(_ content: Page) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(content.title)
                        .font(Theme.title(.largeTitle, weight: .bold))
                    Text(content.lead)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(content.items) { item in
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: item.symbol)
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 36)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.headline)
                                Text(item.detail)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 12)
        }
    }

    private var dots: some View {
        HStack(spacing: 8) {
            ForEach(pages.indices, id: \.self) { number in
                Circle()
                    .fill(number == page ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Page \(page + 1) of \(pages.count)")
    }
}
