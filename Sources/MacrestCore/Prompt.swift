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

    /// The tick's side: post the question for a slot (the app, if running, shows it). The answer comes back as a
    /// `prompt_answer` event, recorded through `macrest-run record`; the tick acts on it.
    public static func post(planID: String, name: String, slot: Date, minutes: Int) {
        DistributedNotificationCenter.default().postNotificationName(question, object: nil, userInfo: [
            "plan": planID, "name": name, "token": token(planID: planID, slot: slot), "minutes": minutes,
        ], deliverImmediately: true)
    }
    public static func token(planID: String, slot: Date) -> String { "\(planID)|\(Int(slot.timeIntervalSince1970))" }
    public static func parse(token: String) -> (planID: String, slot: Date)? {
        guard let bar = token.lastIndex(of: "|"), let t = Double(token[token.index(after: bar)...]) else { return nil }
        return (String(token[..<bar]), Date(timeIntervalSince1970: t))
    }
    /// The app's side: record the answer (the tick then runs, holds or skips the slot).
    public static func record(token: String, _ a: Answer) {
        guard let (plan, slot) = parse(token: token) else { return }
        History.append(events: [History.Event(at: Date(), planID: plan, repoKey: "", type: "prompt_answer",
                                              payload: "{\"slot\":\(slot.timeIntervalSince1970),\"answer\":\"\(a.rawValue)\"}")])
    }

}
