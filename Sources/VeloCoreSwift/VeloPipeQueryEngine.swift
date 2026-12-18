import CVeloCore
import Foundation

// MARK: - Composable Pipe Query AST & Stage Summaries

public enum VeloPipeStageKind: String, Sendable, Equatable {
    case fuzzy
    case type
    case ext
    case regex
    case size
    case time
    case depth
    case content
    case sort
    case limit
    case flag
    case error
}

public struct VeloPipeStageSummary: Sendable, Equatable {
    public let kind: VeloPipeStageKind
    public let label: String
    public let negated: Bool

    public init(kind: VeloPipeStageKind, label: String, negated: Bool = false) {
        self.kind = kind
        self.label = label
        self.negated = negated
    }
}

public struct VeloContentStageSpec: Sendable, Equatable {
    public let pattern: String
    public let useRegex: Bool
    public let caseSensitive: Bool
    public let negated: Bool

    public init(pattern: String, useRegex: Bool, caseSensitive: Bool, negated: Bool = false) {
        self.pattern = pattern
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.negated = negated
    }
}

public struct VeloParsedPipePipeline: Sendable {
    public var arenaSpec: VeloPipeEvalSpecSwift
    public var contentStages: [VeloContentStageSpec]
    public var stageSummaries: [VeloPipeStageSummary]
    public var finalLimit: Int
    public var explicitSort: Bool
    public var includeHiddenRequested: Bool
    public var scopeHereOnly: Bool
    public var syntaxError: String?

    public var isEmpty: Bool {
        stageSummaries.isEmpty && syntaxError == nil
    }

    public var hasContentStages: Bool {
        !contentStages.isEmpty
    }
}

public struct VeloPipeMatchedNode: Sendable, Equatable {
    public let node: VeloNodeEntry
    public let fullPath: String
    public let score: Int32
    public let matchPositions: [UInt16]
    public let contentMatchLine: UInt64?
    public let contentMatchColumn: UInt16?
    public let contentMatchPreview: String?

    public init(
        node: VeloNodeEntry,
        fullPath: String,
        score: Int32,
        matchPositions: [UInt16],
        contentMatchLine: UInt64? = nil,
        contentMatchColumn: UInt16? = nil,
        contentMatchPreview: String? = nil
    ) {
        self.node = node
        self.fullPath = fullPath
        self.score = score
        self.matchPositions = matchPositions
        self.contentMatchLine = contentMatchLine
        self.contentMatchColumn = contentMatchColumn
        self.contentMatchPreview = contentMatchPreview
    }
}

public struct VeloPipeExecutionOutput: Sendable {
    public let pipeline: VeloParsedPipePipeline
    public let results: [VeloPipeMatchedNode]
    public let totalArenaMatched: Int
    public let nodesScanned: Int
    public let contentFilesScanned: Int
    public let contentFilesSkippedDataless: Int
    public let contentFilesSkippedBinary: Int
    public let elapsedMs: Double
    public let cancelled: Bool
    public let errorMessage: String?
}

// MARK: - VeloPipeQueryEngine

public enum VeloPipeQueryEngine {

    // MARK: - Lexing & Pipe Splitting (Quote + Regex Aware)

    /// Splits a raw query string into pipe stages separated by `|` outside of quotes and `/regex/` literals.
    public static func splitPipeStages(_ raw: String) -> [String] {
        var stages: [String] = []
        var cur = ""
        let chars = Array(raw)
        var i = 0
        var quoteChar: Character? = nil
        var inRegex = false

        while i < chars.count {
            let c = chars[i]
            if let q = quoteChar {
                cur.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    cur.append(chars[i])
                } else if c == q {
                    quoteChar = nil
                }
                i += 1
                continue
            }

            if inRegex {
                cur.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    cur.append(chars[i])
                } else if c == "/" {
                    inRegex = false
                }
                i += 1
                continue
            }

            if c == "\"" || c == "'" {
                // Only enter single-quote string if preceded by ':' or '=' or whitespace (so `'exact` fzf token works!)
                let prevIsKeyDelim = cur.last == ":" || cur.last == "="
                if c == "\"" || prevIsKeyDelim {
                    quoteChar = c
                }
                cur.append(c)
                i += 1
                continue
            }

            if c == "/" {
                // Enter regex literal if at start of token, after '!', ':', '=', '@'
                let prev = cur.last
                if prev == nil || prev == " " || prev == "\t" || prev == "!" || prev == ":" || prev == "=" || prev == "@" {
                    // Check if a closing unescaped '/' exists ahead so `/Users/foo` paths or lone `/` aren't misread
                    if hasClosingRegexSlash(chars, from: i + 1) {
                        inRegex = true
                    }
                }
                cur.append(c)
                i += 1
                continue
            }

