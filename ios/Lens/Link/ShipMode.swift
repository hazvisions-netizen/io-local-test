/// The test of ship mode in Maintenance: whether its button can be pressed, and if not, why.
enum ShipMode {
    /// After an earlier test both displays stayed dark. The firmware now starts them again by
    /// itself. True again once a log from glasses started on the charger shows them on at the first try.
    static let mayTest = false
    static let whyNot = "Switched off, because after this test the displays stayed dark. It comes back once the glasses' log confirms a clean start on the charger, with the displays on at the first try."
}
