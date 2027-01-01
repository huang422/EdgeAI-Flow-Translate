import SwiftUI

/// One line of the main window's footer. Problems are orange, everything else is quiet.
struct StatusLine: Equatable, ExpressibleByStringInterpolation {
    let text: String
    private(set) var isProblem = false

    init(stringLiteral text: String) { self.text = text }

    static func problem(_ text: String) -> StatusLine {
        var line = StatusLine(stringLiteral: text)
        line.isProblem = true
        return line
    }

    var isEmpty: Bool { text.isEmpty }
    var color: Color { isProblem ? .orange : CaptionTheme.Palette.inkSecondary }
}
