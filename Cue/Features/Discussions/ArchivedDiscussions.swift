import SwiftUI

struct DiscussionFeedback: ViewModifier {
    let inbox: Inbox
    @Binding var notices: [DiscussionChange]
    @Binding var deleting: Set<Location>?
    var headerHeight: CGFloat?
    var didDelete: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        Group {
            if let headerHeight {
                content.overlay(alignment: .top) {
                    notice.padding(.top, headerHeight)
                }
            } else {
                VStack(spacing: 0) {
                    notice
                    content
                }
            }
        }
        .alert(deleting?.count == 1 ? String(localized: "Delete this conversation from Cue?") : String(localized: "Delete these \(deleting?.count ?? 0) conversations from Cue?"),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { ids in
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Delete"), role: .destructive) {
                if let change = inbox.changeVisibility(of: ids, to: .removed) { notices.append(change) }
                didDelete()
            }
        } message: { ids in
            if ids.count == 1, let chat = inbox.conversations.first(where: { ids.contains($0.id) }) {
                Text(String(localized: "“\(inbox.title(for: chat))” will be removed from Cue. The agents’ local history will be kept."))
            } else {
                Text(String(localized: "The selected conversations will be removed from Cue. The agents’ local history will be kept."))
            }
        }
    }

    private var notice: some View {
        ZStack {
            if let change = notices.last {
                DiscussionToast(change: change) { undo in
                    guard notices.last?.id == change.id else { return }
                    if undo { inbox.undo(change) }
                    notices.removeLast()
                }
                .id(change.id)
                .padding(.horizontal, 8)
                .padding(.top, headerHeight == nil ? 0 : 8)
                .padding(.bottom, 8)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .clipped()
        .animation(reduceMotion ? .easeOut(duration: 0.1) :
                   (notices.isEmpty ? .easeIn(duration: 0.16) : .easeOut(duration: 0.2)), value: notices.last?.id)
    }
}

private struct DiscussionToast: View {
    let change: DiscussionChange
    let finish: (Bool) -> Void
    @State private var hovered = false
    private enum Action { case undo, close }
    @FocusState private var focused: Action?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var message: String {
        let count = change.original.count
        switch change.destination {
        case .active:
            return count == 1 ? String(localized: "Conversation restored")
                : String(localized: "\(count) conversations restored")
        case .archived:
            return count == 1 ? String(localized: "Conversation archived")
                : String(localized: "\(count) conversations archived")
        case .removed:
            return count == 1 ? String(localized: "Conversation deleted")
                : String(localized: "\(count) conversations deleted")
        }
    }

    var body: some View {
        let paused = hovered || focused != nil || voiceOver
        HStack(spacing: 10) {
            TablerIcon("circle-check", size: 16).foregroundStyle(ReviewColor.green)
            Text(message).foregroundStyle(ReviewColor.text)
            Button(String(localized: "Cancel")) { finish(true) }
                .buttonStyle(.link).foregroundStyle(ReviewColor.saffron).focused($focused, equals: .undo)
            Button { finish(false) } label: { TablerIcon("x", size: 13).padding(4) }
                .buttonStyle(.borderless).focused($focused, equals: .close)
                .accessibilityLabel(String(localized: "Dismiss notification")).help(String(localized: "Dismiss notification"))
        }
        .font(.callout).padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 9)
        .cuePanel().shadow(color: .black.opacity(0.13), radius: 5, y: 2)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement(String(localized: "\(message). Undo available.")).post() }
        .task(id: paused) {
            guard !paused else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            finish(false)
        }
    }
}

struct ArchivedDiscussions: View {
    let inbox: Inbox
    @Environment(\.dismiss) private var dismiss
    @State private var notices: [DiscussionChange] = []
    @State private var deleting: Set<Location>?

    var body: some View {
        let archived = inbox.conversations.filter { inbox.isArchived($0.id) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Archived Conversations")).font(.title2.bold())
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            archiveList(archived)
                .modifier(DiscussionFeedback(inbox: inbox, notices: $notices, deleting: $deleting))
        }
        .padding(20).frame(minWidth: 450, minHeight: 330)
        .foregroundStyle(ReviewColor.text).background(Color("DiscussionSurface"))
    }

    @ViewBuilder private func archiveList(_ archived: [Conversation]) -> some View {
        if archived.isEmpty {
            ContentUnavailableView { Label(String(localized: "No Archived Conversations"), tabler: "archive", size: 24) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(archived) { chat in
                        let title = inbox.title(for: chat)
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title).lineLimit(2)
                                Text(inbox.project(for: chat.id)?.name ?? String(localized: "No project"))
                                    .font(.caption).foregroundStyle(ReviewColor.muted)
                            }
                            Spacer()
                            Button(String(localized: "Restore")) {
                                if let change = inbox.changeVisibility(of: [chat.id], to: .active) { notices.append(change) }
                            }.accessibilityLabel(String(localized: "Restore \(title)"))
                            Button { deleting = [chat.id] } label: { TablerIcon("trash", size: 15).padding(4) }
                                .buttonStyle(.borderless).accessibilityLabel(String(localized: "Delete \(title)")).help(String(localized: "Delete"))
                        }.padding(10)
                        ReviewColor.rule
                    }
                }
            }
        }
    }
}

struct ArchivedNotificationView: View {
    let inbox: Inbox
    let target: NotificationDestination
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(String(localized: "Archived conversation · Read only"), tabler: "archive").font(.headline)
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            if let chat = inbox.conversations.first(where: { $0.id == target.location }),
               inbox.isArchived(chat.id), let project = inbox.project(for: chat.id) {
                Text(inbox.title(for: chat)).font(.title2.bold()).padding()
                Transcript(conversation: chat, project: project, mailbox: inbox.mailbox, inbox: inbox, archive: target) { _ in }
                    .id(target.id)
            } else {
                Text(String(localized: "This conversation is unavailable in Cue.")).padding()
            }
        }.frame(minWidth: 480, idealWidth: 680, minHeight: 360, idealHeight: 520)
    }
}
