import CoreGraphics

/// Height budget for the Usage summary facet. The popup facet is a fixed 304 pt viewport, so
/// the chart plot gives way to the secondary lines and the "top sessions" block: rows are added
/// only as far as they fit, the plot absorbs what is left (44...85 pt). Pure, so the arithmetic
/// is checked in `tools/verify-models.swift` for 1-4 providers and every line combination.
/// The constants are measured from snapshots (point heights of each block incl. its spacing).
enum UsageFacetLayout {
    static let facetHeight: CGFloat = 304
    static let maxPlot: CGFloat = 85
    static let minPlot: CGFloat = 44
    static let maxSessionRows = 3

    // Block heights (pt), measured.
    static let selector: CGFloat = 37
    static let headline: CGFloat = 55
    static let moneyOneLine: CGFloat = 24
    static let moneyTwoLines: CGFloat = 34
    static let chartLabels: CGFloat = 24
    static let chips: CGFloat = 44
    static let sessionRow: CGFloat = 20
    static let sessionsLink: CGFloat = 20

    struct Plan: Equatable {
        let plotHeight: CGFloat
        let sessionRows: Int
        let showSessionsLink: Bool
    }

    /// Height of the provider legend/bars block: one provider is a one-line legend, n >= 2 are bars.
    static func providerBlock(_ count: Int) -> CGFloat {
        count <= 0 ? 0 : count == 1 ? 24 : CGFloat(count) * 29 + 1
    }

    /// `moneyLines`: 0 none, 1 one line (dollars + comparison share it), 2 stacked.
    /// `sessionsAvailable`: sessions in the period; `showSessions` false when the user hid them.
    static func plan(providerCount: Int, moneyLines: Int, sessionsAvailable: Int,
                     showSessions: Bool, showChart: Bool = true) -> Plan {
        let money: CGFloat = moneyLines == 0 ? 0 : moneyLines == 1 ? moneyOneLine : moneyTwoLines
        let fixed = selector + headline + money + providerBlock(providerCount)
            + (showChart ? chartLabels : 0) + chips
        let free = facetHeight - fixed
        let floor = showChart ? minPlot : 0
        guard showSessions, sessionsAvailable > 0 else {
            return Plan(plotHeight: min(maxPlot, max(minPlot, free)), sessionRows: 0, showSessionsLink: false)
        }
        // Reserve the chart floor and the link; fill rows with what remains.
        let roomForRows = free - floor - sessionsLink
        let rows = roomForRows <= 0 ? 0
            : min(maxSessionRows, sessionsAvailable, Int((roomForRows / sessionRow).rounded(.down)))
        let link = free - floor >= sessionsLink
        let used = CGFloat(rows) * sessionRow + (link ? sessionsLink : 0)
        return Plan(plotHeight: min(maxPlot, max(minPlot, free - used)), sessionRows: rows, showSessionsLink: link)
    }

    /// Dollar text and comparison share one line when their combined length fits ~394 pt of 11 pt text.
    static func moneyLines(dollarChars: Int, compareChars: Int) -> Int {
        if dollarChars == 0 && compareChars == 0 { return 0 }
        if dollarChars == 0 || compareChars == 0 { return 1 }
        return dollarChars + compareChars + 3 <= 62 ? 1 : 2
    }
}
