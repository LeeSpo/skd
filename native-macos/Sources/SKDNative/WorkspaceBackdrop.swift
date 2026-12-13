import AppKit
import SwiftUI

/// One wallpaper for the whole terminal area. It sits behind `Workspace.container`,
/// so splitting, dragging a divider or resizing a pane never moves it.
@MainActor
struct WorkspaceBackdrop: View {
    @Bindable var workspace: Workspace
    let colors: ChromeColors

    var body: some View {
        if let image = workspace.settings.visibleBackgroundImage {
            let theme = colors.terminalTheme(override: workspace.appearance.terminalThemeId(workspace.settings))
            ZStack {
                Color(nsColor: theme.background.withAlphaComponent(
                    colors.terminalOpacity(workspace.settings, appearance: workspace.appearance)))
                TerminalBackgroundImage(data: image,
                                        opacityPercent: workspace.settings.backgroundImageOpacity,
                                        blur: workspace.settings.backgroundImageBlur,
                                        position: workspace.settings.backgroundImagePosition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