            if c == "|" {
                let trimmed = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    stages.append(trimmed)
                }
                cur = ""
                i += 1
                continue
            }

            cur.append(c)
            i += 1
        }

        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            stages.append(tail)
        }
        return stages
    }

    private static func hasClosingRegexSlash(_ chars: [Character], from start: Int) -> Bool {
        var j = start
        while j < chars.count {
            if chars[j] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "/" {
                return j > start
            }
            j += 1
        }
        return false
    }

    /// Tokenizes a single pipe stage preserving quoted values (`contains:"hello world"`) and `/regex/flags`.
    private static func tokenizeStage(_ stage: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        let chars = Array(stage)
        var i = 0
        var quoteChar: Character? = nil
        var inRegex = false

        while i < chars.count {
            let c = chars[i]
            if let q = quoteChar {
                cur.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    cur.append(chars[i])
                } else if c == q {
                    quoteChar = nil
                }
                i += 1
                continue
            }
            if inRegex {
                cur.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    cur.append(chars[i])
                } else if c == "/" {
                    inRegex = false
                }
                i += 1
                continue
            }

            if c == " " || c == "\t" {
                if !cur.isEmpty {
                    tokens.append(cur)
                    cur = ""
                }
                i += 1
                continue
            }

            if c == "\"" || (c == "'" && (cur.last == ":" || cur.last == "=")) {
                quoteChar = c
                cur.append(c)
                i += 1
                continue
            }

            if c == "/" {
                let prev = cur.last
                if prev == nil || prev == "!" || prev == ":" || prev == "=" || prev == "@" {
                    if hasClosingRegexSlash(chars, from: i + 1) {
                        inRegex = true
                    }
                }
                cur.append(c)
                i += 1
                continue
            }

            cur.append(c)
            i += 1
        }

        if !cur.isEmpty {
            tokens.append(cur)
        }
        return tokens
    }

    // MARK: - Parser

    public static func parse(_ rawQuery: String, nowEpoch: Int64 = Int64(Date().timeIntervalSince1970)) -> VeloParsedPipePipeline {
        var spec = VeloPipeEvalSpecSwift()
        var contentStages: [VeloContentStageSpec] = []
        var summaries: [VeloPipeStageSummary] = []
        var fuzzyTokens: [String] = []
        var finalLimit = 500
        var explicitSort = false
        var includeHidden = false
        var scopeHereOnly = false
        var syntaxError: String? = nil

        let rawStages = splitPipeStages(rawQuery)

        for stageStr in rawStages {
            let tokens = tokenizeStage(stageStr)
            var tIdx = 0
            while tIdx < tokens.count {
                var tok = tokens[tIdx]
                tIdx += 1

                // Support multi-word `sort:size desc` / `sort size desc`
                let lowerTok = tok.lowercased()
                if lowerTok == "sort" && tIdx < tokens.count {
                    tok = "sort:" + tokens[tIdx]
                    tIdx += 1
                } else if (lowerTok == "limit" || lowerTok == "head" || lowerTok == "top") && tIdx < tokens.count {
                    tok = "limit:" + tokens[tIdx]
                    tIdx += 1
                } else if (lowerTok == "files" || lowerTok == "file") && rawStages.count > 1 {
                    spec.typeFilter = VELO_FILTER_TYPE_FILE
                    spec.typeNegated = false
                    summaries.append(VeloPipeStageSummary(kind: .type, label: "type:file"))
                    continue
                } else if (lowerTok == "dirs" || lowerTok == "folders" || lowerTok == "dir") && rawStages.count > 1 {
                    spec.typeFilter = VELO_FILTER_TYPE_DIR
                    spec.typeNegated = false
                    summaries.append(VeloPipeStageSummary(kind: .type, label: "type:dir"))
                    continue
                } else if lowerTok == "unique" || lowerTok == "dedup" {
                    continue
                } else if lowerTok == "and" || lowerTok == "&&" {
                    continue
                }

                // Check negation prefix `!` or `not:`
                var negated = false
                var body = tok
                if body.hasPrefix("!") && body.count > 1 {
                    // Only treat as structured negation if body after `!` is a structured predicate or regex;
                    // plain `!node_modules` goes to fuzzy engine as negated atom.
                    let after = String(body.dropFirst())
                    if isStructuredToken(after) || isRegexLiteral(after) {
                        negated = true
                        body = after
                    }
                } else if body.lowercased().hasPrefix("not:") && body.count > 4 {
                    negated = true
                    body = String(body.dropFirst(4))
                }

                // Bare `@pattern` or `@/regex/i` content search shorthand
                if body.hasPrefix("@") && body.count > 1 {
                    let rest = String(body.dropFirst())
                    if let (pat, isRe, cs) = parsePatternOrRegexValue(rest, defaultSmartCase: true) {
                        contentStages.append(VeloContentStageSpec(pattern: pat, useRegex: isRe, caseSensitive: cs, negated: negated))
                        summaries.append(VeloPipeStageSummary(kind: .content, label: (negated ? "!" : "") + "contains:\(isRe ? "/\(pat)/" : "\"\(pat)\"")", negated: negated))
                    }
                    continue
                }

                // Bare `/regex/flags` literal (basename unless contains `/`, or path if contains `\/`)
                if let (pat, cs) = parseRegexLiteral(body) {
                    let target: VeloRegexTarget = pat.contains("/") ? VELO_REGEX_TARGET_PATH : VELO_REGEX_TARGET_NAME
                    spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: pat, target: target, caseSensitive: cs, negated: negated))
                    summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")/\(pat)/\(cs ? "c" : "i")", negated: negated))
                    continue
                }

                // Glob shorthand like `*.json`, `*.{c,h}`, `Velo*.swift`
                if !body.contains(":") && (body.contains("*") || body.contains("?")) && !body.hasPrefix("'") {
                    let regexPat = globToAnchoredRegex(body)
                    spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: regexPat, target: VELO_REGEX_TARGET_NAME, caseSensitive: false, negated: negated))
                    summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")\(body)", negated: negated))
                    continue
                }

                // Key:Value structured predicates
                if let colonIdx = body.firstIndex(of: ":") {
                    let key = String(body[..<colonIdx]).lowercased()
                    let val = String(body[body.index(after: colonIdx)...])

                    switch key {
                    case "type", "is", "kind":
                        if applyTypeOrSemantic(val: val, negated: negated, spec: &spec, includeHidden: &includeHidden, summaries: &summaries) {
                            continue
                        }
                    case "ext", "extension", "filetype":
                        if applyExtensionFilter(val: val, negated: negated, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "name", "file", "filename":
                        if let (pat, isRe, cs) = parsePatternOrRegexValue(val, defaultSmartCase: false) {
                            if isRe {
                                spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: pat, target: VELO_REGEX_TARGET_NAME, caseSensitive: cs, negated: negated))
                                summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")name:/\(pat)/", negated: negated))
                            } else if pat.contains("*") || pat.contains("?") {
                                spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: globToAnchoredRegex(pat), target: VELO_REGEX_TARGET_NAME, caseSensitive: cs, negated: negated))
                                summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")name:\(pat)", negated: negated))
                            } else {
                                fuzzyTokens.append(negated ? "!\(pat)" : "'\(pat)")
                                summaries.append(VeloPipeStageSummary(kind: .fuzzy, label: "\(negated ? "!" : "")name:\(pat)", negated: negated))
                            }
                            continue
                        }
                    case "path", "dir", "inpath":
                        if let (pat, isRe, cs) = parsePatternOrRegexValue(val, defaultSmartCase: false) {
                            let finalRe = isRe ? pat : NSRegularExpression.escapedPattern(for: pat)
                            spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: finalRe, target: VELO_REGEX_TARGET_PATH, caseSensitive: cs, negated: negated))
                            summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")path:\(isRe ? "/\(pat)/" : pat)", negated: negated))
                            continue
                        }
                    case "re", "regex", "rx":
                        let (pat, cs) = parseRegexLiteral(val) ?? (unquote(val), hasUppercase(unquote(val)))
                        if !pat.isEmpty {
                            let target: VeloRegexTarget = pat.contains("/") ? VELO_REGEX_TARGET_PATH : VELO_REGEX_TARGET_NAME
                            spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: pat, target: target, caseSensitive: cs, negated: negated))
                            summaries.append(VeloPipeStageSummary(kind: .regex, label: "\(negated ? "!" : "")/\(pat)/", negated: negated))
                            continue
                        }
                    case "size", "bytes":
                        if applySizeFilter(val: val, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "modified", "mtime", "mod":
                        if applyTimeFilter(val: val, nowEpoch: nowEpoch, isCreated: false, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "created", "birthtime", "birth":
                        if applyTimeFilter(val: val, nowEpoch: nowEpoch, isCreated: true, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "depth", "level":
                        if applyDepthFilter(val: val, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "contains", "has", "grep", "content", "match", "text", "icontains", "contains_cs":
                        let forceCS: Bool? = (key == "contains_cs") ? true : (key == "icontains" ? false : nil)
                        let defaultRegex = (key == "grep")
                        if let (pat, isRe, smartCS) = parsePatternOrRegexValue(val, defaultSmartCase: true, defaultRegexIfUnquoted: defaultRegex) {
                            let cs = forceCS ?? smartCS
                            contentStages.append(VeloContentStageSpec(pattern: pat, useRegex: isRe, caseSensitive: cs, negated: negated))
                            let display = isRe ? "/\(pat)/\(cs ? "c" : "i")" : "\"\(pat)\""
                            summaries.append(VeloPipeStageSummary(kind: .content, label: "\(negated ? "!" : "")contains:\(display)", negated: negated))
                            continue
                        }
                    case "git":
                        if applyGitFilter(val: val, spec: &spec, summaries: &summaries) {
                            continue
                        }
                    case "hidden", "dotfiles":
                        let b = parseBool(val)
                        let effective = negated ? !b : b
                        spec.hiddenFilter = effective ? 1 : 0
                        if effective { includeHidden = true }
                        summaries.append(VeloPipeStageSummary(kind: .flag, label: "hidden:\(effective)"))
                        continue
                    case "dataless", "cloud":
                        let b = parseBool(val)
                        let effective = negated ? !b : b
                        spec.datalessFilter = effective ? 1 : 0
                        summaries.append(VeloPipeStageSummary(kind: .flag, label: "dataless:\(effective)"))
                        continue
                    case "executable", "exec":
                        let b = parseBool(val)
                        let effective = negated ? !b : b
                        spec.executableFilter = effective ? 1 : 0
                        summaries.append(VeloPipeStageSummary(kind: .flag, label: "exec:\(effective)"))
                        continue
                    case "in", "scope":
                        let lv = val.lowercased()
                        if lv == "here" || lv == "dir" || lv == "current" {
                            scopeHereOnly = true
                            spec.maxDepth = 1
                            summaries.append(VeloPipeStageSummary(kind: .depth, label: "in:here"))
                            continue
                        } else if lv == "subtree" || lv == "tree" || lv == "global" || lv == "all" {
                            scopeHereOnly = false
                            continue
                        }
                    case "sort", "order", "orderby":
                        // Look ahead for optional `asc` / `desc` token right after `sort:size`
                        var dirToken: String? = nil
                        if tIdx < tokens.count {
                            let peek = tokens[tIdx].lowercased()
                            if peek == "asc" || peek == "desc" {
                                dirToken = peek
                                tIdx += 1
                            }
                        }
                        if applySort(val: val, dirToken: dirToken, spec: &spec, explicitSort: &explicitSort, summaries: &summaries) {
                            continue
                        }
                    case "limit", "head", "top", "take":
                        if let n = Int(val), n > 0 {
                            finalLimit = min(n, 20_000)
                            summaries.append(VeloPipeStageSummary(kind: .limit, label: "limit:\(finalLimit)"))
                            continue
                        }
                    default:
                        break
                    }
                }

                // Otherwise treat as a standard NEON fuzzy / fzf atom (`vel`, `'exact`, `^pre`, `.rs$`, `!excl`)
                fuzzyTokens.append(tok)
                summaries.append(VeloPipeStageSummary(kind: .fuzzy, label: tok, negated: tok.hasPrefix("!")))
            }
        }

        if !fuzzyTokens.isEmpty {
            spec.fuzzyQuery = fuzzyTokens.joined(separator: " ")
        }
        if !explicitSort {
            spec.sortKey = VELO_PIPE_SORT_SCORE
            spec.sortAscending = false
        }
        // If content stages follow, widen arena extraction so content stages scan all surviving candidates
        spec.maxResults = contentStages.isEmpty ? finalLimit : max(finalLimit * 20, 25_000)

        // Validate regex syntax eagerly for crisp diagnostics
        for rf in spec.regexFilters {
            if let err = validatePosixRegex(rf.pattern, caseSensitive: rf.caseSensitive) {
                syntaxError = "Regex error in /\(rf.pattern)/: \(err)"
                break
            }
        }
        if syntaxError == nil {
            for cs in contentStages where cs.useRegex {
                if let err = validatePosixRegex(cs.pattern, caseSensitive: cs.caseSensitive) {
                    syntaxError = "Content regex error in /\(cs.pattern)/: \(err)"
                    break
                }
            }
        }

        return VeloParsedPipePipeline(
            arenaSpec: spec,
            contentStages: contentStages,
            stageSummaries: summaries,
            finalLimit: finalLimit,
            explicitSort: explicitSort,
            includeHiddenRequested: includeHidden,
            scopeHereOnly: scopeHereOnly,
            syntaxError: syntaxError
        )
    }

    // MARK: - Execution (Cost-Based Multi-Stage Arena + NEON mmap Content Pipeline)

    public static func execute(
        rawQuery: String,
        arena: VeloArenaHandle,
        scopeParentID: UInt32 = VELO_NODE_INVALID,
        excludeRootPath: String? = nil,
        cancelFlag: VeloCancelFlag? = nil
    ) -> VeloPipeExecutionOutput {
        let startTime = CFAbsoluteTimeGetCurrent()
        var pipeline = parse(rawQuery)

        if let err = pipeline.syntaxError {
            return VeloPipeExecutionOutput(
                pipeline: pipeline,
                results: [],
                totalArenaMatched: 0,
                nodesScanned: Int(arena.nodeCount),
                contentFilesScanned: 0,
                contentFilesSkippedDataless: 0,
                contentFilesSkippedBinary: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0,
                cancelled: false,
                errorMessage: err
            )
        }

        if pipeline.isEmpty {
            return VeloPipeExecutionOutput(
                pipeline: pipeline,
                results: [],
                totalArenaMatched: 0,
                nodesScanned: Int(arena.nodeCount),
                contentFilesScanned: 0,
                contentFilesSkippedDataless: 0,
                contentFilesSkippedBinary: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0,
                cancelled: false,
                errorMessage: nil
            )
        }

        pipeline.arenaSpec.scopeParentID = scopeParentID
        pipeline.arenaSpec.excludeScopeRoot = true
        // Content stages only apply to regular non-dataless files (automatic pushdown!)
        if pipeline.hasContentStages && pipeline.arenaSpec.typeFilter == VELO_FILTER_TYPE_ANY {
            pipeline.arenaSpec.typeFilter = VELO_FILTER_TYPE_FILE
            pipeline.arenaSpec.typeNegated = false
        }

        let arenaOut: VeloPipeEvalOutput
        do {
            arenaOut = try arena.evalPipe(pipeline.arenaSpec, cancelFlag: cancelFlag)
        } catch {
            return VeloPipeExecutionOutput(
                pipeline: pipeline,
                results: [],
                totalArenaMatched: 0,
                nodesScanned: Int(arena.nodeCount),
                contentFilesScanned: 0,
                contentFilesSkippedDataless: 0,
                contentFilesSkippedBinary: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0,
                cancelled: cancelFlag?.isCancelled ?? false,
                errorMessage: error.localizedDescription
            )
        }

        if arenaOut.cancelled || (cancelFlag?.isCancelled ?? false) {
            return VeloPipeExecutionOutput(
                pipeline: pipeline,
                results: [],
                totalArenaMatched: arenaOut.totalMatched,
                nodesScanned: arenaOut.nodesScanned,
                contentFilesScanned: 0,
                contentFilesSkippedDataless: 0,
                contentFilesSkippedBinary: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0,
                cancelled: true,
                errorMessage: nil
            )
        }

        // Hydrate surviving arena nodes (deduplicated by path)
        var candidates: [VeloPipeMatchedNode] = []
        candidates.reserveCapacity(arenaOut.matches.count)
        var seenPaths = Set<String>()
        seenPaths.reserveCapacity(arenaOut.matches.count)

        for m in arenaOut.matches {
            guard let node = arena.getNode(nodeID: m.nodeID),
                  let path = arena.getPath(nodeID: m.nodeID) else { continue }
            if let excl = excludeRootPath, path == excl { continue }
            guard seenPaths.insert(path).inserted else { continue }
            candidates.append(VeloPipeMatchedNode(
                node: node,
                fullPath: path,
                score: m.score,
                matchPositions: m.matchPositions
            ))
        }

        var totalContentScanned = 0
        var totalContentDataless = 0
        var totalContentBinary = 0

        // Execute chained content stages sequentially via multi-threaded NEON mmap C17 engine
        for stage in pipeline.contentStages {
            if cancelFlag?.isCancelled ?? false {
                return VeloPipeExecutionOutput(
                    pipeline: pipeline,
                    results: [],
                    totalArenaMatched: arenaOut.totalMatched,
                    nodesScanned: arenaOut.nodesScanned,
                    contentFilesScanned: totalContentScanned,
                    contentFilesSkippedDataless: totalContentDataless,
                    contentFilesSkippedBinary: totalContentBinary,
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0,
                    cancelled: true,
                    errorMessage: nil
                )
            }
            guard !candidates.isEmpty else { break }

            let candidatePaths = candidates.map(\.fullPath)
            let searchCap = stage.negated ? candidatePaths.count : max(pipeline.finalLimit * 4, 2000)
            guard let cOut = try? VeloVFS.contentSearchFiles(
                paths: candidatePaths,
                pattern: stage.pattern,
                useRegex: stage.useRegex,
                caseSensitive: stage.caseSensitive,
                stopAfterFirstPerFile: true,
                maxMatches: searchCap,
                cancelFlag: cancelFlag
            ) else {
                continue
            }

            totalContentScanned += cOut.filesScanned
            totalContentDataless += cOut.filesSkippedDataless
            totalContentBinary += cOut.filesSkippedBinary

            var matchByPath: [String: VeloContentMatchItem] = [:]
            matchByPath.reserveCapacity(cOut.matches.count)
            for cm in cOut.matches {
                if matchByPath[cm.filePath] == nil {
                    matchByPath[cm.filePath] = cm
                }
            }

            if stage.negated {
                candidates = candidates.filter { matchByPath[$0.fullPath] == nil }
            } else {
                var next: [VeloPipeMatchedNode] = []
                next.reserveCapacity(matchByPath.count)
                for cand in candidates {
                    if let hit = matchByPath[cand.fullPath] {
                        next.append(VeloPipeMatchedNode(
                            node: cand.node,
                            fullPath: cand.fullPath,
                            score: cand.score + 50,
                            matchPositions: cand.matchPositions,
                            contentMatchLine: hit.lineNumber,
                            contentMatchColumn: hit.matchColumn,
                            contentMatchPreview: hit.linePreview
                        ))
                    }
                }
                candidates = next
            }
        }

        // Apply final limit
        if candidates.count > pipeline.finalLimit {
            candidates = Array(candidates.prefix(pipeline.finalLimit))
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        return VeloPipeExecutionOutput(
            pipeline: pipeline,
            results: candidates,
            totalArenaMatched: pipeline.hasContentStages ? candidates.count : arenaOut.totalMatched,
            nodesScanned: arenaOut.nodesScanned,
            contentFilesScanned: totalContentScanned,
            contentFilesSkippedDataless: totalContentDataless,
            contentFilesSkippedBinary: totalContentBinary,
            elapsedMs: elapsed,
            cancelled: cancelFlag?.isCancelled ?? false,
            errorMessage: nil
        )
    }

    // MARK: - Predicate Helpers

    private static func isStructuredToken(_ token: String) -> Bool {
        if token.hasPrefix("@") { return true }
        guard let colon = token.firstIndex(of: ":") else { return false }
        let k = String(token[..<colon]).lowercased()
        let known: Set<String> = [
            "type", "is", "kind", "ext", "extension", "filetype", "name", "file", "filename",
            "path", "dir", "inpath", "re", "regex", "rx", "size", "bytes", "modified", "mtime",
            "mod", "created", "birthtime", "birth", "depth", "level", "contains", "has", "grep",
            "content", "match", "text", "icontains", "contains_cs", "git", "hidden", "dotfiles",
            "dataless", "cloud", "executable", "exec", "in", "scope", "sort", "order", "orderby",
            "limit", "head", "top", "take"
        ]
        return known.contains(k)
    }

    private static func isRegexLiteral(_ s: String) -> Bool {
        parseRegexLiteral(s) != nil
    }

    /// Parses `/pattern/` or `/pattern/i` or `/pattern/c`. Default is case-insensitive unless `/c` or uppercase letters (SmartCase).
    private static func parseRegexLiteral(_ s: String) -> (pattern: String, caseSensitive: Bool)? {
        guard s.hasPrefix("/"), s.count >= 3 else { return nil }
        let chars = Array(s)
        var closeIdx: Int? = nil
        var i = 1
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == "/" {
                closeIdx = i
                break
            }
            i += 1
        }
        guard let end = closeIdx, end > 1 else { return nil }
        let pat = String(chars[1..<end]).replacingOccurrences(of: "\\/", with: "/")
        let flagsStr = (end + 1 < chars.count) ? String(chars[(end + 1)...]).lowercased() : ""
        for f in flagsStr {
            if f != "i" && f != "c" && f != "s" && f != "m" && f != "g" {
                return nil
            }
        }
        let caseSensitive: Bool
        if flagsStr.contains("i") {
            caseSensitive = false
        } else if flagsStr.contains("c") {
            caseSensitive = true
        } else {
            caseSensitive = hasUppercase(pat)
        }
        return (pat, caseSensitive)
    }

    private static func parsePatternOrRegexValue(
        _ rawVal: String,
        defaultSmartCase: Bool,
        defaultRegexIfUnquoted: Bool = false
    ) -> (pattern: String, isRegex: Bool, caseSensitive: Bool)? {
        guard !rawVal.isEmpty else { return nil }
        if let (pat, cs) = parseRegexLiteral(rawVal) {
            return (pat, true, cs)
        }
        let isQuoted = (rawVal.hasPrefix("\"") && rawVal.hasSuffix("\"") && rawVal.count >= 2) ||
                       (rawVal.hasPrefix("'") && rawVal.hasSuffix("'") && rawVal.count >= 2)
        let unq = unquote(rawVal)
        guard !unq.isEmpty else { return nil }
        let cs = defaultSmartCase ? hasUppercase(unq) : false
        return (unq, !isQuoted && defaultRegexIfUnquoted, cs)
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2) ||
           (s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2) {
            let inner = String(s.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\'", with: "'")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return s
    }

    private static func hasUppercase(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
    }

    private static func parseBool(_ s: String) -> Bool {
        let l = s.lowercased()
        return l == "true" || l == "1" || l == "yes" || l == "on"
    }

    private static func globToAnchoredRegex(_ glob: String) -> String {
        var out = "^"
        let chars = Array(glob)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "*": out += ".*"
            case "?": out += "."
            case "{":
                if let close = chars[(i + 1)...].firstIndex(of: "}") {
                    let inner = String(chars[(i + 1)..<close])
                    let alts = inner.split(separator: ",").map { NSRegularExpression.escapedPattern(for: String($0)) }
                    out += "(" + alts.joined(separator: "|") + ")"
                    i = close
                } else {
                    out += "\\{"
                }
            case ".", "+", "^", "$", "(", ")", "[", "]", "|", "\\":
                out += "\\"
                out.append(c)
            default:
                out.append(c)
            }
            i += 1
        }
        out += "$"
        return out
    }

    private static func applyTypeOrSemantic(
        val: String,
        negated: Bool,
        spec: inout VeloPipeEvalSpecSwift,
        includeHidden: inout Bool,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        // Support regex over file types e.g. `type:/json|yaml|toml/i` -> treated as ext regex!
        if let (pat, cs) = parseRegexLiteral(val) {
            spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: pat, target: VELO_REGEX_TARGET_EXT, caseSensitive: cs, negated: negated))
            summaries.append(VeloPipeStageSummary(kind: .type, label: "\(negated ? "!" : "")type:/\(pat)/", negated: negated))
            return true
        }

        let lv = val.lowercased()
        switch lv {
        case "file", "f", "regular":
            spec.typeFilter = VELO_FILTER_TYPE_FILE
            spec.typeNegated = negated
        case "dir", "d", "folder", "directory":
            spec.typeFilter = VELO_FILTER_TYPE_DIR
            spec.typeNegated = negated
        case "symlink", "link", "l":
            spec.typeFilter = VELO_FILTER_TYPE_SYMLINK
            spec.typeNegated = negated
        case "app", "bundle":
            spec.typeFilter = VELO_FILTER_TYPE_APP
            spec.typeNegated = negated
        case "text", "txt", "plain":
            spec.semanticType = VELO_SEMANTIC_TEXT
            spec.semanticNegated = negated
        case "code", "source", "src":
            spec.semanticType = VELO_SEMANTIC_CODE
            spec.semanticNegated = negated
        case "json", "jsonl":
            spec.semanticType = VELO_SEMANTIC_JSON
            spec.semanticNegated = negated
        case "markdown", "md":
            spec.semanticType = VELO_SEMANTIC_MARKDOWN
            spec.semanticNegated = negated
        case "data", "table", "tabular", "db":
            spec.semanticType = VELO_SEMANTIC_DATA
            spec.semanticNegated = negated
        case "image", "img", "photo", "pic":
            spec.semanticType = VELO_SEMANTIC_IMAGE
            spec.semanticNegated = negated
        case "video", "movie", "vid":
            spec.semanticType = VELO_SEMANTIC_VIDEO
            spec.semanticNegated = negated
        case "audio", "sound", "music":
            spec.semanticType = VELO_SEMANTIC_AUDIO
            spec.semanticNegated = negated
        case "media":
            spec.semanticType = VELO_SEMANTIC_MEDIA
            spec.semanticNegated = negated
        case "archive", "compressed", "zip":
            spec.semanticType = VELO_SEMANTIC_ARCHIVE
            spec.semanticNegated = negated
        case "document", "doc", "docs", "pdf":
            spec.semanticType = VELO_SEMANTIC_DOCUMENT
            spec.semanticNegated = negated
        case "binary", "bin":
            spec.semanticType = VELO_SEMANTIC_BINARY
            spec.semanticNegated = negated
        case "executable", "exec":
            spec.semanticType = VELO_SEMANTIC_EXECUTABLE
            spec.semanticNegated = negated
        case "font", "fonts":
            spec.semanticType = VELO_SEMANTIC_FONT
            spec.semanticNegated = negated
        case "3d", "model", "mesh":
            spec.semanticType = VELO_SEMANTIC_MODEL3D
            spec.semanticNegated = negated
        case "empty":
            spec.minSize = negated ? 1 : 0
            spec.maxSize = negated ? -1 : 0
            spec.typeFilter = VELO_FILTER_TYPE_FILE
        case "large":
            spec.minSize = 100 * 1024 * 1024
            spec.minSizeExclusive = true
            spec.typeFilter = VELO_FILTER_TYPE_FILE
        case "hidden":
            spec.hiddenFilter = negated ? 0 : 1
            if !negated { includeHidden = true }
        case "dataless", "cloud":
            spec.datalessFilter = negated ? 0 : 1
        default:
            // Treat unknown `type:csv` or `type:swift,c` cleanly as extension list
            return applyExtensionFilter(val: val, negated: negated, spec: &spec, summaries: &summaries)
        }

        summaries.append(VeloPipeStageSummary(kind: .type, label: "\(negated ? "!" : "")type:\(lv)", negated: negated))
        return true
    }

    private static func applyExtensionFilter(
        val: String,
        negated: Bool,
        spec: inout VeloPipeEvalSpecSwift,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        if let (pat, cs) = parseRegexLiteral(val) {
            spec.regexFilters.append(VeloPipeRegexFilterSwift(pattern: pat, target: VELO_REGEX_TARGET_EXT, caseSensitive: cs, negated: negated))
            summaries.append(VeloPipeStageSummary(kind: .ext, label: "\(negated ? "!" : "")ext:/\(pat)/", negated: negated))
            return true
        }
        let parts = val.split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return false }
        if negated {
            spec.excludedExtensions.append(contentsOf: parts)
        } else {
            spec.extensions.append(contentsOf: parts)
        }
        summaries.append(VeloPipeStageSummary(kind: .ext, label: "\(negated ? "!" : "")ext:\(parts.joined(separator: ","))", negated: negated))
        return true
    }

    private static func applySizeFilter(
        val: String,
        spec: inout VeloPipeEvalSpecSwift,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        // Range syntax: `100KB..5MB`
        if let range = val.range(of: "..") {
            let lhs = String(val[..<range.lowerBound])
            let rhs = String(val[range.upperBound...])
            guard let lo = parseByteSize(lhs), let hi = parseByteSize(rhs) else { return false }
            spec.minSize = lo
            spec.minSizeExclusive = false
            spec.maxSize = hi
            spec.maxSizeExclusive = false
            summaries.append(VeloPipeStageSummary(kind: .size, label: "size:\(val)"))
            return true
        }

        var p = val
        var op = "="
        if p.hasPrefix(">=") { op = ">="; p = String(p.dropFirst(2)) }
        else if p.hasPrefix("<=") { op = "<="; p = String(p.dropFirst(2)) }
        else if p.hasPrefix(">") { op = ">"; p = String(p.dropFirst()) }
        else if p.hasPrefix("<") { op = "<"; p = String(p.dropFirst()) }
        else if p.hasPrefix("=") { op = "="; p = String(p.dropFirst()) }

        guard let bytes = parseByteSize(p) else { return false }
        switch op {
        case ">":
            spec.minSize = bytes
            spec.minSizeExclusive = true
        case ">=":
            spec.minSize = bytes
            spec.minSizeExclusive = false
        case "<":
            spec.maxSize = bytes
            spec.maxSizeExclusive = true
        case "<=":
            spec.maxSize = bytes
            spec.maxSizeExclusive = false
        default:
            spec.minSize = bytes
            spec.maxSize = bytes
            spec.minSizeExclusive = false
            spec.maxSizeExclusive = false
        }
        summaries.append(VeloPipeStageSummary(kind: .size, label: "size:\(val)"))
        return true
    }

    public static func parseByteSize(_ raw: String) -> Int64? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return nil }
        var numStr = ""
        var unitStr = ""
        for c in s {
            if (c.isNumber || c == ".") && unitStr.isEmpty {
                numStr.append(c)
            } else if !c.isWhitespace {
                unitStr.append(c)
            }
        }
        guard let num = Double(numStr), num.isFinite, num >= 0 else { return nil }
        let mult: Double
        switch unitStr {
        case "", "b": mult = 1.0
        case "k", "ki", "kib": mult = 1024.0
        case "kb": mult = 1000.0
        case "m", "mi", "mib": mult = 1024.0 * 1024.0
        case "mb": mult = 1000.0 * 1000.0
        case "g", "gi", "gib": mult = 1024.0 * 1024.0 * 1024.0
        case "gb": mult = 1000.0 * 1000.0 * 1000.0
        case "t", "ti", "tib": mult = 1024.0 * 1024.0 * 1024.0 * 1024.0
        case "tb": mult = 1000.0 * 1000.0 * 1000.0 * 1000.0
        default: return nil
        }
        return Int64((num * mult).rounded())
    }

    private static func applyTimeFilter(
        val: String,
        nowEpoch: Int64,
        isCreated: Bool,
        spec: inout VeloPipeEvalSpecSwift,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        let lv = val.lowercased()
        var p = lv
        var op = "<"
        if lv == "today" {
            p = "24h"
            op = "<"
        } else if lv == "week" {
            p = "7d"
            op = "<"
        } else if lv == "month" {
            p = "30d"
            op = "<"
        } else if p.hasPrefix(">=") || p.hasPrefix("<=") {
            op = String(p.prefix(1))
            p = String(p.dropFirst(2))
        } else if p.hasPrefix(">") || p.hasPrefix("<") {
            op = String(p.prefix(1))
            p = String(p.dropFirst())
        }

        var numStr = ""
        var unitStr = ""
        for c in p {
            if (c.isNumber || c == ".") && unitStr.isEmpty {
                numStr.append(c)
            } else if !c.isWhitespace {
                unitStr.append(c)
            }
        }
        guard let num = Double(numStr), num.isFinite, num >= 0 else { return false }
        let secMult: Double
        switch unitStr {
        case "s", "sec", "secs": secMult = 1
        case "m", "min", "mins": secMult = 60
        case "h", "hr", "hrs", "hour", "hours": secMult = 3600
        case "", "d", "day", "days": secMult = 86400
        case "w", "wk", "week", "weeks": secMult = 86400 * 7
        case "mo", "mon", "month", "months": secMult = 86400 * 30
        case "y", "yr", "year", "years": secMult = 86400 * 365
        default: return false
        }
        let cutoff = max(0, nowEpoch - Int64((num * secMult).rounded()))
        if isCreated {
            if op == "<" { spec.birthtimeAfterSec = cutoff }
            else { spec.birthtimeBeforeSec = cutoff }
            summaries.append(VeloPipeStageSummary(kind: .time, label: "created:\(val)"))
        } else {
            if op == "<" { spec.mtimeAfterSec = cutoff }
            else { spec.mtimeBeforeSec = cutoff }
            summaries.append(VeloPipeStageSummary(kind: .time, label: "modified:\(val)"))
        }
        return true
    }

    private static func applyDepthFilter(
        val: String,
        spec: inout VeloPipeEvalSpecSwift,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        if let range = val.range(of: "..") {
            guard let lo = Int32(val[..<range.lowerBound]), let hi = Int32(val[range.upperBound...]) else { return false }
            spec.minDepth = lo
            spec.maxDepth = hi
            summaries.append(VeloPipeStageSummary(kind: .depth, label: "depth:\(val)"))
            return true
        }
        if val.hasPrefix(">="), let n = Int32(val.dropFirst(2)) {
            spec.minDepth = n
        } else if val.hasPrefix("<="), let n = Int32(val.dropFirst(2)) {
            spec.maxDepth = n
        } else if val.hasPrefix(">"), let n = Int32(val.dropFirst()) {
            spec.minDepth = n + 1
        } else if val.hasPrefix("<"), let n = Int32(val.dropFirst()) {
            spec.maxDepth = max(0, n - 1)
        } else if let n = Int32(val) {
            spec.minDepth = n
            spec.maxDepth = n
        } else {
            return false
        }
        summaries.append(VeloPipeStageSummary(kind: .depth, label: "depth:\(val)"))
        return true
    }

    private static func applyGitFilter(
        val: String,
        spec: inout VeloPipeEvalSpecSwift,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        switch val.lowercased() {
        case "dirty": spec.gitFilter = -2
        case "clean": spec.gitFilter = Int8(VELO_GIT_CLEAN.rawValue)
        case "modified", "mod": spec.gitFilter = Int8(VELO_GIT_MODIFIED.rawValue)
        case "staged": spec.gitFilter = Int8(VELO_GIT_STAGED.rawValue)
        case "untracked": spec.gitFilter = Int8(VELO_GIT_UNTRACKED.rawValue)
        case "ignored": spec.gitFilter = Int8(VELO_GIT_IGNORED.rawValue)
        case "conflicted": spec.gitFilter = Int8(VELO_GIT_CONFLICTED.rawValue)
        default: return false
        }
        summaries.append(VeloPipeStageSummary(kind: .flag, label: "git:\(val.lowercased())"))
        return true
    }

    private static func applySort(
        val: String,
        dirToken: String?,
        spec: inout VeloPipeEvalSpecSwift,
        explicitSort: inout Bool,
        summaries: inout [VeloPipeStageSummary]
    ) -> Bool {
        var field = val.lowercased()
        var asc: Bool? = nil
        if field.hasPrefix("-") {
            asc = false
            field = String(field.dropFirst())
        } else if field.hasPrefix("+") {
            asc = true
            field = String(field.dropFirst())
        }
        if let d = dirToken {
            asc = (d == "asc")
        }

        switch field {
        case "size", "bytes":
            spec.sortKey = VELO_PIPE_SORT_SIZE
            spec.sortAscending = asc ?? false
        case "mtime", "modified", "date", "time":
            spec.sortKey = VELO_PIPE_SORT_MTIME
            spec.sortAscending = asc ?? false
        case "name", "alpha":
            spec.sortKey = VELO_PIPE_SORT_NAME
            spec.sortAscending = asc ?? true
        case "depth":
            spec.sortKey = VELO_PIPE_SORT_DEPTH
            spec.sortAscending = asc ?? true
        case "score", "rank", "relevance":
            spec.sortKey = VELO_PIPE_SORT_SCORE
            spec.sortAscending = asc ?? false
        default:
            return false
        }
        explicitSort = true
        let dirLabel = spec.sortAscending ? "asc" : "desc"
        summaries.append(VeloPipeStageSummary(kind: .sort, label: "sort:\(field) \(dirLabel)"))
        return true
    }

    private static func validatePosixRegex(_ pattern: String, caseSensitive: Bool) -> String? {
        var re = regex_t()
        var flags = REG_EXTENDED | REG_ENHANCED
        if !caseSensitive { flags |= REG_ICASE }
        let rc = pattern.withCString { regcomp(&re, $0, flags) }
        if rc == 0 {
            regfree(&re)
            return nil
        }
        var buf = [CChar](repeating: 0, count: 256)
        regerror(rc, &re, &buf, buf.count)
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
