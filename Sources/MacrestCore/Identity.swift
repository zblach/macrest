import Foundation

/// Single source of truth for the app's reverse-DNS identity.
/// scripts/build-app.sh writes the same value into Info.plist; keep them in sync.
public enum Identity {
    public static let bundleID = "io.github.zblach.macrest"
}
