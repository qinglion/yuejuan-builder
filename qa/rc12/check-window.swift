import Foundation
import CoreGraphics

// Only return presence of a regular window for the process under test.
let pid = Int(CommandLine.arguments[1])!
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
for window in windows {
    guard window[kCGWindowOwnerPID as String] as? Int == pid,
          window[kCGWindowLayer as String] as? Int == 0,
          let rect = window[kCGWindowBounds as String] as? [String:Any],
          let w = rect["Width"] as? Double, let h = rect["Height"] as? Double,
          w >= 320, h >= 200 else { continue }
    print(Int(w),Int(h))
    exit(0)
}
exit(1)
