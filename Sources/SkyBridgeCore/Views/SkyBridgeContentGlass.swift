import SwiftUI
#if os(macOS)
import SkyBridgeWeatherRendering
#endif

/// The same neutral optical layer backs dashboard panels and the shared UI wrappers.
@available(iOS 26.0, macOS 26.0, *)
public struct SkyBridgePanelGlass: View {
    private let cornerRadius: CGFloat
    private let backdropOpacity: Double?
    private let strokeColor: Color

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(cornerRadius: CGFloat, backdropOpacity: Double? = nil, strokeColor: Color = .clear) {
        self.cornerRadius = cornerRadius
        self.backdropOpacity = backdropOpacity
        self.strokeColor = strokeColor
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let standardOpacity = colorScheme == .dark ? 0.24 : 0.18
        let opacity = contrast == .increased ? max(standardOpacity, backdropOpacity ?? standardOpacity) : (backdropOpacity ?? standardOpacity)
        shape.fill(.clear)
            .glassEffect(reduceTransparency || contrast == .increased ? .regular : .clear, in: shape)
            .background((colorScheme == .dark ? Color.black : .white).opacity(reduceTransparency ? 1 : opacity), in: shape)
            .overlay(shape.strokeBorder(strokeColor, lineWidth: 1).allowsHitTesting(false))
    }
}

#if os(macOS)
private struct ContentGlassSettings: Equatable {
    var enabled = true
    var opacity = 0.8
}

private extension EnvironmentValues {
    @Entry var contentGlassSettings = ContentGlassSettings()
    @Entry var insideContentGlass = false
}

@available(macOS 14.0, *)
private struct ContentGlassSurface: ViewModifier {
    let cornerRadius: CGFloat
    let reading: Bool

    @Environment(\.contentGlassSettings) private var settings
    @Environment(\.insideContentGlass) private var insidePanel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.environment(\.insideContentGlass, true)
            .background { panelBackground.allowsHitTesting(false).accessibilityHidden(true) }
    }

    @ViewBuilder
    private var panelBackground: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if insidePanel {
            // Nested rows share the parent's refraction. A small flat fill gives
            // controls a local reading surface without blurring the scene twice.
            if reading {
                shape.fill((colorScheme == .dark ? Color.black : .white)
                    .opacity(contrast == .increased ? 0.38 : 0.28))
            } else {
                shape.fill(Color.white.opacity(0.035))
            }
        } else if settings.enabled {
            if #available(macOS 26.0, *) {
                SkyBridgePanelGlass(
                    cornerRadius: cornerRadius,
                    backdropOpacity: settings.opacity * 0.14 + (reading ? 0.30 : 0)
                )
                .weatherGlassSurface(cornerRadius: cornerRadius)
            } else {
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 1))
                    .weatherGlassSurface(cornerRadius: cornerRadius)
            }
        } else if reduceTransparency {
            shape.fill(Color(nsColor: .windowBackgroundColor))
        } else {
            shape.fill(.regularMaterial)
        }
    }
}

@available(macOS 14.0, *)
public extension View {
    func skyBridgeContentGlass(cornerRadius: CGFloat, reading: Bool = false) -> some View {
        modifier(ContentGlassSurface(cornerRadius: cornerRadius, reading: reading))
    }

    func skyBridgeContentGlassSettings(enabled: Bool, opacity: Double) -> some View {
        environment(\.contentGlassSettings, ContentGlassSettings(enabled: enabled, opacity: min(1, max(0, opacity))))
    }
}
#endif

@available(macOS 14.0, iOS 17.0, *)
public extension Color {
    /// Supporting text remains distinguishable over bright portions of a Mac wallpaper.
    static var skyBridgePanelSecondary: Color {
        #if os(macOS)
        .primary.opacity(0.86)
        #else
        .secondary
        #endif
    }
}

@available(macOS 14.0, iOS 17.0, *)
public extension View {
    /// Rain on a pane stops at its own visible scroll area, including when nested.
    func skyBridgeContentGlassViewport() -> some View {
        #if os(macOS)
        weatherGlassClippingRegion()
        #else
        self
        #endif
    }

    /// Preserve the native bezel, disabled state, keyboard focus and default button behavior.
    func skyBridgeSecondaryButton() -> some View {
        #if os(macOS)
        buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.primary)
            .background {
                Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.40))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        #else
        buttonStyle(.bordered)
        #endif
    }
}
