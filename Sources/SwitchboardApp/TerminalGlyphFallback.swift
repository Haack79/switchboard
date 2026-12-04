import CoreText
import Foundation
import SwiftTerm
import os

/// Draws the Powerline prompt symbols, such as the branch symbol U+E0A0, from an installed font that has them.
/// SwiftTerm asks it only about a symbol that the pane's own font lacks. SwiftTerm fits the glyph into one cell. The
/// cell width and the line height still come from the pane's font.
final class TerminalGlyphFallback: TerminalGlyphFallbackProvider, @unchecked Sendable {
  /// The symbols that every Powerline font has. A font qualifies only when it has all of them.
  static let powerlineCore: [UInt32] = [0xE0A0, 0xE0A1, 0xE0A2, 0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3]

  /// The code points the fallback draws, and how SwiftTerm places each.
  static let claimed: [(range: ClosedRange<UInt32>, placement: TerminalGlyphPlacementPolicy.Placement)] = [
    (0xE0A0...0xE0A3, .icon), (0xE0B0...0xE0BF, .stretch),
  ]

  /// The separators that SwiftTerm draws itself. SwiftTerm never asks the fallback about them.
  static let drawnBySwiftTerm: Set<UInt32> = [0xE0B0, 0xE0B2, 0xE0B4, 0xE0B6]

  /// The placement of each claimed symbol that `font` has and SwiftTerm does not draw.
  static func policies(in font: CTFont) -> [UInt32: TerminalGlyphPlacementPolicy] {
    var policies: [UInt32: TerminalGlyphPlacementPolicy] = [:]
    for (range, placement) in claimed {
      for value in range where !drawnBySwiftTerm.contains(value) && glyph(for: value, in: font) != nil {
        policies[value] = TerminalGlyphPlacementPolicy(placement: placement)
      }
    }
    return policies
  }

  /// The search of the installed fonts. A change to the installed fonts clears it, so the next pane searches again.
  private static let search = OSAllocatedUnfairLock<Task<TerminalGlyphFallback?, Never>?>(initialState: nil)
  private static let fontsChanged = NotificationCenter.default.addObserver(
    forName: kCTFontManagerRegisteredFontsChangedNotification as NSNotification.Name, object: nil, queue: nil
  ) { _ in search.withLock { $0 = nil } }

  /// The fallback that the installed fonts allow, or nil when no installed font qualifies. The search runs off the
  /// main thread and takes about half a second. Later calls return its result until the installed fonts change.
  static func loadInstalled() async -> TerminalGlyphFallback? {
    _ = fontsChanged
    let task = search.withLock { search in
      if let search { return search }
      let task = Task.detached(priority: .userInitiated) { TerminalGlyphFallback(candidates: installedCandidates()) }
      search = task
      return task
    }
    return await task.value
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
  /// "i", and every core symbol must have the same advance. The separators U+E0B0 and U+E0B2 must fill the cell as
  /// `fillsCell` describes. The advance check rejects a proportional font that puts other glyphs at these
  /// private-use code points, as STIX Two Math does. The shape check rejects a monospaced font that puts letters
  /// there, as Fairfax HD does with Cirth.
  static func qualifies(_ font: CTFont) -> Bool {
    let advances = ([0x30, 0x4D, 0x69] + powerlineCore).map { advance(of: $0, in: font) }
    guard let first = advances[0], advances.allSatisfy({ $0 == first }) else { return false }
    return [0xE0B0, 0xE0B2].allSatisfy { fillsCell($0, in: font, advance: first) }
  }

  /// Whether the glyph's ink reaches below the baseline by half the descent, above the capitals by a tenth of the cap
  /// height, and across four fifths of `advance`. A Powerline separator does all three, and a letter does not.
  static func fillsCell(_ value: UInt32, in font: CTFont, advance: CGFloat) -> Bool {
    guard var glyph = glyph(for: value, in: font) else { return false }
    let ink = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
    return -ink.minY >= CTFontGetDescent(font) / 2 && ink.maxY >= CTFontGetCapHeight(font) * 1.1
      && ink.width >= advance * 0.8
  }

  /// `font`'s own glyph for the BMP code point `value`, or nil when `font` has no glyph for it.
  static func glyph(for value: UInt32, in font: CTFont) -> CGGlyph? {
    var unit = UniChar(value)
    var glyph = CGGlyph(0)
    return CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1) ? glyph : nil
  }

  /// The advance of `font`'s own glyph for the BMP code point `value`, or nil when `font` has no glyph for it.
  static func advance(of value: UInt32, in font: CTFont) -> CGFloat? {
    guard var glyph = glyph(for: value, in: font) else { return nil }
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
