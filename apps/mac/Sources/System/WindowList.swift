import CoreGraphics
import Foundation

protocol WindowListing: Sendable {
    func onScreenWindows() -> [WindowInfo]
}

/// Lists the on-screen windows of the main display with CGWindowList.
/// It needs no permission. Window titles need Screen Recording.
struct CGWindowLister: WindowListing {
    func onScreenWindows() -> [WindowInfo] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let main = CGDisplayBounds(CGMainDisplayID())
        var out: [WindowInfo] = []
        for (order, d) in list.enumerated() {
            guard let number = d[kCGWindowNumber as String] as? UInt32,
                  let pid = d[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = d[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 0, bounds.height > 0, bounds.intersects(main),
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { continue }
            let title = d[kCGWindowName as String] as? String
            out.append(WindowInfo(
                id: number, ownerPID: pid, ownerName: d[kCGWindowOwnerName as String] as? String ?? "",
                title: title?.isEmpty == false ? title : nil, bounds: bounds,
                layer: d[kCGWindowLayer as String] as? Int ?? 0, order: order
            ))
        }
        return out
    }
}
