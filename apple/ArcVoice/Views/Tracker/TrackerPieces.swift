import SwiftUI

// Small pieces the ARC tracker's screens share.

extension ArcStage {
    var color: Color {
        switch self {
        case .upcoming: return .blue
        case .reading: return .orange
        case .finished: return .purple
        case .posted: return .green
        }
    }
}

/// The status as a small colored capsule.
struct StageBadge: View {
    let stage: ArcStage

    var body: some View {
        Label(stage.shortLabel, systemImage: stage.symbol)
            .font(.caption.weight(.semibold))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(stage.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(stage.color.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}

/// The status capsule; tapping it offers the other steps. Two taps to
/// change a status, from the list itself.
struct StageMenu: View {
    let stage: ArcStage
    let onPick: (ArcStage) -> Void

    var body: some View {
        Menu {
            ForEach(ArcStage.allCases) { choice in
                Button {
                    onPick(choice)
                } label: {
                    Label(choice.label, systemImage: choice == stage ? "checkmark" : choice.symbol)
                }
            }
        } label: {
            StageBadge(stage: stage)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel("Status: \(stage.label)")
        .accessibilityHint("Changes the status")
    }
}

/// The cover, or a soft placeholder with the title's first letter.
struct CoverThumb: View {
    @EnvironmentObject private var tracker: TrackerStore
    let entry: ArcEntry
    var width: CGFloat = 46

    var body: some View {
        ZStack {
            if let cover = entry.cover {
                StoredPicture(url: tracker.thumbnailURL(cover.id))
            } else {
                LinearGradient(colors: [tint.opacity(0.55), tint.opacity(0.25)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(initial)
                    .font(.system(size: width * 0.42, weight: .semibold, design: .serif))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: max(4, width / 10)))
        .accessibilityHidden(true)
    }

    private var initial: String {
        let words = entry.title.drop { !$0.isLetter && !$0.isNumber }
        return words.first.map { String($0).uppercased() } ?? "?"
    }

    /// A color that stays the same for a title, so placeholders are easy to
    /// tell apart.
    private var tint: Color {
        let palette: [Color] = [.purple, .indigo, .teal, .pink, .orange, .blue, .mint, .brown]
        let sum = entry.title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[abs(sum) % palette.count]
    }
}

/// "Review due in 3 days", "Released 6 days ago", "Releases Summer of 2027".
enum DueText {
    static func days(until date: Date, from now: Date = Date()) -> Int {
        let calendar = Calendar.current
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                       to: calendar.startOfDay(for: date)).day ?? 0
    }

    static func phrase(for due: ArcEntry.Due, entry: ArcEntry, now: Date = Date()) -> String {
        if due.approximate {
            return "Releases \(entry.release.text)"
        }
        let days = days(until: due.date, from: now)
        let shortDate = due.date.formatted(.dateTime.month(.abbreviated).day())
        switch due.kind {
        case .review:
            switch days {
            case ..<0: return "Review was due \(count(-days)) ago"
            case 0: return "Review due today"
            case 1: return "Review due tomorrow"
            case 2...30: return "Review due in \(count(days))"
            default: return "Review due \(shortDate)"
            }
        case .release:
            // A book that is out and read: what is owed is the review, so
            // say that rather than leave a bare date in red.
            if days < 0, entry.stage == .finished {
                return days < -30
                    ? "Review not posted \u{00B7} out since \(shortDate)"
                    : "Review not posted \u{00B7} out \(count(-days))"
            }
            switch days {
            case ..<(-30): return "Released \(due.date.formatted(.dateTime.month(.abbreviated).day().year()))"
            case ..<0: return "Released \(count(-days)) ago"
            case 0: return "Releases today"
            case 1: return "Releases tomorrow"
            case 2...30: return "Releases in \(count(days))"
            default: return "Releases \(due.date.formatted(.dateTime.month(.abbreviated).day().year()))"
            }
        case .promo(let title):
            switch days {
            case ..<0: return "\(title), \(count(-days)) late"
            case 0: return "\(title) today"
            case 1: return "\(title) tomorrow"
            case 2...30: return "\(title) in \(count(days))"
            default: return "\(title) \(shortDate)"
            }
        }
    }

    static func urgency(for due: ArcEntry.Due, now: Date = Date()) -> Color {
        guard !due.approximate else { return .secondary }
        let days = days(until: due.date, from: now)
        if days < 0 { return .red }
        if days <= 7 { return .orange }
        return .secondary
    }

    private static func count(_ days: Int) -> String {
        days == 1 ? "1 day" : "\(days) days"
    }
}

/// One link: what it is, the address, and a button to open it.
struct LinkRow: View {
    @Binding var link: ArcLink

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("What it is", text: $link.label)
                    .font(.subheadline.weight(.semibold))
                TextField("Paste the link", text: $link.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
            }
            if let url = link.openable {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open \(link.label)")
            }
        }
    }
}

/// A list of links that can be added to, edited and deleted, for a form,
/// with room under it for something that goes with the links.
struct LinksSection<Extra: View>: View {
    let title: String
    @Binding var links: [ArcLink]
    var suggestions: [String] = ArcLink.suggestions
    @ViewBuilder var extra: Extra

    var body: some View {
        Section(title) {
            ForEach($links) { $link in
                LinkRow(link: $link)
                    .contextMenu {
                        Button(role: .destructive) {
                            links.removeAll { $0.id == link.id }
                        } label: {
                            Label("Delete link", systemImage: "trash")
                        }
                    }
            }
            .onDelete { links.remove(atOffsets: $0) }
            Menu {
                ForEach(suggestions, id: \.self) { kind in
                    Button(kind) { links.append(ArcLink(label: kind, url: "")) }
                }
                Button("Something else") { links.append(ArcLink(label: "", url: "")) }
            } label: {
                Label("Add a link", systemImage: "link.badge.plus")
            }
            extra
        }
    }
}

extension LinksSection where Extra == EmptyView {
    init(title: String, links: Binding<[ArcLink]>, suggestions: [String] = ArcLink.suggestions) {
        self.init(title: title, links: links, suggestions: suggestions) { EmptyView() }
    }
}

/// A short "Copied" note at the bottom of the screen.
struct CopiedNote: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let message {
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(1.6))
                        withAnimation { self.message = nil }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: message)
    }
}

extension View {
    func copiedNote(_ message: Binding<String?>) -> some View {
        modifier(CopiedNote(message: message))
    }
}

/// The hashtags line. On the iPhone it is a text view of its own with
/// spelling checks off and the keyboard that has "#" on its first page:
/// SwiftUI's field kept checking spelling even with autocorrection off, so
/// a tap on "#enemiestolovers" selected the word to "correct" it and the
/// next key typed replaced it.
struct HashtagField: View {
    @Binding var text: String

    var body: some View {
        #if os(iOS)
        PlainTextView(text: $text)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("#romantasy #slowburn")
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Hashtags")
        #else
        TextField("#romantasy #slowburn", text: $text, axis: .vertical)
            .autocorrectionDisabled()
        #endif
    }
}

#if os(iOS)
private struct PlainTextView: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.spellCheckingType = .no
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.keyboardType = .twitter
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // This keyboard has no Return key, so it gets a Done button.
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        bar.items = [
            UIBarButtonItem(systemItem: .flexibleSpace),
            UIBarButtonItem(title: "Done", style: .done, target: view, action: #selector(UIResponder.resignFirstResponder)),
        ]
        bar.sizeToFit()
        view.inputAccessoryView = bar
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fitted.height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ view: UITextView) {
            text.wrappedValue = view.text
        }
    }
}
#endif
