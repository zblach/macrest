// Locates an app's on-screen windows for `screencapture -l` (used by scripts/screenshots.sh).
//   windows id <owner>        its largest window (the main window)
//   windows popover <owner>   its smallest other window (an open popover)
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count == 3, ["id", "popover"].contains(args[1]) else {
    FileHandle.standardError.write("usage: windows id|popover <owner>\n".data(using: .utf8)!); exit(2)
}
func area(_ w: [String: Any]) -> CGFloat {
    let r = CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary) ?? .zero
    return r.width * r.height
}
let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
// Layers 0–23 are app windows and popovers; 25 is the menu bar extra. Skip slivers (shadows, tracking windows).
let mine = info.filter {
    $0[kCGWindowOwnerName as String] as? String == args[2] && ($0[kCGWindowLayer as String] as? Int ?? 0) < 24 && area($0) > 10_000
}.sorted { area($0) > area($1) }
let pick = args[1] == "id" ? mine.first : (mine.count > 1 ? mine.last : nil)
guard let w = pick else { FileHandle.standardError.write("no \(args[1]) window for \(args[2])\n".data(using: .utf8)!); exit(1) }
print(w[kCGWindowNumber as String] as! Int)
