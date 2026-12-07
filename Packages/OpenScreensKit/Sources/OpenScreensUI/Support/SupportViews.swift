import OpenScreensCore
import SwiftUI

// What the app asks of the people who use it: a star on the project's page,
// and to follow who makes it. It is said in four places. A card at the foot
// of the library, when ``SupportPrompt`` says the time has come; a band in
// what is new after an update; and, for whoever goes looking, Settings and
// the Mac's Help menu. None of them is in the way of anything.

extension View {
    /// Puts the app's asking for a star at the foot of this view while it
    /// is due.
    ///
    /// At the foot and not the top: nothing above it moves when it comes,
    /// so a computer about to be clicked is still where it was.
    func supportCard() -> some View {
        modifier(SupportCardInset())
    }
}

private struct SupportCardInset: ViewModifier {
    @Environment(AppModel.self) private var model

    private var showing: SupportModel.Showing? {
        // An update that is waiting, and what is new in one that was
        // installed, are said first and by themselves.
        guard model.updates.phase.release == nil, model.whatsNew.isEmpty else { return nil }
        return model.support.showing
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let showing {
                    SupportCard(showing: showing)
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                        .padding(.bottom, 12)
                        // It takes the height it needs and asks for none:
                        // a window may be made as small with the card at
                        // its foot as without it.
                        .frame(minHeight: 0, alignment: .bottom)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: showing)
    }
}

// MARK: - The card

/// The question, or the thanks that follow it, on glass.
struct SupportCard: View {
    @Environment(AppModel.self) private var model
    let showing: SupportModel.Showing

    private static let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Side by side where there is room for the words beside the
            // buttons, and one above the other on a phone held upright.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    message
                        .frame(idealWidth: 340, maxWidth: .infinity, alignment: .leading)
                    buttons(sideBySide: true)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 14) {
                    message
                    // Words too long to stand side by side, in another
                    // language or set larger, go one above the other.
                    ViewThatFits(in: .horizontal) {
                        buttons(sideBySide: true)
                        buttons(sideBySide: false)
                    }
                }
            }
            Divider()
            FollowRow()
        }
        .padding(18)
        // A width it is never narrower than, for the Mac's sake. A window
        // finds out how small it may be made by asking its views how small
        // they can be, and words that may not be cut short answer for no
        // width at all with a letter to a line: a card taller than any
        // window, which pushed the library and the sidebar out of theirs.
        .frame(minWidth: 300, maxWidth: 760)
        // The library scrolls under the card. Glass by itself lets the
        // colours of what is behind through, and the words have to be read
        // against whatever is there.
        .background(.background.opacity(0.74), in: Self.shape)
        .glassPanel(cornerRadius: 24)
        .frame(maxWidth: .infinity)
        // Text set very large would leave the library no room above it.
        // Settings says the same, at any size.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .contain)
    }

    private var tint: Color {
        showing == .question ? .yellow : .pink
    }

    private var title: LocalizedStringKey {
        showing == .question ? "OpenScreens is free and open source" : "Thank you"
    }

    private var detail: LocalizedStringKey {
        showing == .question
            ? "No ads, no account and nothing to pay. If it is useful to you, a star on GitHub is how other people find it."
            : "A star is how a free app gets found."
    }

    private var message: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: showing == .question ? "star.fill" : "heart.fill")
                .font(.title2)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(tint.opacity(0.18), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func buttons(sideBySide: Bool) -> some View {
        let layout = sideBySide
            ? AnyLayout(HStackLayout(spacing: 10))
            : AnyLayout(VStackLayout(spacing: 10))
        layout {
            switch showing {
            case .question:
                // Above one another, the one that is asked for comes first.
                if sideBySide { notNow(fillsWidth: false) }
                StarButton(fromQuestion: true, fillsWidth: !sideBySide)
                if !sideBySide { notNow(fillsWidth: true) }
            case .thanks:
                Button {
                    model.support.done()
                } label: {
                    Text("Done")
                        .frame(minWidth: 64)
                        .frame(maxWidth: sideBySide ? nil : .infinity)
                }
                .compatGlassProminentButtonStyle()
            }
        }
        .controlSize(.large)
    }

    private func notNow(fillsWidth: Bool) -> some View {
        Button {
            model.support.notNow()
        } label: {
            Text("Not Now")
                .lineLimit(1)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .compatGlassButtonStyle()
    }
}

/// Goes to the project's page, where the star is given, and notes that it
/// did.
struct StarButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    var fromQuestion = false
    var fillsWidth = false

    var body: some View {
        Button {
            model.support.followedStarLink(fromQuestion: fromQuestion)
            openURL(AppLinks.repository)
        } label: {
            Label("Star on GitHub", systemImage: "star.fill")
                .lineLimit(1)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .compatGlassProminentButtonStyle()
    }
}

// MARK: - Who to follow

/// Who makes the app, and the three places to follow what comes next.
struct FollowRow: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                caption
                    .frame(idealWidth: 260, maxWidth: .infinity, alignment: .leading)
                FollowLinks()
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                caption
                FollowLinks()
            }
        }
    }

    private var caption: some View {
        // The name is set apart as a piece of text of its own. Marked up in
        // the sentence instead, it stays unmarked in Chinese, where there is
        // no space on either side of it.
        Text("Made by \(Text(verbatim: AppLinks.developerName).fontWeight(.semibold)). Follow for what comes next:")
            .font(Self.captionFont)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A step under the words above it, which is a different step on each
    /// platform's scale.
    private static var captionFont: Font {
        #if os(macOS)
        .callout
        #else
        .subheadline
        #endif
    }
}

