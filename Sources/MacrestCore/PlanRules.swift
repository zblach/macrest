import Foundation

extension Plan {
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
