import Foundation

/// The pre-start question ("starts in 5 minutes: run now, postpone, skip"). The runner asks; the macrest app
/// presents it as a native notification and answers. Transport is a pair of distributed notifications matched by a
/// token. The runner never waits past the deadline: no answer, no app, or Focus all mean "run" (decision 20).
public enum PreStartPrompt {
    public enum Answer: String { case run, postpone, skip }
    public static let question = Notification.Name(Identity.bundleID + ".prompt")
    public static let answer = Notification.Name(Identity.bundleID + ".prompt-answer")
    public static let category = Identity.bundleID + ".prestart"
    public static var lead: TimeInterval = 300
    public static var postponeBy: TimeInterval = 3600

    /// Runner side.
    @MainActor
    public static func ask(planID: String, timeout: TimeInterval = lead) async -> Answer {
        let token = UUID().uuidString
        let center = DistributedNotificationCenter.default()
        return await withCheckedContinuation { (cont: CheckedContinuation<Answer, Never>) in
            var observer: NSObjectProtocol?
            var done = false
            let finish = { (a: Answer) in
                guard !done else { return }
                done = true
                if let o = observer { center.removeObserver(o) }
                cont.resume(returning: a)
            }
            observer = center.addObserver(forName: answer, object: nil, queue: .main) { n in
                guard n.userInfo?["token"] as? String == token else { return }
                let a = (n.userInfo?["answer"] as? String).flatMap(Answer.init(rawValue:)) ?? .run
                MainActor.assumeIsolated { finish(a) }
            }
            center.postNotificationName(question, object: nil, userInfo: [
                "plan": planID, "token": token, "minutes": Int((timeout / 60).rounded()),
            ], deliverImmediately: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { finish(.run) } }
        }
    }

    /// Presenter side.
    public static func reply(token: String, _ a: Answer) {
        DistributedNotificationCenter.default().postNotificationName(
            answer, object: nil, userInfo: ["token": token, "answer": a.rawValue], deliverImmediately: true)
    }
}