/// The three places, as buttons that say where they go, in a row that
/// starts another when it is full.
struct FollowLinks: View {
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(FollowPlace.allCases) { place in
                Link(destination: place.url) {
                    Text(verbatim: place.name)
                        .lineLimit(1)
                }
                .compatGlassButtonStyle()
                .buttonBorderShape(.capsule)
                .accessibilityLabel(place.accessibilityLabel)
            }
        }
    }
}

/// Lays views out in a row, and starts another row when one is full.
nonisolated struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, within: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let origins = arrange(subviews, within: bounds.width).origins
        for (subview, origin) in zip(subviews, origins) {
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, within width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width
            widest = max(widest, x)
            x += spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (origins, CGSize(width: widest, height: y + rowHeight))
    }
}

/// A place to follow who makes the app.
enum FollowPlace: CaseIterable, Identifiable {
    case gitHub, x, linkedIn

    var id: Self { self }

    /// The name on the button. The one letter of X would read as a button
    /// that closes something.
    var name: String {
        switch self {
        case .gitHub: "GitHub"
        case .x: "X (Twitter)"
        case .linkedIn: "LinkedIn"
        }
    }

    /// The name by which the person is found there.
    var handle: String {
        switch self {
        case .gitHub: "@burakgon"
        case .x: "@bgnceo"
        case .linkedIn: AppLinks.developerName
        }
    }

    var symbolName: String {
        switch self {
        case .gitHub: "chevron.left.forwardslash.chevron.right"
        case .x: "at"
        case .linkedIn: "briefcase"
        }
    }

    var url: URL {
        switch self {
        case .gitHub: AppLinks.developerOnGitHub
        case .x: AppLinks.developerOnX
        case .linkedIn: AppLinks.developerOnLinkedIn
        }
    }

    var accessibilityLabel: String {
        String(localized: "Follow \(AppLinks.developerName) on \(name)")
    }
}

// MARK: - In what is new

/// The same asking after an update, above the button that closes what is
/// new: a line and its links. Once the link to the project's page has been
/// followed it says only who to follow.
struct SupportBand: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.support.hasFollowedStarLink {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        ask
                            .frame(idealWidth: 250, maxWidth: .infinity, alignment: .leading)
                        StarButton()
                            .fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        ask
                        StarButton()
                    }
                }
            }
            FollowRow()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var ask: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "star.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text("OpenScreens is free and open source. A star on GitHub is how other people find it.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - In Settings

/// The star, as a section of Settings.
struct StarSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            Link(destination: AppLinks.repository) {
                OutsideLinkLabel {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Star OpenScreens on GitHub")
                            .foregroundStyle(Color.primary)
                        Text("Free and open source. A star is how other people find it.")
                            .font(.callout)
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.yellow)
                }
            }
            // A link opens by itself. This only notes that it did, so that
            // the library does not ask for what has been seen to.
            .environment(\.openURL, OpenURLAction { _ in
                model.support.followedStarLink()
                return .systemAction
            })
        }
    }
}

/// Who makes the app and where to follow them, as a section of Settings.
struct FollowSection: View {
    var body: some View {
        Section {
            ForEach(FollowPlace.allCases) { place in
                Link(destination: place.url) {
                    OutsideLinkLabel {
                        HStack {
                            Text(verbatim: place.name)
                                .foregroundStyle(Color.primary)
                            Spacer(minLength: 8)
                            Text(verbatim: place.handle)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                    } icon: {
                        Image(systemName: place.symbolName)
                    }
                }
                .accessibilityLabel(place.accessibilityLabel)
            }
        } header: {
            Text("Made by \(AppLinks.developerName)")
        } footer: {
            Text("Follow for what comes next.")
        }
    }
}
