import SwiftUI

// in the switcher's order, the note first
enum Tab: String, CaseIterable {
    case note = "Note"
    case transcript = "Transcript"
    case speakers = "Speakers"
}

struct MeetingView: View {
    @Environment(Store.self) private var store
    let meetingId: String
    @State private var detail: MeetingDetail?
    @State private var tab: Tab?
    @State private var error: String?

    var body: some View {
        if store.meeting(meetingId)?.sourceType == "obsidian" {
            ImportedView(meetingId: meetingId)
        } else {
            processed
        }
    }

    private var processed: some View {
        Group {
            if let detail, let tab {
                switch tab {
                case .speakers: SpeakersView(detail: detail, about: about, tab: tabBinding) { self.detail = $0 }
                case .transcript: TranscriptView(meetingId: meetingId, about: about, tab: tabBinding)
                case .note: NoteView(meetingId: meetingId, about: about, tab: tabBinding)
                }
            } else if let error {
                LoadFailed(title: "Couldn't Load This Meeting", error: error) { await load() }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .task(id: store.revision) { await load() }
        .onChange(of: store.focusTime) { if store.focusTime != nil { tab = .transcript } }
        .onChange(of: store.showTab) {
            if let shown = store.showTab {
                tab = shown
                store.showTab = nil
            }
        }
        .onDisappear { Player.shared.stop() }
    }

    private var tabBinding: Binding<Tab> { Binding(get: { tab ?? .note }, set: { tab = $0 }) }

    // the line over the title
    private var about: String {
        guard let detail else { return "" }
        var parts = [detail.date, detail.minutes.map { "\(Int($0.rounded())) min" },
                     count(Double(detail.speakers.count), "speaker")].compactMap { $0 }
        if detail.split == true, let owner = detail.owner { parts.append("\(owner) on their own channel") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do {
            let loaded: MeetingDetail = try await API.get(API.meeting(meetingId))
            detail = loaded
            error = nil
            // open where the meeting is in its workflow, as the inbox does
            if tab == nil {
                // the note, unless speakers still need naming
                tab = store.showTab ?? (store.focusTime != nil ? .transcript : loaded.status != "done" ? .speakers : .note)
                store.showTab = nil
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

// in place of a spinner when a load fails, with a way to try it again
struct LoadFailed: View {
    let title: String
    let error: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(error)
        } actions: {
            Button("Try Again") { Task { await retry() } }
                .buttonStyle(.pill)
        }
    }
}

// speakers

enum Decision: Equatable {
    case name(String, enroll: Bool)
    case skip
    case same(String)
}

// the top of the meeting's page: when it was and its title, which stay put while the rest of the
// page scrolls under them. each tab draws it, so the note's side pane can sit beside all of it
struct MeetingTitle: View {
    @Environment(Store.self) private var store
    let meetingId: String
    let about: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(about)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(store.meeting(meetingId)?.name ?? meetingId)
                .font(.system(size: 28, weight: .bold))
                // a long title in a narrow pane gets smaller before it's cut off
                .minimumScaleFactor(0.7)
                .lineLimit(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .modifier(NoteColumn(scrolls: false))
    }
}

// the note, transcript and speakers switcher with the shown tab's own actions, at the top of
// what scrolls
struct MeetingBar<Actions: View>: View {
    @Binding var tab: Tab
    @ViewBuilder var actions: Actions

    // under the title, with what the title leaves below itself
    static var top: CGFloat { 14 }

    var body: some View {
        // one line when there's room, else the actions go over the tabs, and in the narrowest
        // pane the main action is only its icon
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                tabs.frame(width: 260)
                Spacer(minLength: 0)
                HStack(spacing: 6) { actions }.labelStyle(.titleOnly)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) { actions }.labelStyle(.titleOnly)
                tabs
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) { actions }.labelStyle(.iconOnly)
                tabs
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }

    private var tabs: some View {
        TabStrip(selection: $tab, items: Tab.allCases.map { TabItem(value: $0, label: $0.rawValue) })
    }
}

struct SpeakersView: View {
    @Environment(Store.self) private var store
    let detail: MeetingDetail
    let about: String
    @Binding var tab: Tab
    let updated: (MeetingDetail) -> Void
    @State private var decisions: [String: Decision] = [:]
    @State private var expanded: Set<String> = []
    @State private var people: [String] = []
    @State private var saving = false
    // the speaker whose name is being typed
    @FocusState private var naming: String?

    var body: some View {
        let unresolved = detail.speakers.filter { !$0.resolved }
        let resolved = detail.speakers.filter(\.resolved)
        VStack(spacing: 0) {
            MeetingTitle(meetingId: detail.meetingId, about: about)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    MeetingBar(tab: $tab) {
                        Button(saving ? "Saving…" : "Save Names") { Task { await apply() } }
                            .buttonStyle(.primary)
                            .disabled(decisions.isEmpty || saving)
                            .keyboardShortcut(.return, modifiers: .command)
                            .help("Name the speakers and update the transcript")
                    }
                    if unresolved.isEmpty {
                        Label("Every speaker is named. Nothing to review.", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        GroupHeader("Needs a Name")
                        ForEach(unresolved) { card($0) }
                    }
                    if !resolved.isEmpty {
                        GroupHeader("Identified").padding(.top, 10)
                        ForEach(resolved) { card($0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(NoteColumn(scrolls: true, top: MeetingBar<EmptyView>.top))
        }
        .task {
            let found: [Person] = (try? await API.get(["api", "people"])) ?? []
            people = found.map(\.name).sorted()
        }
    }

    @ViewBuilder
    private func card(_ spk: Speaker) -> some View {
        let open = !spk.resolved || expanded.contains(spk.speaker)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(spk.label).font(.headline)
                    Text("\(status(spk)) · \(Int((spk.minutes ?? 0).rounded())) min")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if spk.resolved {
                    Button(open ? "Done" : "Wrong?") {
                        if open { expanded.remove(spk.speaker) } else { expanded.insert(spk.speaker) }
                    }
                    .buttonStyle(.pill)
                }
            }
            if open { editor(spk) }
            if let d = decisions[spk.speaker] {
                Label(describe(d, for: spk.speaker), systemImage: "arrow.turn.down.right")
                    .font(.callout)
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    @ViewBuilder
    private func editor(_ spk: Speaker) -> some View {
        let player = Player.shared
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(spk.clips.enumerated()), id: \.offset) { i, clip in
                let key = "\(spk.speaker)-\(i)"
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button {
                        Task { await player.toggle(key, meeting: detail.meetingId, speaker: spk.speaker, start: clip.start, end: clip.end) }
                    } label: {
                        Label(player.playing == key ? "Stop" : "Play",
                              systemImage: player.playing == key ? "stop.fill" : "play.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 14, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(player.playing == key ? "Stop playing" : "Play this clip")
                    Text(timestamp(clip.start))
                        .monospacedDigit()
                        .frame(minWidth: 40, alignment: .leading)
                        .foregroundStyle(.secondary)
                    Text(clip.text?.isEmpty == false ? clip.text! : "no words")
                        .italic(clip.text?.isEmpty != false)
                        .lineLimit(2)
                }
            }
        }

        let suggestions = spk.suggestions.filter { $0.score > 0.3 }
        if !suggestions.isEmpty {
            // wraps onto more lines in a narrow pane
            FlowLayout(spacing: 6, trailing: false) {
                ForEach(suggestions, id: \.name) { s in
                    let chosen = decisions[spk.speaker] == .name(s.name, enroll: enroll(spk))
                    Button {
                        decisions[spk.speaker] = chosen ? nil : .name(s.name, enroll: enroll(spk))
                    } label: {
                        Text("\(s.name)  \(Text(percent(s.score)).foregroundStyle(chosen ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)))")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(chosen ? Color.white : Color.primary)
                            .padding(.horizontal, 11)
                            .frame(height: 28)
                            .background(Capsule().fill(chosen ? Theme.accentFill : Theme.track))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
        }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { nameFields(spk) }
            VStack(alignment: .leading, spacing: 8) { nameFields(spk) }
        }

        // one line when there's room, else one under another
        ViewThatFits(in: .horizontal) {
            HStack { otherChoices(spk) }
            VStack(alignment: .leading, spacing: 8) { otherChoices(spk) }
        }
    }

    @ViewBuilder
    private func nameFields(_ spk: Speaker) -> some View {
        TextField("Search people or type a new name", text: nameBinding(spk))
            .textFieldStyle(.plain)
            .focused($naming, equals: spk.speaker)
            .textInputSuggestions {
                let typed = typedName(spk)
                if typed.count > 1 {
                    ForEach(people.filter { $0.localizedCaseInsensitiveContains(typed) && $0 != typed }.prefix(8), id: \.self) {
                        Text($0).textInputCompletion($0)
                    }
                }
            }
            .fieldBox(focused: naming == spk.speaker)
            // a set ideal width, so typing never changes which layout fits
            .frame(minWidth: 0, idealWidth: 300, maxWidth: 300)
        Toggle("Add voice to profile", isOn: enrollBinding(spk))
            .disabled(typedName(spk).isEmpty)
            .fixedSize()
    }

    @ViewBuilder
    private func otherChoices(_ spk: Speaker) -> some View {
        let others = detail.speakers.filter { $0.speaker != spk.speaker && !$0.isMic }
        if !spk.isMic && !others.isEmpty {
            Picker("Same person as", selection: sameBinding(spk)) {
                Text("Choose").tag(String?.none)
                ForEach(others) { Text($0.label).tag(Optional($0.speaker)) }
            }
            .fixedSize()
        }
        Button(decisions[spk.speaker] == .skip ? "Will Stay Unnamed" : "Leave Unnamed") {
            decisions[spk.speaker] = decisions[spk.speaker] == .skip ? nil : .skip
        }
        .buttonStyle(.pill)
        if decisions[spk.speaker] != nil {
            Button("Undo") { decisions[spk.speaker] = nil }
                .buttonStyle(.pill)
        }
    }

    // bindings onto the decisions

    private func typedName(_ spk: Speaker) -> String {
        if case .name(let name, _) = decisions[spk.speaker] { return name }
        return ""
    }

    private func enroll(_ spk: Speaker) -> Bool {
        if case .name(_, let enroll) = decisions[spk.speaker] { return enroll }
        return true
    }

    private func nameBinding(_ spk: Speaker) -> Binding<String> {
        Binding(get: { typedName(spk) }, set: { name in
            decisions[spk.speaker] = name.isEmpty ? nil : .name(name, enroll: enroll(spk))
        })
    }

    private func enrollBinding(_ spk: Speaker) -> Binding<Bool> {
        Binding(get: { enroll(spk) }, set: { on in
            if case .name(let name, _) = decisions[spk.speaker] { decisions[spk.speaker] = .name(name, enroll: on) }
        })
    }

    private func sameBinding(_ spk: Speaker) -> Binding<String?> {
        Binding(get: {
            if case .same(let target) = decisions[spk.speaker] { return target }
            return nil
        }, set: { target in
            decisions[spk.speaker] = target.map { .same($0) }
        })
    }

    // the name a speaker will have once saved
    private func finalName(_ spk: Speaker) -> String? {
        switch decisions[spk.speaker] {
        case .name(let name, _): return name.trimmingCharacters(in: .whitespaces)
        case .skip, .same: return nil
        case nil: return spk.resolved ? spk.name : nil
        }
    }

    // a speaker given the name of another speaker in this meeting is merged into it, since that
    // means diarization split one person in two. the one already named keeps the voice, or
    // else the one who spoke longest. returns {source: target}
    private func splitMerges() -> [String: String] {
        let named = detail.speakers.filter { !$0.isMic && finalName($0) != nil }
        var targets: [String: String] = [:]
        for group in Dictionary(grouping: named, by: { finalName($0)!.lowercased() }).values where group.count > 1 {
            let chosen = group.filter { if case .name = decisions[$0.speaker] { true } else { false } }
            guard !chosen.isEmpty else { continue }
            let target = group.first { decisions[$0.speaker] == nil }
                ?? group.max { ($0.minutes ?? 0) < ($1.minutes ?? 0) }!
            for spk in chosen where spk.speaker != target.speaker { targets[spk.speaker] = target.speaker }
        }
        return targets
    }

    private func status(_ spk: Speaker) -> String {
        switch spk.status {
        case "mic": return "your mic channel"
        case "matched": return "matched \(percent(spk.score ?? 0))"
        case "confirmed": return "confirmed"
        case "skipped": return "left unnamed"
        default:
            if let best = spk.bestName { return "unknown, closest \(best) \(percent(spk.bestScore ?? 0))" }
            return "unknown"
        }
    }

    private func describe(_ d: Decision, for speaker: String) -> String {
        switch d {
        case .skip: return "Will be left unnamed"
        case .same(let target):
            return "Will be merged into \(detail.speakers.first { $0.speaker == target }?.label ?? target)"
        case .name(let name, let enroll):
            if let target = splitMerges()[speaker] {
                let label = detail.speakers.first { $0.speaker == target }?.label ?? target
                return "Will be merged into \(label), the same person\(enroll ? ", with the voice added to their profile" : "")"
            }
            let known = people.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            return "Will be named \(name)\(known ? "" : " (new person)")\(enroll ? "" : ", voice not added to profile")"
        }
    }

    private func apply() async {
        var body = ApplyRequest()
        let splits = splitMerges()
        for (speaker, d) in decisions {
            if let target = splits[speaker] {
                body.merges.append([speaker, target])
                continue
            }
            switch d {
            case .name(let name, let enroll):
                body.names[speaker] = name.trimmingCharacters(in: .whitespaces)
                if !enroll { body.noEnroll.append(speaker) }
            case .skip:
                body.skip.append(speaker)
            case .same(let target):
                if decisions[target] == .same(speaker) {
                    return store.show("Two speakers are each marked as the same as the other, keep only one")
                }
                body.merges.append([speaker, target])
            }
        }
        // the speaker a split joins takes the voice into the profile when any part of it asked
        for target in Set(splits.values) {
            let parts = splits.filter { $0.value == target }.map(\.key) + [target]
            let wanted = parts.contains { if case .name(_, true) = decisions[$0] { true } else { false } }
            guard let name = finalName(detail.speakers.first { $0.speaker == target }!) else { continue }
            if wanted {
                body.names[target] = name
                body.noEnroll.removeAll { $0 == target }
            }
        }
        // merge chains resolve in order, so a speaker merged into one that is itself merged goes first
        let sources = Set(body.merges.map { $0[0] })
        body.merges.sort { sources.contains($0[1]) && !sources.contains($1[1]) }
        saving = true
        defer { saving = false }
        Player.shared.stop()
        await store.run {
            let result: MeetingDetail = try await API.post(API.meeting(detail.meetingId, "apply"), body)
            decisions = [:]
            expanded = []
            updated(result)
            store.show(result.status == "done" ? "Saved. The transcript is updated." : "Saved. Some speakers still need a name.")
            await store.refresh()
        }
    }
}

// transcript

struct TranscriptView: View {
    @Environment(Store.self) private var store
    let meetingId: String
    let about: String
    @Binding var tab: Tab
    @State private var transcript: Transcript?
    @State private var loadError: String?
    @State private var filter = ""
    @FocusState private var filterFocused: Bool
    @FocusState private var replacementFocused: Bool
    // too narrow for the names to have a column of their own
    @State private var narrow = false
    @State private var highlighted: Double?
    // counts each cmd+f, which scrolls back up to the filter
    @State private var finds = 0
    @AppStorage(Prefs.noteFont) private var font = NoteFont.system
    @AppStorage(Prefs.noteRoomy) private var roomy = false
    // replacing fixes the filter's word throughout the meeting
    @State private var replacing = false
    @State private var replacement = ""
    @State private var addToVocabulary = true
    @State private var working = false

    // the filter as a whole word, any case, with any spaces or hyphens between its words,
    // as the server matches it
    private var wordPattern: NSRegularExpression? {
        let parts = filter.split { $0.isWhitespace || $0 == "-" }.map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !parts.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: "(?<!\\w)" + parts.joined(separator: "[\\s-]*") + "(?!\\w)",
                                        options: .caseInsensitive)
    }

    private var replaceCount: Int {
        guard let pattern = wordPattern else { return 0 }
        return (transcript?.turns ?? []).reduce(0) { total, turn in
            total + pattern.numberOfMatches(in: turn.text, range: NSRange(turn.text.startIndex..., in: turn.text))
        }
    }

    private var turns: [Turn] {
        let all = transcript?.turns ?? []
        guard !filter.isEmpty else { return all }
        return all.filter { $0.text.localizedCaseInsensitiveContains(filter) || ($0.name ?? "").localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(spacing: 0) {
            MeetingTitle(meetingId: meetingId, about: about)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: Bool.self) { $0.size.width < 520 } action: { narrow = $0 }
        }
        // cmd+f, which the meeting list's search field handles, finds in here instead
        .onAppear { store.findInTranscript = (meetingId, { finds += 1 }) }
        // the next meeting's transcript can appear before this one goes
        .onDisappear { if store.findInTranscript?.meetingId == meetingId { store.findInTranscript = nil } }
        .task(id: store.revision) { await load() }
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    bar.id(Self.barId)
                    filterBar.padding(.bottom, 12)
                    if transcript == nil || turns.isEmpty {
                        placeholder.frame(maxWidth: .infinity, minHeight: 260)
                    } else {
                        LazyVStack(alignment: .leading, spacing: roomy ? 8 : 2) {
                            ForEach(turns) { row($0) }
                        }
                    }
                }
            }
            .modifier(NoteColumn(scrolls: true, top: MeetingBar<EmptyView>.top))
            .onChange(of: transcript?.turns.count) { focus(proxy) }
            .onChange(of: store.focusTime) { focus(proxy) }
            .onChange(of: finds) {
                proxy.scrollTo(Self.barId, anchor: .top)
                filterFocused = true
            }
        }
    }

    private static let barId = "bar"

    private var bar: some View {
        MeetingBar(tab: $tab) {
            SquircleButton("doc.on.doc", help: "Copy the transcript as markdown") {
                if let transcript { store.copy(transcript.markdown, "transcript") }
            }
            .disabled(transcript == nil)
            SquircleButton("folder", help: "Show the transcript file in Finder") {
                Task { await store.reveal(meetingId) }
            }
        }
    }

    // in place of the turns when there are none to show
    @ViewBuilder private var placeholder: some View {
        if transcript == nil {
            if let loadError {
                LoadFailed(title: "Couldn't Load the Transcript", error: loadError) { await load() }
            } else {
                ProgressView()
            }
        } else if filter.isEmpty {
            ContentUnavailableView("No Speech Found", systemImage: "waveform.slash")
        } else {
            ContentUnavailableView.search(text: filter)
        }
    }

    private func row(_ turn: Turn) -> some View {
        // the name over the words in a narrow pane, else beside them
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            speaker(turn)
            Text(turn.text)
                .font(.system(size: 13, design: font.design))
                .textSelection(.enabled)
                .lineSpacing(roomy ? 7 : 3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(highlighted == turn.id ? Theme.accentSoft : .clear))
        // the box reaches past the column, so the words line up with the title
        .padding(.horizontal, -10)
        .id(turn.id)
    }

    private func speaker(_ turn: Turn) -> some View {
        let player = Player.shared
        let key = "turn-\(turn.start)"
        let layout = narrow ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
        return layout {
            Text(turn.name ?? turn.speaker)
                .fontWeight(.semibold)
                .foregroundStyle(color(turn.speaker))
            Button {
                Task { await player.toggle(key, meeting: meetingId, speaker: turn.speaker, start: turn.start, end: turn.end) }
            } label: {
                Label(timestamp(turn.start), systemImage: player.playing == key ? "stop.fill" : "play.fill")
                    .monospacedDigit()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Play this turn")
        }
        .frame(width: narrow ? nil : 140, alignment: .leading)
    }

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(.secondary)
                    TextField(replacing ? "Find" : "Filter the transcript", text: $filter)
                        .textFieldStyle(.plain)
                        .focused($filterFocused)
                    if !filter.isEmpty {
                        Text(replacing ? "\(replaceCount) to replace" : "\(turns.count) of \(transcript?.turns.count ?? 0)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize()
                    }
                }
                .fieldBox(focused: filterFocused)
                SquircleButton("character.cursor.ibeam",
                               help: replacing ? "Hide Replace" : "Fix a misheard word or name throughout this meeting",
                               fill: replacing ? Theme.accentFill : nil) { replacing.toggle() }
                    .accessibilityLabel("Replace")
                    .accessibilityAddTraits(replacing ? .isSelected : [])
            }
            if replacing {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.down.right")
                        .foregroundStyle(.secondary)
                    TextField("Replace with", text: $replacement)
                        .textFieldStyle(.plain)
                        .focused($replacementFocused)
                        .onSubmit { Task { await replaceAll() } }
                }
                .fieldBox(focused: replacementFocused)
                HStack {
                    Toggle("Add to Vocabulary", isOn: $addToVocabulary)
                        .toggleStyle(.checkbox)
                        .help("Also fix it in later recordings, by adding it to the vocabulary")
                    Spacer(minLength: 0)
                    Button("Replace All") { Task { await replaceAll() } }
                        .buttonStyle(.pill)
                        .disabled(!canReplace)
                        .help("Replace every whole-word match in the transcript and the note")
                }
            }
        }
    }

    // a failed reload keeps the transcript already showing
    private func load() async {
        do {
            transcript = try await API.get(API.meeting(meetingId, "transcript"))
            loadError = nil
        } catch {
            // a load cut short by a newer one isn't a failure
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private var canReplace: Bool {
        let find = filter.trimmingCharacters(in: .whitespaces)
        let new = replacement.trimmingCharacters(in: .whitespaces)
        return !working && !find.isEmpty && !new.isEmpty && find != new
    }

    private func replaceAll() async {
        guard canReplace else { return }
        working = true
        let find = filter.trimmingCharacters(in: .whitespaces)
        let new = replacement.trimmingCharacters(in: .whitespaces)
        if await store.replace(meetingId, find: find, with: new, vocabulary: addToVocabulary) {
            // show where the new word went
            filter = new
            replacement = ""
        }
        working = false
    }

    // a link to a moment opens on the turn it falls in
    private func focus(_ proxy: ScrollViewProxy) {
        guard let time = store.focusTime, let turns = transcript?.turns, !turns.isEmpty else { return }
        let turn = turns.last { $0.start <= time + 0.5 } ?? turns[0]
        filter = ""
        highlighted = turn.id
        store.focusTime = nil
        Task {
            // let the list lay out before scrolling
            try? await Task.sleep(for: .milliseconds(100))
            withAnimation { proxy.scrollTo(turn.id, anchor: .center) }
        }
    }

    // a steady color per speaker, so a conversation reads at a glance
    private func color(_ speaker: String) -> Color {
        let colors: [Color] = [Theme.accent, .orange, .teal, .pink, .brown, .mint, .cyan]
        if speaker == "MIC" { return .green }
        // hashValue changes between launches, so sum the characters instead
        return colors[speaker.unicodeScalars.reduce(0) { $0 + Int($1.value) } % colors.count]
    }
}

// helpers

func timestamp(_ seconds: Double) -> String {
    let s = Int(seconds)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

func percent(_ score: Double) -> String { "\(Int((score * 100).rounded()))%" }
