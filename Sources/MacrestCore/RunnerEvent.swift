import Foundation

public enum AccessIssue: String, Codable { case fullDisk, folders }

public enum RunnerEvent: Codable {
    case phase(BackupPhase)
    case finding(HeadsUp.Item)
    case repository(RepositoryTest.Result)
    case failure(String, AccessIssue?)
    case ready

    public var line: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    public static func decode(_ line: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(line.utf8))
    }
}
