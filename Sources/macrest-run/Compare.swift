import AppKit
import Security
import MacrestCore

/// This private verb accepts only the sibling GUI, never a terminal or an arbitrary executable.
private func launchedByApp() -> Bool {
    let pid = getppid()
    let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("macrest")
    guard let url = NSRunningApplication(processIdentifier: pid)?.executableURL,
          url.resolvingSymlinksInPath() == sibling?.resolvingSymlinksInPath() else { return false }
    var parent: SecCode?
    var runner: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &parent) == errSecSuccess,
          SecCodeCopySelf([], &runner) == errSecSuccess, let parent, let runner,
          SecCodeCheckValidity(parent, [], nil) == errSecSuccess else { return false }
    func signing(_ code: SecCode) -> NSDictionary? {
        var info: CFDictionary?
        var signed: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &signed) == errSecSuccess, let signed,
              SecCodeCopySigningInformation(signed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return info as NSDictionary?
    }
    guard let app = signing(parent), let own = signing(runner),
          app[kSecCodeInfoIdentifier] as? String == Identity.bundleID else { return false }
    if let leaf = (own[kSecCodeInfoCertificates] as? [SecCertificate])?.first {
        guard let other = (app[kSecCodeInfoCertificates] as? [SecCertificate])?.first else { return false }
        return CFEqual(leaf, other)
    }
    // Ad-hoc developer builds have no stable signing identity or inherited release grants.
    return app[kSecCodeInfoCertificates] == nil && own[kSecCodeInfoCertificates] == nil
}

func runComparison() async throws {
    guard launchedByApp() else { throw CocoaError(.fileReadNoPermission) }
    History.readOnly = true
    let request = try JSONDecoder().decode(ComparisonRequest.self, from: FileHandle.standardInput.readDataToEndOfFile())
    let output = try await request.perform(config: ConfigStore.load())
    FileHandle.standardOutput.write(output)
}
