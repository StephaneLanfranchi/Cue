import SwiftUI

@MainActor @Observable final class ChatComposition {
    var drafts: [Location: AddressedDraft] = [:]
    var sending = Set<Location>()
    struct SendFailure {
        let submission: UUID
        let detail: String
    }
    var failures: [Location: SendFailure] = [:]
    var pins = Set(UserDefaults.standard.stringArray(forKey: "mail.pins") ?? []) {
        didSet { UserDefaults.standard.set(Array(pins), forKey: "mail.pins") }
    }

    private let draftKey = "cue.recentDrafts"

    init() {
        if let data = UserDefaults.standard.data(forKey: draftKey),
           let saved = try? PropertyListDecoder().decode([String: AddressedDraft].self, from: data) {
            for (key, var draft) in saved {
                for (agent, item) in draft.extensions where item.kind != "plugin" &&
                        !ComposerToken.tokens(in: draft.text).contains(where: { $0.matchesSkill(item.name) }) {
                    draft.attach(item, to: agent)
                }
                drafts[.recent(key)] = draft
            }
        }
    }

    func saveRecentDrafts(in inbox: Inbox) {
        var saved: [String: AddressedDraft] = [:]
        for (location, draft) in drafts {
            guard case .recent(let key) = location, !inbox.isRemoved(location),
                  !draft.messageBody.isEmpty || !(draft.references ?? []).isEmpty else { continue }
            saved[key] = draft
        }
        if let data = try? PropertyListEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: draftKey) }
    }
}
