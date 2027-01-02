enum ScrollSceneID: String, CaseIterable {
    case cmdTab
    case iShotManual
    case dockGrid
    case iPhoneMirroring

    var preferenceKey: String { "scenes.\(rawValue)" }
}

struct ScrollSceneSettings: Equatable {
    private var disabled: Set<ScrollSceneID> = []

    subscript(id: ScrollSceneID) -> Bool {
        get { !disabled.contains(id) }
        set {
            if newValue { disabled.remove(id) }
            else { disabled.insert(id) }
        }
    }
}
