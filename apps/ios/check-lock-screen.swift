// Self-check of the Lock Screen's rows (no test target for the widget):
//   swiftc apps/ios/ZurafaAgents/LockScreenRows.swift apps/ios/check-lock-screen.swift -o /tmp/check-lock-screen && /tmp/check-lock-screen
@main enum Check {
    static func main() {
        // Rows as the Mac sorts them, prompts first: "b" blocked, "w" working.
        var s = lockScreen(["b1", "w1", "w2", "w3"], blocked: { $0.hasPrefix("b") })
        precondition(s.asking == "b1" && s.rows == ["w1"] && s.more == 2, "a prompt and one team row: the box and two rows passed 160 pt")
        s = lockScreen(["b1", "b2", "w1"], blocked: { $0.hasPrefix("b") })
        precondition(s.asking == "b1" && s.rows == ["b2"] && s.more == 1, "a second prompt is the row beside the box")
        s = lockScreen(["w1", "w2", "w3", "w4"], blocked: { $0.hasPrefix("b") })
        precondition(s.asking == nil && s.rows == ["w1", "w2", "w3"] && s.more == 1, "no prompt: three rows")
        s = lockScreen(["b1"], blocked: { $0.hasPrefix("b") })
        precondition(s.asking == "b1" && s.rows.isEmpty && s.more == 0)
        print("lock screen rows checked")
    }
}
