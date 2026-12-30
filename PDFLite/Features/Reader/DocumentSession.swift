import AppKit
import Observation
import os.log
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Snapshot of the bibliography entry being previewed plus the on-screen anchor used to position
/// the floating panel. `destination` is the original link destination (when known); we use it for
/// the "jump" button so the user lands at the exact entry instead of the top of the page.
/// Equality intentionally ignores `destination` since `PDFDestination` doesn't conform to
/// `Equatable`, and the entry+anchor pair is enough to detect "is this the same preview".
struct ReferencePreviewState {
    let entry: ReferenceEntry
    let anchor: NSRect
    let destination: PDFDestination?
}

extension ReferencePreviewState: Equatable {
    static func == (lhs: ReferencePreviewState, rhs: ReferencePreviewState) -> Bool {
        lhs.entry == rhs.entry && lhs.anchor == rhs.anchor
    }
}

/// Pending password prompt for an encrypted PDF. Holds the session reservation while the
/// unlock sheet is open so duplicate opens focus this window instead of spawning another tab.
struct LockedDocumentPrompt: Equatable {
    let url: URL
    var errorMessage: String?

    var fileName: String {
        RemoteDocumentLibrary.displayName(forFileName: url.lastPathComponent)
    }
}

/// Snapshot of a hovered highlight's bound translation plus its screen-space anchor rect.
struct HighlightPreviewState: Equatable {
    let item: HighlightItem
    let anchor: NSRect
}

/// Snapshot of a floating Figure/Table preview card plus its pin and full-page view toggles.
struct FigurePreviewState: Equatable {
    let id: UUID
    var content: FigurePreviewContent
    let anchor: NSRect
    var isPinned: Bool = false
    var showsFullPage: Bool = false

    static func == (lhs: FigurePreviewState, rhs: FigurePreviewState) -> Bool {
        lhs.id == rhs.id
            && lhs.anchor == rhs.anchor
            && lhs.isPinned == rhs.isPinned
            && lhs.showsFullPage == rhs.showsFullPage
    }
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case outline
    case thumbnails
    case annotations

    var id: String { rawValue }
    var label: String {
        switch self {
        case .outline: return "目录"
        case .thumbnails: return "缩略图"
        case .annotations: return "标注"
        }
    }
    var systemImage: String {
        switch self {
        case .outline: return "list.bullet.indent"
        case .thumbnails: return "rectangle.grid.2x2"
        case .annotations: return "highlighter"
        }
    }
}

/// Unified toolbar/menu layout selection: standard PDFKit reading modes plus the zoom-driven
/// multi-column overview grid. Persisted `displayMode` remains single/two-up only.
enum ReaderLayoutSelection: Hashable {
    case singlePageContinuous
    case twoUpContinuous
    case multiColumn
}

@MainActor
@Observable
final class DocumentSession {
    private let logger = Logger(subsystem: "com.pdflite.app", category: "DocumentSession")

    // MARK: - Document state
    private(set) var fileURL: URL?
    private(set) var openingURL: URL?
    /// Banner state: transient failures auto-clear, standing conditions stay until dismissed or
    /// the document changes. Views read `persistenceNotice`; everything posts through `notices`.
    let notices = NoticeBoard()
    var persistenceNotice: SessionNotice? { notices.current }
    @ObservationIgnored let documentRepository: DocumentRepository
    @ObservationIgnored private let annotationRepository: AnnotationRepository
    let recall: RecallLibrary
    // A visit is independent of the shelf we may already have opened this paper from.
    private(set) var recallVisit: RecallLibrary?
    @ObservationIgnored private weak var previousReaderFocus: NSView?
    var isVisitingRecall: Bool { recallVisit != nil }
    var canVisitRecall: Bool {
        hasDocument && !isOverviewGridActive && annotationReview == nil &&
            regionDraft == nil && !regionArmed && !regionWritePending
    }

