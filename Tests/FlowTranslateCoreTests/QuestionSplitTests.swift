import XCTest
@testable import FlowTranslateCore

/// Several questions in one breath, and requests that both ask and instruct.
final class QuestionSplitTests: XCTestCase {

    // MARK: - Splitting the question field

    func testASingleQuestionStaysWhole() {
        let ir = PromptIR(question: "為什麼字幕會跳動？")
        XCTAssertEqual(ir.questions, ["為什麼字幕會跳動？"])
    }

    func testTwoQuestionsBecomeTwoItems() {
        let ir = PromptIR(question: "task 跟 question 怎麼分的？為何只會出現一種？")
        XCTAssertEqual(ir.questions.count, 2)
        XCTAssertTrue(ir.questions[0].contains("怎麼分"))
        XCTAssertTrue(ir.questions[1].contains("只會出現一種"))
    }

    func testAPremiseStaysWithItsQuestion() {
        // "字幕會跳動" asks nothing. As an item of its own it would be a numbered
        // question with no question in it.
        let ir = PromptIR(question: "字幕會跳動。為什麼？")
        XCTAssertEqual(ir.questions.count, 1)
        XCTAssertTrue(ir.questions[0].contains("字幕會跳動"))
        XCTAssertTrue(ir.questions[0].contains("為什麼"))
    }

    func testTrailingNonQuestionIsKeptNotDropped() {
        let ir = PromptIR(question: "要用哪一個？我沒有偏好。")
        XCTAssertEqual(ir.questions.count, 1)
        XCTAssertTrue(ir.questions[0].contains("我沒有偏好"))
    }

    func testEmptyQuestionYieldsNothing() {
        XCTAssertEqual(PromptIR(question: "   ").questions, [])
    }

    func testMultipleQuestionsAreNumberedInTheRenderedPrompt() {
        let ir = PromptIR(question: "為什麼會跳動？要怎麼修？")
        let prompt = PromptRenderer.render(
            ir, options: .init(kind: .prompt, symbolMode: .off)
        ).content
        XCTAssertTrue(prompt.contains("1."), prompt)
        XCTAssertTrue(prompt.contains("2."), prompt)
    }

    func testOneQuestionIsNotNumbered() {
        let ir = PromptIR(question: "為什麼會跳動？")
        let prompt = PromptRenderer.render(
            ir, options: .init(kind: .prompt, symbolMode: .off)
        ).content
        XCTAssertFalse(prompt.contains("1."), prompt)
    }

    // MARK: - Classification of a request that asks *and* instructs

    func testAMixedRequestKeepsItsWork() {
        // The regression: `為何` made the whole request a question, so the model's
        // goal was blanked and the instruction disappeared from the prompt.
        let ir = PromptIR(goal: "修好 finalize")
        let result = PromptIRParser.classifying(ir, from: "為何字幕會跳動？順便把 finalize 修好。")
        XCTAssertEqual(result.goal, "修好 finalize")
        XCTAssertTrue(result.question.contains("為何字幕會跳動"))
        XCTAssertFalse(result.question.contains("順便"))
    }

    func testAPureQuestionBlanksTheInventedGoal() {
        let ir = PromptIR(goal: "說明字幕跳動的原因")
        let result = PromptIRParser.classifying(ir, from: "為何字幕會跳動？")
        XCTAssertEqual(result.goal, "")
        XCTAssertTrue(result.isPureQuestion)
    }

    func testAQuestionTheModelAlreadyFoundIsLeftAlone() {
        let ir = PromptIR(goal: "修好 finalize", question: "為何會跳動？")
        let result = PromptIRParser.classifying(ir, from: "為何字幕會跳動？順便把 finalize 修好。")
        XCTAssertEqual(result, ir)
    }

    func testAnInstructionIsNotTurnedIntoAQuestion() {
        let ir = PromptIR(goal: "把重試加到 Uploader.swift")
        let result = PromptIRParser.classifying(ir, from: "把重試加到 Uploader.swift。")
        XCTAssertEqual(result, ir)
    }

    // MARK: - One sentence that asks and instructs

    func testAnOrderInTheSameSentenceAsAQuestionKeepsGoalAndSteps() {
        // Dictation has commas only, so all of this is one sentence, and "哪個"
        // made the whole of it a question.
        let ir = PromptIR(
            goal: "修好啟動時的 crash", steps: ["找出造成 crash 的 commit", "補一個回歸測試"]
        )
        let result = PromptIRParser.classifying(
            ir, from: "幫我修好啟動時的 crash，看看哪個 commit 造成的，然後補一個回歸測試"
        )
        XCTAssertEqual(result.goal, ir.goal)
        XCTAssertEqual(result.steps, ir.steps)
        XCTAssertTrue(result.asksAQuestion)
        let prompt = PromptRenderer.render(result, options: .init(kind: .prompt, symbolMode: .off)).content
        XCTAssertTrue(prompt.contains("補一個回歸測試"), prompt)
        XCTAssertFalse(prompt.contains("Do not jump into implementation"), prompt)
    }

    func testAnOrderFollowedByAnInvitationToAskKeepsTheGoal() {
        let ir = PromptIR(goal: "修好這個 bug")
        for request in [
            "修好這個 bug，有什麼問題再跟我說",
            "修好 crash，會議前要完成，哪些檔案有改到跟我說",
            "修好 crash，看看是哪個 commit 造成的",
            "幫我修好 crash，是哪個 commit 造成的",
            "為什麼會這樣，修好它",
            "When the upload fails, add a retry",
        ] {
            XCTAssertEqual(PromptIRParser.classifying(ir, from: request).goal, ir.goal, request)
        }
        XCTAssertTrue(PromptIRParser.salvage(from: "修好這個 bug，有什麼問題再跟我說").asksForWork)
    }

    func testAPureQuestionWithoutAQuestionMarkStaysOne() {
        let ir = PromptIR(goal: "The model's invented instruction")
        for request in [
            "把快捷鍵關掉要怎麼做",
            "如果我用這個方式，檔案要匯出放在哪裡",
            "把快取拿掉，會有什麼影響",
            "把 timeout 設成 30 秒，為什麼還是斷線",
            "加上重試之後，差別在哪",
            "把快取拿掉，效能會不會變差",
            "新增這個設定，要放在哪裡",
            "哪個比較好，加上重試還是改成同步",
            "為什麼把快取拿掉，加上重試，還是會失敗",
            "Which is better, remove the cache or add a retry",
            "why does it fail when I remove the cache, add a file and save",
            "修好這個 bug，要改哪個檔案？",
        ] {
            let result = PromptIRParser.classifying(ir, from: request)
            XCTAssertTrue(result.isPureQuestion, request)
            XCTAssertTrue(PromptIRParser.salvage(from: request).isPureQuestion, request)
        }
    }

    func testChineseQuestionsAreJoinedWithoutASpace() {
        let result = PromptIRParser.classifying(
            PromptIR(goal: "x"), from: "為什麼會跳動？要怎麼修？"
        )
        XCTAssertEqual(result.question, "為什麼會跳動？要怎麼修？")
        XCTAssertEqual(PromptIR(question: "字幕會跳動。為什麼？").questions, ["字幕會跳動。為什麼？"])
    }

    func testEveryQuestionInAMultiQuestionRequestIsKept() {
        let ir = PromptIR(goal: "比較兩種做法")
        let result = PromptIRParser.classifying(
            ir, from: "task 跟 question 怎麼分的？為何只會出現一種？"
        )
        XCTAssertEqual(result.questions.count, 2)
    }
}
