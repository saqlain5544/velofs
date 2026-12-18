import AppKit
import CVeloCore
import Foundation
import VeloCoreSwift

@MainActor
public final class SinglePaneBrowserViewController: NSViewController {
    public var onFocused: ((SinglePaneBrowserViewController) -> Void)?
    public var onDirectoryChanged: ((URL) -> Void)?
    public var onSelectionChanged: (([BrowserFileItem]) -> Void)?
    public var onTelemetryUpdated: ((_ totalItems: Int, _ selectedCount: Int, _ selectedBytes: UInt64, _ indexedCount: UInt32, _ fuzzyMs: Double?) -> Void)?
    public var onSearchStateChanged: ((_ stages: [VeloPipeStageSummary], _ errorMessage: String?, _ statusText: String?) -> Void)?
    public var onSearchBannerUpdated: ((VeloSearchBannerState) -> Void)?
    public var onRequestAction: ((String, [BrowserFileItem]) -> Void)?
    public var onOpenFileRequested: ((URL) -> Void)?

    public private(set) var currentDirectory: URL
    public private(set) var arena: VeloArenaHandle?
    private var watcher: VeloWatcherHandle?
    private var rootNodeID: UInt32 = VELO_NODE_INVALID

    private var backHistory: [URL] = []
    private var forwardHistory: [URL] = []
    private var directoryItems: [BrowserFileItem] = []
    private var displayedItems: [BrowserFileItem] = []
    private var activeFuzzyQuery: String = ""
    private var lastFuzzyMs: Double?
    private var isFuzzyFlatList: Bool = false

    public private(set) var layoutMode: VeloLayoutMode = .outline
    public private(set) var sortColumn: VeloSortColumn = .name
    public private(set) var sortAscending: Bool = true
    public private(set) var visibleColumns: [VeloSortColumn] = VeloSortColumn.defaultVisibleColumns
    private var showHidden: Bool = VeloConfigManager.shared.config.showHidden
    private var density: RowDensity = VeloConfigManager.shared.config.density

    private var loadGeneration: UInt64 = 0
    private var searchGeneration: UInt64 = 0
    private var evalTicketCounter: UInt64 = 0
    private var lastAppliedEvalTicket: UInt64 = 0
    private var activeSearchCancel: VeloCancelFlag?
    private var activeCrawlCancel: VeloCancelFlag?
    private var activeSearchArena: VeloArenaHandle?
    private var isSubtreeCrawling: Bool = false
    private var subtreeIndexedCount: UInt32 = 0
    private var forceScopeHereOnly: Bool = false
    private var searchDebounceTask: Task<Void, Never>?
    private var watcherDebounceTask: Task<Void, Never>?
    private var backgroundCrawlTask: Task<Void, Never>?

    private let headerBar = NSView()
    private let pathBadgeLabel = NSTextField(labelWithString: "")
    private let hostContainer = NSView()
    private let focusBorderLayer = CALayer()
    private var isPaneFocused: Bool = false
    private var showPaneHeader: Bool

    private lazy var outlineVC = OutlineBrowserViewController()
    private lazy var millerVC = MillerColumnsViewController()
    private lazy var gridView = MetalThumbnailGridView(frame: .zero)
    private weak var activeContentView: NSView?

    public init(initialDirectory: URL, showPaneHeader: Bool = false) {
        self.currentDirectory = initialDirectory
        self.showPaneHeader = showPaneHeader
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = PaneClickableView(frame: NSRect(x: 0, y: 0, width: 520, height: 520))
        root.wantsLayer = true
        root.onMouseDown = { [weak self] in
            guard let self else { return }
            self.onFocused?(self)
        }
        self.view = root
        setupUI(in: root)
        navigate(to: currentDirectory, recordHistory: false)
    }

    private func setupUI(in root: NSView) {
        headerBar.wantsLayer = true
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.isHidden = !showPaneHeader

        pathBadgeLabel.font = VeloThemePalette.monoSmall
        pathBadgeLabel.lineBreakMode = .byTruncatingHead
        pathBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(pathBadgeLabel)

        hostContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerBar)
        root.addSubview(hostContainer)

        let headerHeight = headerBar.heightAnchor.constraint(equalToConstant: showPaneHeader ? 24 : 0)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerHeight,

            pathBadgeLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            pathBadgeLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 8),
            pathBadgeLabel.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -8),

            hostContainer.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            hostContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hostContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hostContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        wireChildCallbacks()
        setLayoutMode(.outline, persistState: false)
    }

    private func wireChildCallbacks() {
        outlineVC.onSelectionChanged = { [weak self] sel in
            self?.handleSelectionUpdate(sel)
        }
        outlineVC.onActivateItem = { [weak self] item in
            self?.activateItem(item)
        }
        outlineVC.onSortChanged = { [weak self] col, asc in
            guard let self else { return }
            self.sortColumn = col
            self.sortAscending = asc
            self.persistCurrentViewState()
        }
        outlineVC.onVisibleColumnsChanged = { [weak self] cols in
            guard let self else { return }
            self.visibleColumns = cols
            self.persistCurrentViewState()
        }
        outlineVC.onRequestRename = { [weak self] url, newName in
            self?.performInlineRename(url: url, newName: newName)
        }
        outlineVC.onRequestAction = { [weak self] actionID, items in
            self?.onRequestAction?(actionID, items)
        }
        outlineVC.onRequestClearSearch = { [weak self] in
            self?.applyFuzzyFilter(query: "", globalScope: false)
        }

        millerVC.onSelectionChanged = { [weak self] sel in
            self?.handleSelectionUpdate(sel)
        }
        millerVC.onActivateItem = { [weak self] item in
            self?.activateItem(item)
        }

        gridView.onSelectionChanged = { [weak self] sel in
            self?.handleSelectionUpdate(sel)
        }
        gridView.onActivateItem = { [weak self] item in
            self?.activateItem(item)
        }
    }

    public func setPaneHeaderVisible(_ visible: Bool) {
        showPaneHeader = visible
        headerBar.isHidden = !visible
        for c in headerBar.constraints where c.firstAttribute == .height {
            c.constant = visible ? 24 : 0
        }
    }

    public func setFocusedAppearance(_ focused: Bool) {
        isPaneFocused = focused
        let palette = VeloThemeManager.shared.palette
        view.layer?.borderWidth = showPaneHeader && focused ? 1.5 : 0
        view.layer?.borderColor = focused ? palette.accent.cgColor : NSColor.clear.cgColor
        headerBar.layer?.backgroundColor = (focused ? palette.accent.withAlphaComponent(0.14) : palette.surface).cgColor
    }

    public func applyConfig(_ config: VeloConfig) {
        let hiddenChanged = (showHidden != config.showHidden)
        showHidden = config.showHidden
        density = config.density
        outlineVC.applyDensity(density)
        millerVC.applyDensity(density)
        setFocusedAppearance(isPaneFocused)
        if hiddenChanged {
            reloadCurrentDirectory()
        }
    }

    public var canGoBack: Bool { !backHistory.isEmpty }
    public var canGoForward: Bool { !forwardHistory.isEmpty }

    public func navigate(to url: URL, recordHistory: Bool = true) {
        let normalizedPath = VeloVFS.normalizeFirmlink(path: url.path)
        let targetURL = URL(fileURLWithPath: normalizedPath, isDirectory: true)

        if recordHistory && targetURL.path != currentDirectory.path {
            backHistory.append(currentDirectory)
            forwardHistory.removeAll()
        }

        currentDirectory = targetURL
        pathBadgeLabel.stringValue = targetURL.path
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        activeSearchCancel?.cancel()
        activeCrawlCancel?.cancel()
        activeSearchCancel = nil
        activeCrawlCancel = nil
        activeSearchArena = nil
        isSubtreeCrawling = false
        subtreeIndexedCount = 0
        activeFuzzyQuery = ""
        lastFuzzyMs = nil
        isFuzzyFlatList = false
        outlineVC.setSearchOverlayState(isActive: false, isSearching: false, query: "", rootName: "")
        onSearchStateChanged?([], nil, nil)
        onSearchBannerUpdated?(.inactive)

        // Restore per-directory ViewState from SQLite (never .DS_Store)
        if let saved = ViewStateStore.shared.state(for: targetURL.path) {
            sortColumn = saved.sortColumn
            sortAscending = saved.sortAscending
            visibleColumns = saved.visibleColumns
        }

        onDirectoryChanged?(targetURL)
        reloadCurrentDirectory()
    }

    public func goBack() {
        guard let prev = backHistory.popLast() else { return }
        forwardHistory.append(currentDirectory)
        navigate(to: prev, recordHistory: false)
    }

    public func goForward() {
        guard let next = forwardHistory.popLast() else { return }
        backHistory.append(currentDirectory)
        navigate(to: next, recordHistory: false)
    }

    public func goUp() {
        let parent = currentDirectory.deletingLastPathComponent()
        if parent.path != currentDirectory.path {
            navigate(to: parent)
        }
    }

    public func setLayoutMode(_ mode: VeloLayoutMode, persistState: Bool = true) {
        layoutMode = mode
        switch mode {
        case .outline, .dualPane:
            hostContentView(outlineVC.view)
        case .miller:
            hostContentView(millerVC.view)
        case .grid:
            hostContentView(gridView)
        }
        renderDisplayedItems()
        if persistState {
            persistCurrentViewState()
        }
    }

    public func setSortColumn(_ col: VeloSortColumn) {
        if sortColumn == col {
            sortAscending.toggle()
        } else {
            sortColumn = col
            sortAscending = true
        }
        persistCurrentViewState()
        renderDisplayedItems()
    }

    public func toggleSortDirection() {
        sortAscending.toggle()
        persistCurrentViewState()
        renderDisplayedItems()
    }

    public func toggleColumn(_ col: VeloSortColumn) {
        if visibleColumns.contains(col) {
            visibleColumns.removeAll { $0 == col }
        } else {
            visibleColumns.append(col)
        }
        outlineVC.applyVisibleColumns(visibleColumns)
        persistCurrentViewState()
    }

    public func toggleHiddenFiles() {
        showHidden.toggle()
        reloadCurrentDirectory()
    }

    public func reloadCurrentDirectory() {
        loadGeneration &+= 1
        let gen = loadGeneration
        let dirURL = currentDirectory
        let incHidden = showHidden

        watcherDebounceTask?.cancel()
        backgroundCrawlTask?.cancel()

        // Phase 1 (<2ms): Load immediate directory entries on dedicated I/O queue (never blocking Swift cooperative pool)
        VeloBackgroundQueues.vfsIO.async { [weak self] in
            let listing = try? VeloVFS.listDirBulk(path: dirURL.path, includeHidden: incHidden)
            let entryCount = listing?.entries.count ?? 0
            let arenaHandle = try? VeloArenaHandle(initialCapacity: UInt32(max(256, entryCount * 2)))
            var rootID: UInt32 = VELO_NODE_INVALID
            var items: [BrowserFileItem] = []

            if let arenaHandle {
                rootID = arenaHandle.addNode(
                    parentID: VELO_NODE_INVALID,
                    name: dirURL.path,
                    flags: UInt32(VELO_FLAG_DIR.rawValue)
                )
                if let entries = listing?.entries {
                    items.reserveCapacity(entries.count)
                    for e in entries {
                        let nid = arenaHandle.addNode(
                            parentID: rootID,
                            name: e.name,
                            flags: e.flags,
                            logicalBytes: e.logicalBytes,
                            physicalBytes: e.physicalBytes,
                            mtimeSec: e.mtimeSec,
                            birthtimeSec: e.birthtimeSec,
                            ino: e.ino,
                            dev: e.dev
                        )
                        items.append(BrowserFileItem(dirEntry: e, parentURL: dirURL, nodeID: nid))
                    }
                }
            }

            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                // Let ARC deinit free any previous arena once background Preview/Inspector tasks drop references
                self.watcher?.destroy()
                self.arena = arenaHandle
                self.rootNodeID = rootID
                self.directoryItems = items
                self.displayedItems = items
                self.setupWatcher(for: dirURL, arena: arenaHandle)
                if !self.activeFuzzyQuery.isEmpty {
                    self.applyFuzzyFilter(query: self.activeFuzzyQuery, globalScope: false)
                } else {
                    self.renderDisplayedItems()
                }
                self.emitTelemetry()

                // Phase 2: Optional non-blocking shallow background crawl after 350ms idle into a fresh RCU arena snapshot
                if entryCount > 0 && entryCount < 400 {
                    self.scheduleShallowSubtreeCrawl(dirURL: dirURL, includeHidden: incHidden, generation: gen)
                }
            }
        }
    }

    private func scheduleShallowSubtreeCrawl(
        dirURL: URL,
        includeHidden: Bool,
        generation: UInt64
    ) {
        let path = dirURL.path
        // Never recursively crawl huge root/system/home trees on navigation
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == "/" || path == home || path.hasPrefix("/System") || path.hasPrefix("/Volumes") || path.hasPrefix("/Library") || path.hasPrefix(home + "/Library") {
            return
        }
        backgroundCrawlTask?.cancel()
        backgroundCrawlTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
            VeloBackgroundQueues.crawler.async { [weak self] in
                guard let crawledArena = try? VeloArenaHandle(initialCapacity: 2048) else { return }
                let crawledRootID = (try? crawledArena.crawlTree(
                    rootPath: path,
                    options: VeloCrawlOptionsSwift(
                        maxThreads: 2,
                        maxDepth: 2,
                        includeHidden: includeHidden,
                        skipDatalessContents: true,
                        localMountsOnly: true
                    )
                )) ?? VELO_NODE_INVALID
                guard crawledArena.nodeCount > 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    // Atomic RCU arena swap — zero duplicate nodes, zero reader/writer contention
                    self.arena = crawledArena
                    self.rootNodeID = crawledRootID
                    self.emitTelemetry()
                }
            }
        }
    }

    public func setSearchScopeHereOnly(_ hereOnly: Bool) {
        guard forceScopeHereOnly != hereOnly else { return }
        forceScopeHereOnly = hereOnly
        if !activeFuzzyQuery.isEmpty {
            applyFuzzyFilter(query: activeFuzzyQuery, globalScope: false, immediate: true)
        }
    }

    private func displayRootName(for url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if url.path == home { return "~" }
        return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    public func applyFuzzyFilter(query: String, globalScope: Bool, immediate: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        activeFuzzyQuery = trimmed
        searchGeneration &+= 1
        let sGen = searchGeneration
        evalTicketCounter &+= 1
        lastAppliedEvalTicket = evalTicketCounter

        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        activeSearchCancel?.cancel()
        activeSearchCancel = nil

        guard !trimmed.isEmpty else {
            activeCrawlCancel?.cancel()
            activeCrawlCancel = nil
            activeSearchArena = nil
            isSubtreeCrawling = false
            subtreeIndexedCount = 0
            lastFuzzyMs = nil
            isFuzzyFlatList = false
            displayedItems = directoryItems
            outlineVC.setSearchOverlayState(isActive: false, isSearching: false, query: "", rootName: "")
            renderDisplayedItems()
            emitTelemetry()
            onSearchStateChanged?([], nil, nil)
            onSearchBannerUpdated?(.inactive)
            return
        }

        let rootDisplay = displayRootName(for: currentDirectory)
        let parsed = VeloPipeQueryEngine.parse(trimmed)
        let effectiveHereOnly = forceScopeHereOnly || parsed.scopeHereOnly
        if let err = parsed.syntaxError {
            outlineVC.setSearchOverlayState(isActive: false, isSearching: false, query: trimmed, rootName: rootDisplay)
            onSearchStateChanged?(parsed.stageSummaries, err, nil)
            onSearchBannerUpdated?(VeloSearchBannerState(
                isActive: true,
                isSearching: false,
                isCrawling: false,
                query: trimmed,
                rootDisplayName: rootDisplay,
                matchCount: displayedItems.count,
                indexedCount: max(subtreeIndexedCount, (activeSearchArena ?? arena)?.nodeCount ?? 0),
                contentFilesScanned: 0,
                elapsedMs: nil,
                scopeHereOnly: effectiveHereOnly,
                stages: parsed.stageSummaries,
                errorMessage: err
            ))
            return
        }

        // Frame-0 immediate UI response: activate spinner, progress bar, banner & searching overlay right away!
        let immediateIndexed = max(subtreeIndexedCount, (activeSearchArena ?? arena)?.nodeCount ?? 0)
        outlineVC.setSearchOverlayState(isActive: true, isSearching: true, query: trimmed, rootName: rootDisplay)
        onSearchStateChanged?(parsed.stageSummaries, nil, "Searching \(rootDisplay)…")
        onSearchBannerUpdated?(VeloSearchBannerState(
            isActive: true,
            isSearching: true,
            isCrawling: isSubtreeCrawling,
            query: trimmed,
            rootDisplayName: rootDisplay,
            matchCount: displayedItems.count,
            indexedCount: immediateIndexed,
            contentFilesScanned: 0,
            elapsedMs: lastFuzzyMs,
            scopeHereOnly: effectiveHereOnly,
            stages: parsed.stageSummaries,
            errorMessage: nil
        ))

        let effectiveHidden = showHidden || parsed.includeHiddenRequested
        let searchRootPath = currentDirectory.path
        let hasWarmIndex = (VeloSubtreeIndexCache.shared.lookupCoveringIndex(for: searchRootPath, includeHidden: effectiveHidden)?.isComplete == true)
        let delayMs: Int = immediate ? 0 : (hasWarmIndex ? 25 : 45)

        if delayMs == 0 {
            executeSearchPipeline(
                trimmed: trimmed,
                parsed: parsed,
                effectiveHereOnly: effectiveHereOnly,
                effectiveHidden: effectiveHidden,
                searchRootPath: searchRootPath,
                rootDisplay: rootDisplay,
                searchGen: sGen
            )
        } else {
            searchDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled, self.searchGeneration == sGen else { return }
                self.executeSearchPipeline(
                    trimmed: trimmed,
                    parsed: parsed,
                    effectiveHereOnly: effectiveHereOnly,
                    effectiveHidden: effectiveHidden,
                    searchRootPath: searchRootPath,
                    rootDisplay: rootDisplay,
                    searchGen: sGen
                )
            }
        }
    }

    private func executeSearchPipeline(
        trimmed: String,
        parsed: VeloParsedPipePipeline,
        effectiveHereOnly: Bool,
        effectiveHidden: Bool,
        searchRootPath: String,
        rootDisplay: String,
        searchGen sGen: UInt64
    ) {
        let queryCancel = VeloCancelFlag()
        activeSearchCancel = queryCancel

        // If user forced `Here` mode via banner toggle and query doesn't already specify `in:here`, prepend it
        let evalQuery = (forceScopeHereOnly && !parsed.scopeHereOnly) ? "in:here \(trimmed)" : trimmed

        // Phase A: Check if a complete covering full-depth subtree index already exists in LRU cache
        if !effectiveHereOnly,
           let cachedSnap = VeloSubtreeIndexCache.shared.lookupCoveringIndex(for: searchRootPath, includeHidden: effectiveHidden),
           cachedSnap.isComplete {
            activeSearchArena = cachedSnap.arena
            isSubtreeCrawling = false
            subtreeIndexedCount = cachedSnap.nodesIndexed
            runPipeEvaluation(
                query: evalQuery,
                displayQuery: trimmed,
                arena: cachedSnap.arena,
                scopeNodeID: cachedSnap.scopeNodeID,
                searchRootPath: searchRootPath,
                rootDisplay: rootDisplay,
                scopeHereOnly: false,
                isCrawlComplete: true,
                indexedCount: cachedSnap.nodesIndexed,
                searchGen: sGen,
                cancelFlag: queryCancel
            )
            return
        }

        // Phase B (<1ms immediate paint): Evaluate against the current pane's arena right away
        if let immediateArena = activeSearchArena ?? arena {
            let scopeID = immediateArena.findByPath(searchRootPath) ?? rootNodeID
            runPipeEvaluation(
                query: evalQuery,
                displayQuery: trimmed,
                arena: immediateArena,
                scopeNodeID: scopeID,
                searchRootPath: searchRootPath,
                rootDisplay: rootDisplay,
                scopeHereOnly: effectiveHereOnly,
                isCrawlComplete: effectiveHereOnly,
                indexedCount: immediateArena.nodeCount,
                searchGen: sGen,
                cancelFlag: queryCancel
            )
        }

        // Phase C (Full recursive leaf-node crawl from currentDirectory down to all leaf files!)
        guard !effectiveHereOnly else { return }

        if isSubtreeCrawling, let liveArena = activeSearchArena {
            let scopeID = liveArena.findByPath(searchRootPath) ?? VELO_NODE_INVALID
            runPipeEvaluation(
                query: evalQuery,
                displayQuery: trimmed,
                arena: liveArena,
                scopeNodeID: scopeID,
                searchRootPath: searchRootPath,
                rootDisplay: rootDisplay,
                scopeHereOnly: false,
                isCrawlComplete: false,
                indexedCount: liveArena.nodeCount,
                searchGen: sGen,
                cancelFlag: queryCancel
            )
            return
        }

        activeCrawlCancel?.cancel()
        let crawlCancel = VeloCancelFlag()
        activeCrawlCancel = crawlCancel
        isSubtreeCrawling = true
        onSearchStateChanged?(parsed.stageSummaries, nil, "Indexing \(rootDisplay)…")
        onSearchBannerUpdated?(VeloSearchBannerState(
            isActive: true,
            isSearching: true,
            isCrawling: true,
            query: trimmed,
            rootDisplayName: rootDisplay,
            matchCount: displayedItems.count,
            indexedCount: max(subtreeIndexedCount, (activeSearchArena ?? arena)?.nodeCount ?? 0),
            contentFilesScanned: 0,
            elapsedMs: lastFuzzyMs,
            scopeHereOnly: false,
            stages: parsed.stageSummaries,
            errorMessage: nil
        ))

        VeloSubtreeIndexCache.shared.acquireOrStreamCrawl(
            rootPath: searchRootPath,
            includeHidden: effectiveHidden,
            maxDepth: 64,
            maxNodes: 1_500_000,
            cancelFlag: crawlCancel
        ) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.currentDirectory.path == searchRootPath, !self.activeFuzzyQuery.isEmpty else {
                    crawlCancel.cancel()
                    return
                }
                self.activeSearchArena = snap.arena
                self.subtreeIndexedCount = snap.nodesIndexed
                self.isSubtreeCrawling = !snap.isComplete

                let latestQuery = self.activeFuzzyQuery
                let latestParsed = VeloPipeQueryEngine.parse(latestQuery)
                let latestHere = self.forceScopeHereOnly || latestParsed.scopeHereOnly
                let latestEvalQuery = (self.forceScopeHereOnly && !latestParsed.scopeHereOnly) ? "in:here \(latestQuery)" : latestQuery
                let latestGen = self.searchGeneration
                let latestCancel = self.activeSearchCancel ?? VeloCancelFlag()
                self.runPipeEvaluation(
                    query: latestEvalQuery,
                    displayQuery: latestQuery,
                    arena: snap.arena,
                    scopeNodeID: snap.scopeNodeID,
                    searchRootPath: searchRootPath,
                    rootDisplay: rootDisplay,
                    scopeHereOnly: latestHere,
                    isCrawlComplete: snap.isComplete,
                    indexedCount: snap.nodesIndexed,
                    searchGen: latestGen,
                    cancelFlag: latestCancel
                )
            }
        }
    }

    private func runPipeEvaluation(
        query: String,
        displayQuery: String,
        arena evalArena: VeloArenaHandle,
        scopeNodeID: UInt32,
        searchRootPath: String,
        rootDisplay: String,
        scopeHereOnly: Bool,
        isCrawlComplete: Bool,
        indexedCount: UInt32,
        searchGen: UInt64,
        cancelFlag: VeloCancelFlag
    ) {
        let evalTicket = evalTicketCounter + 1
        evalTicketCounter = evalTicket

        VeloBackgroundQueues.vfsIO.async { [weak self] in
            let output = VeloPipeQueryEngine.execute(
                rawQuery: query,
                arena: evalArena,
                scopeParentID: scopeNodeID,
                excludeRootPath: searchRootPath,
                cancelFlag: cancelFlag
            )
            guard !output.cancelled else { return }

            let items = output.results.map { matched in
                BrowserFileItem(
                    nodeEntry: matched.node,
                    fullPath: matched.fullPath,
                    matchPositions: matched.matchPositions,
                    relativeTo: searchRootPath,
                    contentMatchLine: matched.contentMatchLine,
                    contentMatchPreview: matched.contentMatchPreview
                )
            }

            Task { @MainActor [weak self] in
                guard let self, self.searchGeneration == searchGen else { return }
                // Never allow an older concurrent Phase B snapshot to overwrite a newer Phase C completion!
                if evalTicket < self.lastAppliedEvalTicket { return }
                self.lastAppliedEvalTicket = evalTicket
                let effectiveDone = isCrawlComplete || !self.isSubtreeCrawling
                if let err = output.errorMessage {
                    self.outlineVC.setSearchOverlayState(isActive: false, isSearching: false, query: displayQuery, rootName: rootDisplay)
                    self.onSearchStateChanged?(output.pipeline.stageSummaries, err, nil)
                    self.onSearchBannerUpdated?(VeloSearchBannerState(
                        isActive: true,
                        isSearching: false,
                        isCrawling: false,
                        query: displayQuery,
                        rootDisplayName: rootDisplay,
                        matchCount: self.displayedItems.count,
                        indexedCount: indexedCount,
                        contentFilesScanned: output.contentFilesScanned,
                        elapsedMs: output.elapsedMs,
                        scopeHereOnly: scopeHereOnly,
                        stages: output.pipeline.stageSummaries,
                        errorMessage: err
                    ))
                    return
                }
                self.lastFuzzyMs = output.elapsedMs
                self.isFuzzyFlatList = true
                self.displayedItems = items
                self.outlineVC.setSearchOverlayState(
                    isActive: true,
                    isSearching: !effectiveDone,
                    query: displayQuery,
                    rootName: rootDisplay
                )
                self.renderDisplayedItems()
                self.emitTelemetry()

                let status: String
                if !effectiveDone {
                    status = String(format: "Indexing… %u nodes · %d hits (%.1f ms)", indexedCount, items.count, output.elapsedMs)
                } else if output.contentFilesScanned > 0 {
                    status = String(
                        format: "%u nodes · %d files scanned · %d hits (%.1f ms)",
                        indexedCount,
                        output.contentFilesScanned,
                        items.count,
                        output.elapsedMs
                    )
                } else {
                    status = String(format: "%u nodes · %d hits (%.1f ms)", indexedCount, items.count, output.elapsedMs)
                }
                self.onSearchStateChanged?(output.pipeline.stageSummaries, nil, status)
                self.onSearchBannerUpdated?(VeloSearchBannerState(
                    isActive: true,
                    isSearching: !effectiveDone,
                    isCrawling: !effectiveDone,
                    query: displayQuery,
                    rootDisplayName: rootDisplay,
                    matchCount: items.count,
                    indexedCount: indexedCount,
                    contentFilesScanned: output.contentFilesScanned,
                    elapsedMs: output.elapsedMs,
                    scopeHereOnly: scopeHereOnly,
                    stages: output.pipeline.stageSummaries,
                    errorMessage: nil
                ))
            }
        }
    }

    public func invalidateAndRefresh() {
        VeloSubtreeIndexCache.shared.invalidate(covering: currentDirectory.path)
        activeSearchArena = nil
        reloadCurrentDirectory()
    }

    public func selectedItems() -> [BrowserFileItem] {
        switch layoutMode {
        case .outline, .dualPane:
            return outlineVC.selectedItems()
        case .miller:
            return millerVC.selectedItems()
        case .grid:
            return gridView.selectedItems()
        }
    }

    // MARK: - Navigation Proxy

    public func moveSelection(delta: Int, extendSelection: Bool = false) {
        if layoutMode == .outline || layoutMode == .dualPane {
            outlineVC.moveSelection(delta: delta, extendSelection: extendSelection)
        }
    }

    public func moveToTop(extendSelection: Bool = false) {
        outlineVC.moveToTop(extendSelection: extendSelection)
    }

    public func moveToBottom(extendSelection: Bool = false) {
        outlineVC.moveToBottom(extendSelection: extendSelection)
    }

    public func toggleSelectCurrentAndAdvance() {
        outlineVC.toggleSelectCurrentAndAdvance()
    }

    public func beginInlineRename() {
        if layoutMode == .outline || layoutMode == .dualPane {
            outlineVC.beginInlineRename()
        }
    }

    public func clearSelection() {
        outlineVC.clearSelection()
    }

    public func activateFocusedItem() {
        if let first = selectedItems().first {
            activateItem(first)
        }
    }

    // MARK: - Private Helpers

    private func setupWatcher(for dirURL: URL, arena: VeloArenaHandle?) {
        guard let arena else { return }
        guard let w = try? VeloWatcherHandle(arena: arena, onEvent: { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleWatcherRefresh()
            }
        }) else { return }

        // Use kqueue EVFILT_VNODE on the exact active directory for <1ms live updates
        // without recursive subtree FSEvents reload storms.
        try? w.watchDir(dirURL.path)
        self.watcher = w
    }

    private func scheduleWatcherRefresh() {
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            self?.reloadCurrentDirectory()
        }
    }

    private func hostContentView(_ target: NSView) {
        if activeContentView === target { return }
        activeContentView?.removeFromSuperview()
        target.translatesAutoresizingMaskIntoConstraints = false
        hostContainer.addSubview(target)
        NSLayoutConstraint.activate([
            target.topAnchor.constraint(equalTo: hostContainer.topAnchor),
            target.leadingAnchor.constraint(equalTo: hostContainer.leadingAnchor),
            target.trailingAnchor.constraint(equalTo: hostContainer.trailingAnchor),
            target.bottomAnchor.constraint(equalTo: hostContainer.bottomAnchor)
        ])
        activeContentView = target
    }

    private func renderDisplayedItems() {
        switch layoutMode {
        case .outline, .dualPane:
            outlineVC.setItems(
                displayedItems,
                directory: currentDirectory,
                sortColumn: sortColumn,
                sortAscending: sortAscending,
                visibleColumns: visibleColumns,
                showHidden: showHidden,
                density: density,
                isFuzzyFlatList: isFuzzyFlatList
            )
        case .miller:
            millerVC.setRootItems(
                displayedItems,
                directory: currentDirectory,
                sortColumn: sortColumn,
                sortAscending: sortAscending,
                showHidden: showHidden,
                density: density
            )
        case .grid:
            let sorted = isFuzzyFlatList ? displayedItems : BrowserFormatting.sort(displayedItems, by: sortColumn, ascending: sortAscending)
            gridView.setItems(sorted)
        }
    }

    private func activateItem(_ item: BrowserFileItem) {
        if item.nodeID != VELO_NODE_INVALID {
            arena?.touchFrecency(nodeID: item.nodeID, delta: 1.0)
        }
        if item.isDirectory && !item.isAppBundle {
            navigate(to: item.url)
        } else {
            onOpenFileRequested?(item.url)
        }
    }

    private func performInlineRename(url: URL, newName: String) {
        let dstURL = url.deletingLastPathComponent().appendingPathComponent(newName, isDirectory: url.hasDirectoryPath)
        let row = BatchRenamePreviewRow(
            sourceURL: url,
            originalName: url.lastPathComponent,
            proposedName: newName,
            destinationURL: dstURL,
            status: url.lastPathComponent.lowercased() == newName.lowercased() ? .caseOnlyRename : .ready,
            needsTwoPhaseTemp: url.lastPathComponent.lowercased() == newName.lowercased()
        )
        if let result = try? BatchRenamer.execute(rows: [row], undoStore: .shared) {
            VeloFileJobsManager.shared.recordBatchRename(result)
            reloadCurrentDirectory()
        }
    }

    private func persistCurrentViewState() {
        let st = DirectoryViewState(
            directoryPath: currentDirectory.path,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            visibleColumns: visibleColumns,
            layoutMode: layoutMode
        )
        ViewStateStore.shared.save(st)
    }

    private func handleSelectionUpdate(_ selection: [BrowserFileItem]) {
        onSelectionChanged?(selection)
        emitTelemetry(selection: selection)
    }

    private func emitTelemetry(selection: [BrowserFileItem]? = nil) {
        let sel = selection ?? selectedItems()
        let bytes = sel.reduce(UInt64(0)) { $0 &+ $1.logicalBytes }
        let idxCount = max(subtreeIndexedCount, (activeSearchArena ?? arena)?.nodeCount ?? UInt32(directoryItems.count))
        onTelemetryUpdated?(displayedItems.count, sel.count, bytes, idxCount, lastFuzzyMs)
    }
}

