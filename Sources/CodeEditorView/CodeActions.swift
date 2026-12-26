//
//  CodeActions.swift
//  
//
//  Created by Manuel M T Chakravarty on 31/01/2023.
//

import Combine
import SwiftUI
import os

import LanguageSupport


private let logger = Logger(subsystem: "org.justtesting.CodeEditorView", category: "CodeActions")


#if os(iOS) || os(visionOS)

// MARK: -
// MARK: UIKit version

extension CodeView {

  // TODO: Code actions still need to be implemented for iOS
  func infoAction() {
  }
}


#elseif os(macOS)

// MARK: -
// MARK: AppKit version

// MARK: Code info support

/// Popover used to display the result of an info code query.
///
final class InfoPopover: NSPopover {

  /// Create an info popover with the given view displaying the code info.
  ///
  /// - Parameter view: the view displaying the queried code information.
  ///
  init(displaying view: any View, width: CGFloat) {
    super.init()
    let rootView = ViewThatFits(in: .vertical) {

        // The info view without a scroll view if it is small enough to fit vertically.
        AnyView(view).padding().fixedSize(horizontal: false, vertical: true)

        // The info view wrapped in a scroll view if it exceeds the popover.
        ScrollView(.vertical){ AnyView(view).padding() }
      }
      .frame(width: width)
      .frame(maxHeight: 800)
      .environment(\.openURL, OpenURLAction{ url in
        print(url)
//        Task {
//          try await NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/Applications/Safari.app"), configuration: .init())
//        }
//        return .systemAction(URL(string: "safari://")!)
        return .handled
      })
    let hostingController = NSHostingController(rootView: rootView)
    hostingController.sizingOptions = [.standardBounds, .preferredContentSize]
    contentViewController = hostingController
    behavior = .transient
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

extension CodeView {

  /// Retain and display the given info popover.
  ///
  /// - Parameters:
  ///   - infoPopover: The new info popover to be displayed.
  ///   - range: The range of characters that the popover ought to refer to.
  ///
  @MainActor
  func show(infoPopover: InfoPopover, for range: NSRange) {

    // If there is already a popover, close it first.
    self.infoPopover?.close()

    self.infoPopover = infoPopover

    let screenRect         = firstRect(forCharacterRange: range, actualRange: nil),
        nonEmptyScreenRect = if screenRect.isEmpty {
                               NSRect(origin: screenRect.origin, size: CGSize(width: 1, height: 1))
                             } else { screenRect },
        windowRect         = window!.convertFromScreen(nonEmptyScreenRect)

    infoPopover.show(relativeTo: convert(windowRect, from: nil), of: self, preferredEdge: .maxY)
  }

  func infoAction() {
    guard let languageService = optLanguageService else { return }

    let width = min((window?.frame.width ?? 250) * 0.75, 500)

    let range = selectedRange()
    Task {
      do {
        if let info = try await languageService.info(at: range.location) {

          showFindIndicator(for: info.anchor ?? range)
          show(infoPopover: InfoPopover(displaying: info.view, width: width), for: info.anchor ?? range)

        }
      } catch let error { logger.trace("Info action failed: \(error.localizedDescription)") }
    }
  }
}


// MARK: Completions support

/// The various operations that arise through the user interacting with the completion panel.
///
public enum CompletionProgress {

  /// Cancel code completion (e.g., user pressed ESC).
  ///
  case cancel

  /// Completion selected and the range it replaces if available.
  ///
  case completion(Completions.Completion)

  /// Addtional keystroke to refine the search.
  ///
  case input(NSEvent)
}

/// Panel used to display completions.
///
final class CompletionPanel: NSPanel {

  struct CompletionView: View {
    @Bindable var viewState: ObservableViewState
    var language: LanguageConfiguration = .none
    var theme: Theme = .defaultLight
    var accept: (Int) -> Void = { _ in }

    @FocusState private var isFocused: Bool

    @ViewBuilder
    var completionsList: some View {

      if viewState.completions.items.isEmpty { Text("No Completions").padding() }
      else {
        List(viewState.completions.items, selection: $viewState.selection) { item in
          AnyView(item.rowView(viewState.selection == item.id))
            .lineLimit(1)
            .truncationMode(.middle)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
        }
        // The list's primary action handles double-click and resolves the clicked row's identity.
        .contextMenu(forSelectionType: Int.self) { _ in
        } primaryAction: { ids in
          if let id = ids.first { accept(id) }
        }
      }
    }

    /// Renders a code detail without adding a second editable text view to the popup.
    private func codePreview(_ code: String) -> some View {
      Text(Self.highlightedCode(code, language: language, theme: theme))
        .font(Font(theme.font))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color(nsColor: theme.backgroundColour), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Uses the editor's storage delegate and token-to-colour mapping for read-only code.
    static func highlightedCode(_ code: String, language: LanguageConfiguration, theme: Theme) -> AttributedString {
      let storage = CodeStorage(theme: theme)
      let delegate = CodeStorageDelegate(with: language, isPreview: true, setText: { _ in })
      storage.delegate = delegate
      storage.replaceCharacters(in: .zero, with: code)
      var result = AttributedString(code)
      result.foregroundColor = Color(nsColor: theme.textColour)
      withExtendedLifetime(delegate) {
        storage.enumerateTokens(in: NSRange(location: 0, length: storage.length)) { token in
          guard let range = Range(token.range, in: result) else { return }
          result[range].foregroundColor = Color(nsColor: storage.colour(for: token))
        }
      }
      return result
    }

    var body: some View {
      Group {
        if viewState.completions.items.isEmpty {

          Text("No Completions")
            .focusable(true)
            .focusEffectDisabled()
            .frame(width: 200, height: 50)
            .background(Color(nsColor: .windowBackgroundColor))
            .focused($isFocused)

        } else {

          VStack(alignment: .leading, spacing: 0) {

            completionsList
              .focused($isFocused)

            Divider()
              .overlay(.gray.opacity(0.5))
              .frame(height: 0.5)

            if let selectedCompletion = (viewState.completions.items.first{ $0.id == viewState.selection }) {
              ScrollView {
                HStack {
                  if let code = selectedCompletion.documentationCode {
                    codePreview(code)
                  } else {
                    AnyView(selectedCompletion.documentationView)
                  }
                  Spacer()
                }
                .padding([.top, .bottom], 2)
              }
              .padding([.leading], 8)
              .frame(maxWidth: .infinity, minHeight: 100)
            }

          }
          .frame(minWidth: 400, maxWidth: .infinity, minHeight: 300, maxHeight: 500)
          .background(Color(nsColor: .windowBackgroundColor))

        }
      }
      .ignoresSafeArea()
      .clipShape(RoundedRectangle(cornerRadius: 10))
      .overlay {
        RoundedRectangle(cornerRadius: 10)
          .stroke(.gray.opacity(0.5))
      }
      .onAppear{ isFocused = true }
    }
  }

  class HostedCompletionView: NSHostingView<CompletionView> {

    override func becomeFirstResponder() -> Bool {

      // This is very dodgy, but I just don't know another way to make the initial first responder a SwiftUI view
      // somewhere inside the guts of this hosting view.
      DispatchQueue.main.async { [self] in
        window!.selectKeyView(following: self)
      }
      return true
    }

    @MainActor
    override func keyDown(with event: NSEvent) {
      guard let window = window as? CompletionPanel else { super.keyDown(with: event); return }

      if event.keyCode == keyCodeDownArrow || event.keyCode == keyCodeUpArrow {

        // Pass arrow keys to the panel view
        super.keyDown(with: event)

      } else if event.keyCode == keyCodeReturn || event.keyCode == keyCodeTab {

        window.acceptCompletion(id: window.viewState.selection)

      } else if event.keyCode == keyCodeESC {

        // cancel completion on ESC
        window.progressHandler?(.cancel)

      } else if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {

        // cancel completion and pass event on on any editing commands
        window.progressHandler?(.input(event))
        window.close()

      } else {

        // just pass on on anything we don't know about
        window.progressHandler?(.input(event))

      }
    }
  }

  /// This class encapsulates the state that may change while a completion panel is being displayed. It needs to be
  /// observable, such that SwiftUI views update properly on states changes.
  ///
  @Observable
  class ObservableViewState {
    var selection:   Int?        = nil
    var completions: Completions

    init(completions: Completions = .none) {
      self.selection   = nil
      self.completions = completions
    }
  }

  /// The current set of completions and the `id` of the currently selected item from the completions.
  ///
  private(set) var viewState: ObservableViewState = ObservableViewState()

  /// Whenever there is progress in the completion interaction, this is fed back to the code view by reporting
  /// progress via this handler.
  ///
  /// NB: Whenver a finalising completion progress is being reported, this property is reset to `nil`. This allows
  ///     sending a `.cancel` from `close()` without risk of a superflous progress message.
  ///
  var progressHandler: ((CompletionProgress) -> Void)?

  /// The content view at its precise type.
  ///
  private let hostingView: HostedCompletionView

  /// The observer for the 'didResignKeyNotification' notification.
  ///
  private var didResignObserver: NSObjectProtocol?
  
  /// The task resolving completion items (if active).
  ///
  private var resolveTask: Task<Void, any Error>?

  init() {
    hostingView = HostedCompletionView(rootView: CompletionView(viewState: viewState))
    hostingView.sizingOptions = [.maxSize, .minSize]

    super.init(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
               styleMask: [.nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
    collectionBehavior.insert(.fullScreenAuxiliary)
    isFloatingPanel             = true
    titleVisibility             = .hidden
    titlebarAppearsTransparent  = true
    isMovableByWindowBackground = false
    hidesOnDeactivate           = true
    animationBehavior           = .utilityWindow
    backgroundColor             = .clear

    standardWindowButton(.closeButton)?.isHidden       = true
    standardWindowButton(.miniaturizeButton)?.isHidden = true
    standardWindowButton(.zoomButton)?.isHidden        = true

    contentView = hostingView

    self.didResignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                    object: self,
                                                                    queue: nil) { [weak self] _notification in

      self?.close()
    }
  }

  deinit {
    if let didResignObserver { NotificationCenter.default.removeObserver(didResignObserver) }
  }

  override var canBecomeKey: Bool { true }

  override func close() {
    // We cancel the completion process if the window gets closed (and the `progressHandler` is still active (i.e., it
    // is non-`nil`).
    if isKeyWindow { progressHandler?(.cancel) }
    super.close()
  }

  /// Commits the current item for both keyboard acceptance and a double-clicked list row.
  func acceptCompletion(id: Int?) {
    guard let item = viewState.completions.items.first(where: { $0.id == id }) else {
      progressHandler?(.cancel)
      return
    }
    progressHandler?(.completion(item))
  }

  /// Set a list of completions and ensure that the completion panel is shown if the completion list is non-empty.
  ///
  /// - Parameters:
  ///   - completions: The new list of completions.
  ///   - screenRect: The rectangle enclosing the range of characters that form the prefix of the word that is being
  ///       completed. If no `rect` is provided, it is assumed that the last provided one is still valid. The
  ///       rectangle is in screen coordinates.
  ///   - explicitTrigger: The completion computation was explicitly triggered.
  ///   - language: The active editor configuration used for code previews.
  ///   - theme: The active editor palette and font used for code previews.
  ///   - handler: Closure used to report progress in the completion interaction back to the code view.
  ///
  /// The completion panel gets aligned such that `rect` leading aligns with the completion labels in the completion
  /// panel.
  ///
  func set(completions: Completions,
           anchoredAt screenRect: CGRect? = nil,
           explicitTrigger: Bool,
           language: LanguageConfiguration = .none,
           theme: Theme = .defaultLight,
           handler: @escaping (CompletionProgress) -> Void)
  {
    // Cancel any still running reolve task before updating the completions that are being resolved; otherwise, we can
    // get oout-of-bounds indexing.
    resolveTask?.cancel()
    var completions = completions

    completions.items.sort()

    self.viewState       = ObservableViewState(completions: completions)
    self.progressHandler = handler

    if let screenRect {
      // FIXME: the panel needs to be above or below the rectangle depending on its position and size
      // FIXME: the panel needs to be aligned at the completion labels and not at its leading edge
      setFrameTopLeftPoint(CGPoint(x: screenRect.minX, y: screenRect.minY))
    }

    // The initial selection is the first item marked as selected, if any, or otherwise, the first item in the list.
    viewState.selection = if let selected = (completions.items.first{ $0.selected }) { selected.id }
                          else { completions.items.first?.id }

    // Update the view and show the window if and only if there are completion items to show.
    if completions.items.isEmpty && !explicitTrigger { close() }
    else {

      hostingView.rootView = CompletionView(viewState: self.viewState, language: language, theme: theme) { [weak self] id in
        self?.acceptCompletion(id: id)
      }
      if !isVisible {

        makeKeyAndOrderFront(nil)
        Task {
          makeFirstResponder(contentView)
        }

      }

      // Refine all refinable items.
      resolveTask = Task { @MainActor [weak self] in
        guard let self else { return }
        for item in self.viewState.completions.items.enumerated() {
          if let refinedItem = try? await item.element.refine() {

            try Task.checkCancellation()    // NB: Important if a new completion request has been made in the meantime.
            self.viewState.completions.items[item.offset] = refinedItem
          }
        }
      }
    }
  }
}


#Preview {
  @Previewable @State var viewState
    = CompletionPanel.ObservableViewState(completions:
                                            Completions(isIncomplete: false,
                                                        items: [
                                                          Completions.Completion(id: 1,
                                                                                 rowView: { _ in Text("foo") },
                                                                                 documentationView: Text("Best function!"),
                                                                                 selected: false,
                                                                                 sortText: "foo",
                                                                                 filterText: "foo",
                                                                                 insertText: "foo",
                                                                                 insertRange: NSRange(location: 0, length: 1),
                                                                                 commitCharacters: [],
                                                                                 refine: { nil }),
                                                          Completions.Completion(id: 2,
                                                                                 rowView: { _ in Text("fop") },
                                                                                 documentationView: Text("Second best function!"),
                                                                                 selected: false,
                                                                                 sortText: "fop",
                                                                                 filterText: "fop",
                                                                                 insertText: "fop",
                                                                                 insertRange: NSRange(location: 0, length: 1),
                                                                                 commitCharacters: [],
                                                                                 refine: { nil }),
                                                          Completions.Completion(id: 3,
                                                                                 rowView: { _ in Text("fabc") },
                                                                                 documentationView: Text("My best function!"),
                                                                                 selected: false,
                                                                                 sortText: "fabc",
                                                                                 filterText: "fabc",
                                                                                 insertText: "fabc",
                                                                                 insertRange: NSRange(location: 0, length: 1),
                                                                                 commitCharacters: [],
                                                                                 refine: { nil }),
                                                        ]))

  CompletionPanel.CompletionView(viewState: viewState)
}

extension CodeView {

  /// Select the first field only after the text view has accepted the completion edit.
  func beginCompletionPlaceholders(_ ranges: [NSRange], insertedText: String, at location: Int) {
    guard !ranges.isEmpty, let storage = textStorage else { return }
    let insertedLength = insertedText.utf16.count
    let insertion = NSRange(location: location, length: insertedLength)
    guard insertion.upperBound <= storage.length,
          (storage.string as NSString).substring(with: insertion) == insertedText,
          ranges.allSatisfy({
            $0.location >= 0 && $0.location <= insertedLength
              && $0.length >= 0 && $0.length <= insertedLength - $0.location
              && Range($0, in: insertedText) != nil
          }),
          zip(ranges, ranges.dropFirst()).allSatisfy({ $0.upperBound <= $1.location })
    else { return }
    completionPlaceholders = ranges.map { NSRange(location: location + $0.location, length: $0.length) }
    completionPlaceholders.append(NSRange(location: insertion.upperBound, length: 0))
    selectCompletionPlaceholder(completionPlaceholders[0])
  }

  /// Updates the active field and shifts following fields after an edit within the active field.
  func updateCompletionPlaceholders(after edit: NSRange, lengthDelta: Int) {
    guard let active = completionPlaceholders.first else { return }
    let oldLength = edit.length - lengthDelta
    guard undoManager?.isUndoing != true, undoManager?.isRedoing != true,
          edit.location >= active.location, oldLength >= 0,
          edit.location + oldLength <= active.upperBound
    else {
      completionPlaceholders.removeAll()
      return
    }
    completionPlaceholders[0].length += lengthDelta
    for index in completionPlaceholders.indices.dropFirst() {
      completionPlaceholders[index].location += lengthDelta
    }
  }

  /// Advances to the next field or places the caret at the end of the inserted text.
  func advanceCompletionPlaceholder() -> Bool {
    guard let active = completionPlaceholders.first else { return false }
    let selection = selectedRange()
    guard selection.location >= active.location, selection.upperBound <= active.upperBound else {
      completionPlaceholders.removeAll()
      return false
    }
    completionPlaceholders.removeFirst()
    guard let next = completionPlaceholders.first else { return false }
    if completionPlaceholders.count == 1 { completionPlaceholders.removeAll() }
    selectCompletionPlaceholder(next)
    return true
  }

  /// Ends the session when the user moves the caret outside the active field.
  func endCompletionIfSelectionLeftPlaceholder() {
    guard let active = completionPlaceholders.first else { return }
    let selection = selectedRange()
    if selectedRanges.count != 1 || selection.location < active.location || selection.upperBound > active.upperBound {
      completionPlaceholders.removeAll()
    }
  }

  private func selectCompletionPlaceholder(_ range: NSRange) {
    setSelectedRange(range)
    scrollRangeToVisible(range)
  }

  /// Cancel pending results and discard the current insertion callback.
  @MainActor
  func dismissCompletions() {
    completionTask?.cancel()
    completionPanel.progressHandler = nil
    if completionPanel.isVisible { completionPanel.close() }
  }

  /// Sets a new list of completions and positions the completions panel such that it aligned with the given character
  /// range.
  ///
  /// - Parameters:
  ///   - completions: The new list of completions to be displayed.
  ///   - range: The characters range at whose leading edge the completion panel is to be aligned.
  ///   - explicitTrigger: The completion computation was explicitly triggered.
  ///
  ///   - isCurrent: Whether the editor still matches the context used for these completions.
  @MainActor
  func show(completions: Completions,
            for range: NSRange,
            explicitTrigger: Bool,
            isCurrent: @escaping () -> Bool) {

    completionPanel.set(completions: completions, 
                        anchoredAt: firstRect(forCharacterRange: range, actualRange: nil),
                        explicitTrigger: explicitTrigger,
                        language: language,
                        theme: theme) {
      [weak self] completionProgress in

      switch completionProgress {

      case .cancel:
        self?.dismissCompletions()

      case .completion(let item):
        guard let self else { return }
        let replacement = item.insertRange ?? range
        if isCurrent(), let length = textStorage?.length,
           replacement.location >= 0, replacement.location <= length,
           replacement.length >= 0, replacement.length <= length - replacement.location
        {
          breakUndoCoalescing()
          self.insertText(item.insertText, replacementRange: replacement)
          breakUndoCoalescing()
          beginCompletionPlaceholders(item.placeholders, insertedText: item.insertText, at: replacement.location)
        }
        dismissCompletions()

      case .input(let event):
        self?.interpretKeyEvents([event])
      }
    }
  }

  /// Actually do query the language service for code completions and display them.
  ///
  /// - Parameters:
  ///   - location: The character location for which code completions are requested.
  ///   - explicitTrigger: The completion computation was explicitly triggered.
  ///
  func computeAndShowCompletions(at location: Int, explicitTrigger: Bool) async throws {
    guard completionPlaceholders.isEmpty, isEditable, !hasMarkedText(), let languageService = optLanguageService,
          selectedRanges == [NSValue(range: NSRange(location: location, length: 0))]
    else { return }

    let source = string
    let selection = selectedRanges
    let isCurrent = { [weak self, weak languageService] in
      guard let self, let languageService else { return false }
      return self.window != nil && self.isEditable && !self.hasMarkedText()
        && self.optLanguageService === languageService && self.selectedRanges == selection && self.string == source
    }

    do {

      let reason: CompletionTriggerReason = if completionPanel.isKeyWindow { .incomplete } else { .standard },
          completions                     = try await languageService.completions(at: location, reason: reason)
      try Task.checkCancellation()   // may have been cancelled in the meantime due to further user action
      guard isCurrent(),
            explicitTrigger || window?.isKeyWindow == true || completionPanel.isKeyWindow
      else { return }
      show(completions: completions, for: rangeForUserCompletion, explicitTrigger: explicitTrigger, isCurrent: isCurrent)

    } catch let error { logger.trace("Completion action failed: \(error.localizedDescription)") }
  }
  
  /// Explicitly user initiated completion action by a command or trigger character.
  ///
  func completionAction() {

    // Stop any already running completion task
    completionTask?.cancel()

    // If we already show the completion panel close it — we want the shortcut to toggle visbility. Otherwise,
    // initiate a completion task.
    if completionPanel.isKeyWindow {

      completionPanel.close()

    } else {

      let location = selectedRange().location
      if let codeStorageDelegate = optCodeStorage?.delegate as? CodeStorageDelegate,
         !codeStorageDelegate.lineMap.isWithinComment(range: NSRange(location: location, length: 0))
      {
        completionTask = Task {
          try await computeAndShowCompletions(at: location, explicitTrigger: true)
        }
      }

    }
  }
  
  /// FIXME: This is language dependent and should take the language configuration into account. (In Haskell, it
  /// FIXME: should, .e.g., include "'" as well.)
  private static let identifierCharacterSet = CharacterSet.alphanumerics.union(.init(charactersIn: "_"))

  /// Debounces completion for a newly typed identifier character at the end of a prefix.
  /// Explicit requests do not use this gate.
  func considerCompletionFor(range: NSRange, typedCharacter edit: NSRange?) {
    completionTask?.cancel()
    guard isEditable, !hasMarkedText(), completionPlaceholders.isEmpty,
          optLanguageService != nil,
          let edit, let storage = optCodeStorage,
          let delegate = storage.delegate as? CodeStorageDelegate,
          selectedRanges == [NSValue(range: NSRange(location: range.upperBound, length: 0))],
          Self.canAutomaticallyComplete(storage.string, prefix: range, typedCharacter: edit,
                                        panelIsOpen: completionPanel.isKeyWindow),
          !delegate.lineMap.isWithinComment(range: NSRange(location: range.upperBound, length: 0))
    else {
      dismissCompletions()
      return
    }

    let source = storage.string
    completionTask = Task { [weak self] in
      guard let self else { return }
      if !self.completionPanel.isKeyWindow {
        try await Task.sleep(for: .milliseconds(450))
      }
      guard self.string == source, self.window?.isKeyWindow == true || self.completionPanel.isKeyWindow else { return }
      try await self.computeAndShowCompletions(at: range.upperBound, explicitTrigger: false)
    }
  }

  /// Checks the actual edit rather than trusting the native completion range to exclude punctuation.
  static func canAutomaticallyComplete(_ source: String, prefix: NSRange, typedCharacter edit: NSRange,
                                       panelIsOpen: Bool) -> Bool {
    guard let prefixRange = Range(prefix, in: source), let editRange = Range(edit, in: source),
          prefixRange.upperBound == editRange.upperBound,
          prefixRange.lowerBound <= editRange.lowerBound,
          !editRange.isEmpty,
          source[editRange].unicodeScalars.allSatisfy(identifierCharacterSet.contains)
    else { return false }

    let word = source[prefixRange]
    guard word.count >= (panelIsOpen ? 1 : 3),
          word.unicodeScalars.allSatisfy(identifierCharacterSet.contains),
          word.unicodeScalars.contains(where: CharacterSet.letters.contains)
    else { return false }

    return prefixRange.upperBound == source.endIndex
      || !source[prefixRange.upperBound].unicodeScalars.contains(where: identifierCharacterSet.contains)
  }

}

#endif
