import SwiftUI

enum RequestAgentState {
    case waiting, running, question, published, interrupted, publicationFailed

    var label: String {
        switch self {
        case .waiting: String(localized: "Waiting")
        case .running: String(localized: "In progress")
        case .question: String(localized: "Reply needed")
        case .published: String(localized: "Reply published")
        case .interrupted: String(localized: "Interrupted")
        case .publicationFailed: String(localized: "Publication failed")
        }
    }
}

struct RequestAgentProgress: Identifiable, Equatable {
    let agent: Agent
    let state: RequestAgentState
    // Identifies the invocation across mailbox and activity refreshes.
    let started: Double?
    let lastPrerequisite: Agent?
    var id: Agent { agent }
}

private struct GlyphAnchors: PreferenceKey {
    static var defaultValue: [Agent: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Agent: Anchor<CGRect>], nextValue: () -> [Agent: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct AgentStatusStrip: View {
    let agents: [RequestAgentProgress]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visibleSince = Date.now
    @State private var transfer: Transfer?

    private struct Transfer: Equatable {
        let from, to: Agent
        let date: Date
    }

    private var labels: some View {
        ForEach(agents) { item in
            HStack(spacing: 5) {
                AgentIcon(item.agent, size: 15)
                Text(item.agent.rawValue).font(.callout.weight(.medium))
                    .foregroundStyle(item.state == .waiting || item.state == .published ? ReviewColor.muted : ReviewColor.text)
                AgentStatusGlyph(state: item.state)
                    .anchorPreference(key: GlyphAnchors.self, value: .bounds) { [item.agent: $0] }
            }.fixedSize().accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.agent.rawValue), \(item.state.label)")
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 22) { labels }
            VStack(alignment: .leading, spacing: 5) { labels }
        }
        .overlayPreferenceValue(GlyphAnchors.self) { anchors in
            if !reduceMotion, let transfer, let from = anchors[transfer.from], let to = anchors[transfer.to] {
                GeometryReader { proxy in
                    let a = proxy[from], b = proxy[to]
                    if abs(a.midY - b.midY) < 3 {
                        TimelineView(.animation) { frame in
                            let phase = min(1, max(0, frame.date.timeIntervalSince(transfer.date) / 0.54))
                            let head = 1 - pow(1 - phase, 2)
                            let tail = phase * phase
                            let x1 = a.midX + (b.midX - a.midX) * tail
                            let x2 = a.midX + (b.midX - a.midX) * head
                            Capsule().fill(LinearGradient(colors: [.clear, ReviewColor.saffron],
                                                          startPoint: x2 >= x1 ? .leading : .trailing,
                                                          endPoint: x2 >= x1 ? .trailing : .leading))
                                .frame(width: abs(x2 - x1), height: 1.5)
                                .position(x: (x1 + x2) / 2, y: a.maxY + 2)
                                .opacity(sin(.pi * phase))
                        }
                    }
                }.accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .onAppear { visibleSince = .now }
        .onChange(of: agents) { old, new in
            guard !reduceMotion else { transfer = nil; return }
            for item in new where item.state == .running {
                guard let previous = old.first(where: { $0.agent == item.agent }),
                      let source = item.lastPrerequisite,
                      previous.state != .running || previous.lastPrerequisite != source || previous.started != item.started,
                      let start = item.started, start >= visibleSince.timeIntervalSince1970 else { continue }
                transfer = Transfer(from: source, to: item.agent, date: .now)
                break
            }
        }
        .task(id: transfer) {
            guard transfer != nil else { return }
            do { try await Task.sleep(for: .milliseconds(540)); transfer = nil } catch {}
        }
    }
}

private struct AgentStatusGlyph: View {
    let state: RequestAgentState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var size = 16.0
    @State private var changed: Date?

    var body: some View {
        Group {
            if state == .running && !reduceMotion {
                TimelineView(.animation) { frame in
                    let seconds = frame.date.timeIntervalSinceReferenceDate
                    let angle = seconds.truncatingRemainder(dividingBy: 1.32) / 1.32
                    let length = 0.54 - 0.20 * cos(2 * .pi * seconds / 1.76)
                    ring(length: length, degrees: 360 * angle)
                }
            } else if let changed, !reduceMotion {
                TimelineView(.animation) { frame in
                    glyph(age: max(0, frame.date.timeIntervalSince(changed)))
                }
            } else {
                glyph(age: 1)
            }
        }.frame(width: size, height: size)
            .onChange(of: state) { _, value in
                changed = reduceMotion || value == .running || value == .waiting ? nil : .now
            }
            .task(id: changed) {
                guard changed != nil else { return }
                do { try await Task.sleep(for: .milliseconds(340)); changed = nil } catch {}
            }
            .accessibilityHidden(true)
    }

    private func ring(length: CGFloat, degrees: Double) -> some View {
        ZStack {
            Circle().stroke(ReviewColor.muted.opacity(0.24), lineWidth: 1.2)
            Circle().trim(from: 0, to: length).stroke(ReviewColor.saffron, style: .init(lineWidth: 1.35, lineCap: .round))
                .rotationEffect(.degrees(degrees - 90))
        }.padding(size / 9)
    }

    @ViewBuilder private func glyph(age: Double) -> some View {
        switch state {
        case .running: ring(length: 0.56, degrees: 0)
        case .published:
            let seal = min(1, age / 0.26)
            let ink = min(1, max(0, (age - 0.07) / 0.26))
            ZStack {
                Circle().trim(from: 0, to: 0.55 + 0.45 * seal)
                    .stroke(ReviewColor.green.opacity(0.74), style: .init(lineWidth: 1.2, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(size / 9)
                Path { p in
                    p.move(to: CGPoint(x: size * 0.35, y: size * 0.50))
                    p.addLine(to: CGPoint(x: size * 0.46, y: size * 0.61))
                    p.addLine(to: CGPoint(x: size * 0.67, y: size * 0.39))
                }.trim(from: 0, to: ink).stroke(ReviewColor.green, style: .init(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
            }
        case .waiting: TablerIcon("clock", size: size).foregroundStyle(ReviewColor.muted)
        case .interrupted, .publicationFailed, .question:
            let progress = min(1, age / 0.22)
            TablerIcon(state == .question ? "messages" : "alert-circle", size: size)
                .foregroundStyle(state == .question ? ReviewColor.saffron : Color.red)
                .scaleEffect(0.88 + 0.12 * progress).opacity(0.45 + 0.55 * progress)
        }
    }
}
