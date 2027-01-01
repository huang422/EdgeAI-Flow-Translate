import Testing
@testable import FlowTranslateCore

@Suite struct OriginalCaptionRowsTests {
    @Test func wrappingDoesNotPullAlreadyDisplayedWordsToTheNextRow() {
        var caption = OriginalCaptionRows()
        caption.update("We read the report, and", fits: { $0.count <= 25 })
        caption.update("We read the report, and now we decide.", fits: { $0.count <= 25 })
        #expect(caption.rows == ["We read the report, and", "now we decide."])
    }

    @Test func longSentenceWrapsWithoutDroppingWords() {
        var caption = OriginalCaptionRows()
        caption.update("We read the report, and now we can decide together.",
                       fits: { $0.count <= 20 })
        #expect(caption.rows == ["We read the report,", "and now we can", "decide together."])
    }

    /// Fed one character at a time, no row may change once the next one is open.
    @Test(arguments: ["We read the report, and now we can decide together whether Philadelphia is ready.",
                      "我們上個禮拜把新的版本上線了，然後有幾個客戶說沒有反應，所以今天要再檢查一次。"])
    func aFullRowNeverChanges(_ text: String) {
        var caption = OriginalCaptionRows()
        for count in 1...text.count {
            let before = caption.rows
            caption.update(String(text.prefix(count)), fits: { $0.count <= 20 })
            #expect(caption.rows.starts(with: before.dropLast()))
        }
        #expect(caption.rows.count > 1)
        #expect(caption.rows.joined().filter { $0 != " " } == text.filter { $0 != " " })
    }

    /// The last words of a finished sentence can move on to the next one.
    @Test func aSentenceCanEndBeforeItsLastRow() {
        var caption = OriginalCaptionRows()
        caption.update("We read the report, and now we can decide", fits: { $0.count <= 20 })
        #expect(caption.rows == ["We read the report,", "and now we can", "decide"])
        var shorter = caption
        shorter.update("We read the report, and now", fits: { $0.count <= 20 })
        #expect(shorter.rows == ["We read the report,", "and now"])
        caption.update("We read the report,", fits: { $0.count <= 20 })
        #expect(caption.rows == ["We read the report,"])
    }

    /// Simplified text becomes Traditional without changing its length.
    @Test func aScriptChangeKeepsTheRows() {
        var caption = OriginalCaptionRows()
        caption.update("我们上个礼拜把新的版本上线了然后有几个客户", fits: { $0.count <= 12 })
        caption.update("我們上個禮拜把新的版本上線了然後有幾個客戶說", fits: { $0.count <= 12 })
        #expect(caption.rows == ["我們上個禮拜把新的版本上", "線了然後有幾個客戶說"])
    }
}
