/// What the Lock Screen shows: the first that needs you, boxed, then the other rows, three of them, or one beside the
/// box, and how many are left out. iOS cuts a Live Activity at 160 pt, and the box with two rows passed it (Lock Screen
/// shot, 2026-12-23). Plain Swift, so `apps/ios/check-lock-screen.swift` checks it without a simulator.
func lockScreen<Row>(_ agents: [Row], blocked: (Row) -> Bool) -> (asking: Row?, rows: [Row], more: Int) {
    var rest = agents
    let asking = rest.firstIndex(where: blocked).map { rest.remove(at: $0) }
    let rows = Array(rest.prefix(asking == nil ? 3 : 1))
    return (asking, rows, rest.count - rows.count)
}
