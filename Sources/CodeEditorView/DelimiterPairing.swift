import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

extension CodeEditor {
  /// Enables immediate pairing for individual delimiters. A nil configuration keeps legacy pairing.
  public struct DelimiterPairingConfiguration: Equatable {
    /// The language's alternative spellings for an opening and closing block.
    public struct BlockKeywords: Equatable {
      public let open: String
      public let close: String

      public init(open: String, close: String) {
        self.open = open
        self.close = close
      }
    }

    public var pairsQuotes: Bool
    public var pairsParentheses: Bool
    public var pairsBlocks: Bool
    public var blockKeywords: BlockKeywords?

    public init(pairsQuotes: Bool, pairsParentheses: Bool, pairsBlocks: Bool,
                blockKeywords: BlockKeywords? = nil) {
      self.pairsQuotes = pairsQuotes
      self.pairsParentheses = pairsParentheses
      self.pairsBlocks = pairsBlocks
      self.blockKeywords = blockKeywords
    }
  }
}

extension EnvironmentValues {
  @Entry public var codeEditorDelimiterPairing: CodeEditor.DelimiterPairingConfiguration? = nil
}

#if os(macOS) || os(iOS) || os(visionOS)
/// Tracks only delimiters inserted by this editor so typed or pasted closers stay ordinary text.
struct DelimiterPairing {
  enum Kind {
    case quotes, parentheses, blocks
  }

  struct Pair {
    let kind: Kind
    var opening: NSRange
    var closing: NSRange
    let closer: String
    var isKeywordBlock = false
    /// The initial whitespace inside an empty keyword block.
    var emptyBlock: String? = nil
  }

  private(set) var pairs: [Pair] = []
  var isApplyingEdit = false

  mutating func add(_ pair: Pair) {
    pairs.append(pair)
  }

  mutating func reset() {
    pairs.removeAll()
  }

  /// Relocates pairs after an edit, discarding any delimiter that is itself changed.
  mutating func didEdit(_ range: NSRange, delta: Int) {
    guard !pairs.isEmpty, range.length >= delta else { return }
    let replaced = NSRange(location: range.location, length: range.length - delta)
    func shifted(_ delimiter: NSRange) -> NSRange? {
      if replaced.upperBound <= delimiter.location {
        return NSRange(location: delimiter.location + delta, length: delimiter.length)
      }
      return replaced.location >= delimiter.upperBound ? delimiter : nil
    }
    pairs = pairs.compactMap { pair in
      guard let opening = shifted(pair.opening), let closing = shifted(pair.closing) else { return nil }
      var updated = pair
      updated.opening = opening
      updated.closing = closing
      return updated
    }
  }
}

extension CodeView {
  /// Configures modern pairing while keeping legacy square-bracket and comment handling.
  func configureDelimiterPairing(_ configuration: CodeEditor.DelimiterPairingConfiguration?) {
    guard delimiterConfiguration != configuration else { return }
    delimiterConfiguration = configuration
    (optCodeStorage?.delegate as? CodeStorageDelegate)?.usesExplicitDelimiterPairing = configuration != nil
    if configuration == nil { delimiterPairing.reset() }
  }

