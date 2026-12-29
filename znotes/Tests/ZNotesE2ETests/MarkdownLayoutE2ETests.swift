import XCTest

/// One document takes the same place in the WYSIWYG mode and on the page of the split. The page is laid out by WebKit from
/// `page.css`, the text by TextKit from `look.rs`: a number changed in one of them only is found here.
final class MarkdownLayoutE2ETests: MarkdownTestCase {
    /// Every word `w<n>` stands in one row in both modes, and the empty lines are those that are written most often.
    /// Each document fits a window of the usual size: on the machines of GitHub the screen has no room for a higher one.
    /// Not here, as the plan of the layout says: a gap smaller than an empty line (after `###`, between loose items), several
    /// empty lines, and what is not drawn from the same numbers (tables, images, diagrams).
    private let documents = [
        """
        # w0

        w1

        w2

        ## w3

        w4

        ---

        w5

        ### w6
        w7

        """,
        """
        w0

        #### w1
        w2
        ##### w3
        w4
        ###### w5
        w6

        # w7
        ## w8
        w9

        """,
        """
        w0

        - w1
        - w2
          - w3
          - w4
        - w5

        1. w6
        2. w7

        > w8
        >
        > w9

        """,
        """
        > w0
        >
        > > w1
        >
        > ## w2
        > w3

        w4

        > [!NOTE]
        > w5
        >
        > w6

        ## w7

        > w8

        """,
        """
        ```
        w0
        w1

        w2
        ```

        w3

        ```
        w4
        ```

        ```
        w5
        ```

        ## w6

        ```
        w7
        ```

        """,
        """
        ```
        w0
        ```

        - w1
        - w2

        > w3
        >
        > ```
        > w4
        > w5
        > ```

        w6
        ***
        w7

        """,
        """
        - w0 `code` ==mark==
          - `code` w1
            - w2
        - [ ] w3 `code`
          - [x] w4

        10. w5
            - w6

        > - w7
        >   - w8

        w9
        : w10
        : w11

        w12[^1]

        [^1]: w13

        """,
        """
        - :tent: w0
          - :tent: w1
            - :tent: w2

        1. :joy: w3
        2. w4

        - [ ] :cat: w5

        w6
        : :cat: w7

        w8[^1]

        [^1]: :cat: w9

        """,
        """
        # :tent: w0

        w1

        :tent:

        w2 :cat:

        > :cat: w3

        w4

        > [!NOTE]
        > :cat: w5

        ```
        :cat:
        w6
        ```

        w7

        """,
    ]

    func testBothModesTakeTheSamePlace() throws {
        // The middle of every word: a row of WebKit is as high as its letters.
        let js = """
        (() => { const out = {}, walk = document.createTreeWalker(document.querySelector('main'), NodeFilter.SHOW_TEXT);
        for (let n; n = walk.nextNode();) for (const m of n.data.matchAll(/w\\d+/g)) { const r = document.createRange();
        r.setStart(n, m.index); r.setEnd(n, m.index + m[0].length); const b = [...r.getClientRects()].pop(); out[m[0]] = b.top + b.height / 2; }
        return out; })()
        """
        var steps: [[String: Any]] = []
        for (i, text) in documents.enumerated() {
            let last = text.components(separatedBy: "w").count - 2
            steps += [open(try file("\(i).md", text)), command("mode-wysiwyg"), state("\"formatted\":true"),
                      // The caret shows the source of its line: in the last one there is none.
                      ["op": "select", "range": [text.utf16.count, 0]], pause(200), ["op": "scroll", "at": 0], pause(200),
                      ["op": "top-state", "path": path("\(i).top")],
                      ["op": "snapshot", "path": path("\(i)-wysiwyg.png")],
                      command("mode-split"), until("document.querySelector('main').innerText", "w\(last)"), pause(300), eval(js, "\(i)"),
                      ["op": "snapshot", "path": path("\(i)-split.png")]]
        }
        try launch(steps)
        if let folder = ProcessInfo.processInfo.environment["ZNOTES_TEST_PICTURES"] {
            for i in documents.indices {
                for mode in ["wysiwyg", "split"] {
                    try FileManager.default.copyItem(atPath: path("\(i)-\(mode).png"), toPath: "\(folder)/\(i)-\(mode).png")
                }
            }
        }
        for (i, text) in documents.enumerated() {
            let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value("\(i)").utf8)) as? [String: Double])
            let state = try json("\(i).top")
            let rows = try XCTUnwrap(state["text"] as? [[Double]]), heights = try XCTUnwrap(state["heights"] as? [Double])
            let middles = Dictionary(uniqueKeysWithValues: zip(rows, heights).map { (Int($0[0]), $0[1] + $1 / 2) })
            var words: [(line: Int, name: String)] = []
            for (n, line) in text.components(separatedBy: "\n").enumerated() {
                if let r = line.range(of: "w\\d+", options: .regularExpression) { words.append((n, String(line[r]))) }
            }
            XCTAssertGreaterThan(words.count, 7)
            for (a, b) in zip(words, words.dropFirst()) {
                let page = try XCTUnwrap(page[b.name], b.name) - XCTUnwrap(page[a.name], a.name)
                let editor = try XCTUnwrap(middles[b.line], "\(b.name) is not on the screen") - XCTUnwrap(middles[a.line], a.name)
                // Lines next to each other in a block or in a list have no gap.
                let isOneBlock = b.line == a.line + 1 && page < 25
                XCTAssertEqual(editor, page, accuracy: isOneBlock ? 1 : 2, "document \(i), \(a.name) – \(b.name)")
            }
        }
    }

    /// Only the look changes: not a byte of the file, with any line breaks, after the caret has been everywhere.
    func testFileStaysAsItIs() throws {
        for (name, eol) in [("lf", "\n"), ("crlf", "\r\n"), ("cr", "\r")] {
            let text = documents.joined(separator: "\n").replacingOccurrences(of: "\n", with: eol), url = try file("\(name).md", text)
            var steps: [[String: Any]] = [open(url), command("mode-wysiwyg"), state("\"formatted\":true")]
            for _ in 0..<text.components(separatedBy: eol).count { steps.append(["op": "command", "name": "moveDown:"]) }
            steps += [command("mode-split"), pause(100), command("mode-wysiwyg"), state("\"formatted\":true"), command("mode-source"), ui(name), ["op": "save"], pause(100)]
            try launch(steps)
            XCTAssertEqual(try json(name + ".ui")["dirty"] as? Bool, false, name)
            XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8), name)
        }
    }
}
