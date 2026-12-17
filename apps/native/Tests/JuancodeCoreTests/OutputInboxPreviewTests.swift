import Testing
@testable import JuancodeCore

struct OutputInboxPreviewTests {
    @Test func stripsCsiOscAndCarriageReturns() {
        let raw = "\u{1B}[31mred\u{1B}[0m \u{1B}[2K\u{1B}[1Aup\u{1B}]0;title\u{07}done\u{1B}]8;;x\u{1B}\\\r\nnext\rlast\u{1B}[3"
        #expect(OutputInbox.stripANSI(raw) == "red updone\nnext\nlast")
    }

    @Test func previewDropsMarkdownMarkersAndBlankLines() {
        let md = """
        ### Heading

        **#29793** is [the ticket](https://x.test) with `code`.

        - first item
        > quoted
        ```swift
        let x = 1
        ```
        """
        #expect(OutputInbox.preview(md) == "Heading #29793 is the ticket with code. first item quoted let x = 1")
    }

    @Test func previewOfAnsiOnlyOutputIsEmpty() {
        #expect(OutputInbox.preview("\u{1B}[0m\n\n") == "")
        #expect(OutputInbox.orPlaceholder("") == "No output saved.")
    }
}
