import Foundation

extension Plan {
    /// Valid plan IDs are safe in file names, file names and restic tags.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Why this copy of the app shouldn't own the background item, or nil if it's installed: a translocated copy (a
    /// random read-only mount that vanishes) or a build directory would leave schedules pointing at nothing.
    public static func installProblem(bundlePath: String,
                                      home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String? {
        if bundlePath.contains("/AppTranslocation/") {
            return "macOS is running a temporary copy of macrest (App Translocation), so scheduling is inactive. Move macrest.app to Applications and open it from there."
        }
        let h = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(h + "/Applications/") else {
            return "macrest is running from \(bundlePath), outside Applications, so scheduling is inactive. Move it to Applications and open it from there."
        }
        return nil
    }

}
