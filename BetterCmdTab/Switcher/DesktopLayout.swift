import AppKit

struct DesktopLayout {
    struct Space {
        let id: UInt64
        let isDesktop: Bool
    }

    let display: CGDirectDisplayID
    let spaces: [Space]
    let current: Int

    static func resolve(_ displays: [[String: Any]], active: UInt64, displayID: (String) -> CGDirectDisplayID?) -> Self? {
        for entry in displays {
            guard let list = entry["Spaces"] as? [[String: Any]],
                  let identifier = entry["Display Identifier"] as? String else { continue }
            let spaces = list.compactMap { item -> Space? in
                guard let id = PrivateAPI.spaceId(item), id != 0 else { return nil }
                return Space(id: id, isDesktop: item["type"] as? Int == 0)
            }
            guard let current = spaces.firstIndex(where: { $0.id == active }),
                  let display = displayID(identifier) else { continue }
            return Self(display: display, spaces: spaces, current: current)
        }
        return nil
    }

    static func arrowStep(keyCode: Int) -> Int? {
        switch keyCode {
        case 123, 126: -1
        case 124, 125: 1
        default: nil
        }
    }

    func step(_ index: Int, by delta: Int) -> Int {
        (index + delta % spaces.count + spaces.count) % spaces.count
    }
}

struct DesktopWindows {
    var order: [CGWindowID] = []
    var frames: [CGWindowID: CGRect] = [:]
    var membership: [CGWindowID: Set<UInt64>] = [:]

    static func read(_ ids: [CGWindowID]) -> Self {
        var result = Self(membership: PrivateAPI.desktopMembership(ids))
        let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID, result.membership[id] != nil,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { continue }
            result.order.append(id)
            result.frames[id] = rect
        }
        result.order += ids.filter { result.frames[$0] == nil }
        return result
    }

    func windows(on space: UInt64) -> [CGWindowID] {
        order.filter { membership[$0]?.contains(space) == true }
    }
}