@MainActor
private final class PaneClickableView: NSView {
    var onMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
}

@MainActor
public final class DualPaneSplitViewController: NSSplitViewController {
    public var onActivePaneChanged: ((SinglePaneBrowserViewController) -> Void)?

    public let leftPane: SinglePaneBrowserViewController
    public let rightPane: SinglePaneBrowserViewController
    public private(set) var activePane: SinglePaneBrowserViewController

    public init(leftDirectory: URL, rightDirectory: URL) {
        self.leftPane = SinglePaneBrowserViewController(initialDirectory: leftDirectory, showPaneHeader: true)
        self.rightPane = SinglePaneBrowserViewController(initialDirectory: rightDirectory, showPaneHeader: true)
        self.activePane = self.leftPane
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let leftItem = NSSplitViewItem(viewController: leftPane)
        leftItem.minimumThickness = 180
        leftItem.holdingPriority = .defaultLow
        let rightItem = NSSplitViewItem(viewController: rightPane)
        rightItem.minimumThickness = 180
        rightItem.holdingPriority = .defaultLow

        addSplitViewItem(leftItem)
        addSplitViewItem(rightItem)

        leftPane.onFocused = { [weak self] pane in
            self?.setActivePane(pane)
        }
        rightPane.onFocused = { [weak self] pane in
            self?.setActivePane(pane)
        }
        setActivePane(leftPane)
    }

    public var inactivePane: SinglePaneBrowserViewController {
        activePane === leftPane ? rightPane : leftPane
    }

    public func toggleActivePane() {
        setActivePane(inactivePane)
    }

    public func setActivePane(_ pane: SinglePaneBrowserViewController) {
        activePane = pane
        leftPane.setFocusedAppearance(pane === leftPane)
        rightPane.setFocusedAppearance(pane === rightPane)
        onActivePaneChanged?(pane)
    }
}
