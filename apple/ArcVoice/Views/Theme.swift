import SwiftUI

/// How ArcVoice looks: rosewater paper, berry ink, serif for anything that
/// is a book's own words or name, the system font for controls.
///
/// Everything visual that more than one screen needs lives here, so the
/// screens agree with each other and a change is made once.
enum Theme {

    // MARK: Colors

    /// The page: warm, a little pink, never pure white.
    static let paper = Color(light: 0xFBF5F2, dark: 0x1B1417)
    /// A surface lifted off the page: cards, the player.
    static let card = Color(light: 0xFFFDFB, dark: 0x271D21)
    /// Text.
    static let ink = Color(light: 0x2E1A22, dark: 0xF4E9E6)
    /// Supporting text.
    static let inkSoft = Color(light: 0x74606A, dark: 0xBBA6AC)
    /// Text that is there to be read past: the sentences around the one
    /// being spoken.
    static let inkFaint = Color(light: 0x9C8A92, dark: 0x8E7A81)
    /// The one accent: buttons, progress, what is selected.
    static let berry = Color(light: 0x8E2F52, dark: 0xE892AE)
    /// What is written on a berry fill.
    static let onBerry = Color(light: 0xFFF7F4, dark: 0x2B1019)
    /// A quiet tint of the accent: tracks, the sentence being read, chips.
    static let blush = Color(light: 0xF5DDE2, dark: 0x3B2530)
    /// The glow around the play button while the voice speaks.
    static let halo = Color(light: 0xE9A3BA, dark: 0xA8456B)
    /// What a shadow is made of: warm in light, plain dark in dark, where a
    /// light shadow would glow.
    static let shade = Color(light: 0x2E1A22, dark: 0x000000)
    /// Past its date.
    static let overdue = Color(light: 0xB4382E, dark: 0xF09A8E)
    /// Due within the week.
    static let soon = Color(light: 0xA1622A, dark: 0xE5B57E)
    /// Done: a ticked task, a posted review.
    static let done = Color(light: 0x4C7350, dark: 0xA6CBA3)
    /// Hairlines.
    static let line = Color(light: 0xEADCD9, dark: 0x3A2C31)

    // MARK: Type

    /// A book's title, a screen's heading.
    static func title(_ style: Font.TextStyle = .title2, weight: Font.Weight = .semibold) -> Font {
        .system(style, design: .serif, weight: weight)
    }

    /// The book's own text, set for reading: serif, a little larger than
    /// body, following her text size setting.
    static let reading = Font.system(.title3, design: .serif)

    // MARK: Shape

    static let cardRadius: CGFloat = 22
    static let controlRadius: CGFloat = 14
}

extension Color {
    /// A color with its own value in light and in dark appearance.
    init(light: UInt32, dark: UInt32) {
        #if os(iOS)
        self.init(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
        #else
        self.init(nsColor: NSColor(name: nil) { appearance in
            NSColor(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
        #endif
    }

    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

#if os(iOS)
private typealias PlatformColor = UIColor
#else
private typealias PlatformColor = NSColor
#endif

extension PlatformColor {
    fileprivate convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - Paper

/// The page behind a screen: the paper color with the grain of uncoated
/// stock, so large empty areas are not flat. Drawn once; it does not move.
struct PaperBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Rectangle()
            .fill(Theme.paper)
            .colorEffect(ShaderLibrary.paperGrain(.float(scheme == .dark ? 0.016 : 0.022)))
            .ignoresSafeArea()
    }
}

extension View {
    /// Puts a screen on paper, hiding a list's own background.
    func onPaper() -> some View {
        scrollContentBackground(.hidden)
            .background { PaperBackground() }
    }

    /// A surface lifted off the page.
    func card(radius: CGFloat = Theme.cardRadius) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Theme.card)
                .shadow(color: Theme.shade.opacity(0.07), radius: 14, y: 6)
                .shadow(color: Theme.shade.opacity(0.04), radius: 1.5, y: 0.5)
        }
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Theme.line.opacity(0.7), lineWidth: 0.5)
        }
    }
}

// MARK: - Book covers

/// A book's cover. With a picture, the picture. Without one, a cloth-bound
/// cover made for the title: a cloth color that stays the same for a title,
/// a ruled frame, the title set in serif, a spine hinge on the left.
struct BookCover<Picture: View>: View {
    let title: String
    var width: CGFloat = 46
    @ViewBuilder var picture: Picture

    private var height: CGFloat { width * 1.5 }
    private var radius: CGFloat { max(2, width * 0.045) }

