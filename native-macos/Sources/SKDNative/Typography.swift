import AppKit
import SwiftUI

/// The fixed-size chrome fonts. Terminal and editor fonts are user settings and
/// stay outside this, as do the semantic styles (`.caption`, `.callout`,
/// `.headline`, `.title2`), which keep Dynamic Type scaling.
package enum Typography {
    package enum Token: CaseIterable, Equatable {
        case body, bodyMedium, bodySemibold, bodyMono, bodyMonoSemibold
        case dense, denseMedium, denseSemibold, denseMono
        case secondary, secondaryMedium, secondarySemibold, secondaryMono, secondaryMonoSemibold
        case subhead, subheadMedium, subheadSemibold
        case dialogTitle, sheetTitle, groupTitle, alertTitle, pageTitle
        case glyphSmall, glyphLarge, glyphHero

        package var size: CGFloat {
            switch self {
            case .body, .bodyMedium, .bodySemibold, .bodyMono, .bodyMonoSemibold: 13
            case .dense, .denseMedium, .denseSemibold, .denseMono: 12
            case .secondary, .secondaryMedium, .secondarySemibold, .secondaryMono,
                 .secondaryMonoSemibold: 11
            case .subhead, .subheadMedium, .subheadSemibold: 14
            case .dialogTitle: 15
            case .sheetTitle, .groupTitle: 16
            case .alertTitle: 18
            case .pageTitle: 22
            case .glyphSmall: 10
            case .glyphLarge: 15
            case .glyphHero: 38
            }
        }

        package var weight: Font.Weight {
            switch self {
            case .bodyMedium, .denseMedium, .secondaryMedium, .subheadMedium,
                 .groupTitle, .dialogTitle: .medium
            case .bodySemibold, .denseSemibold, .secondarySemibold, .subheadSemibold,
                 .bodyMonoSemibold, .secondaryMonoSemibold,
                 .sheetTitle, .alertTitle, .pageTitle: .semibold
            case .glyphSmall: .bold
            case .body, .bodyMono, .dense, .denseMono, .secondary, .secondaryMono,
                 .subhead, .glyphLarge, .glyphHero: .regular
            }
        }

        package var design: Font.Design {
            switch self {
            case .bodyMono, .denseMono, .secondaryMono, .bodyMonoSemibold, .secondaryMonoSemibold: .monospaced
            default: .default
            }
        }

        package var font: Font { .system(size: size, weight: weight, design: design) }

        /// The AppKit twin of `font`, for chrome that lives in `NSView`s.
        package var nsFont: NSFont {
            switch design {
            case .monospaced: NSFont.monospacedSystemFont(ofSize: size, weight: nsWeight)
            default: NSFont.systemFont(ofSize: size, weight: nsWeight)
            }
        }

        private var nsWeight: NSFont.Weight {
            switch weight {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            default: fatalError("\(self) uses a weight with no AppKit mapping")
            }
        }
    }
}
