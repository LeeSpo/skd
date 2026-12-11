import Foundation
import SKDNative
import SwiftUI

/// The triples the app draws. Changing one of these is a visual change, not a
/// refactor.
func typographyMatchesTheRecordedBaseline() throws {
    let baseline: [(token: Typography.Token, size: CGFloat, weight: Font.Weight, design: Font.Design)] = [
        (.body, 13, .regular, .default),
        (.bodyMedium, 13, .medium, .default),
        (.bodySemibold, 13, .semibold, .default),
        (.bodyMono, 13, .regular, .monospaced),
        (.bodyMonoSemibold, 13, .semibold, .monospaced),
        (.dense, 12, .regular, .default),
        (.denseMedium, 12, .medium, .default),
        (.denseSemibold, 12, .semibold, .default),
        (.denseMono, 12, .regular, .monospaced),
        (.secondary, 11, .regular, .default),
        (.secondaryMedium, 11, .medium, .default),
        (.secondarySemibold, 11, .semibold, .default),
        (.secondaryMono, 11, .regular, .monospaced),
        (.secondaryMonoSemibold, 11, .semibold, .monospaced),
        (.subhead, 14, .regular, .default),
        (.subheadMedium, 14, .medium, .default),
        (.subheadSemibold, 14, .semibold, .default),
        (.dialogTitle, 15, .medium, .default),
        (.sheetTitle, 16, .semibold, .default),
        (.groupTitle, 16, .medium, .default),
        (.alertTitle, 18, .semibold, .default),
        (.pageTitle, 22, .semibold, .default),
        (.glyphSmall, 10, .bold, .default),
        (.glyphLarge, 15, .regular, .default),
        (.glyphHero, 38, .regular, .default),
    ]

    try expect(Typography.Token.allCases.count == baseline.count,
               "Typography.Token has \(Typography.Token.allCases.count) cases, the baseline has \(baseline.count)")
    try expect(Set(Typography.Token.allCases) == Set(baseline.map(\.token)),
               "Typography.Token cases differ from the baseline")

    for entry in baseline {
        try expect(entry.token.size == entry.size,
                   "\(entry.token) is \(entry.token.size)pt, the baseline is \(entry.size)pt")
        try expect(entry.token.weight == entry.weight,
                   "\(entry.token) weighs \(entry.token.weight), the baseline weighs \(entry.weight)")
        try expect(entry.token.design == entry.design,
                   "\(entry.token) is \(entry.token.design), the baseline is \(entry.design)")
    }

    let triples = Set(baseline.map { "\($0.size)/\($0.weight)/\($0.design)" })
    try expect(triples.count == baseline.count, "Two tokens share a size, weight and design")
}