  /// Handles single-caret native typing with the same edit rules on AppKit and UIKit.
  func handleDelimiterEdit(in range: NSRange, replacement: String) -> Bool {
    guard isEditable, let configuration = delimiterConfiguration, !delimiterPairing.isApplyingEdit,
          let source = optCodeStorage?.string as NSString?, let selection = delimiterSelection,
          Range(range, in: source as String) != nil
    else { return false }
    #if os(macOS)
    guard !hasMarkedText(), undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return false }
    #else
    guard markedTextRange == nil, undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return false }
    #endif

    if replacement.isEmpty, selection.length == 0, range.length > 0, range.upperBound == selection.location,
       let pair = delimiterPairing.pairs.last(where: { pair in
         guard configuration.enables(pair.kind), pair.opening.upperBound <= pair.closing.location else { return false }
         if let emptyBlock = pair.emptyBlock {
           let body = NSRange(location: pair.opening.upperBound, length: pair.closing.location - pair.opening.upperBound)
           let bodyLineEnd = (emptyBlock as NSString).range(of: "\n", options: .backwards).location
           return selection.location == body.location + bodyLineEnd && range.location >= body.location
             && source.substring(with: body) == emptyBlock
         }
         return range.location >= pair.opening.location && range.upperBound == pair.opening.upperBound
           && pair.opening.upperBound == pair.closing.location
       }) {
      let removal = NSUnionRange(pair.opening, pair.closing)
      return applyDelimiterEdit("", replacing: removal, selecting: NSRange(location: removal.location, length: 0))
    }

    if range.length == 0,
       let pair = delimiterPairing.pairs.last(where: {
         configuration.enables($0.kind) && !$0.isKeywordBlock
           && $0.closing.location == range.location && $0.closer == replacement
       }) {
      selectDelimiterRange(NSRange(location: pair.closing.upperBound, length: 0))
      return true
    }

    if configuration.pairsBlocks,
       completeBlockCloser(replacement, at: range, in: source) { return true }

    if replacement == "\n" {
      return pairBlockOnReturn(in: range, source: source, configuration: configuration)
    }

    let closer: String
    let kind: DelimiterPairing.Kind
    switch replacement {
    case "\"", "'", "`":
      guard configuration.pairsQuotes else { return false }
      closer = replacement
      kind = .quotes
    case "(" where configuration.pairsParentheses:
      closer = ")"
      kind = .parentheses
    case "{" where configuration.pairsBlocks:
      closer = "}"
      kind = .blocks
    default:
      return false
    }
    guard range == selection, range.length > 0 || canOpenDelimiter(at: range.location) else { return false }

    let selectedText = source.substring(with: range)
    let opening = NSRange(location: range.location, length: replacement.utf16.count)
    let interior = NSRange(location: opening.upperBound, length: range.length)
    let closing = NSRange(location: interior.upperBound, length: closer.utf16.count)
    guard applyDelimiterEdit(replacement + selectedText + closer, replacing: range, selecting: interior) else {
      return false
    }
    delimiterPairing.add(.init(kind: kind, opening: opening, closing: closing, closer: closer))
    return true
  }

  /// Wraps selected lines using the same keyword pair and indentation as Return.
  func wrapSelectionInBlockKeywords() {
    guard isEditable, let configuration = delimiterConfiguration, configuration.pairsBlocks,
          let keywords = configuration.blockKeywords, let selection = delimiterSelection, selection.length > 0,
          let source = optCodeStorage?.string as NSString?, Range(selection, in: source as String) != nil
    else { return }

    let base = lineIndentation(in: source, before: selection.location)
    let indent = indentation.defaultIndentation
    let selected = source.substring(with: selection)
    let lines = selected.split(separator: "\n", omittingEmptySubsequences: false)
    let body = base + lines.map { indent + $0 }.joined(separator: "\n")
    let prefix = keywords.open + "\n"
    let suffix = "\n" + base
    let contentRange = NSRange(location: selection.location + prefix.utf16.count, length: body.utf16.count)
    let closerRange = NSRange(location: contentRange.upperBound + suffix.utf16.count, length: keywords.close.utf16.count)
    if applyDelimiterEdit(prefix + body + suffix + keywords.close, replacing: selection, selecting: contentRange) {
      delimiterPairing.add(.init(kind: .blocks, opening: NSRange(location: selection.location, length: keywords.open.utf16.count),
                                 closing: closerRange, closer: keywords.close, isKeywordBlock: true))
    }
  }

  private var delimiterSelection: NSRange? {
    #if os(macOS)
    return selectedRanges.count == 1 ? selectedRange() : nil
    #else
    return selectedRange
    #endif
  }

  private func selectDelimiterRange(_ range: NSRange) {
    #if os(macOS)
    setSelectedRange(range)
    #else
    selectedRange = range
    #endif
    scrollRangeToVisible(range)
  }

  /// Uses the native text input path so the replacement is one undoable edit.
  private func applyDelimiterEdit(_ text: String, replacing range: NSRange, selecting selection: NSRange) -> Bool {
    guard let contents = optCodeStorage?.string as NSString? else { return false }
    let inserted = NSRange(location: range.location, length: text.utf16.count)
    let expectedLength = contents.length - range.length + inserted.length
    delimiterPairing.isApplyingEdit = true
    defer { delimiterPairing.isApplyingEdit = false }
    #if os(macOS)
    breakUndoCoalescing()
    insertText(text, replacementRange: range)
    breakUndoCoalescing()
    #else
    guard let start = position(from: beginningOfDocument, offset: range.location),
          let end = position(from: start, offset: range.length),
          let textRange = textRange(from: start, to: end) else { return false }
    replace(textRange, withText: text)
    #endif
    guard let updated = optCodeStorage?.string as NSString?, updated.length == expectedLength,
          updated.substring(with: inserted) == text else { return false }
    selectDelimiterRange(selection)
    return true
  }

  private func pairBlockOnReturn(in range: NSRange, source: NSString,
                                 configuration: CodeEditor.DelimiterPairingConfiguration) -> Bool {
    guard configuration.pairsBlocks, let keywords = configuration.blockKeywords, range.length == 0,
          let storage = optCodeStorage, let delegate = storage.delegate as? CodeStorageDelegate else { return false }
    let line = source.lineRange(for: range)
    let before = source.substring(with: NSRange(location: line.location, length: range.location - line.location))
    let after = source.substring(with: NSRange(location: range.location, length: line.upperBound - range.location))
    let trimmed = before.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasSuffix(keywords.open), after.allSatisfy(\.isWhitespace) else { return false }

    let trailing = before.reversed().prefix(while: { $0 == " " || $0 == "\t" }).count
    let opening = NSRange(location: range.location - trailing - keywords.open.utf16.count, length: keywords.open.utf16.count)
    guard storage.tokenOnly(at: opening.location)?.range == opening,
          storage.tokenOnly(at: opening.location)?.token == .keyword,
          !delegate.lineMap.isWithinComment(range: opening)
    else { return false }

    let base = lineIndentation(in: source, before: range.location)
    // Keep an existing same-level closer, but allow a new nested block before its parent's end.
    let remainder = source.substring(from: range.location).drop(while: \.isWhitespace)
    let nextLocation = source.length - remainder.utf16.count
    if remainder.hasPrefix(keywords.close),
       remainder.dropFirst(keywords.close.count).first.map({ !$0.isLetter && !$0.isNumber && $0 != "_" }) ?? true,
       lineIndentation(in: source, before: nextLocation) == base,
       !delimiterPairing.pairs.contains(where: { $0.closing.location == nextLocation }) {
      return false
    }

    let prefix = "\n" + base + indentation.defaultIndentation
    let whitespace = prefix + "\n" + base
    let caret = NSRange(location: range.location + prefix.utf16.count, length: 0)
    let closing = NSRange(location: range.location + whitespace.utf16.count, length: keywords.close.utf16.count)
    let existingWhitespace = source.substring(with: NSRange(location: opening.upperBound, length: range.location - opening.upperBound))
    guard applyDelimiterEdit(whitespace + keywords.close, replacing: range, selecting: caret) else { return false }
    delimiterPairing.add(.init(kind: .blocks, opening: opening, closing: closing, closer: keywords.close, isKeywordBlock: true,
                               emptyBlock: existingWhitespace + whitespace))
    return true
  }

  /// Skips an existing closer on its line, or after Return confirms a closer on the preceding blank line.
  private func completeBlockCloser(_ replacement: String, at range: NSRange, in source: NSString) -> Bool {
    guard range.length == 0, let pair = delimiterPairing.pairs.last(where: {
      $0.isKeywordBlock && $0.closing.location >= range.location
        && (replacement == "\n" || ($0.closing.location == range.location && $0.closer.last.map(String.init) == replacement))
    }) else { return false }

    let prefix = replacement == "\n" ? pair.closer : String(pair.closer.dropLast())
    let start = range.location - prefix.utf16.count
    guard start >= pair.opening.upperBound,
          source.substring(with: NSRange(location: start, length: prefix.utf16.count)) == prefix,
          source.substring(with: NSRange(location: range.location, length: pair.closing.location - range.location))
            .allSatisfy(\.isWhitespace) else { return false }
    let line = source.lineRange(for: NSRange(location: start, length: 0))
    guard source.substring(with: NSRange(location: line.location, length: start - line.location))
      .allSatisfy(\.isWhitespace) else { return false }
    let selection = NSRange(location: pair.closing.upperBound - prefix.utf16.count, length: 0)
    return applyDelimiterEdit("", replacing: NSRange(location: start, length: prefix.utf16.count), selecting: selection)
  }

  private func lineIndentation(in source: NSString, before location: Int) -> String {
    let line = source.lineRange(for: NSRange(location: location, length: 0))
    let prefix = source.substring(with: NSRange(location: line.location, length: location - line.location))
    return String(prefix.prefix(while: { $0 == " " || $0 == "\t" }))
  }

  private func canOpenDelimiter(at location: Int) -> Bool {
    guard let storage = optCodeStorage, let delegate = storage.delegate as? CodeStorageDelegate else { return false }
    if delegate.lineMap.isWithinComment(range: NSRange(location: location, length: 0)) { return false }
    if let token = storage.tokenOnly(at: location), location > token.range.location {
      if token.token == .string || token.token == .character { return false }
      if (storage.string as NSString).substring(with: token.range).hasPrefix("`") { return false }
    }
    return true
  }
}

private extension CodeEditor.DelimiterPairingConfiguration {
  func enables(_ kind: DelimiterPairing.Kind) -> Bool {
    switch kind {
    case .quotes: pairsQuotes
    case .parentheses: pairsParentheses
    case .blocks: pairsBlocks
    }
  }
}
#endif
