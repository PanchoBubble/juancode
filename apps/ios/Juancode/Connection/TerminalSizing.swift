/// SwiftTerm queues size notifications. Only the current, laid-out grid may resize the PTY.
enum TerminalSizing {
    static func accepts(cols: Int, rows: Int, currentCols: Int, currentRows: Int,
                        hasLayout: Bool, following: Bool) -> Bool {
        hasLayout && !following && cols > 0 && rows > 0
            && cols == currentCols && rows == currentRows
    }
}
