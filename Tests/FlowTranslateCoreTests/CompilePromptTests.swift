import Foundation
import Testing
@testable import FlowTranslateCore

/// "Keep my wording" holds only if the model is never shown a symbol to answer
/// with: whatever it copies, the renderer writes out in the rulebook's words.
@Suite("Compile prompt")
struct CompilePromptTests {

    @Test(arguments: [PromptOutputLanguage.english, .traditionalChinese])
    func keepMyWordingNamesNoSymbol(_ language: PromptOutputLanguage) {
        let prompt = CompilePrompt.system(
            language: language, rulebook: PromptStdlib.all, symbolMode: .off
        )
        for symbol in PromptStdlib.all.symbols {
            #expect(!prompt.contains(symbol), "\(symbol)")
        }
        #expect(prompt.contains(language == .english ? "Do not add dependencies" : "\"不要新增套件\""))
    }

    @Test(arguments: [PromptOutputLanguage.english, .traditionalChinese])
    func theSymbolModesShowTheCatalogueAndTheSymbols(_ language: PromptOutputLanguage) {
        for mode in PromptSymbolMode.allCases where mode != .off {
            let prompt = CompilePrompt.system(
                language: language, rulebook: PromptStdlib.all, symbolMode: mode
            )
            #expect(PromptStdlib.all.symbols.allSatisfy(prompt.contains))
            #expect(prompt.contains("\"constraints\":[\"NO_DEPS\",\"TEST_PASS\"]"))
        }
    }

    /// The renderer's half of the promise: a sentence stays a sentence.
    @Test func aSentenceStaysASentence() {
        let ir = PromptIR(goal: "加上重試", constraints: ["不要新增套件"])
        let content = PromptRenderer.render(ir, options: .init(
            kind: .prompt, language: .traditionalChinese, symbolMode: .off
        )).content
        #expect(content.contains("不要新增套件"), "\(content)")
    }
}