    func toggleRecallVisit() {
        if isVisitingRecall { endRecallVisit(); return }
        // Option-drag starts a capture directly, without arming the toolbar button.
        guard canVisitRecall, pdfView?.regionCapture.dragging != true else { return }
        figureReading = nil
        let window = hostWindow ?? pdfView?.window
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            previousReaderFocus = editor.delegate as? NSView
        } else {
            previousReaderFocus = window?.firstResponder as? NSView
        }
        let visit = RecallLibrary(repository: annotationRepository)
        visit.isPresented = true
        recallVisit = visit
        window?.makeFirstResponder(nil)
    }

    func endRecallVisit() {
        guard let visit = recallVisit else { return }
        visit.previewID = nil
        recallVisit = nil
        defer { previousReaderFocus = nil }
        guard let window = hostWindow ?? pdfView?.window else { return }
        if let focus = previousReaderFocus, focus.window === window, window.makeFirstResponder(focus) { return }
        if let pdfView, pdfView.window === window { window.makeFirstResponder(pdfView) }
    }
    private weak var visitOrigin: DocumentSession?
    private var originURL: URL?
    func setReadingOrigin(_ source: DocumentSession?) {
        visitOrigin = source
        originURL = source?.requestedURL
    }
    private var availableReader: DocumentSession? {
        guard let source = visitOrigin, source.hostWindow != nil, source.hasDocument,
              source.requestedURL == originURL else { return nil }
        return source
    }
    var returnsToReader: Bool { availableReader != nil }
    weak var recallOrigin: DocumentSession?
    private var availableShelf: DocumentSession? {
        guard let origin = recallOrigin, origin.canAcceptOpen, origin.hostWindow != nil else { return nil }
        return origin
    }

    var returnsToRecall: Bool { (availableShelf ?? self).recall.isPresented }
    var shelfActionTitle: String {
        if let source = availableReader { return "回到「\(source.title)」第 \(source.currentPageIndex + 1) 页" }
        return returnsToRecall ? "回到回顾" : "回到书架"
    }

    func returnToShelf() {
        if let window = availableReader?.hostWindow {
            setReadingOrigin(nil)
            window.makeKeyAndOrderFront(nil)
        } else if let window = availableShelf?.hostWindow {
            recallOrigin = nil
            window.makeKeyAndOrderFront(nil)
        } else {
            closeDocument()
        }
    }
    @ObservationIgnored private var pendingRecall: (documentID: Int64, groupID: String)?
    @ObservationIgnored private let translationRepository: TranslationRepository
    @ObservationIgnored private let didOpenDocument: (URL) -> Void
    /// Called when an open is refused because the file is gone, so stale recents entries
    /// (bookshelf cards, 最近打开 menu) don't fail the same way on every click.
    @ObservationIgnored private let didFindMissingFile: (URL) -> Void
    /// Full-file content hash. Injectable so tests can hold the hash back and interleave view
    /// attachment with it, the ordering that decides whether a moved file's saved position lands.
    @ObservationIgnored private let fileHasher: @Sendable (URL) throws -> String
    /// PDF parsing, injectable so tests can hand back documents PDFKit itself won't produce
    /// (e.g. one with no pages) to exercise the open-failure paths.
    @ObservationIgnored private let documentParser: @Sendable (URL) -> ParsedDocument?
    private(set) var document: PDFDocument?
    private(set) var documentId: Int64?
    private(set) var pageCount: Int = 0
    private(set) var currentPageIndex: Int = 0
    var pageEntryRequested = false
    var pageControlsVisible = false
    var canEnterPage: Bool {
        hasDocument && !isOverviewGridActive && !regionArmed && regionFeedback == nil &&
            annotationReview == nil && !isVisitingRecall
    }
    private(set) var loadError: String?
    /// Non-nil while waiting for the user to enter a password for an encrypted PDF.
    private(set) var lockedDocumentPrompt: LockedDocumentPrompt?
    @ObservationIgnored private var pendingLockedDocument: PDFDocument?
    /// Sampled pages had no text layer (likely scanned). Drives a dismissible hint banner.
    private(set) var isLikelyScanned = false
    var scannedHintDismissed = false

    // MARK: - View state
    var displayMode: PDFDisplayMode = .singlePageContinuous {
        didSet {
            if oldValue != displayMode {
                if !isRestoringLocation { userNavigationRevision += 1 }
                scheduleSave()
                schedulePageWarmup(direction: .both, delayMilliseconds: 250)
            }
        }
    }
    private(set) var scaleFactor: CGFloat = 1.0
    /// Integer percentage mirrored from `scaleFactor` only when the rounded value changes, so
    /// sub-percent pinch/zoom ticks don't force `PDFFloatingBar` to rebuild at 120 Hz.
    private(set) var displayedZoomPercent: Int = 100
    /// Multi-column overview grid state (entered by zooming out past threshold or clicking the
    /// toolbar toggle). Orthogonal to persisted `displayMode`.
    private(set) var isOverviewGridActive: Bool = false
    private(set) var overviewColumnCount: Int = 4
    private(set) var overviewScale: CGFloat = 0.40
    /// Dedicated background renderer for overview grid cards (separate CGPDFDocument, 64 MiB cap).
    @ObservationIgnored let pageGridRenderer = PageGridRenderer()
    @ObservationIgnored private var preOverviewScale: CGFloat?
    @ObservationIgnored private var preOverviewAutoScales: Bool = true
    @ObservationIgnored private var lastOverviewTransitionAt: ContinuousClock.Instant?
    @ObservationIgnored private var overviewViewportWidth: CGFloat = 1200
    @ObservationIgnored private var cachedPageAspectRatios: [Int: CGFloat] = [:]
    /// True while the viewport is actively scrolling (drag or momentum). The floating selection
    /// panel hides during scroll and re-presents at the selection's new position on idle.
    private(set) var isViewportScrolling = false
    var isViewportZooming = false
    var isSidebarVisible: Bool = false {
        didSet {
            if !isSidebarVisible { annotationReview = nil }
            if isSidebarVisible && sidebarTab == .outline {
                updateActiveOutlineItem()
            }
        }
    }
    var sidebarTab: SidebarTab = .outline {
        didSet {
            if sidebarTab != .annotations { annotationReview = nil }
            if isSidebarVisible && sidebarTab == .outline {
                updateActiveOutlineItem()
            }
        }
    }
    var isSearchVisible: Bool = false
    /// Lets the user temporarily dismiss the contextual search results list in the sidebar while
    /// keeping the search bar open; resets when a new search starts.
    var isSearchResultsSidebarHidden: Bool = false
    /// Bumped by every ⌘F. `isSearchVisible` can't say "already open, focus the field again", so
    /// the search bar observes this counter instead.
    private(set) var searchFocusRequest = 0
    var isTranslationInspectorVisible: Bool = false

    // MARK: - Outline & search
    private(set) var outlineRoot: OutlineItem?
    /// Outline entry the current page falls under, plus its ancestor chain. The sidebar
    /// highlights the entry, auto-expands the ancestors, and scrolls it into view.
    private(set) var activeOutlineItemID: String?
    private(set) var activeOutlineAncestorIDs: Set<String> = []
    @ObservationIgnored private var outlineFlat: [FlatOutlineEntry] = []
    /// `outlineFlat` re-sorted by pageIndex (stable), so the per-page-turn active-entry lookup
    /// can binary-search instead of scanning the whole outline.
    @ObservationIgnored private var outlineByPage: [FlatOutlineEntry] = []
    var search = SearchService()

    // MARK: - Navigation history (Smart Jump v0)
    var navigation = NavigationHistoryService()

    // MARK: - Translation
    var translation = TranslationService()

    // MARK: - Settings
    @ObservationIgnored let readerSettings: ReaderSettings
    var isPreviewingOriginal = false
    var pageAppearance: PageAppearance {
        isPreviewingOriginal ? .original : readerSettings.pageAppearance
    }

    // MARK: - Selection & annotations
    private(set) var selection: SelectionSnapshot?
    private(set) var selectionRevision: Int = 0
    private(set) var annotationService: AnnotationService?
    private(set) var annotationsReady = false
    /// Logical highlights for the current document, ordered top-to-bottom by page.
    private(set) var highlights: [HighlightItem] = [] {
        didSet {
            if let save = lastBookmarkSave, !highlights.contains(where: { $0.id == save.id }) {
                lastBookmarkSave = nil
            }
            if let feedback = regionFeedback, !highlights.contains(where: { $0.id == feedback.groupID }) {
                regionFeedback = nil
            }
            if let selectedHighlightID, !highlights.contains(where: { $0.id == selectedHighlightID }) {
                self.selectedHighlightID = nil
            }
            if let change = importanceChange, !highlights.contains(where: { $0.id == change.groupID }) {
                importanceChange = nil
            }
            if let peek = bookmarkPeek, !highlights.contains(where: { $0.id == peek.id }) {
                bookmarkPeek = nil
            }
            if let review = regularReview, !highlights.contains(where: { $0.id == review.id }) {
                regularReview = nil
                regionDraft = nil
            }
        }
    }
    private(set) var selectedHighlightID: String?
    /// Only a new save should light up its group. Reloading or remounting
    /// the rail must not replay feedback for an earlier document visit.
    private(set) var lastBookmarkSave: (id: String, until: ContinuousClock.Instant)?

    private func signalBookmarkSave(_ id: String) {
        lastBookmarkSave = (id, .now.advanced(by: .milliseconds(1050)))
    }
    @ObservationIgnored private var insertions: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var importanceWrites: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    struct ImportanceChange: Identifiable, Equatable {
        let id = UUID()
        let groupID: String
        let isImportant: Bool
    }
    private(set) var importanceChange: ImportanceChange?

    var activeHighlightID: String? {
        if let review = annotationReview { return review.id }
        guard let selectedHighlightID, let item = highlights.first(where: { $0.id == selectedHighlightID }),
              (item.pageIndex...item.endPageIndex).contains(currentPageIndex) else { return nil }
        return selectedHighlightID
    }

    /// Chain writes for this logical highlight only. A drag can follow creation before
    /// the insert commits, or be undone while SQLite is busy.
    func setImportant(_ value: Bool, groupID: String, undoing: Bool = false) {
        guard let documentId, highlights.contains(where: { $0.id == groupID }) else { return }
        let token = UUID()
        let prior = importanceWrites[groupID]?.task
        let insert = insertions[groupID]
        let generation = openGeneration
        let repository = annotationRepository
        let task = Task { [weak self] in
            defer {
                if self?.importanceWrites[groupID]?.id == token { self?.importanceWrites[groupID] = nil }
            }
            await prior?.value
            do {
                try await insert?.value
                try await repository.setImportant(value, documentId: documentId, groupId: groupID)
                guard let self, self.openGeneration == generation,
                      let index = self.highlights.firstIndex(where: { $0.id == groupID }) else { return }
                guard self.highlights[index].isImportant != value else { return }
                self.highlights[index].isImportant = value
                self.regionFeedback = nil
                self.importanceChange = undoing ? nil : ImportanceChange(groupID: groupID, isImportant: value)
            } catch {
                guard let self, self.openGeneration == generation,
                      self.highlights.contains(where: { $0.id == groupID }) else { return }
                self.notices.post(.transient("无法保存重点标记，请重试"))
            }
        }
        importanceWrites[groupID] = (token, task)
    }

    func undoImportance() {
        guard let change = importanceChange else { return }
        importanceChange = nil
        setImportant(!change.isImportant, groupID: change.groupID, undoing: true)
    }
    /// Window-local review is separate from the hover translation and from reading history.
    struct BookmarkContext: Equatable {
        enum Trigger { case pull, space, click }
        let trigger: Trigger
        let anchorY: CGFloat
        /// Only a page group is bounded. The full index keeps its live category filter.
        let members: Set<String>?
    }

    struct AnnotationReview: Equatable {
        var id: HighlightItem.ID
        let momentary: Bool
        let filter: BookmarkFilter
        let bookmark: BookmarkContext?
    }
    private var regularReview: AnnotationReview?
    private var bookmarkPeek: AnnotationReview?
    /// A temporary peek can cover another preview. Name the immediate destination.
    var reviewReturnTitle: String {
        if bookmarkPeek != nil && regularReview != nil { return "回到预览" }
        return "回到第 \(currentPageIndex + 1) 页"
    }

    private(set) var annotationReview: AnnotationReview? {
        get { bookmarkPeek ?? regularReview }
        set {
            if newValue?.id != annotationReview?.id { regionDraft = nil }
            bookmarkPeek = nil
            regularReview = newValue
        }
    }

    var reviewItems: [HighlightItem] {
        guard let annotationReview else { return [] }
        // Removing the current star should not abruptly close the page being read.
        let rows = annotationReview.filter.rows(in: highlights, keeping: annotationReview.id)
        guard let members = annotationReview.bookmark?.members else { return rows }
        return rows.filter { members.contains($0.id) }
    }

    var reviewIndex: Int? {
        guard let annotationReview else { return nil }
        return reviewItems.firstIndex { $0.id == annotationReview.id }
    }

    func reviewHighlight(_ item: HighlightItem, momentary: Bool = false, filter: BookmarkFilter = .all,
                         bookmark: BookmarkContext? = nil) {
        guard filter.rows(in: highlights).contains(where: { $0.id == item.id }) else { return }
        guard bookmark?.members?.contains(item.id) != false else { return }
        let borrowing = bookmark.map { $0.trigger != .click } ?? false
        if borrowing && (regionDraft != nil || regionArmed || regularReview?.momentary == true) { return }
        regionArmed = false
        regionFeedback = nil
        dismissHighlightPreview()
        dismissReferencePreview()
        dismissFigurePreviewIfUnpinned()
        let review = AnnotationReview(id: item.id, momentary: borrowing || momentary, filter: filter, bookmark: bookmark)
        if borrowing { bookmarkPeek = review }
        else { annotationReview = review }
    }

    func stepReview(by delta: Int) {
        guard regionDraft == nil else { return }
        let items = reviewItems
        guard let index = reviewIndex, items.indices.contains(index + delta) else { return }
        if bookmarkPeek != nil { bookmarkPeek?.id = items[index + delta].id }
        else { regularReview?.id = items[index + delta].id }
    }

    func releaseBookmark(_ trigger: BookmarkContext.Trigger) {
        if bookmarkPeek?.bookmark?.trigger == trigger { bookmarkPeek = nil }
    }

    func endReview(momentaryOnly: Bool = false) {
        if momentaryOnly, bookmarkPeek != nil { bookmarkPeek = nil; return }
        if !momentaryOnly || annotationReview?.momentary == true { annotationReview = nil }
    }
    /// Active hover translation preview anchored to a highlighted span in the PDF view.
    private(set) var highlightPreview: HighlightPreviewState?
    @ObservationIgnored private let highlightHoverDebouncer = TrailingDebouncer()
    @ObservationIgnored private let highlightDismissDebouncer = TrailingDebouncer()
    @ObservationIgnored private var isPointerInsideHighlightPreview = false
    @ObservationIgnored private var hoveredHighlightGroupId: String?

    // MARK: - Reference & figure preview (Phase 4)
    private(set) var referencePreview: ReferencePreviewState?
    private(set) var figurePreview: FigurePreviewState?
    @ObservationIgnored private var referenceIndex: ReferenceIndex?
    @ObservationIgnored private var referenceIndexPrepareTask: Task<Void, Never>?
    @ObservationIgnored private var autoSelectionActionTask: Task<Void, Never>?

    // MARK: - PDFView ref
    weak var pdfView: ReaderPDFView?
    /// The NSWindow hosting this session's reader view. Set by WindowFocusBridge; used to focus
    /// the right window when the same file is opened again (works even before a PDF is loaded).
    @ObservationIgnored weak var hostWindow: NSWindow?

    // MARK: - Pending state to apply after the bridge attaches
    /// True when a fresh document was just loaded and the bridge needs to restore reading
    /// state on the next updateNSView pass. (Annotations restore separately, once the file
    /// hash has confirmed document identity.)
    private(set) var needsBridgeRestore: Bool = false
    @ObservationIgnored private var pendingLocation: ReadingLocation?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var isRestoringLocation = false
    @ObservationIgnored private var hasSearchOrigin = false
    @ObservationIgnored var isApplyingSearchSelection = false
    /// Counts moments the USER took control of the viewport — scroll, pinch, keyboard, mouse, or a
    /// navigation / zoom command — and nothing else. PDFKit's own first-layout, auto-scale and
    /// resize notifications are indistinguishable from user scrolling at the notification level,
    /// so they deliberately don't feed this counter; input is caught at `ReaderPDFView` and in
    /// the session commands. The open pipeline compares it to decide whether a late-arriving
    /// (hash-matched) reading location may still be applied.
    @ObservationIgnored private var userNavigationRevision = 0
    /// Page the view was presented on; a page change the input hooks didn't attribute (thumbnail
    /// click, scroller drag) still counts as the user having moved on.
    @ObservationIgnored private var presentedPageIndex = 0

    // Debounced reading-state save.
    @ObservationIgnored private let saveDebouncer = TrailingDebouncer()
    private var openTask: Task<Void, Never>?
    /// Monotonic counter guarding the async open pipeline: every openDocument/closeDocument bumps
    /// it, and each await-resume point checks it so a superseded open can't apply stale state.
    @ObservationIgnored private var openGeneration = 0
    private let saveDebounce: Duration = .milliseconds(500)
    private let pageWarmup = PDFPageWarmupService()
    @ObservationIgnored private let scrollIdleDebouncer = TrailingDebouncer()
    @ObservationIgnored private let scaleWarmupDebouncer = TrailingDebouncer()
    @ObservationIgnored private var isScrollActive = false
    @ObservationIgnored private var lastWarmupDirection: PDFPageWarmupDirection = .both
    /// FigureReference regex result cached per selection revision — refreshPanel reads
    /// `currentFigureReference` on every panel update, including once per streamed token.
    @ObservationIgnored private var figureReferenceCache: (revision: Int, value: FigureReference?)?

    var hasDocument: Bool { document != nil }
    var canUseOverviewGrid: Bool {
        hasDocument && pageCount >= OverviewGridLayout.minPagesForManualOverview
    }
    var layoutSelection: ReaderLayoutSelection {
        get {
            if isOverviewGridActive { return .multiColumn }
            return displayMode == .twoUpContinuous ? .twoUpContinuous : .singlePageContinuous
        }
        set {
            switch newValue {
            case .multiColumn:
                enterOverviewManually()
            case .singlePageContinuous:
                if isOverviewGridActive {
                    exitOverview(selectingPage: nil, restorePreOverviewScale: true)
                }
                displayMode = .singlePageContinuous
            case .twoUpContinuous:
                if isOverviewGridActive {
                    exitOverview(selectingPage: nil, restorePreOverviewScale: true)
                }
                displayMode = .twoUpContinuous
            }
        }
    }
    /// Pages containing at least one highlight (for overview card badges).
    var highlightedPageIndexSet: Set<Int> {
        var result: Set<Int> = []
        for item in highlights {
            for p in item.pageIndex...max(item.pageIndex, item.endPageIndex) {
                result.insert(p)
            }
        }
        return result
    }
    /// Pages containing at least one highlight with a bound translation (used by `ReaderPDFView`
    /// to short-circuit 120 Hz `mouseMoved` annotation scans in O(1)).
    var hoverableHighlightPageIndexSet: Set<Int> {
        var result: Set<Int> = []
        for item in highlights where item.hasTranslation {
            for p in item.pageIndex...max(item.pageIndex, item.endPageIndex) {
                result.insert(p)
            }
        }
        return result
    }
    /// Per-page search hit counts for overview card badges. Only aggregated when overview is active.
    var searchMatchCountsByPage: [Int: Int] {
        guard isOverviewGridActive, !search.results.isEmpty, let document else { return [:] }
        var counts: [Int: Int] = [:]
        for selection in search.results {
            if let page = selection.pages.first {
                let idx = document.index(for: page)
                if idx != NSNotFound {
                    counts[idx, default: 0] += 1
                }
            }
        }
        return counts
    }
    var canAcceptOpen: Bool { document == nil && fileURL == nil && openingURL == nil && lockedDocumentPrompt == nil }
    var requestedURL: URL? { lockedDocumentPrompt?.url ?? openingURL ?? fileURL }
    var showsSearchResultsSidebar: Bool {
        isSearchVisible && !isSearchResultsSidebarHidden && !search.query.isEmpty
    }
    var canHighlight: Bool {
        hasSelection && !isSelectionTooLong && annotationsReady && documentId != nil && documentRepository.isPersistent
    }
    /// Why highlighting can't run right now, as a notice; nil when nothing is in the way.
    private var highlightBlocker: SessionNotice? {
        if !documentRepository.isPersistent { return .annotationsNotSaved }
        if hasDocument && (!annotationsReady || documentId == nil) { return .preparingAnnotations }
        return nil
    }
    var highlightHelp: String {
        isSelectionTooLong ? SelectionLimits.tooLongMessage(for: "高亮") : (highlightBlocker?.message ?? "高亮选区")
    }
    var canGoNext: Bool { hasDocument && currentPageIndex < pageCount - 1 }
    var canGoPrevious: Bool { hasDocument && currentPageIndex > 0 }
    var hasSelection: Bool { selection != nil }

    var title: String {
        fileURL.map { RemoteDocumentLibrary.displayName(forFileName: $0.lastPathComponent) } ?? "PDFLite"
    }

    init(documentRepository: DocumentRepository = .shared,
         annotationRepository: AnnotationRepository = .shared,
         translationRepository: TranslationRepository = .shared,
         readerSettings: ReaderSettings = .shared,
         didOpenDocument: @escaping (URL) -> Void = { RecentFilesService.shared.add($0) },
         didFindMissingFile: @escaping (URL) -> Void = { RecentFilesService.shared.remove(url: $0) },
         fileHasher: @escaping @Sendable (URL) throws -> String = { try FileHash.sha256(of: $0) },
         documentParser: @escaping @Sendable (URL) -> ParsedDocument? = { ParsedDocument.parse(url: $0) }) {
        self.documentRepository = documentRepository
        self.annotationRepository = annotationRepository
        self.recall = RecallLibrary(repository: annotationRepository)
        self.translationRepository = translationRepository
        self.readerSettings = readerSettings
        self.didOpenDocument = didOpenDocument
        self.didFindMissingFile = didFindMissingFile
        self.fileHasher = fileHasher
        self.documentParser = documentParser
        search.onNavigate = { [weak self] selection in self?.navigateSearchResult(selection) }
        search.onClear = { [weak self] in
            self?.hasSearchOrigin = false
            self?.isSearchResultsSidebarHidden = false
        }
    }

    // MARK: - Open

    func presentOpenPanel() {
        DocumentOpener.presentOpenPanel(preferring: self)
    }

    func applyRecallStar(_ entry: RecallEntry, value: Bool) {
        guard documentId == entry.source.id,
              let index = highlights.firstIndex(where: { $0.id == entry.item.id }) else { return }
        highlights[index].isImportant = value
        if importanceChange?.groupID == entry.item.id { importanceChange = nil }
    }

    func requestRecallJump(_ entry: RecallEntry) {
        guard requestedURL == entry.source.url.standardizedFileURL else { return }
        pendingRecall = (entry.source.id, entry.item.id)
        applyRecallJumpIfReady()
    }

    private func applyRecallJumpIfReady() {
        guard let target = pendingRecall, annotationsReady, !needsBridgeRestore,
              let pdfView, pdfView.document === document, pdfView.hasUsableSize else { return }
        pendingRecall = nil
        guard documentId == target.documentID,
              let item = highlights.first(where: { $0.id == target.groupID }) else {
            notices.post(.transient("这处标注已不在原文中"))
            return
        }
        if isOverviewGridActive { closeOverviewStateOnly() }
        jumpToHighlight(item)
    }

    func openDocument(url: URL) {
        setReadingOrigin(nil)
        recallOrigin = nil
        pendingRecall = nil
        loadError = nil
        pendingLockedDocument = nil
        lockedDocumentPrompt = nil

        guard FileManager.default.fileExists(atPath: url.path) else {
            loadError = "文件不存在：\(url.path)"
            didFindMissingFile(url)
            return
        }

        flushSave()
        openTask?.cancel()
        openingURL = url.standardizedFileURL
        notices.reset()
        openGeneration += 1
        let generation = openGeneration
        let standardizedURL = url.standardizedFileURL
        let parser = documentParser

        openTask = Task { [weak self] in
            // Parse the document and build the outline tree off the main thread — nothing else
            // can see this PDFDocument yet, so the worker thread owns it exclusively.
            let parsed: ParsedDocument? = await Task.detached(priority: .userInitiated) {
                parser(standardizedURL)
            }.value

            guard let self, !Task.isCancelled, self.openGeneration == generation else { return }
            defer {
                if self.openGeneration == generation { self.openingURL = nil }
            }

            guard let parsed else {
                self.loadError = "无法打开 PDF：\(standardizedURL.lastPathComponent)"
                return
            }
            if parsed.document.isLocked {
                // Hold the locked PDFDocument and prompt the user for a password instead of
                // refusing the file outright (mirrors PageFlow's PDFManager unlock flow).
                self.pendingLockedDocument = parsed.document
                self.lockedDocumentPrompt = LockedDocumentPrompt(url: standardizedURL, errorMessage: nil)
                return
            }
            await self.completeOpen(parsed: parsed, url: standardizedURL, generation: generation)
        }
    }

    /// Attempt to unlock the pending encrypted PDF with `password`
    /// (https://developer.apple.com/documentation/pdfkit/pdfdocument/unlock(withpassword:)).
    /// Returns true when unlocked and loading resumes; false keeps the prompt open with an error.
    @discardableResult
    func unlockLockedDocument(password: String) -> Bool {
        guard let doc = pendingLockedDocument,
              let prompt = lockedDocumentPrompt else { return false }

        guard doc.unlock(withPassword: password), !doc.isLocked else {
            lockedDocumentPrompt = LockedDocumentPrompt(url: prompt.url, errorMessage: "密码不正确，请重试")
            return false
        }

        let url = prompt.url
        pendingLockedDocument = nil
        lockedDocumentPrompt = nil
        openTask?.cancel()
        openingURL = url
        openGeneration += 1
        let generation = openGeneration

        openTask = Task { [weak self] in
            // Re-parse outline and text-layer probe now that the PDF is unlocked.
            let parsed = ParsedDocument.parse(document: doc)
            guard let self, !Task.isCancelled, self.openGeneration == generation else { return }
            defer {
                if self.openGeneration == generation { self.openingURL = nil }
            }
            await self.completeOpen(parsed: parsed, url: url, generation: generation)
        }
        return true
    }

    func cancelLockedDocument() {
        pendingLockedDocument = nil
        lockedDocumentPrompt = nil
    }

    private func completeOpen(parsed: ParsedDocument, url standardizedURL: URL, generation: Int) async {
        // A truncated / incomplete download can parse as a PDF with no pages at all. Treat it
        // as a failed open: no blank "1 / 0" reader, no database row, no recents entry.
        if parsed.document.pageCount == 0 {
            self.loadError = "无法打开 PDF：\(standardizedURL.lastPathComponent) 不含任何页面，文件可能已损坏或下载不完整"
            return
        }

        // Fast path: restore reading state by URL so the document opens at the right page
        // immediately. The full-file hash (true identity) runs afterwards, off the render path.
        let provisional = try? await documentRepository.find(byURL: standardizedURL)
        guard !Task.isCancelled, self.openGeneration == generation else { return }

        self.presentDocument(parsed, url: standardizedURL, provisional: provisional)
        let presentationRevision = self.userNavigationRevision

        // Task.detached is not a child task, so cancelling the open (window closed, another
        // file requested) must be forwarded by hand or a big file keeps being read to the end.
        let hasher = self.fileHasher
        let hashTask = Task.detached(priority: .utility) {
            Result { try hasher(standardizedURL) }
        }
        let hashResult: Result<String, Error> = await withTaskCancellationHandler {
            await hashTask.value
        } onCancel: {
            hashTask.cancel()
        }
        guard !Task.isCancelled, self.openGeneration == generation else { return }

        await self.finishPersistence(url: standardizedURL,
                                     document: parsed.document,
                                     hashResult: hashResult,
                                     provisional: provisional,
                                     generation: generation,
                                     presentationRevision: presentationRevision)
    }

    /// First phase of open: put the document on screen with the best reading state we know so
    /// far (the URL-matched record). Runs before hashing / DB upsert so first render never waits
    /// on a full-file read.
    private func presentDocument(_ parsed: ParsedDocument, url: URL, provisional: DocumentRecord?) {
        if pendingRecall != nil, let id = recall.previewID {
            if recall.isPresented { recall.returnID = id }
            else { recall.shelfReturnPath = url.standardizedFileURL.path }
        }
        recall.previewID = nil
        resetRegionState()
        let doc = parsed.document
        fileURL = url
        openingURL = nil
        document = doc
        documentId = nil // unknown until the hash confirms identity
        pageControlsVisible = false
        pageEntryRequested = false
        isLikelyScanned = parsed.isLikelyScanned
        scannedHintDismissed = false
        pageCount = doc.pageCount
        currentPageIndex = max(0, min(doc.pageCount - 1, provisional?.lastPage ?? 0))
        presentedPageIndex = currentPageIndex
        outlineRoot = parsed.outline
        outlineFlat = []
        if let children = parsed.outline?.children {
            Self.flattenOutline(children, ancestors: [], into: &outlineFlat)
        }
        // Keep document order within a page; the viewport coordinate distinguishes sections.
        outlineByPage = outlineFlat.enumerated()
            .sorted { ($0.element.pageIndex, $0.offset) < ($1.element.pageIndex, $1.offset) }
            .map(\.element)
        annotationsReady = false
        highlights = []
        insertions.removeAll()
        importanceWrites.removeAll()
        dismissHighlightPreview()
        annotationService = AnnotationService(document: doc)
        let newReferenceIndex = ReferenceIndex(document: doc)
        referenceIndex = newReferenceIndex
        referencePreview = nil
        figurePreview = nil
        figureJumpTask?.cancel()
        figureJumpTask = nil
        referenceIndexPrepareTask?.cancel()
        // Build the bibliography index off the click path. A short breather lets the first page
        // render land; prepare() runs the extraction off the main actor entirely.
        referenceIndexPrepareTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
            guard let self, self.referenceIndex === newReferenceIndex else { return }
            await newReferenceIndex.prepare()
        }
        search.clear()
        navigation.clear()
        dropSelection()
        translation.reset()

        if let savedMode = provisional?.displayMode {
            displayMode = PDFDisplayMode.from(dbValue: savedMode)
        }
        let initialScale = CGFloat(provisional?.lastZoom ?? 1.0)
        scaleFactor = initialScale
        displayedZoomPercent = Int((initialScale * 100).rounded())
        isOverviewGridActive = false
        preOverviewScale = nil
        preOverviewAutoScales = true
        cachedPageAspectRatios = [:]
        pageGridRenderer.attach(url: url, document: doc)
        pendingLocation = provisional.map(ReadingLocation.init(record:)) ?? ReadingLocation(pageIndex: 0)
        needsBridgeRestore = true
        updateActiveOutlineItem()
        if !documentRepository.isPersistent {
            notices.post(.persistent("无法保存阅读进度和标注，阅读仍可继续。请检查存储空间与文件权限后重新打开应用。"))
        }

        // Hand the live PDFDocument to the warmup service. Sharing the same instance lets
        // page.thumbnail() prime the very same per-document caches PDFView reads from when it
        // rasterizes pages on screen — that's what makes neighbouring pages feel instant.
        pageWarmup.attach(document: doc)

        didOpenDocument(url)
        schedulePageWarmup(direction: .forward, delayMilliseconds: 500)
    }

    /// Second phase of open: hash confirms document identity, then upsert + annotation restore.
    /// SQLite failure doesn't block reading, it just disables persistence for this session
    /// (per §8 reading > persistence).
    private func finishPersistence(url: URL,
                                   document doc: PDFDocument,
                                   hashResult: Result<String, Error>,
                                   provisional: DocumentRecord?,
                                   generation: Int,
                                   presentationRevision: Int) async {
        let hash: String?
        switch hashResult {
        case .success(let value):
            hash = value
        case .failure(let error):
            logger.error("Failed to hash \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            notices.post(.persistent("无法确认文档内容，本次阅读进度和标注无法保存。请重新打开文件。"))
            hash = nil
        }
        guard let hash else { return }

        let record: DocumentRecord
        do {
            record = try await documentRepository.upsert(
                fileHash: hash,
                fileURL: url,
                title: RemoteDocumentLibrary.displayName(forFileName: url.lastPathComponent),
                pageCount: doc.pageCount
            )
        } catch {
            logger.error("DocumentRepository upsert failed: \(error.localizedDescription, privacy: .public)")
            guard openGeneration == generation, document === doc else { return }
            notices.post(.persistent("无法保存阅读进度和标注：\(error.localizedDescription)"))
            return
        }
        guard openGeneration == generation, document === doc else { return }

        documentId = record.id

        // The URL row we restored from can turn out to belong to different content (file replaced
        // in place), or the hash may match a record under an old path (file moved). Re-apply the
        // reading state that actually belongs to this content — unless the user has taken control
        // of the viewport since presentation. PDFKit's own layout notifications (which arrive
        // between presentation and now) don't count; only input and commands do.
        //
        // Nothing is saved before this point (documentId was nil), and once the location is
        // applied — or pending, in which case saves write the pending location back unchanged —
        // a flush can't replace the record's saved position with a page the user never chose.
        let userMoved = userNavigationRevision != presentationRevision
            || currentPageIndex != presentedPageIndex
        if record.id != provisional?.id, !userMoved {
            let location = ReadingLocation(record: record)
            if let pdfView, pdfView.document === doc, !needsBridgeRestore {
                restoreLocation(location, in: pdfView)
            } else {
                pendingLocation = location
                needsBridgeRestore = true
            }
        }

        if let id = record.id {
            do {
                let annotations = try await annotationRepository.list(forDocumentId: id)
                guard openGeneration == generation, document === doc else { return }
                annotationService?.restore(records: annotations)
                let resolvedHighlights = await resolveHighlightItems(from: annotations)
                guard openGeneration == generation, document === doc else { return }
                highlights = resolvedHighlights
                annotationsReady = true
                notices.resolve(.preparingAnnotations)
                applyRecallJumpIfReady()
            } catch {
                guard openGeneration == generation, document === doc else { return }
                notices.post(.persistent("无法恢复已保存的标注：\(error.localizedDescription)"))
            }
        }
    }

    func closeDocument() {
        endRecallVisit()
        setReadingOrigin(nil)
        recallOrigin = nil
        pendingRecall = nil
        resetRegionState()
        isPreviewingOriginal = false
        openTask?.cancel()
        openTask = nil
        openGeneration += 1
        scrollIdleDebouncer.cancel()
        scaleWarmupDebouncer.cancel()
        isScrollActive = false
        isViewportScrolling = false
        isViewportZooming = false
        lastWarmupDirection = .both
        pageWarmup.reset()
        isOverviewGridActive = false
        preOverviewScale = nil
        preOverviewAutoScales = true
        cachedPageAspectRatios = [:]
        pageGridRenderer.attach(url: nil, document: nil)
        flushSave()
        fileURL = nil
        openingURL = nil
        pendingLockedDocument = nil
        lockedDocumentPrompt = nil
        pendingLocation = nil
        needsBridgeRestore = false
        notices.reset()
        document = nil
        documentId = nil
        isLikelyScanned = false
        scannedHintDismissed = false
        pageCount = 0
        currentPageIndex = 0
        outlineRoot = nil
        outlineFlat = []
        outlineByPage = []
        activeOutlineItemID = nil
        activeOutlineAncestorIDs = []
        annotationService = nil
        annotationsReady = false
        highlights = []
        insertions.removeAll()
        importanceWrites.removeAll()
        dismissHighlightPreview()
        isSearchResultsSidebarHidden = false
        referenceIndexPrepareTask?.cancel()
        referenceIndexPrepareTask = nil
        referenceIndex = nil
        referencePreview = nil
        figurePreview = nil
        figureJumpTask?.cancel()
        figureJumpTask = nil
        autoSelectionActionTask?.cancel()
        autoSelectionActionTask = nil
        dropSelection()
        search.clear()
        translation.reset()
        navigation.clear()
        isTranslationInspectorVisible = false
    }

    func flushReadingState() {
        flushSave()
    }

    func clearLoadError() {
        loadError = nil
    }

    // MARK: - Bridge handshake

    /// The user took control of the viewport — see `userNavigationRevision`. Called by the bridge
    /// for direct input (scroll, pinch, keyboard, mouse) and by every navigation / zoom command.
    func noteUserNavigation(fromViewport: Bool = false) {
        // Only direct PDF input dismisses the controls. Clicking next or zoom
        // also moves the viewport and must leave the next button reachable.
        if fromViewport && pageControlsVisible { pageControlsVisible = false }
        pendingRecall = nil
        if annotationReview != nil { endReview() }
        userNavigationRevision += 1
    }

    func restoreBridgeIfNeeded(in view: ReaderPDFView) {
        guard needsBridgeRestore, let location = pendingLocation else { return }
        // SwiftUI runs the first updateNSView before it sizes the view. PDFKit lays a zero-sized
        // view out against a degenerate viewport and settles on the page top, silently dropping
        // the intra-page offset — so wait: `ReaderPDFView.sizeBecameUsableHandler` re-enters here
        // on the first real size. Until then `currentNavigationEntry` keeps answering with the
        // pending location, so history and flushes never see the unrestored view.
        guard view.hasUsableSize else { return }
        needsBridgeRestore = false
        pendingLocation = nil
        restoreLocation(location, in: view)
        applyRecallJumpIfReady()
    }

    private func restoreLocation(_ location: ReadingLocation, in view: PDFView) {
        isRestoringLocation = true
        location.restore(in: view)
        displayMode = view.displayMode
        scaleFactor = view.scaleFactor
        displayedZoomPercent = Int((view.scaleFactor * 100).rounded())
        isRestoringLocation = false
    }

    func restoreReaderKeyboardFocusIfAppropriate() {
        guard !isVisitingRecall, let pdfView,
              let window = pdfView.window,
              window.isKeyWindow else { return }

        if let responder = window.firstResponder {
            if responder is NSTextView {
                return
            }
            if let responderView = responder as? NSView,
               responderView.isDescendant(of: pdfView) {
                return
            }
        }

        window.makeFirstResponder(pdfView)
    }

    // MARK: - Navigation
    //
    // Public goTo* are user-perceived jumps and push the current location onto the back stack.
    // nextPage/previousPage are continuous reading and do NOT push. goBack/goForward swap entries
    // between back and forward stacks without ever pushing — that's what keeps Cmd-[ / Cmd-]
    // cycles stable.

    func goToPage(_ index: Int) {
        guard let document, let pdfView,
              index >= 0, index < document.pageCount,
              let page = document.page(at: index) else { return }
        if isOverviewGridActive {
            exitOverview(selectingPage: index, restorePreOverviewScale: true)
            return
        }
        guard index != currentPageIndex else { return }
        recordCurrentForHistory()
        pdfView.go(to: page)
    }

    func goToDestination(_ destination: PDFDestination) {
        guard let pdfView else { return }
        if isOverviewGridActive {
            closeOverviewStateOnly()
        }
        recordCurrentForHistory()
        pdfView.go(to: destination)
    }

    func goToSelection(_ selection: PDFSelection) {
        guard let pdfView else { return }
        if isOverviewGridActive {
            closeOverviewStateOnly()
        }
        recordCurrentForHistory()
        pdfView.go(to: selection)
    }

    func recordInternalLinkNavigation(to destination: PDFDestination) {
        guard let document, let targetPage = destination.page else { return }
        let targetIndex = document.index(for: targetPage)
        guard targetIndex != NSNotFound else { return }
        recordCurrentForHistory()
    }

    func nextPage() {
        guard canGoNext, let pdfView else { return }
        noteUserNavigation()
        pdfView.goToNextPage(nil)
    }

    func previousPage() {
        guard canGoPrevious, let pdfView else { return }
        noteUserNavigation()
        pdfView.goToPreviousPage(nil)
    }

    func goToFirstPage() {
        guard let document, let pdfView,
              let page = document.page(at: 0),
              currentPageIndex != 0 else { return }
        recordCurrentForHistory()
        pdfView.go(to: page)
    }

    func goToLastPage() {
        guard let document, let pdfView,
              document.pageCount > 0,
              let page = document.page(at: document.pageCount - 1),
              currentPageIndex != document.pageCount - 1 else { return }
        recordCurrentForHistory()
        pdfView.go(to: page)
    }

    func goBack() {
        hasSearchOrigin = false
        guard let entry = navigation.goBack(saving: currentNavigationEntry()) else { return }
        applyNavigationEntry(entry)
    }

    func goForward() {
        hasSearchOrigin = false
        guard let entry = navigation.goForward(saving: currentNavigationEntry()) else { return }
        applyNavigationEntry(entry)
    }

    private func currentNavigationEntry() -> ReadingLocation? {
        if needsBridgeRestore { return pendingLocation }
        guard let pdfView, pdfView.document === document else { return nil }
        return ReadingLocation.capture(in: pdfView)
    }

    private func recordCurrentForHistory() {
        hasSearchOrigin = false
        noteUserNavigation()
        navigation.recordJump(from: currentNavigationEntry())
    }

    private func applyNavigationEntry(_ entry: ReadingLocation) {
        guard let pdfView else { return }
        noteUserNavigation()
        restoreLocation(entry, in: pdfView)
        scheduleSave()
    }

    // MARK: - Zoom & Multi-Column Overview

    func zoomIn() {
        if isOverviewGridActive {
            stepOverviewColumns(by: -1)
            return
        }
        guard let pdfView else { return }
        noteUserNavigation()
        pdfView.autoScales = false
        pdfView.zoomIn(nil)
    }

    func zoomOut() {
        if isOverviewGridActive {
            stepOverviewColumns(by: 1)
            return
        }
        guard let pdfView else { return }
        noteUserNavigation()
        let beforeScale = pdfView.scaleFactor
        let beforeAuto = pdfView.autoScales
        pdfView.autoScales = false
        pdfView.zoomOut(nil)
        if pageCount >= OverviewGridLayout.minPagesForAutoOverview,
           pdfView.bounds.width > 200 {
            let threshold = OverviewGridLayout.enterThresholdScale(
                viewportWidth: pdfView.bounds.width,
                pageWidth: referencePageWidth()
            )
            if pdfView.scaleFactor <= threshold {
                enterOverviewFromZoom(OverviewZoomTrigger(
                    viewportWidth: pdfView.bounds.width,
                    targetScale: pdfView.scaleFactor,
                    preGestureScale: beforeScale,
                    preGestureAutoScales: beforeAuto
                ))
            }
        }
    }

    func actualSize() {
        if isOverviewGridActive {
            exitOverview(selectingPage: nil, restorePreOverviewScale: false, targetScale: 1.0)
            return
        }
        guard let pdfView else { return }
        noteUserNavigation()
        pdfView.autoScales = false
        pdfView.scaleFactor = 1.0
        scheduleSave()
    }

    func fitWidth() {
        if isOverviewGridActive {
            exitOverview(selectingPage: nil, restorePreOverviewScale: false, fitWidthOnExit: true)
            return
        }
        guard let pdfView else { return }
        noteUserNavigation()
        pdfView.autoScales = true
        scheduleSave()
    }

    func enterOverviewManually() {
        guard canUseOverviewGrid, !isOverviewGridActive else { return }
        let viewportWidth = max(320, pdfView?.bounds.width ?? overviewViewportWidth)
        let pageWidth = referencePageWidth()
        preOverviewScale = pdfView?.scaleFactor ?? scaleFactor
        preOverviewAutoScales = pdfView?.autoScales ?? true
        overviewViewportWidth = viewportWidth
        let initialScale = OverviewGridLayout.defaultManualScale(
            viewportWidth: viewportWidth,
            pageWidth: pageWidth
        )
        overviewScale = initialScale
        overviewColumnCount = OverviewGridLayout.columnCount(
            forScale: initialScale,
            viewportWidth: viewportWidth,
            pageWidth: pageWidth
        )
        dismissOverlaysForOverview()
        isOverviewGridActive = true
        lastOverviewTransitionAt = .now
    }

    func enterOverviewFromZoom(_ trigger: OverviewZoomTrigger) {
        guard pageCount >= OverviewGridLayout.minPagesForAutoOverview, !isOverviewGridActive else { return }
        if let last = lastOverviewTransitionAt, ContinuousClock.now - last < .milliseconds(220) {
            return
        }
        let viewportWidth = max(320, trigger.viewportWidth)
        let pageWidth = referencePageWidth()
        let enterThreshold = OverviewGridLayout.enterThresholdScale(
            viewportWidth: viewportWidth,
            pageWidth: pageWidth
        )
        preOverviewScale = trigger.preGestureScale
        preOverviewAutoScales = trigger.preGestureAutoScales
        overviewViewportWidth = viewportWidth
        overviewScale = min(trigger.targetScale, enterThreshold * 0.96)
        overviewColumnCount = OverviewGridLayout.columnCount(
            forScale: overviewScale,
            viewportWidth: viewportWidth,
            pageWidth: pageWidth
        )
        dismissOverlaysForOverview()
        isOverviewGridActive = true
        lastOverviewTransitionAt = .now
    }

    func updateOverviewViewportWidth(_ width: CGFloat) {
        guard width > 200 else { return }
        overviewViewportWidth = width
        guard isOverviewGridActive else { return }
        overviewColumnCount = OverviewGridLayout.columnCount(
            forScale: overviewScale,
            viewportWidth: width,
            pageWidth: referencePageWidth()
        )
    }

    func adjustOverviewZoom(magnification: CGFloat, hoveredPageIndex: Int?, viewportWidth: CGFloat) {
        guard isOverviewGridActive, magnification != 0 else { return }
        // Boost trackpad pinch gain inside overview so one natural gesture sweeps across 3–6 columns.
        let factor = exp(magnification * 1.9)
        applyOverviewZoom(factor: factor, zoomingIn: magnification > 0, hoveredPageIndex: hoveredPageIndex, viewportWidth: viewportWidth)
    }

    func adjustOverviewZoom(commandScrollDelta: CGFloat, hoveredPageIndex: Int?, viewportWidth: CGFloat) {
        guard isOverviewGridActive, commandScrollDelta != 0 else { return }
        let sensitivity = (pdfView?.commandScrollZoomSensitivity ?? 0.0025) * 1.45
        let factor = exp(commandScrollDelta * sensitivity)
        applyOverviewZoom(factor: factor, zoomingIn: commandScrollDelta > 0, hoveredPageIndex: hoveredPageIndex, viewportWidth: viewportWidth)
    }

    func stepOverviewColumns(by delta: Int) {
        guard isOverviewGridActive else { return }
        let targetCols = overviewColumnCount + delta
        if targetCols < OverviewGridLayout.minColumns {
            exitOverview(selectingPage: currentPageIndex, restorePreOverviewScale: true)
            return
        }
        let clamped = min(OverviewGridLayout.maxColumns, targetCols)
        let pageWidth = referencePageWidth()
        overviewColumnCount = clamped
        overviewScale = OverviewGridLayout.scale(
            forColumns: clamped,
            viewportWidth: overviewViewportWidth,
            pageWidth: pageWidth
        )
    }

    func exitOverview(
        selectingPage targetPageIndex: Int?,
        restorePreOverviewScale: Bool,
        targetScale: CGFloat? = nil,
        fitWidthOnExit: Bool = false
    ) {
        guard isOverviewGridActive else { return }
        closeOverviewStateOnly()
        lastOverviewTransitionAt = .now

        guard let pdfView, let document else { return }
        let pageWidth = referencePageWidth()
        let viewportWidth = max(320, pdfView.bounds.width)
        let safeExitFloor = OverviewGridLayout.exitThresholdScale(
            viewportWidth: viewportWidth,
            pageWidth: pageWidth
        )

        if fitWidthOnExit {
            noteUserNavigation()
            pdfView.autoScales = true
        } else if let targetScale {
            noteUserNavigation()
            pdfView.autoScales = false
            pdfView.scaleFactor = max(targetScale, safeExitFloor)
        } else if restorePreOverviewScale {
            if preOverviewAutoScales {
                pdfView.autoScales = true
            } else if let saved = preOverviewScale, saved.isFinite, saved > 0 {
                pdfView.autoScales = false
                // If the user started zooming out from an already-small scale, lift above the
                // exit floor so clicking a page never drops back into a tiny unreadable view.
                pdfView.scaleFactor = max(saved, safeExitFloor)
            } else {
                pdfView.autoScales = true
            }
        }

        if let targetPageIndex,
           targetPageIndex >= 0,
           targetPageIndex < document.pageCount,
           let page = document.page(at: targetPageIndex) {
            if targetPageIndex != currentPageIndex {
                recordCurrentForHistory()
            } else {
                noteUserNavigation()
            }
            pdfView.go(to: page)
            currentPageIndex = targetPageIndex
            updateActiveOutlineItem()
        }

        scaleFactor = pdfView.scaleFactor
        displayedZoomPercent = Int((pdfView.scaleFactor * 100).rounded())
        scheduleSave()
        DispatchQueue.main.async { [weak self] in
            self?.focusReader()
        }
    }

    func pageAspectRatio(at index: Int) -> CGFloat {
        if let cached = cachedPageAspectRatios[index] {
            return cached
        }
        guard let page = document?.page(at: index) else {
            return OverviewGridLayout.defaultCardAspectRatio
        }
        let box = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        let isQuarter = rotation == 90 || rotation == 270
        let w = isQuarter ? box.height : box.width
        let h = isQuarter ? box.width : box.height
        let ratio = (w > 1 && h > 1) ? min(max(w / h, 0.4), 2.4) : OverviewGridLayout.defaultCardAspectRatio
        cachedPageAspectRatios[index] = ratio
        return ratio
    }

    private func applyOverviewZoom(
        factor: CGFloat,
        zoomingIn: Bool,
        hoveredPageIndex: Int?,
        viewportWidth: CGFloat
    ) {
        let width = max(320, viewportWidth)
        overviewViewportWidth = width
        let pageWidth = referencePageWidth()
        let minScale = OverviewGridLayout.minOverviewScale(viewportWidth: width, pageWidth: pageWidth)
        let exitThreshold = OverviewGridLayout.exitThresholdScale(viewportWidth: width, pageWidth: pageWidth)

        let nextScale = max(minScale, overviewScale * factor)
        if zoomingIn, nextScale >= exitThreshold {
            // Short cooldown after entering prevents trailing gesture inertia from immediately
            // bouncing back out.
            if let last = lastOverviewTransitionAt, ContinuousClock.now - last < .milliseconds(180) {
                overviewScale = exitThreshold * 0.99
                overviewColumnCount = OverviewGridLayout.minColumns
                return
            }
            exitOverview(
                selectingPage: hoveredPageIndex ?? currentPageIndex,
                restorePreOverviewScale: false,
                targetScale: nextScale
            )
            return
        }

        overviewScale = nextScale
        overviewColumnCount = OverviewGridLayout.columnCount(
            forScale: nextScale,
            viewportWidth: width,
            pageWidth: pageWidth
        )
    }

    private func dismissOverlaysForOverview() {
        figureReading = nil
        regionArmed = false
        regionFeedback = nil
        endReview()
        referencePreview = nil
        dismissHighlightPreview()
        dismissFigurePreviewIfUnpinned()
        pdfView?.clearTextSelection()
        dropSelection()
        pageWarmup.cancelPending()
    }

    private func closeOverviewStateOnly() {
        isOverviewGridActive = false
        pageGridRenderer.clearCache()
    }

    private func referencePageWidth() -> CGFloat {
        guard let page = document?.page(at: currentPageIndex) ?? document?.page(at: 0) else {
            return 612
        }
        let box = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        let w = (rotation == 90 || rotation == 270) ? box.height : box.width
        return w > 1 ? w : 612
    }

    // MARK: - Print

    func printDocument() {
        guard let pdfView, pdfView.document != nil else { return }
        pdfView.print(with: .shared, autoRotate: true)
    }

    // MARK: - Search

    func toggleSearch(open: Bool? = nil) {
        let target = open ?? !isSearchVisible
        if target { regionArmed = false; endReview() }
        isSearchVisible = target
        if target {
            isSearchResultsSidebarHidden = false
            // Also when the bar is already open: ⌘F must pull focus back into the field.
            searchFocusRequest += 1
        } else {
            isSearchResultsSidebarHidden = false
            search.clear()
            focusReader()
        }
    }

    /// Give keyboard focus back to the PDF after the search bar closes, so arrows / space keep
    /// scrolling. Unlike `restoreReaderKeyboardFocusIfAppropriate` this is unconditional: that
    /// method deliberately yields to any NSTextView, and the search field's field editor is
    /// exactly the responder we need to replace — it can even linger after its SwiftUI field is
    /// removed (Skim works around the same AppKit behaviour: SKMainWindowController.m ~1937).
    /// https://developer.apple.com/documentation/appkit/nswindow/makefirstresponder(_:)
    private func focusReader() {
        guard let pdfView, let window = pdfView.window else { return }
        window.makeFirstResponder(pdfView)
    }

    private func navigateSearchResult(_ result: PDFSelection) {
        guard let pdfView else { return }
        if isOverviewGridActive {
            closeOverviewStateOnly()
        }
        noteUserNavigation()
        if !hasSearchOrigin {
            navigation.recordJump(from: currentNavigationEntry())
            hasSearchOrigin = true
        }
        isApplyingSearchSelection = true
        pdfView.setCurrentSelection(result, animate: false)
        pdfView.go(to: result)
        isApplyingSearchSelection = false
        handleSelectionChanged(nil)
    }

    // MARK: - Region bookmarks

    struct RegionChange: Identifiable {
        let id = UUID()
        let groupID: String
        let previous: CGRect?
    }

    var figureReading: FigureReading? {
        didSet { if oldValue !== figureReading { oldValue?.stop() } }
    }
    private(set) var readsNextRegion = false
    var regionArmed = false {
        didSet { if !regionArmed { readsNextRegion = false } }
    }
    var regionDraft: CGRect?
    var regionFeedback: RegionChange?
    private(set) var regionWritePending = false

    var canCaptureRegion: Bool {
        canInspectRegion && annotationsReady && documentId != nil && documentRepository.isPersistent
    }

    var canInspectRegion: Bool {
        hasDocument && !isVisitingRecall && !isOverviewGridActive && annotationReview == nil && !regionWritePending
    }

    private func resetRegionState() {
        figureReading = nil
        regionArmed = false
        regionDraft = nil
        regionFeedback = nil
        regionWritePending = false
        pdfView?.regionCapture.cancel()
    }

    func toggleRegionCapture(read: Bool = false) {
        guard read ? canInspectRegion : canCaptureRegion else { return }
        let shouldArm = !regionArmed || readsNextRegion != read
        readsNextRegion = read
        regionArmed = shouldArm
        if regionArmed { prepareRegionCapture() }
        else { pdfView?.regionCapture.cancel() }
    }

    func prepareRegionCapture() {
        figureReading = nil
        regionFeedback = nil
        importanceChange = nil
        dismissReferencePreview()
        dismissHighlightPreview()
        dismissFigurePreviewIfUnpinned()
        pdfView?.clearTextSelection()
        dropSelection()
        focusReader()
    }

    func saveRegion(pageIndex: Int, rect: CGRect, label: String? = nil) {
        regionArmed = false
        if let highlightBlocker { notices.post(highlightBlocker); return }
        guard canCaptureRegion, let documentId, let document,
              (0..<document.pageCount).contains(pageIndex), let page = document.page(at: pageIndex),
              let clipped = RegionGeometry.clipped(rect, to: page.bounds(for: .cropBox)),
              let bounds = try? AnnotationRectCoder.encode([clipped]) else { return }
        if let existing = highlights.first(where: { $0.isRegion && $0.pageIndex == pageIndex && $0.anchorRect == clipped }) {
            reviewHighlight(existing)
            return
        }
        let id = UUID().uuidString
        let now = Date()
        let record = AnnotationRecord(id: id, groupId: id, documentId: documentId, pageIndex: pageIndex,
                                      annotationType: "region", boundsJSON: bounds, noteContent: label,
                                      createdAt: now, updatedAt: now)
        writeRegion { repository in
            try await repository.insertAll([record])
        } commit: { session in
            session.highlights = HighlightItem.sortInReadingOrder(session.highlights + HighlightItem.buildList(from: [record]))
            session.selectedHighlightID = id
            session.signalBookmarkSave(id)
            session.regionFeedback = RegionChange(groupID: id, previous: nil)
        }
    }

    func editRegion(id: String) {
        guard !regionWritePending, let item = highlights.first(where: { $0.id == id && $0.isRegion }) else { return }
        if annotationReview?.id != id || annotationReview?.momentary == true {
            reviewHighlight(item)
        } else {
            regionFeedback = nil
        }
        regionDraft = item.anchorRect
    }

    func finishRegionEdit() {
        guard let id = annotationReview?.id, let rect = regionDraft else { return }
        resizeRegion(id: id, rect: rect, undoing: false)
    }

    func undoRegion() {
        guard let change = regionFeedback, !regionWritePending else { return }
        regionFeedback = nil
        if let previous = change.previous {
            resizeRegion(id: change.groupID, rect: previous, undoing: true)
        } else {
            deleteAnnotation(groupId: change.groupID)
        }
    }

    private func resizeRegion(id: String, rect: CGRect, undoing: Bool) {
        guard !regionWritePending, let documentId,
              let item = highlights.first(where: { $0.id == id && $0.isRegion }), let old = item.anchorRect,
              let page = document?.page(at: item.pageIndex),
              let clipped = RegionGeometry.clipped(rect, to: page.bounds(for: .cropBox)) else { return }
        if old == clipped { regionDraft = nil; return }
        writeRegion { repository in
            try await repository.resizeRegion(documentId: documentId, groupId: id, rect: clipped)
        } commit: { session in
            guard let index = session.highlights.firstIndex(where: { $0.id == id }) else { return }
            session.highlights[index].anchorRect = clipped
            session.highlights = HighlightItem.sortInReadingOrder(session.highlights)
            if session.annotationReview?.id == id { session.regionDraft = nil }
            session.regionFeedback = undoing ? nil : RegionChange(groupID: id, previous: old)
        }
    }

    private func writeRegion(_ write: @escaping @MainActor (AnnotationRepository) async throws -> Void,
                             commit: @escaping @MainActor (DocumentSession) -> Void) {
        let source = document
        let repository = annotationRepository
        regionWritePending = true
        Task { [weak self] in
            defer {
                if self?.document === source { self?.regionWritePending = false }
            }
            do {
                try await write(repository)
                guard let self, self.document === source else { return }
                self.importanceChange = nil
                commit(self)
            } catch {
                guard let self, self.document === source else { return }
                self.notices.post(.transient("区域未能保存，请重试"))
            }
        }
    }

    // MARK: - Annotation

    /// Highlight the current selection. No-op if there's no selection or no document record.
    /// When the auto-translate-on-highlight setting is on, also kicks off a translation and
    /// writes the resulting translation row id back onto the annotation when the request lands.
    func highlightSelection() {
        saveTextSelection(.highlight)
    }

    func markSelection() {
        saveTextSelection(.mark)
    }

    private func saveTextSelection(_ style: TextAnnotationStyle) {
        let action = style == .mark ? "标记" : "高亮"
        // An oversized selection (⌘A…) would become one annotation per line — refuse it up front,
        // before any blocker notice, with the reason the user can act on.
        if isSelectionTooLong {
            notices.post(.transient(SelectionLimits.tooLongMessage(for: action)))
            return
        }
        guard canHighlight, let snapshot = selection,
              let documentId, let service = annotationService else {
            if hasSelection, persistenceNotice == nil, let blocker = highlightBlocker {
                notices.post(blocker)
            }
            return
        }

        let records = service.createTextAnnotation(snapshot: snapshot, documentId: documentId, style: style)
        guard let item = HighlightItem.buildList(from: records).first else { return }
        let groupId = item.groupId

        // Re-selecting the same uncoloured passage should find the original
        // bookmark, including its importance, without creating another copy.
        if style == .mark, let existing = highlights.first(where: {
               $0.isTextMark && $0.pageIndex == item.pageIndex && $0.selectedText == item.selectedText &&
               $0.markLines == item.markLines
           }) {
            selectedHighlightID = existing.id
            signalBookmarkSave(existing.id)
            pdfView?.clearTextSelection()
            handleSelectionChanged(nil)
            return
        }

        // Optimistically add the logical highlight to the sidebar list so it updates immediately;
        // rolled back if persistence fails.
        highlights = HighlightItem.sortInReadingOrder(highlights + [item])
        selectedHighlightID = item.id

        let generation = openGeneration
        let repository = annotationRepository
        let translationRepo = translationRepository
        let cleaned = TextCleaner.clean(snapshot.rawText)
        let shouldAutoTranslate = style == .highlight && readerSettings.autoTranslateOnHighlight
        let insert = Task { try await repository.insertAll(records) }
        insertions[groupId] = insert
        Task { [weak self, service] in
            defer { self?.insertions[groupId] = nil }
            do {
                try await insert.value
                if let self, self.openGeneration == generation, self.selectedHighlightID == groupId {
                    self.signalBookmarkSave(groupId)
                }
                // If auto-translate-on-highlight is off, still bind any existing cached
                // translation for the same cleaned text (the common "translate first, then
                // highlight" workflow) so hovering the highlight works out of the box.
                if !shouldAutoTranslate, !cleaned.isEmpty,
                   let cached = try? await translationRepo.findLatest(bySourceTexts: [cleaned])[cleaned] {
                    if let translationId = cached.id {
                        try? await repository.updateTranslationId(groupId: groupId, translationId: translationId)
                    }
                    guard let self, self.openGeneration == generation else { return }
                    self.applyBoundTranslation(cached, toGroupId: groupId)
                }
            } catch {
                // Roll back the runtime annotations so DB and UI stay consistent (§5.4).
                if style == .highlight { service.removeRuntimeAnnotations(groupId: groupId) }
                guard let self, self.openGeneration == generation else { return }
                self.highlights.removeAll { $0.groupId == groupId }
                self.logger.error("Failed to persist annotation: \(error.localizedDescription, privacy: .public)")
                self.notices.post(.transient("无法保存\(action)：\(error.localizedDescription)"))
            }
        }

        if shouldAutoTranslate {
            isTranslationInspectorVisible = true
            translation.translate(snapshot: snapshot, documentId: documentId) { [weak self] saved in
                guard let self, self.openGeneration == generation else { return }
                self.applyBoundTranslation(saved, toGroupId: groupId)
                guard let translationId = saved.id else { return }
                Task {
                    do {
                        try await self.annotationRepository.updateTranslationId(
                            groupId: groupId,
                            translationId: translationId
                        )
                    } catch {
                        self.logger.error(
                            "Failed to bind translation to highlight: \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
            }
        }

        // Clear the blue selection and cancel any pending selection auto-action.
        pdfView?.clearTextSelection()
        handleSelectionChanged(nil)
    }

    /// Resolve translations for restored annotations: explicit `translation_id` first, falling
    /// back to the latest translation matching each highlight's cleaned `source_text`.
    private func resolveHighlightItems(from records: [AnnotationRecord]) async -> [HighlightItem] {
        guard !records.isEmpty else { return [] }
        let explicitIds = records.compactMap(\.translationId)
        let byId = (try? await translationRepository.findByIds(explicitIds)) ?? [:]

        // Group records once to collect cleaned source texts that still need a fallback lookup.
        let preliminary = HighlightItem.buildList(from: records, translationsById: byId)
        let missingTexts = preliminary.filter { !$0.isRegion && !$0.hasTranslation }.map(\.cleanedText)
        let byText = (try? await translationRepository.findLatest(bySourceTexts: missingTexts)) ?? [:]
        return HighlightItem.buildList(
            from: records,
            translationsById: byId,
            translationsBySourceText: byText
        )
    }

    private func applyBoundTranslation(_ record: TranslationRecord, toGroupId groupId: String) {
        guard let index = highlights.firstIndex(where: { $0.groupId == groupId }) else { return }
        highlights[index].translationId = record.id ?? highlights[index].translationId
        highlights[index].translationText = record.targetText
        if highlightPreview?.item.groupId == groupId {
            highlightPreview = HighlightPreviewState(item: highlights[index], anchor: highlightPreview!.anchor)
        }
    }

    /// Jump to a highlight in the sidebar, landing on its first line rect when available and
    /// recording Smart Jump history so ⌘[ returns to where the user was reading.
    func jumpToHighlight(_ item: HighlightItem) {
        endReview()
        selectedHighlightID = item.id
        guard let document,
              item.pageIndex >= 0,
              item.pageIndex < document.pageCount,
              let page = document.page(at: item.pageIndex) else { return }

        dismissHighlightPreview()
        if let rect = item.anchorRect {
            let bounds = page.bounds(for: .cropBox)
            let x = max(bounds.minX, rect.minX - 24)
            let y = min(bounds.maxY, rect.maxY + 60)
            let destination = PDFDestination(page: page, at: CGPoint(x: x, y: y))
            goToDestination(destination)
        } else {
            goToPage(item.pageIndex)
        }
    }

    /// Show a highlight's bound translation in the right-side Inspector.
    func showHighlightTranslationInInspector(_ item: HighlightItem) {
        guard let text = item.translationText, !text.isEmpty else { return }
        dismissHighlightPreview()
        translation.displaySaved(
            sourceText: item.selectedText,
            cleanedText: item.cleanedText,
            targetText: text,
            pageIndex: item.pageIndex
        )
        isTranslationInspectorVisible = true
    }

    /// Translate an existing highlight (from right-click menu or sidebar) and bind the result.
    func translateHighlight(groupId: String) {
        guard let item = highlights.first(where: { $0.groupId == groupId }),
              let document,
              item.pageIndex >= 0, item.pageIndex < document.pageCount,
              let page = document.page(at: item.pageIndex) else { return }

        let anchorRect = item.anchorRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let pageSelection = PageSelection(
            pageIndex: item.pageIndex,
            page: page,
            lineRects: [anchorRect],
            text: item.selectedText
        )
        let snapshot = SelectionSnapshot(pages: [pageSelection], rawText: item.selectedText)
        let generation = openGeneration

        dismissHighlightPreview()
        isTranslationInspectorVisible = true
        translation.translate(snapshot: snapshot, documentId: documentId) { [weak self] saved in
            guard let self, self.openGeneration == generation else { return }
            self.applyBoundTranslation(saved, toGroupId: groupId)
            guard let translationId = saved.id else { return }
            Task {
                try? await self.annotationRepository.updateTranslationId(
                    groupId: groupId,
                    translationId: translationId
                )
            }
        }
    }

    /// Format all highlights of the current document as Markdown and copy to the clipboard.
    @discardableResult
    func copyHighlightsMarkdown(includeTranslations: Bool) -> Bool {
        let markdown = HighlightMarkdownExporter.export(
            title: title,
            items: highlights,
            includeTranslations: includeTranslations
        )
        guard !markdown.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(markdown, forType: .string)
        return true
    }

    // MARK: - Highlight hover translation preview

    func handleHighlightHover(_ context: HighlightHoverContext?) {
        guard let context else {
            hoveredHighlightGroupId = nil
            highlightHoverDebouncer.cancel()
            scheduleHighlightPreviewDismiss()
            return
        }

        hoveredHighlightGroupId = context.groupId
        highlightDismissDebouncer.cancel()

        // Suppress hover cards while the user is selecting text, scrolling, or reading a citation.
        guard !hasSelection, !isViewportScrolling, referencePreview == nil else {
            dismissHighlightPreview()
            return
        }
        guard let item = highlights.first(where: { $0.groupId == context.groupId }),
              item.hasTranslation else {
            highlightHoverDebouncer.cancel()
            scheduleHighlightPreviewDismiss()
            return
        }

        if highlightPreview?.item.groupId == context.groupId {
            return
        }

        let targetGroupId = context.groupId
        let anchor = context.screenRect
        highlightHoverDebouncer.call(after: .milliseconds(260)) { [weak self] in
            guard let self,
                  self.hoveredHighlightGroupId == targetGroupId,
                  !self.hasSelection,
                  !self.isViewportScrolling,
                  self.referencePreview == nil,
                  let latest = self.highlights.first(where: { $0.groupId == targetGroupId }),
                  latest.hasTranslation else { return }
            self.highlightPreview = HighlightPreviewState(item: latest, anchor: anchor)
        }
    }

    func setHighlightPreviewPointerInside(_ inside: Bool) {
        isPointerInsideHighlightPreview = inside
        if inside {
            highlightDismissDebouncer.cancel()
        } else if hoveredHighlightGroupId == nil {
            scheduleHighlightPreviewDismiss(delay: .milliseconds(120))
        }
    }

    func dismissHighlightPreview() {
        hoveredHighlightGroupId = nil
        isPointerInsideHighlightPreview = false
        highlightHoverDebouncer.cancel()
        highlightDismissDebouncer.cancel()
        if highlightPreview != nil {
            highlightPreview = nil
        }
    }

    func copyHighlightPreviewTranslation() {
        guard let text = highlightPreview?.item.translationText, !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func scheduleHighlightPreviewDismiss(delay: Duration = .milliseconds(180)) {
        guard highlightPreview != nil else { return }
        highlightDismissDebouncer.call(after: delay) { [weak self] in
            guard let self, !self.isPointerInsideHighlightPreview, self.hoveredHighlightGroupId == nil else {
                return
            }
            self.highlightPreview = nil
        }
    }

    // MARK: - Reference preview

    /// Try to show a reference preview for `[number]`. Returns true when an entry was found and
    /// the preview state was updated; false means the bibliography didn't have this number and
    /// the caller should fall back to plain navigation.
    @discardableResult
    func requestReferencePreview(number: Int, anchor: NSRect, destination: PDFDestination?) -> Bool {
        guard let entry = referenceIndex?.entry(forNumber: number),
              let document, let target = destination?.page,
              document.index(for: target) == entry.pageIndex else { return false }
        referencePreview = ReferencePreviewState(entry: entry, anchor: anchor, destination: destination)
        dismissHighlightPreview()
        dismissFigurePreviewIfUnpinned()
        // PDFKit normally clears the selection on link-click via super.mouseDown; we swallow the
        // event when previewing, so do it ourselves. Selection panel auto-dismisses through the
        // PDFViewSelectionChanged → handleSelectionChanged → selectionRevision chain.
        pdfView?.clearTextSelection()
        return true
    }

    func dismissReferencePreview() {
        referencePreview = nil
    }

    /// Jump to the bibliography entry currently being previewed. Uses the link's destination when
    /// available so the user lands at the exact entry, not just the page top.
    func jumpToReferencePreview() {
        guard let preview = referencePreview else { return }
        referencePreview = nil
        if let destination = preview.destination {
            goToDestination(destination)
        } else {
            goToPage(preview.entry.pageIndex)
        }
    }

    func copyReferencePreviewEntry() {
        guard let preview = referencePreview else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("[\(preview.entry.number)] \(preview.entry.text)", forType: .string)
    }

    // MARK: - Figure / Table jump

    /// Parsed `Figure 3` / `Table 2` reference derived from the current selection text. nil when
    /// the selection isn't shaped like a figure/table mention. Derived from `selection` but cached
    /// per selectionRevision — the floating panel asks for it on every refresh, including once per
    /// streamed translation token, and the regex parse only depends on the selection text.
    var currentFigureReference: FigureReference? {
        guard let snapshot = selection, !snapshot.isTooLong else { return nil }
        if let cached = figureReferenceCache, cached.revision == selectionRevision {
            return cached.value
        }
        let value = FigureReference.parse(snapshot.rawText)
        figureReferenceCache = (selectionRevision, value)
        return value
    }

    /// Search the document for the figure/table caption matching the current selection and jump
    /// to it. Records nav history via goToSelection so Cmd-[ returns to the inline mention.
    /// The text scan runs off the main actor, so the jump lands a beat later on a long document
    /// (the panel simply stays until then — nothing new is shown). A newer jump supersedes the
    /// one in flight, and a scan that finishes after the document was closed or replaced is
    /// dropped instead of navigating.
    func jumpToCurrentFigure() {
        guard let document,
              let reference = currentFigureReference,
              let snapshot = selection else { return }
        let sourcePage = snapshot.pageIndex
        let generation = openGeneration
        figureJumpTask?.cancel()
        figureJumpTask = Task { [weak self] in
            let target = await FigureJumpService.locate(reference, in: document, excluding: sourcePage)
            guard !Task.isCancelled, let self, let target,
                  self.openGeneration == generation, self.document === document else { return }
            // Drop selection first so the floating panel dismisses; then jump.
            self.pdfView?.clearTextSelection()
            self.selection = nil
            self.goToSelection(target)
        }
    }

    /// Preview a clicked hyperref Figure/Table link in a floating panel instead of jumping away.
    @discardableResult
    func requestFigurePreview(
        reference: FigureReference,
        destination: PDFDestination,
        anchor: NSRect
    ) -> Bool {
        guard let document else { return false }
        let backingScale = pdfView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        guard let content = FigurePreviewService.renderPreview(
            reference: reference,
            destination: destination,
            in: document,
            backingScale: backingScale
        ) else {
            return false
        }
        referencePreview = nil
        dismissHighlightPreview()
        figurePreview = FigurePreviewState(id: UUID(), content: content, anchor: anchor)
        pdfView?.clearTextSelection()
        return true
    }

    /// Locate the Figure/Table matching the current text selection and open it in the floating
    /// preview panel (used by the selection floating card for PDFs without hyperref links).
    func previewCurrentFigure() {
        guard let document,
              let reference = currentFigureReference,
              let snapshot = selection else { return }
        let sourcePage = snapshot.pageIndex
        let generation = openGeneration
        let anchor = selectionScreenRect()
            ?? pdfViewScreenFrame().map { NSRect(x: $0.midX, y: $0.midY, width: 1, height: 1) }
            ?? NSRect(x: 400, y: 400, width: 1, height: 1)
        let backingScale = pdfView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        figureJumpTask?.cancel()
        figureJumpTask = Task { [weak self] in
            let target = await FigureJumpService.locate(reference, in: document, excluding: sourcePage)
            guard !Task.isCancelled, let self, let target,
                  self.openGeneration == generation, self.document === document else { return }
            self.pdfView?.clearTextSelection()
            self.selection = nil
            if let content = FigurePreviewService.renderPreview(
                reference: reference,
                selection: target,
                in: document,
                backingScale: backingScale
            ) {
                self.referencePreview = nil
                self.dismissHighlightPreview()
                self.figurePreview = FigurePreviewState(id: UUID(), content: content, anchor: anchor)
            } else {
                self.goToSelection(target)
            }
        }
    }

    func toggleFigurePreviewPin() {
        guard var current = figurePreview else { return }
        current.isPinned.toggle()
        figurePreview = current
    }

    func toggleFigurePreviewFullPage() {
        guard var current = figurePreview else { return }
        current.showsFullPage.toggle()
        if current.showsFullPage,
           current.content.fullPageImage == nil,
           let page = document?.page(at: current.content.pageIndex) {
            let backingScale = pdfView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            current.content.fullPageImage = FigurePreviewService.renderFullPage(
                of: page,
                backingScale: backingScale
            )
        }
        figurePreview = current
    }

    func jumpToFigurePreview() {
        guard let preview = figurePreview else { return }
        figurePreview = nil
        if let destination = preview.content.destination {
            goToDestination(destination)
        } else {
            goToPage(preview.content.pageIndex)
        }
    }

    func dismissFigurePreview() {
        figurePreview = nil
    }

    func dismissFigurePreviewIfUnpinned() {
        if figurePreview?.isPinned == false {
            figurePreview = nil
        }
    }
    @ObservationIgnored private var figureJumpTask: Task<Void, Never>?

    // MARK: - Translation

    /// The selection is over `SelectionLimits`: it carries no text, and translation, highlighting
    /// and the auto-actions all refuse it. The floating card and the Inspector show why.
    var isSelectionTooLong: Bool { selection?.isTooLong == true }

    /// Translate the current selection. No-op if there is no selection; an oversized one is
    /// refused with a notice and never reaches the network (design §9: only text the user
    /// actively chose leaves the machine).
    func translateCurrentSelection() {
        guard let snapshot = selection else { return }
        guard !snapshot.isTooLong else {
            notices.post(.transient(SelectionLimits.tooLongMessage(for: "翻译")))
            return
        }
        let generation = openGeneration
        let cleaned = TextCleaner.clean(snapshot.rawText)
        let pageIndex = snapshot.pageIndex
        isTranslationInspectorVisible = true
        translation.translate(snapshot: snapshot, documentId: documentId) { [weak self] saved in
            guard let self, self.openGeneration == generation, !cleaned.isEmpty else { return }
            let matchingGroups = self.highlights
                .filter { !$0.isRegion && $0.pageIndex == pageIndex && $0.cleanedText == cleaned }
                .map(\.groupId)
            for groupId in matchingGroups {
                self.applyBoundTranslation(saved, toGroupId: groupId)
                if let translationId = saved.id {
                    Task {
                        try? await self.annotationRepository.updateTranslationId(
                            groupId: groupId,
                            translationId: translationId
                        )
                    }
                }
            }
        }
    }

    func cancelTranslation() {
        translation.cancelInFlight()
    }

    /// Re-run the last translation after an error. Works even if the selection was cleared —
    /// the service keeps the last requested snapshot.
    func retryTranslation() {
        guard translation.canRetry else { return }
        isTranslationInspectorVisible = true
        translation.retryLast()
    }

    /// "重新翻译": discard the cached translation of the current output and fetch a fresh one.
    func retranslateCurrent() {
        guard translation.canRetranslate else { return }
        isTranslationInspectorVisible = true
        translation.retranslate()
    }

    /// Copy the current selection cleaned via `TextCleaner` (fixes PDF hyphenated line breaks and
    /// visual line wraps). ⌘C in the PDF view remains native PDFKit verbatim copy. An oversized
    /// selection has no assembled text, so the card hides its copy button then.
    func copyCurrentSelection() {
        guard let snapshot = selection, !snapshot.isTooLong else { return }
        let text = Self.cleanedCopyText(for: snapshot)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func cleanedCopyText(for snapshot: SelectionSnapshot) -> String {
        let cleaned = TextCleaner.clean(snapshot.rawText)
        return cleaned.isEmpty ? snapshot.rawText : cleaned
    }

    /// The current translation output, but only when it belongs to the current selection.
    /// The floating panel binds to this so it never shows a previous selection's stream.
    var translationMatchingCurrentSelection: TranslationOutput? {
        guard let snapshot = selection,
              isSameSelectionAsCurrentTranslation(snapshot) else { return nil }
        return translation.current
    }

    var shouldDismissSelectionPanelForCompletedTranslation: Bool {
        guard let current = translation.current,
              let snapshot = selection,
              isSameSelectionAsCurrentTranslation(snapshot),
              !current.isStreaming,
              current.errorMessage == nil,
              !current.partial.isEmpty else {
            return false
        }
        return true
    }

    /// Selection rect in screen coordinates, or nil if no usable selection / no window.
    func selectionScreenRect() -> NSRect? {
        guard let snapshot = selection,
              let pdfView,
              let window = pdfView.window else { return nil }

        // Union of every line rect, in page coords.
        let union = snapshot.lineRects.reduce(snapshot.lineRects.first ?? .zero) { $0.union($1) }
        guard !union.isEmpty else { return nil }

        // page → view → window → screen
        let inView = pdfView.convert(union, from: snapshot.page)
        let inWindow = pdfView.convert(inView, to: nil)
        return window.convertToScreen(inWindow)
    }

    /// Center on the line closest to the menu, even when a drag spans pages.
    func selectionPanelAnchor() -> SelectionPanelAnchor? {
        guard let snapshot = selection, let first = snapshot.pages.first, let last = snapshot.pages.last,
              let firstLine = first.lineRects.first, let lastLine = last.lineRects.last,
              let pdfView, let window = pdfView.window else { return nil }
        func screenRect(_ rect: CGRect, on page: PDFPage) -> CGRect {
            let inView = pdfView.convert(rect, from: page)
            return window.convertToScreen(pdfView.convert(inView, to: nil))
        }

        var bounds = CGRect.null
        for page in snapshot.pages {
            let area = page.lineRects.reduce(CGRect.null) { $0.union($1) }
            if !area.isEmpty { bounds = bounds.union(screenRect(area, on: page.page)) }
        }
        guard !bounds.isEmpty else { return nil }
        return SelectionPanelAnchor(bounds: bounds,
                                    firstLineMidX: screenRect(firstLine, on: first.page).midX,
                                    lastLineMidX: screenRect(lastLine, on: last.page).midX)
    }

    /// The PDF view's frame in screen coordinates, used to decide whether an anchored panel's
    /// target is still visible in the viewport.
    func pdfViewScreenFrame() -> NSRect? {
        guard let pdfView, let window = pdfView.window else { return nil }
        let inWindow = pdfView.convert(pdfView.bounds, to: nil)
        return window.convertToScreen(inWindow)
    }

    func deleteAnnotation(groupId: String) {
        guard let service = annotationService else { return }
        let item = highlights.first { $0.id == groupId }
        let insertion = insertions[groupId]
        let repository = annotationRepository
        let generation = openGeneration
        Task { [weak self, service] in
            do {
                try await insertion?.value
                try await repository.delete(groupId: groupId)
                if item?.isRegion != true && item?.isTextMark != true { service.removeRuntimeAnnotations(groupId: groupId) }
                guard let self, self.openGeneration == generation else { return }
                self.highlights.removeAll { $0.groupId == groupId }
                if self.highlightPreview?.item.groupId == groupId {
                    self.dismissHighlightPreview()
                }
            } catch {
                guard let self, self.openGeneration == generation else { return }
                let message = item?.isRegion == true ? "无法移除区域，原收藏已保留" :
                    (item?.isTextMark == true ? "无法移除标记，原标注已保留" : "无法删除高亮，原标注已保留：\(error.localizedDescription)")
                self.notices.post(.transient(message))
            }
        }
    }

    func copyAnnotationText(groupId: String) {
        let repository = annotationRepository
        Task { [weak self] in
            do {
                let raw = try await repository.concatenatedSelectedText(groupId: groupId)
                let cleaned = TextCleaner.clean(raw)
                let text = cleaned.isEmpty ? raw : cleaned
                guard !text.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } catch {
                self?.notices.post(.transient("无法读取标注原文：\(error.localizedDescription)"))
            }
        }
    }

    // MARK: - Bridge callbacks (called from PDFKitRepresentable)

    func handlePageChanged(to index: Int) {
        guard index != currentPageIndex else { return }
        let direction: PDFPageWarmupDirection = index > currentPageIndex ? .forward : .backward
        currentPageIndex = index
        lastWarmupDirection = direction
        // Defer outline sidebar highlight diffing until scroll settles (handleScrollIdle already
        // refreshes it), avoiding SwiftUI sidebar rebuilds on every page crossing during fast flicks.
        if !isScrollActive && isSidebarVisible && sidebarTab == .outline {
            updateActiveOutlineItem()
        }
        // A reference preview is anchored to a fixed screen point; once the page underneath it
        // changes it's pointing at nothing — dismiss instead of lingering over new content.
        if referencePreview != nil {
            referencePreview = nil
        }
        if highlightPreview != nil || hoveredHighlightGroupId != nil {
            dismissHighlightPreview()
        }
        if figurePreview != nil {
            dismissFigurePreviewIfUnpinned()
        }
        scheduleSave()
        if !isScrollActive {
            schedulePageWarmup(direction: direction, delayMilliseconds: 260)
        }
    }

    func handleScaleChanged(_ factor: CGFloat) {
        scaleFactor = factor
        let rounded = Int((factor * 100).rounded())
        if displayedZoomPercent != rounded {
            displayedZoomPercent = rounded
        }
        scheduleSave()
        // PDFViewScaleChanged fires continuously during pinch / Cmd-scroll zoom; debounce here
        // instead of re-creating the warmup service's DispatchWorkItem on every tick. When zoomed
        // in heavily (> 1.8x) to inspect figures, skip background full-page warmup so it doesn't
        // contend with PDFView's high-DPI tile rasterizer.
        if factor > 1.8 || isOverviewGridActive {
            scaleWarmupDebouncer.cancel()
            pageWarmup.cancelPending()
            return
        }
        scaleWarmupDebouncer.call(after: .milliseconds(250)) { [weak self] in
            self?.schedulePageWarmup(direction: .both, delayMilliseconds: 0)
        }
    }

    func handleScrollActivity() {
        guard document != nil else { return }
        if !isScrollActive {
            isScrollActive = true
            pageWarmup.cancelPending()
        }
        if !isViewportScrolling {
            isViewportScrolling = true
        }
        if referencePreview != nil {
            referencePreview = nil
        }
        if highlightPreview != nil || hoveredHighlightGroupId != nil {
            dismissHighlightPreview()
        }
        if figurePreview != nil {
            dismissFigurePreviewIfUnpinned()
        }
        scrollIdleDebouncer.call(after: .milliseconds(220)) { [weak self] in
            self?.handleScrollIdle()
        }
    }

    func cancelActivePageWarmup() {
        pageWarmup.cancelPending()
    }

    func noteScrollDirection(_ direction: PDFPageWarmupDirection) {
        lastWarmupDirection = direction
    }

    func handleSelectionChanged(_ snapshot: SelectionSnapshot?) {
        // Any pending auto-action belongs to the previous selection — drop it before we even
        // touch state so the closure can't fire against a stale snapshot.
        autoSelectionActionTask?.cancel()
        autoSelectionActionTask = nil

        // Note: an in-flight streaming translation for the *previous* selection keeps going —
        // selecting new text (e.g. to copy it) must not burn tokens on an unrequested
        // re-translation. The floating panel only shows a translation that matches the current
        // selection (translationMatchingCurrentSelection), so no stale text is displayed. The
        // auto-action below respects the user's "划词后" setting.
        selection = snapshot
        selectionRevision += 1
        if snapshot != nil {
            dismissHighlightPreview()
        }

        scheduleAutoSelectionActionIfNeeded(for: snapshot)
    }

    /// Clears the selection outside PDFKit's selection-changed path (document swap / close).
    /// The floating panel refreshes only on `selectionRevision`, so a bare `selection = nil`
    /// left the card floating over the bookshelf.
    private func dropSelection() {
        selection = nil
        selectionRevision += 1
    }

    /// When the user has set a "划词后" auto-action, debounce it so we only fire once after the
    /// selection settles (i.e. they stopped dragging). The closure re-checks `selection` to
    /// ensure the user hasn't moved on before triggering.
    private func scheduleAutoSelectionActionIfNeeded(for snapshot: SelectionSnapshot?) {
        // An oversized selection (⌘A) must never trigger the auto-action: translating it would
        // upload the document, highlighting it would create an annotation per line.
        guard let snapshot, !snapshot.isTooLong,
              snapshot.rawText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else {
            return
        }
        let action = readerSettings.selectionAutoAction
        guard action != .none else { return }

        // For .translate: skip if we're already showing this exact translation, otherwise we'd
        // refire on every settle even when nothing changed.
        if action == .translate, isSameSelectionAsCurrentTranslation(snapshot) { return }

        let pinnedText = snapshot.rawText
        let pinnedPage = snapshot.pageIndex

        autoSelectionActionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            guard let self,
                  let current = self.selection,
                  current.rawText == pinnedText,
                  current.pageIndex == pinnedPage else { return }

            switch action {
            case .none:
                break
            case .translate:
                self.translateCurrentSelection()
            case .highlight:
                self.highlightSelection()
            }
        }
    }

    private func isSameSelectionAsCurrentTranslation(_ snapshot: SelectionSnapshot?) -> Bool {
        guard let snapshot, let current = translation.current else { return false }
        return current.pageIndex == snapshot.pageIndex
            && current.sourceText == snapshot.rawText
    }

    // MARK: - Persistence

    private func scheduleSave() {
        guard !isRestoringLocation, !needsBridgeRestore, documentId != nil else { return }
        saveDebouncer.call(after: saveDebounce) { [weak self] in
            guard let self, let id = self.documentId,
                  let location = self.currentNavigationEntry() else { return }
            let generation = self.openGeneration
            self.saveTask?.cancel()
            self.saveTask = Task { [weak self, documentRepository = self.documentRepository] in
                guard !Task.isCancelled else { return }
                do {
                    try await documentRepository.updateReadingState(documentId: id, location: location)
                } catch {
                    guard !Task.isCancelled, let self, self.openGeneration == generation else { return }
                    self.notices.post(.persistent("无法保存阅读进度：\(error.localizedDescription)"))
                }
            }
        }
    }

    private func flushSave() {
        saveDebouncer.cancel()
        saveTask?.cancel()
        saveTask = nil
        guard let documentId, let location = currentNavigationEntry() else { return }
        do {
            try documentRepository.updateReadingStateNow(documentId: documentId, location: location)
        } catch {
            notices.post(.persistent("无法保存阅读进度：\(error.localizedDescription)"))
        }
    }

    // MARK: - Outline tracking

    private static func flattenOutline(_ items: [OutlineItem],
                                       ancestors: [String],
                                       into result: inout [FlatOutlineEntry]) {
        for item in items {
            if let pageIndex = item.pageIndex {
                result.append(FlatOutlineEntry(id: item.id, pageIndex: pageIndex, ancestorIDs: ancestors, point: item.destination?.point))
            }
            if let children = item.children, !children.isEmpty {
                flattenOutline(children, ancestors: ancestors + [item.id], into: &result)
            }
        }
    }

    /// The active entry is the one starting nearest at-or-before the current page — i.e. the
    /// section the reader is currently inside. Binary search over the page-sorted copy, so a
    /// page turn costs O(log n) instead of a scan of the whole outline.
    private func updateActiveOutlineItem() {
        let location = currentNavigationEntry() ?? ReadingLocation(pageIndex: currentPageIndex)
        let best = FlatOutlineEntry.active(in: outlineByPage, at: location)
        let newID = best?.id
        if activeOutlineItemID != newID {
            activeOutlineItemID = newID
            activeOutlineAncestorIDs = Set(best?.ancestorIDs ?? [])
        }
    }

    private func handleScrollIdle() {
        isScrollActive = false
        isViewportScrolling = false
        if isSidebarVisible && sidebarTab == .outline {
            updateActiveOutlineItem()
        }
        scheduleSave()
        schedulePageWarmup(direction: lastWarmupDirection, delayMilliseconds: 220)
    }

    /// Public warmup entry point used by the bridge layer (LiveScroll notifications).
    func requestPageWarmup(direction: PDFPageWarmupDirection, delayMilliseconds: Int) {
        lastWarmupDirection = direction
        schedulePageWarmup(direction: direction, delayMilliseconds: delayMilliseconds)
    }

    private func schedulePageWarmup(direction: PDFPageWarmupDirection,
                                    delayMilliseconds: Int) {
        guard pageCount > 0, document != nil else { return }
        let size = warmupThumbnailSize()
        guard size.width > 0, size.height > 0 else { return }
        pageWarmup.schedule(
            currentPageIndex: currentPageIndex,
            pageCount: pageCount,
            displayMode: displayMode,
            thumbnailSize: size,
            direction: direction,
            delayMilliseconds: delayMilliseconds
        )
    }

    /// Estimate the page's pixel size once (PDF points × PDFView scale × backing scale).
    /// The service applies its raster budget; never multiply the already-scaled viewport width
    /// by the zoom again. Visible PDF rendering remains entirely under PDFView's control.
    private func warmupThumbnailSize() -> CGSize {
        let backingScale = pdfView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let pageSize = document?.page(at: currentPageIndex)?.bounds(for: .cropBox).size
            ?? CGSize(width: 600, height: 840)
        let scale = max(scaleFactor, 0.5) * backingScale
        return PDFPageWarmupService.boundedSize(CGSize(width: pageSize.width * scale,
                                                     height: pageSize.height * scale))
    }
}
