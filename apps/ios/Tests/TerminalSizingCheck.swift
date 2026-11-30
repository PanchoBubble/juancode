@main
struct TerminalSizingCheck {
    static func main() {
        assert(TerminalSizing.accepts(cols: 60, rows: 40, currentCols: 60, currentRows: 40,
                                      hasLayout: true, following: false))
        // A queued desktop-size notification must not overwrite the settled phone size.
        assert(!TerminalSizing.accepts(cols: 180, rows: 50, currentCols: 60, currentRows: 40,
                                       hasLayout: true, following: false))
        // Initial font setup and foreign-grid layout must never become phone resize requests.
        assert(!TerminalSizing.accepts(cols: 80, rows: 24, currentCols: 80, currentRows: 24,
                                       hasLayout: false, following: false))
        assert(!TerminalSizing.accepts(cols: 180, rows: 50, currentCols: 180, currentRows: 50,
                                       hasLayout: true, following: true))
        assert(!TerminalSizing.accepts(cols: 0, rows: 0, currentCols: 0, currentRows: 0,
                                       hasLayout: true, following: false))
        print("Terminal sizing checks passed")
    }
}
