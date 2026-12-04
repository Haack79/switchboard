import CoreText
import Foundation
import SwiftTerm

/// Draws the Powerline prompt symbols, such as the branch symbol U+E0A0, from an installed font that has them.
/// SwiftTerm asks it only about a symbol that the pane's own font lacks. SwiftTerm fits the glyph into one cell. The
/// cell width and the line height still come from the pane's font.
final class TerminalGlyphFallback: TerminalGlyphFallbackProvider, @unchecked Sendable {
  /// The symbols that every Powerline font has. A font qualifies only when it has all of them.
  static let powerlineCore: [UInt32] = [0xE0A0, 0xE0A1, 0xE0A2, 0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3]

  /// How SwiftTerm places `value`, or nil when the fallback never draws it. SwiftTerm draws U+E0B0, U+E0B2, U+E0B4,
  /// and U+E0B6 itself and never asks about them.
  static func policy(for value: UInt32) -> TerminalGlyphPlacementPolicy? {
    switch value {
    case 0xE0A0...0xE0A3: TerminalGlyphPlacementPolicy(placement: .icon)
    case 0xE0B0...0xE0BF: TerminalGlyphPlacementPolicy(placement: .stretch)
    default: nil
    }
  }

  /// The placement of each symbol that `font` has.
  static func policies(in font: CTFont) -> [UInt32: TerminalGlyphPlacementPolicy] {
    var policies: [UInt32: TerminalGlyphPlacementPolicy] = [:]
    for value in UInt32(0xE0A0)...0xE0BF where advance(of: value, in: font) != nil {
      policies[value] = policy(for: value)
    }
    return policies
  }

  /// The fallback that the installed fonts allow, or nil when no installed font qualifies. The first read searches
  /// the installed fonts, which takes about half a second.
  static let installed = TerminalGlyphFallback(candidates: installedCandidates())

  /// Reads `installed` off the main thread.
  static func loadInstalled() async -> TerminalGlyphFallback? {
    await Task.detached(priority: .userInitiated) { installed }.value
  }

  let font: CTFont
  let policies: [UInt32: TerminalGlyphPlacementPolicy]
  let generation: UInt64 = 0
  private let lock = NSLock()
  private var sizedFonts: [CGFloat: CTFont] = [:]

  /// Picks the qualifying candidate with the most symbols, then the upright one with the weight closest to regular,
  /// then the first PostScript name. It returns nil when no candidate qualifies.
  init?(candidates: [CTFont]) {
    let ranked = candidates.filter(Self.qualifies).map { font in
      let traits = CTFontGetSymbolicTraits(font)
      let weight = (CTFontCopyTraits(font) as? [CFString: Any])?[kCTFontWeightTrait] as? CGFloat ?? 0
      let policies = Self.policies(in: font)
      let rank = (
        -policies.count, traits.contains(.traitItalic) ? 1 : 0, abs(weight), CTFontCopyPostScriptName(font) as String
      )
      return (font: font, policies: policies, rank: rank)
    }
    guard let best = ranked.min(by: { $0.rank < $1.rank }) else { return nil }
    font = best.font
    policies = best.policies
  }

  /// Whether `font` is a terminal font with the Powerline symbols. It must have every core symbol, and "0", "M",
  /// "i", and each core symbol must have one advance. The advance check rejects a proportional font that puts other
  /// glyphs at these private-use code points, as STIX Two Math does.
  static func qualifies(_ font: CTFont) -> Bool {
    let advances = ([0x30, 0x4D, 0x69] + powerlineCore).map { advance(of: $0, in: font) }
    guard let first = advances[0] else { return false }
    return advances.allSatisfy { $0 == first }
  }

  /// The advance of `font`'s own glyph for the BMP code point `value`, or nil when `font` has no glyph for it.
  static func advance(of value: UInt32, in font: CTFont) -> CGFloat? {
    var unit = UniChar(value)
    var glyph = CGGlyph(0)
    guard CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1) else { return nil }
    return CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)
  }

  /// The installed fonts that have every core symbol.
  static func installedCandidates() -> [CTFont] {
    let core = String(String.UnicodeScalarView(powerlineCore.compactMap(Unicode.Scalar.init)))
    let query = CTFontDescriptorCreateWithAttributes(
      [kCTFontCharacterSetAttribute: CFCharacterSetCreateWithCharactersInString(nil, core as CFString)] as CFDictionary)
    let collection = CTFontCollectionCreateWithFontDescriptors([query] as CFArray, nil)
    let matches = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
    // A matching descriptor keeps the query's character set. A font made from it has only the glyphs in that set.
    // A font made from the name alone has all of its glyphs.
    return matches.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
      .map { CTFontCreateWithName($0 as CFString, 12, nil) }
  }

  func placementPolicy(for scalar: Unicode.Scalar) -> TerminalGlyphPlacementPolicy? {
    policies[scalar.value]
  }

  /// Returns one instance per size. SwiftTerm's caches key on the font's identity.
  func fallbackFont(forPointSize size: CGFloat) -> CTFont? {
    lock.withLock {
      if let sized = sizedFonts[size] { return sized }
      let sized = CTFontCreateCopyWithAttributes(font, size, nil, nil)
      sizedFonts[size] = sized
      return sized
    }
  }
}