    var body: some View {
        ZStack {
            if Picture.self == EmptyView.self {
                cloth
            } else {
                picture
            }
            hinge
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.black.opacity(0.10), lineWidth: 0.5)
        }
        .shadow(color: Theme.shade.opacity(0.22), radius: width * 0.09, x: width * 0.02, y: width * 0.06)
        .accessibilityHidden(true)
    }

    private var cloth: some View {
        let colors = ClothColor.for(title)
        return ZStack {
            Rectangle()
                .fill(colors.cloth)
                .colorEffect(ShaderLibrary.bookCloth(.float2(width, height), .float(0.05)))
            // The ruled frame stamped into cloth covers.
            RoundedRectangle(cornerRadius: width * 0.03)
                .strokeBorder(colors.foil.opacity(0.55), lineWidth: max(0.5, width * 0.008))
                .padding(.leading, width * 0.15)
                .padding([.trailing, .vertical], width * 0.08)
            if width >= 76 {
                Text(title)
                    .font(.system(size: width * 0.115, weight: .semibold, design: .serif))
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(colors.foil)
                    .padding(.leading, width * 0.22)
                    .padding(.trailing, width * 0.15)
                    .padding(.vertical, width * 0.16)
            } else {
                Text(initial)
                    .font(.system(size: width * 0.44, weight: .semibold, design: .serif))
                    .foregroundStyle(colors.foil)
                    .padding(.leading, width * 0.07)
            }
        }
    }

    /// The groove where the cover board meets the spine.
    private var hinge: some View {
        HStack(spacing: 0) {
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.14), location: 0),
                    .init(color: .white.opacity(0.0), location: 0.5),
                    .init(color: .black.opacity(0.22), location: 0.82),
                    .init(color: .white.opacity(0.10), location: 1),
                ], startPoint: .leading, endPoint: .trailing
            )
            .frame(width: max(3, width * 0.075))
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
    }

    private var initial: String {
        let words = title.drop { !$0.isLetter && !$0.isNumber }
        return words.first.map { String($0).uppercased() } ?? "?"
    }
}

extension BookCover where Picture == EmptyView {
    init(title: String, width: CGFloat = 46) {
        self.init(title: title, width: width) { EmptyView() }
    }
}

/// The cloth a title is bound in and the foil it is stamped with.
private struct ClothColor {
    let cloth: Color
    let foil: Color

    private static let all: [ClothColor] = [
        .init(cloth: Color(hex: 0x8E2F52), foil: Color(hex: 0xF6DCC8)),  // berry
        .init(cloth: Color(hex: 0x5B3A68), foil: Color(hex: 0xF1DDE6)),  // plum
        .init(cloth: Color(hex: 0x6C8068), foil: Color(hex: 0xF7EFE0)),  // sage
        .init(cloth: Color(hex: 0x4D607F), foil: Color(hex: 0xF3E6D8)),  // dusk blue
        .init(cloth: Color(hex: 0xB9788C), foil: Color(hex: 0xFFF6F0)),  // old rose
        .init(cloth: Color(hex: 0x3E6A6C), foil: Color(hex: 0xF4E4CF)),  // teal
        .init(cloth: Color(hex: 0xA8743F), foil: Color(hex: 0xFFF3DF)),  // ochre
        .init(cloth: Color(hex: 0x40303A), foil: Color(hex: 0xE9C9A4)),  // ink
    ]

    /// The same for a title every time, so a book is recognised by its color.
    static func `for`(_ title: String) -> ClothColor {
        let sum = title.lowercased().unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return all[abs(sum % all.count)]
    }
}

// MARK: - Progress

/// How far through a book, as a slim rounded bar.
struct ReadingProgressBar: View {
    let value: Double
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.blush)
                Capsule()
                    .fill(Theme.berry)
                    // Never so short that the rounded end collapses.
                    .frame(width: max(height, proxy.size.width * min(1, max(0, value))))
                    .opacity(value > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Play

/// The play and pause button. While the voice is speaking a soft halo
/// breathes around it, so playing is visible at a glance.
struct PlayButton: View {
    let playing: Bool
    var size: CGFloat = 72
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                VoiceAura(active: playing && !reduceMotion)
                    .frame(width: size * 1.9, height: size * 1.9)
                Circle()
                    .fill(Theme.berry)
                    .frame(width: size, height: size)
                    .shadow(color: Theme.berry.opacity(0.35), radius: size * 0.16, y: size * 0.07)
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Theme.onBerry)
                    // The play triangle looks off-center unless nudged.
                    .offset(x: playing ? 0 : size * 0.03)
                    .contentTransition(.symbolEffect(.replace.downUp))
            }
            // The halo is decoration; the button is the circle.
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .sensoryFeedback(.impact(weight: .light), trigger: playing)
        .accessibilityLabel(playing ? "Pause" : "Play")
    }
}

/// The halo. It only animates while it is showing: paused, it costs nothing.
private struct VoiceAura: View {
    let active: Bool
    /// 0 to 1, eased, so the halo swells in and settles out.
    @State private var level = 0.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active && level == 0)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
            GeometryReader { proxy in
                Rectangle()
                    .fill(.white)
                    .colorEffect(
                        ShaderLibrary.voiceAura(
                            .float2(proxy.size), .float(time), .float(level), .color(Theme.halo)))
            }
        }
        .allowsHitTesting(false)
        .onChange(of: active, initial: true) { _, now in
            withAnimation(.easeInOut(duration: now ? 0.6 : 0.9)) { level = now ? 1 : 0 }
        }
    }
}

/// A button that gives a little under the finger.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The main action on a card: a berry pill.
struct BerryPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.onBerry)
            .padding(.horizontal, 16)
            .frame(minHeight: 38)
            .background(Theme.berry, in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}
