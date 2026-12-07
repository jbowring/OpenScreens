import SwiftUI

// Liquid Glass needs macOS 26 and iOS 26. These wrappers apply the glass
// APIs where the system has them and fall back to a material on macOS 15,
// so the app builds and runs on both.

/// This type describes a glass appearance with the same shape as SwiftUI's `Glass`.
public struct CompatGlass: Sendable {
    var tint: Color?
    var isInteractive: Bool

    /// The standard glass appearance.
    public static let regular = CompatGlass(tint: nil, isInteractive: false)

    /// This method returns the appearance with a tint applied.
    public func tint(_ color: Color?) -> CompatGlass {
        var copy = self
        copy.tint = color
        return copy
    }

    /// This method returns the appearance with interactivity set.
    public func interactive(_ isEnabled: Bool = true) -> CompatGlass {
        var copy = self
        copy.isInteractive = isEnabled
        return copy
    }

    @available(macOS 26.0, iOS 26.0, macCatalyst 26.0, *)
    var glass: Glass {
        Glass.regular.tint(tint).interactive(isInteractive)
    }
}

extension View {
    /// This method applies glass on macOS 26 and later, and a material before it.
    @ViewBuilder
    public func compatGlassEffect<S: Shape>(_ glass: CompatGlass = .regular, in shape: S) -> some View {
        if #available(macOS 26.0, iOS 26.0, macCatalyst 26.0, *) {
            glassEffect(glass.glass, in: shape)
        } else {
            background {
                ZStack {
                    shape.fill(.regularMaterial)
                    if let tint = glass.tint {
                        shape.fill(tint)
                    }
                }
            }
        }
    }

    /// This method applies the glass button style, or a bordered style before macOS 26.
    @ViewBuilder
    public func compatGlassButtonStyle() -> some View {
        if #available(macOS 26.0, iOS 26.0, macCatalyst 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }

    /// This method applies the prominent glass button style, or a prominent bordered style before macOS 26.
    @ViewBuilder
    public func compatGlassProminentButtonStyle() -> some View {
        if #available(macOS 26.0, iOS 26.0, macCatalyst 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }
}
