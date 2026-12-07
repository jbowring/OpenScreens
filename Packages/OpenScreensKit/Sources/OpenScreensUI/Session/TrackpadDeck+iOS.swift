#if os(iOS)
import OpenScreensCore
import QuartzCore
import SwiftUI
import UIKit

/// A trackpad and key row below the picture.
///
/// The deck turns the lower part of the screen into a laptop-style control
/// surface: the remote screen stays fully visible above it, and nothing you
/// do with your fingers covers what you are pointing at. On a foldable held
/// half open it fills the lower half by itself.
struct TrackpadDeck: View {
    let session: RemoteSession

    private var bridge: CanvasBridge { session.canvasBridge }

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ModifierKeys(session: session)
                    Divider()
                        .frame(height: 24)
                        .padding(.horizontal, 2)
                    ForEach([SpecialKey.escape, .tab, .left, .down, .up, .right, .delete, .returnKey], id: \.self) { key in
                        RepeatingKeyButton(key: key, session: session)
                    }
                    Button {
                        bridge.toggleKeyboard()
                    } label: {
                        AccessoryKeyLabel(symbol: "keyboard")
                    }
                    .accessibilityLabel("Keyboard")
                }
                .padding(.horizontal, 10)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)

            DeckSurface(session: session)
                .overlay {
                    Image(systemName: "hand.point.up.left")
                        .font(.system(size: 30, weight: .ultraLight))
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 20, style: .continuous))
                .clipShape(.rect(cornerRadius: 20, style: .continuous))
                .accessibilityLabel("Trackpad")
                .accessibilityHint("Drag to move the pointer. Tap to click. Use two fingers to scroll.")

            HStack(spacing: 8) {
                DeckButton(title: "Click") {
                    bridge.deckClicked(.left)
                }
                DeckButton(title: "Right Click") {
                    bridge.deckClicked(.right)
                }
            }
            .frame(height: 44)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .compatGlassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
    }
}

private struct DeckButton: View {
    let title: LocalizedStringKey
    let action: () -> Void
    @State private var feedbackCount = 0

    var body: some View {
        Button {
            feedbackCount += 1
            action()
        } label: {
            Text(title)
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.quaternary, in: .rect(cornerRadius: 14, style: .continuous))
        .sensoryFeedback(.impact(weight: .light), trigger: feedbackCount)
    }
}

/// The touch-sensitive area of the deck: a Mac's trackpad. See
/// ``TrackpadSurfaceView``.
private struct DeckSurface: UIViewRepresentable {
    let session: RemoteSession

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        TrackpadSurfaceView(session: session)
    }

    func updateUIView(_ view: TrackpadSurfaceView, context: Context) {}
}
#endif
