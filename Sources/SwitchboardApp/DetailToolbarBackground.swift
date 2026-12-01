import AppKit
import SwiftUI

extension View {
  /// Draws the window toolbar's background over the split view's detail column from the column's leading edge.
  /// Before Liquid Glass, AppKit starts that background 3 pt left of the column, over the sidebar's edge. While the
  /// column starts right of the window's leading edge, this hides AppKit's background and draws the same material in
  /// the column's top safe area. Otherwise AppKit's background already lines up, because the sidebar is hidden or
  /// because Liquid Glass extends the column under the floating sidebar.
  func detailToolbarBackground() -> some View { modifier(DetailToolbarBackground()) }
}

private struct DetailToolbarBackground: ViewModifier {
  /// The toolbar's height while this draws its background, and nil while AppKit's background lines up.
  @State private var barHeight: CGFloat?

  func body(content: Content) -> some View {
    content
      // The material is an overlay, so content that scrolls under the toolbar blurs behind it, as behind AppKit's.
      .overlay {
        if let barHeight {
          VStack(spacing: 0) {
            TitlebarMaterial().frame(height: barHeight).clickAnchor("toolbar-background")
            Spacer(minLength: 0)
          }
          .ignoresSafeArea(edges: .top)
          .allowsHitTesting(false)
        }
      }
      // The safe area's leading inset is the part of the column under a floating sidebar.
      .onGeometryChange(for: CGFloat?.self) { proxy in
        proxy.frame(in: .global).minX - proxy.safeAreaInsets.leading > 0 ? proxy.safeAreaInsets.top : nil
      } action: {
        barHeight = $0
      }
      .toolbarBackground(barHeight == nil ? .automatic : .hidden, for: .windowToolbar)
  }
}

/// The material, blending, and state that AppKit gives the toolbar's own background view.
private struct TitlebarMaterial: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .titlebar
    view.blendingMode = .withinWindow
    view.state = .followsWindowActiveState
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
