public enum SidebarQuietInbox {
    /// The inbox shows only requests a person can answer.
    public static func needsYou(_ incidents: [SidebarIncident]) -> [SidebarIncident] {
        incidents.filter { $0.kind == .needsYou }
    }
}
