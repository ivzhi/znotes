import Foundation
import XCTest

@testable import ZNotesCore

final class RegexTests: XCTestCase {
    private func finished(_ e: RegexEvaluation, file: StaticString = #filePath, line: UInt = #line) -> RegexResult? {
        guard case .finished(let r) = e else { XCTFail("expected a result, got \(e)", file: file, line: line); return nil }
        return r
    }

    // MARK: Evaluation

    /// AC-20: two matches with two groups each, preview `1=a 2=b`.
    func testGroupsAndReplacementPreview() throws {
        let r = try XCTUnwrap(finished(RegexEvaluator.evaluate(
            pattern: #"(\w+)=(\w+)"#, flags: [.multiline], text: "a=1 b=2", replacement: "$2=$1")))
        XCTAssertEqual(r.total, 2)
        XCTAssertEqual(r.groupCount, 2)
        XCTAssertEqual(r.matches.map(\.range), [NSRange(location: 0, length: 3), NSRange(location: 4, length: 3)])
        XCTAssertEqual(r.matches[1].groups, [NSRange(location: 4, length: 1), NSRange(location: 6, length: 1)])
        XCTAssertEqual(r.preview, "1=a 2=b")
        // The find bar's replacement syntax: `\1` works too.
        let back = try XCTUnwrap(finished(RegexEvaluator.evaluate(
            pattern: #"(\w+)=(\w+)"#, flags: [], text: "a=1 b=2", replacement: #"\2=\1"#)))
        XCTAssertEqual(back.preview, "1=a 2=b")
    }

    /// FR-28: named groups, groups that did not take part, empty matches.
    func testNamedNonParticipatingGroupsAndEmptyMatches() throws {
        let r = try XCTUnwrap(finished(RegexEvaluator.evaluate(
            pattern: #"(?<key>\w+)=(\d+)?(x)?"#, flags: [], text: "a= b=2", replacement: nil)))
        XCTAssertEqual(r.groupNames, [1: "key"])
        XCTAssertEqual(r.matches[0].groups, [NSRange(location: 0, length: 1), nil, nil])
        XCTAssertEqual(r.matches[1].groups, [NSRange(location: 3, length: 1), NSRange(location: 5, length: 1), nil])
        XCTAssertNil(r.preview)

        let empty = try XCTUnwrap(finished(RegexEvaluator.evaluate(pattern: "x*", flags: [], text: "axb", replacement: "-")))
        XCTAssertEqual(empty.matches.map(\.range), [NSRange(location: 0, length: 0), NSRange(location: 1, length: 1),
                                                    NSRange(location: 2, length: 0), NSRange(location: 3, length: 0)])
        XCTAssertEqual(empty.ranges, [NSRange(location: 1, length: 1)], "only non-empty matches are highlighted")
        XCTAssertEqual(empty.preview, "-a--b-")
        XCTAssertEqual(empty.preview, try NSRegularExpression(pattern: "x*").stringByReplacingMatches(
            in: "axb", range: NSRange(location: 0, length: 3), withTemplate: "-"))
    }

    /// FR-28 with the clarification and AC-38: the table holds 10 000, the total and preview cover all.
    func testTableLimitTotalAndPreviewCoverEveryMatch() throws {
        let text = String(repeating: "ab ", count: 25_000)
        let r = try XCTUnwrap(finished(RegexEvaluator.evaluate(pattern: "a", flags: [], text: text, replacement: "c")))
        XCTAssertEqual(r.matches.count, 10_000)
        XCTAssertEqual(r.total, 25_000)
        XCTAssertEqual(r.ranges.count, 25_000)
        XCTAssertEqual(r.preview, String(repeating: "cb ", count: 25_000))
    }

    func testFlags() throws {
        let text = "One\none"
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "^one$", flags: [], text: text, replacement: nil))?.total, 0)
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "^one$", flags: [.multiline], text: text, replacement: nil))?.total, 1)
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "^one$", flags: [.multiline, .ignoreCase], text: text, replacement: nil))?.total, 2)
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "e.o", flags: [], text: text, replacement: nil))?.total, 0)
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "e.o", flags: [.dotAll], text: text, replacement: nil))?.total, 1)
        XCTAssertEqual(finished(RegexEvaluator.evaluate(pattern: "o n e # word", flags: [.extended], text: text, replacement: nil))?.total, 1)
    }

    /// FR-33 / AC-22 at the core level: catastrophic backtracking is stopped by the clock, without a total.
    func testCatastrophicPatternIsInterrupted() {
        let start = Date()
        let e = RegexEvaluator.evaluate(pattern: "(a+)+$", flags: [], text: String(repeating: "a", count: 40) + "b",
                                        replacement: "x", timeLimit: 0.3)
        let elapsed = Date().timeIntervalSince(start)
        guard case .interrupted(let partial) = e else { return XCTFail("expected an interruption, got \(e)") }
        XCTAssertTrue(partial.isEmpty)
        XCTAssertLessThan(elapsed, 1.5)
        XCTAssertGreaterThanOrEqual(elapsed, 0.3)

        var calls = 0
        let cancelled = RegexEvaluator.evaluate(pattern: "(a+)+$", flags: [], text: String(repeating: "a", count: 40) + "b",
                                                replacement: nil, isCancelled: { calls += 1; return calls > 100 })
        XCTAssertEqual(cancelled, .cancelled)
    }

    func testEmptyAndInvalidPatterns() {
        XCTAssertEqual(RegexEvaluator.evaluate(pattern: "", flags: [], text: "a", replacement: nil), .empty)
        guard case .invalid(let d?) = RegexEvaluator.evaluate(pattern: "(a", flags: [], text: "a", replacement: nil) else {
            return XCTFail("expected a diagnostic")
        }
        XCTAssertEqual(d.problem, .unclosedGroup)
    }

    // MARK: Diagnostics (FR-30)

    /// AC-21 and the five errors FR-30 must tell apart.
    func testFiveRequiredErrorKinds() {
        let cases: [(String, RegexProblem)] = [
            ("(a", .unclosedGroup),
            ("[a", .unclosedClass),
            ("a)", .unmatchedClosingParen),
            ("*a", .nothingToRepeat),
            ("a**", .nothingToRepeat),
            ("a|+", .nothingToRepeat),
            ("(a)\\2", .missingGroup),
            ("(?<n>a)\\k<m>", .missingGroup),
        ]
        for (pattern, problem) in cases {
            XCTAssertEqual(RegexDiagnostics.check(pattern)?.problem, problem, pattern)
        }
    }

    /// Open "(" against stray ")": the engine reports both with one code; the re-check with ")" appended tells them
    /// apart, including parentheses in classes, `\Q…\E`, `(?#…)` and free-spacing comments.
    func testParenthesisFixture() {
        let unclosed = ["(a", "((a)", "(?:a|b", "(?<n>a", "[(]a(", "\\((a", "(?x) ( # )\n a"]
        let stray = ["a)", "(a))", "\\Q(\\E)", "(?#(x)a)", "[)]a)", "(?x) a # (\n )"]
        XCTAssertEqual(unclosed.count + stray.count, 13)
        for p in unclosed { XCTAssertEqual(RegexDiagnostics.check(p)?.problem, .unclosedGroup, p) }
        for p in stray { XCTAssertEqual(RegexDiagnostics.check(p)?.problem, .unmatchedClosingParen, p) }
        // The same pattern can be valid in free-spacing mode: there `#` comments out the ")".
        XCTAssertEqual(RegexDiagnostics.check("(a # )\n", flags: [.extended])?.problem, .unclosedGroup)
        XCTAssertNil(RegexDiagnostics.check("(a # )\n"))
    }

    func testOtherErrors() {
        let cases: [(String, RegexProblem)] = [
            ("(?<n>a)(?<n>b)", .duplicateGroupName),
            ("\\", .badEscape),
            ("\\p{Nope}", .badProperty),
            ("a{2", .badInterval),
            ("x{3,1}", .maxLessThanMin),
            ("(?<=a+)b", .unboundedLookBehind),
            ("[z-a]", .invalidRange),
            ("a{99999999999}", .numberTooBig),
            ("a(?", .syntax),
        ]
        for (pattern, problem) in cases {
            XCTAssertEqual(RegexDiagnostics.check(pattern)?.problem, problem, pattern)
        }
    }

    /// Where the error is (FR-30, S): UTF-16 offset for highlighting, line and column for the message.
    func testErrorPosition() throws {
        let stray = try XCTUnwrap(RegexDiagnostics.check("ab)c"))
        XCTAssertEqual(stray.location, 2)
        XCTAssertEqual(stray.column, 3)
        let star = try XCTUnwrap(RegexDiagnostics.check("😀a**"))
        XCTAssertEqual(star.location, 4, "UTF-16 offset of the second *")
        XCTAssertEqual(star.column, 4, "characters, not UTF-16 units")
        let open = try XCTUnwrap(RegexDiagnostics.check("(ab"))
        XCTAssertEqual(open.location, 3, "an open group is reported at the end")
        let lines = try XCTUnwrap(RegexDiagnostics.check("(?x) a\r\n b )", flags: []))
        XCTAssertEqual(lines.problem, .unmatchedClosingParen)
        XCTAssertEqual(lines.line, 2)
        XCTAssertEqual(lines.column, 4)
        XCTAssertEqual(lines.location, 11)
    }

    /// ICU's C API and NSRegularExpression accept and reject the same patterns, with every flag combination.
    func testDiagnosticsAgreeWithNSRegularExpression() {
        let patterns = [
            "a", "(a", "a)", "[a", "[a]]", "*a", "a**", "a*?", "a*+", "a++", "(a)\\1", "(a)\\2", "\\1", "()\\1",
            "(?<n>a)\\k<n>", "(?<n>a)\\k<m>", "(?<n>a)(?<n>b)", "(?<1a>x)", "\\", "\\Q(\\E", "\\Q(", "\\p{L}", "\\p{Nope}",
            "a{2", "a{2}", "a{,2}", "x{3,1}", "(?<=a+)b", "(?<=ab)c", "[z-a]", "[a-z]", "a{99999999999}", "(?i", "(?i)a",
            "(?z)", "a(?", "(?#c)a", "(?#(x)a)", "a # (\n )", "( # )\n", "😀*", "[[a]", "[^", "|", "a|*", "(?x) ( # )\n a",
            "\\b\\w+\\b", "(?s).", "\\N{LATIN SMALL LETTER A}", "\\N{NOPE}", "[\\p{L}&&[a-z]]", "(?<!a*)b",
        ]
        let flagSets: [RegexFlags] = [[], [.extended], [.ignoreCase, .multiline, .dotAll], [.extended, .dotAll]]
        for flags in flagSets {
            for p in patterns {
                let icu = RegexDiagnostics.check(p, flags: flags) == nil
                let ns = (try? NSRegularExpression(pattern: p, options: flags.options)) != nil
                XCTAssertEqual(icu, ns, "\(p.debugDescription) flags \(flags.rawValue)")
            }
        }
    }

    func testGroupNamesComeFromTheEngine() {
        XCTAssertEqual(RegexDiagnostics.groupNames(#"(?<year>\d{4})-(\d+)-(?<day>\d+)"#), [1: "year", 3: "day"])
        XCTAssertEqual(RegexDiagnostics.groupNames(#"\(?<fake>a)"#), [:], "an escaped paren is not a group")
        XCTAssertEqual(RegexDiagnostics.groupNames(#"(?<=x)a"#), [:])
    }

    // MARK: Transfer to the find bar (FR-32)

    func testFindBarPatternCarriesFlags() {
        XCTAssertEqual(RegexFlags([.multiline]).findBarPattern("a").pattern, "a")
        XCTAssertEqual(RegexFlags([.multiline]).findBarPattern("a").caseSensitive, true)
        XCTAssertEqual(RegexFlags([.multiline, .ignoreCase]).findBarPattern("a").caseSensitive, false)
        XCTAssertEqual(RegexFlags([]).findBarPattern("a").pattern, "(?-m)a")
        XCTAssertEqual(RegexFlags([.multiline, .dotAll]).findBarPattern("a").pattern, "(?s)a")
        XCTAssertEqual(RegexFlags([.dotAll, .extended]).findBarPattern("a").pattern, "(?sx-m)a")
    }

    /// AC-23 at the core level: the find bar's search with the transferred pattern finds the same non-empty matches.
    func testTransferredPatternFindsTheSameMatches() throws {
        let text = "Start\nab\ncd\nEND x\nstart y"
        let cases: [(String, RegexFlags)] = [
            ("b.c", [.dotAll, .multiline]), ("^start", [.ignoreCase]), ("^start", [.multiline]), ("d$", []),
            ("s t a r t # comment", [.extended, .ignoreCase, .multiline]), ("x*", [.multiline]), ("\\w+$", [.dotAll]),
        ]
        for (pattern, flags) in cases {
            let editor = try XCTUnwrap(finished(RegexEvaluator.evaluate(pattern: pattern, flags: flags, text: text, replacement: nil)))
            let t = flags.findBarPattern(pattern)
            let search = try TextSearch(pattern: t.pattern, options: SearchOptions(caseSensitive: t.caseSensitive, regex: true))
            XCTAssertEqual(search.matches(in: text as NSString), editor.ranges, pattern)
        }
    }

    // MARK: Find bar limits

    func testBudgetStopsCatastrophicSearch() throws {
        var search = try TextSearch(pattern: "(a+)+$", replacement: "x", options: SearchOptions(regex: true))
        let text = (String(repeating: "a", count: 40) + "b") as NSString
        let budget = SearchBudget(seconds: 0.2)
        search.budget = budget
        let start = Date()
        XCTAssertEqual(search.count(in: text), 0)
        XCTAssertEqual(budget.stopReason, .timeLimit)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // Exhausted: the next scans return at once.
        let again = Date()
        XCTAssertNil(search.next(in: text, from: 0))
        XCTAssertNil(search.replaceAll(in: text).edit)
        XCTAssertLessThan(Date().timeIntervalSince(again), 0.05)
    }

    func testPerScanBudgetTripsOnceAndReports() throws {
        var search = try TextSearch(pattern: "(a+)+$", options: SearchOptions(regex: true))
        let fired = Counter()
        search.budget = SearchBudget(seconds: 0.05, clock: .perScan) { _ in fired.increment() }
        let text = (String(repeating: "a", count: 40) + "b") as NSString
        _ = search.matches(in: text)
        _ = search.matches(in: text)
        XCTAssertEqual(fired.value, 1)
    }

    /// Seconds of backtracking in total, but a match every few milliseconds: only the time without a match counts.
    func testLongSearchWithRegularMatchesIsNotInterrupted() throws {
        let limit = 0.3
        var search = try TextSearch(pattern: "(a+)+$|x", replacement: "y", options: SearchOptions(regex: true))
        let block = String(repeating: "a", count: 16) + "bx"
        let probe = Date()
        XCTAssertEqual(search.count(in: String(repeating: block, count: 5) as NSString), 5)
        let perBlock = Date().timeIntervalSince(probe) / 5
        let n = max(20, Int(4 * limit / perBlock))
        let text = String(repeating: block, count: n) as NSString

        let budget = SearchBudget(seconds: limit, clock: .sinceMatch)
        search.budget = budget
        let start = Date()
        XCTAssertEqual(search.replaceAll(in: text).count, n)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), limit, "ran longer than the limit")
        XCTAssertNil(budget.stopReason)

        let total = SearchBudget(seconds: limit)
        search.budget = total
        XCTAssertNil(search.replaceAll(in: text).edit)
        XCTAssertEqual(total.stopReason, .timeLimit, "one limit for everything stops the same search")
    }

    func testSearchWithoutNewMatchesIsInterrupted() throws {
        var search = try TextSearch(pattern: "(a+)+$|x", replacement: "y", options: SearchOptions(regex: true))
        let budget = SearchBudget(seconds: 0.2, clock: .sinceMatch)
        search.budget = budget
        let start = Date()
        XCTAssertNil(search.replaceAll(in: "x x x \(String(repeating: "a", count: 40))b" as NSString).edit)
        XCTAssertEqual(budget.stopReason, .timeLimit)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testBudgetWithoutLimitOnlyCancels() throws {
        var search = try TextSearch(pattern: ",", replacement: ";", options: SearchOptions())
        let text = String(repeating: "a,", count: 200_000) as NSString
        let none = SearchBudget(seconds: nil)
        search.budget = none
        XCTAssertEqual(search.replaceAll(in: text).count, 200_000)
        XCTAssertNil(none.stopReason)
        none.cancel()
        XCTAssertNil(search.replaceAll(in: text).edit)
        XCTAssertEqual(none.stopReason, .cancelled)
    }

    /// ICU runs out of backtracking stack in the middle: three matches of five, and no error unless asked for.
    static let overflowPattern = #"x\d|(?:a|b)*c"#
    static let overflowText = "x1 x2 x3 " + String(repeating: "ab", count: 3_000_000) + " x4 x5"

    func testEngineGivingUpIsNotACompleteResult() throws {
        let text = Self.overflowText as NSString
        var search = try TextSearch(pattern: Self.overflowPattern, replacement: "y", options: SearchOptions(regex: true))
        XCTAssertNil(search.replaceAll(in: text).edit, "no edit even without a budget")
        let budget = SearchBudget(seconds: 60, clock: .sinceMatch)
        search.budget = budget
        XCTAssertNil(search.replaceAll(in: text).edit)
        XCTAssertEqual(budget.stopReason, .tooComplex)
    }

    func testEvaluatorReportsEngineGivingUp() {
        let e = RegexEvaluator.evaluate(pattern: Self.overflowPattern, flags: [], text: Self.overflowText,
                                        replacement: "y", timeLimit: 60)
        guard case .tooComplex(let partial) = e else { return XCTFail("expected .tooComplex") }
        XCTAssertEqual(partial.map(\.range.location), [0, 3, 6])
    }

    func testReplaceAllIsAllOrNothing() throws {
        var search = try TextSearch(pattern: "a", replacement: "b", options: SearchOptions())
        let budget = SearchBudget(seconds: 10)
        search.budget = budget
        XCTAssertEqual(search.replaceAll(in: "a a" as NSString).count, 2)
        budget.cancel()
        XCTAssertNil(search.replaceAll(in: "a a" as NSString).edit)
    }

    func testTally() throws {
        let search = try TextSearch(pattern: "ab", options: SearchOptions())
        let text = "ab ab ab" as NSString
        XCTAssertEqual(search.tally(in: text, selection: NSRange(location: 3, length: 2)).count, 3)
        XCTAssertEqual(search.tally(in: text, selection: NSRange(location: 3, length: 2)).current, 2)
        XCTAssertNil(search.tally(in: text, selection: NSRange(location: 3, length: 1)).current)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func increment() { lock.withLock { n += 1 } }
}
