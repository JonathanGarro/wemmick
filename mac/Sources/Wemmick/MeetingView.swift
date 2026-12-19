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
                case .speakers: SpeakersView(detail: detail, tab: tabBinding) { self.detail = $0 }
                case .transcript: TranscriptView(meetingId: meetingId, tab: tabBinding)
                case .note: NoteView(meetingId: meetingId, tab: tabBinding)
                }
            } else if let error {
                LoadFailed(title: "Couldn't Load This Meeting", error: error) { await load() }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(store.meeting(meetingId)?.name ?? meetingId)
        .navigationSubtitle(subtitle)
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

    private var subtitle: String {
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
        }
    }
}

// speakers

enum Decision: Equatable {
    case name(String, enroll: Bool)
    case skip
    case same(String)
}

// the speakers, transcript and note switcher. each tab puts it first in its own toolbar, then
// a flexible spacer, so it sits at the left of the meeting's pane and the tab's buttons at the right
struct TabPicker: View {
    @Binding var tab: Tab

    var body: some View {
        Picker("View", selection: $tab) {
            ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

struct SpeakersView: View {
    @Environment(Store.self) private var store
    let detail: MeetingDetail
    @Binding var tab: Tab
    let updated: (MeetingDetail) -> Void
    @State private var decisions: [String: Decision] = [:]
    @State private var expanded: Set<String> = []
    @State private var people: [String] = []
    @State private var saving = false

    var body: some View {
        let unresolved = detail.speakers.filter { !$0.resolved }
        let resolved = detail.speakers.filter(\.resolved)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if unresolved.isEmpty {
                    Label("Every speaker is named. Nothing to review.", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Needs a Name").font(.headline)
                    ForEach(unresolved) { card($0) }
                }
                if !resolved.isEmpty {
                    Text("Identified").font(.headline).padding(.top, 8)
                    ForEach(resolved) { card($0) }
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .toolbar {
            ToolbarItem { TabPicker(tab: $tab) }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                Button(saving ? "Saving…" : "Save Names") { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(decisions.isEmpty || saving)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Name the speakers and update the transcript")
            }
        }
        .task {
            let found: [Person] = (try? await API.get(["api", "people"])) ?? []
            people = found.map(\.name).sorted()
        }
    }

    @ViewBuilder
    private func card(_ spk: Speaker) -> some View {
        let open = !spk.resolved || expanded.contains(spk.speaker)
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(spk.label).font(.title3.weight(.semibold))
                    Text("\(status(spk)) · \(Int((spk.minutes ?? 0).rounded())) min")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if spk.resolved {
                        Button(open ? "Done" : "Wrong?") {
                            if open { expanded.remove(spk.speaker) } else { expanded.insert(spk.speaker) }
                        }
                        .buttonStyle(.link)
                    }
                }
                if open { editor(spk) }
                if let d = decisions[spk.speaker] {
                    Label(describe(d, for: spk.speaker), systemImage: "arrow.turn.down.right")
                        .font(.callout)
                        .foregroundStyle(store.accentColor)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
                            .frame(width: 14)
                    }
                    .buttonStyle(.borderless)
                    .help(player.playing == key ? "Stop playing" : "Play this clip")
                    Text(timestamp(clip.start))
                        .monospacedDigit()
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
                        Text("\(s.name)  \(Text(percent(s.score)).foregroundStyle(.secondary))")
                    }
                    .buttonStyle(.bordered)
                    .tint(chosen ? store.accentColor : nil)
                }
            }
        }

        HStack {
            TextField("Search people or type a new name", text: nameBinding(spk))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
                .textInputSuggestions {
                    let typed = typedName(spk)
                    if typed.count > 1 {
                        ForEach(people.filter { $0.localizedCaseInsensitiveContains(typed) && $0 != typed }.prefix(8), id: \.self) {
                            Text($0).textInputCompletion($0)
                        }
                    }
                }
            Toggle("Add voice to profile", isOn: enrollBinding(spk))
                .disabled(typedName(spk).isEmpty)
        }

        // one line when there's room, else one under another
        ViewThatFits(in: .horizontal) {
            HStack { otherChoices(spk) }
            VStack(alignment: .leading, spacing: 8) { otherChoices(spk) }
        }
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
        if decisions[spk.speaker] != nil {
            Button("Undo") { decisions[spk.speaker] = nil }
                .buttonStyle(.link)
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
    @Binding var tab: Tab
    @State private var transcript: Transcript?
    @State private var loadError: String?
    @State private var filter = ""
    @FocusState private var filterFocused: Bool
    @State private var highlighted: Double?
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
        let player = Player.shared
        ScrollViewReader { proxy in
        List(turns) { turn in
            let key = "turn-\(turn.start)"
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(turn.name ?? turn.speaker)
                        .fontWeight(.semibold)
                        .foregroundStyle(color(turn.speaker))
                    Button {
                        Task { await player.toggle(key, meeting: meetingId, speaker: turn.speaker, start: turn.start, end: turn.end) }
                    } label: {
                        Label(timestamp(turn.start), systemImage: player.playing == key ? "stop.fill" : "play.fill")
                            .monospacedDigit()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Play this turn")
                }
                .frame(width: 150, alignment: .leading)
                Text(turn.text)
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .listRowBackground(highlighted == turn.id ? store.accentColor.opacity(0.15) : nil)
        }
        .onChange(of: transcript?.turns.count) { focus(proxy) }
        .onChange(of: store.focusTime) { focus(proxy) }
        }
        .overlay {
            if transcript == nil {
                if let loadError {
                    LoadFailed(title: "Couldn't Load the Transcript", error: loadError) { await load() }
                } else {
                    ProgressView()
                }
            } else if turns.isEmpty {
                if filter.isEmpty {
                    ContentUnavailableView("No Speech Found", systemImage: "waveform.slash")
                } else {
                    ContentUnavailableView.search(text: filter)
                }
            }
        }
        .safeAreaInset(edge: .top) {
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(.secondary)
                    TextField(replacing ? "Find" : "Filter the transcript", text: $filter)
                        .textFieldStyle(.plain)
                        .focused($filterFocused)
                    if !filter.isEmpty {
                        Text(replacing ? "\(replaceCount) to replace" : "\(turns.count) of \(transcript?.turns.count ?? 0)")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .monospacedDigit()
                    }
                    Button { withAnimation { replacing.toggle() } } label: {
                        Label("Replace", systemImage: "character.cursor.ibeam")
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(replacing ? store.accentColor : .secondary)
                    .help(replacing ? "Hide Replace" : "Fix a misheard word or name throughout this meeting")
                }
                if replacing {
                    HStack {
                        Image(systemName: "arrow.turn.down.right")
                            .foregroundStyle(.secondary)
                        TextField("Replace with", text: $replacement)
                            .textFieldStyle(.plain)
                            .onSubmit { Task { await replaceAll() } }
                        Toggle("Add to Vocabulary", isOn: $addToVocabulary)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                            .help("Also fix it in later recordings, by adding it to the vocabulary")
                        Button("Replace All") { Task { await replaceAll() } }
                            .controlSize(.small)
                            .disabled(!canReplace)
                            .help("Replace every whole-word match in the transcript and the note")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
            // the same bar as over the note
            .overlay(alignment: .bottom) { Divider() }
        }
        // cmd+f, which the meeting list's search field handles, finds in here instead
        .focusedSceneValue(\.findInTranscript) { filterFocused = true }
        .toolbar {
            ToolbarItem { TabPicker(tab: $tab) }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                Button { if let transcript { store.copy(transcript.markdown, "transcript") } } label: {
                    Label("Copy Transcript", systemImage: "doc.on.doc")
                }
                .disabled(transcript == nil)
                .help("Copy the transcript as markdown")
            }
            ToolbarItem {
                Button { Task { await store.reveal(meetingId) } } label: { Label("Show in Finder", systemImage: "folder") }
                    .help("Show the transcript file in Finder")
            }
        }
        .task(id: store.revision) { await load() }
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
        let colors: [Color] = [.blue, .orange, .purple, .teal, .pink, .indigo, .brown, .mint]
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
