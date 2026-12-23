import SwiftUI

// the look shared with screenbook, daybook and obsidian chat: one purple, one grey for every
// neutral control, a raised sidebar on a plain window, and almost no motion

enum Theme {
    static let accent = Color(light: 0x4b44c8, dark: 0x8a84ff)
    // behind white text. deeper than the accent in dark mode, where white on it is hard to read
    static let accentFill = Color(light: 0x4b44c8, dark: 0x5f58d6)
    static let accentSoft = accent.opacity(0.16)
    static let sidebarSelection = Color.primary.opacity(0.08)
    // the raised sidebar panel, a step lighter than the window around it
    static let panel = Color(light: 0xffffff, dark: 0x3a3d42)
    static let panelEdge = Color(light: 0x000000, dark: 0xffffff).opacity(0.10)
    // the grey of tracks, fields, pills and cards
    static let track = Color.primary.opacity(0.07)
    static let trackHover = Color.primary.opacity(0.14)
}

extension Color {
    // a color that follows the system's light or dark appearance
    init(light: UInt32, dark: UInt32) {
        func ns(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        }
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light)
        })
    }
}

// rows

extension EnvironmentValues {
    // true inside a list row drawn selected, so its text can switch to white on the purple box
    @Entry var rowSelected = false
}

// a row's second line: grey, or a softer white on the selected row
struct RowSecondary: ViewModifier {
    @Environment(\.rowSelected) private var selected

    func body(content: Content) -> some View {
        content.foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
    }
}

extension View {
    func rowSecondary() -> some View { modifier(RowSecondary()) }

    // the purple rounded box behind a selected row
    func rowBox(_ on: Bool) -> some View {
        environment(\.rowSelected, on)
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(on ? Theme.accentFill : .clear))
            .contentShape(Rectangle())
    }

    // a grey rounded card
    func card(padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.track))
    }
}

// a scrolling column of selectable rows, 10 points from each edge like the search field above it.
// used instead of a list, whose selection takes the system's accent rather than this app's and
// whose margins push rows further in. rows go in as RowStackRow. arrows move the selection, and
// with a set of ids for the selection cmd and shift pick more than one
struct RowStack<Content: View>: View {
    // every selectable row, in the order shown
    let ids: [String]
    @Binding var selection: Set<String>
    var multiple = true
    @ViewBuilder var content: Content
    // where a shift-click or shift-arrow extends from, and the end it has reached
    @State private var anchor: String?
    @State private var head: String?
    @FocusState private var focused: Bool

    init(ids: [String], selection: Binding<Set<String>>, @ViewBuilder content: () -> Content) {
        self.ids = ids
        _selection = selection
        self.content = content()
    }

    // one row at a time
    init(ids: [String], selection: Binding<String?>, @ViewBuilder content: () -> Content) {
        self.ids = ids
        _selection = Binding(get: { Set([selection.wrappedValue].compactMap { $0 }) },
                             set: { selection.wrappedValue = $0.first })
        multiple = false
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) { content }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }
            .environment(\.rowStack, RowStackActions(selection: selection, click: click))
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                move(press.key == .downArrow ? 1 : -1, extend: press.modifiers.contains(.shift), proxy)
            }
            .onCommand(#selector(NSResponder.selectAll(_:)), perform: multiple ? { selection = Set(ids) } : nil)
        }
    }

    private func click(_ id: String) {
        focused = true
        let flags = NSEvent.modifierFlags
        if multiple, flags.contains(.command) {
            selection.formSymmetricDifference([id])
            anchor = id
            head = id
        } else if multiple, flags.contains(.shift), let from = start {
            extend(from: from, to: id)
        } else {
            select(id)
        }
    }

    // where extending starts: the last row clicked, or the one selected some other way
    private var start: String? {
        if let anchor, ids.contains(anchor), selection.contains(anchor) { return anchor }
        return ids.first { selection.contains($0) }
    }

    private func select(_ id: String) {
        selection = [id]
        anchor = id
        head = id
    }

    private func extend(from: String, to: String) {
        guard let a = ids.firstIndex(of: from), let b = ids.firstIndex(of: to) else { return }
        selection = Set(ids[min(a, b)...max(a, b)])
        anchor = from
        head = to
    }

    private func move(_ step: Int, extend extending: Bool, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !ids.isEmpty else { return .ignored }
        let current = head.flatMap { selection.contains($0) ? $0 : nil } ?? start
        let i = current.flatMap { ids.firstIndex(of: $0) } ?? (step > 0 ? -1 : ids.count)
        let id = ids[min(ids.count - 1, max(0, i + step))]
        if multiple, extending, let from = start { extend(from: from, to: id) } else { select(id) }
        proxy.scrollTo(id)
        return .handled
    }
}

private struct RowStackActions {
    var selection: Set<String> = []
    var click: (String) -> Void = { _ in }
}

private extension EnvironmentValues {
    @Entry var rowStack = RowStackActions()
}

// a row in a RowStack, which selects on click
struct RowStackRow<Content: View>: View {
    let id: String
    @ViewBuilder var content: Content
    @Environment(\.rowStack) private var stack

    var body: some View {
        let on = stack.selection.contains(id)
        // a button rather than a tap gesture, which drops a quick second click
        Button { stack.click(id) } label: { content.rowBox(on) }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            .id(id)
    }
}

// a small heading between groups of rows, or over a block on a page
struct GroupHeader: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }
}

// over a list column: its name, a line under it, and its buttons at the trailing edge. the text
// lines up with the rows' text below: the stack's 10 point margin plus a row's 10 point inset.
// raised level with the window's buttons, its own go in the toolbar, since macos takes clicks on
// anything else up there as dragging the window
struct ListHeader<Trailing: View>: View {
    let title: String
    var subtitle = ""
    @ViewBuilder var trailing: Trailing
    @Environment(\.raisedHeader) private var raised

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if !raised { trailing }
        }
        .toolbar {
            if raised, Trailing.self != EmptyView.self {
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 8) { trailing }
                        // ends level with the search field below
                        .padding(.leading, 3)
                        .padding(.trailing, 2)
                }
                .bare()
            }
        }
        .frame(minHeight: 34)
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .padding(.top, 2)
        .padding(.bottom, 6)
    }
}

extension EnvironmentValues {
    // true where a list's header is up level with the window's buttons
    @Entry var raisedHeader = false
}

extension ListHeader where Trailing == EmptyView {
    init(title: String, subtitle: String = "") {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

// the top of a page: its title, a line under it, and its actions at the trailing edge
struct PageHeader<Trailing: View>: View {
    let title: String
    var subtitle = ""
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 22, weight: .bold)).lineLimit(2).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
    }
}

extension PageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String = "") {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

// tabs

struct TabItem<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    var count: Int?
    var help: String?
    var id: Value { value }
}

// tabs filling the width in a grey track, the selected one filled purple. the padding tightens
// to keep the counts when there's little room, and below that the counts are left out
struct TabStrip<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [TabItem<Value>]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip(compact: false, padding: 12)
            strip(compact: false, padding: 7)
            strip(compact: true, padding: 7)
        }
        .accessibilityElement(children: .contain)
    }

    private func strip(compact: Bool, padding: CGFloat) -> some View {
        HStack(spacing: 2) {
            ForEach(items) { tab($0, compact: compact, padding: padding) }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.track))
    }

    private func tab(_ item: TabItem<Value>, compact: Bool, padding: CGFloat) -> some View {
        let on = selection == item.value
        return Button { selection = item.value } label: {
            HStack(spacing: 5) {
                Text(item.label).font(.system(size: 12, weight: on ? .semibold : .regular))
                if let count = item.count, !compact {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(on ? Color.white : Color.primary.opacity(0.8))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .frame(minWidth: 16)
                        .background(Capsule().fill(on ? Color.white.opacity(0.25) : Color.primary.opacity(0.12)))
                }
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, padding)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Theme.accentFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.help ?? "")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// fields and buttons

extension View {
    // the grey box of a text field, with a purple edge while typing in place of the focus ring.
    // goes on a plain style text field, the height of a TabStrip
    func fieldBox(focused: Bool) -> some View {
        font(.system(size: 12))
            .tint(Theme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.track))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Theme.accent.opacity(focused ? 0.6 : 0), lineWidth: 1.5))
    }
}

// the one main action on a page
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(enabled ? Theme.accentFill : Theme.track))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}

// every other action with words. a destructive role turns the words red
struct PillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(hovering && enabled ? Theme.trackHover : Theme.track))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
}

// the face of a small icon button: a rounded square, grey or filled with a color
struct SquircleIcon: View {
    let systemImage: String
    var fill: Color?
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(fill == nil || !enabled ? Color.primary : Color.white)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(enabled ? fill ?? (hovering ? Theme.trackHover : Theme.track) : Theme.track))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

struct SquircleButton: View {
    let systemImage: String
    let help: String
    var fill: Color?
    let action: () -> Void

    init(_ systemImage: String, help: String, fill: Color? = nil, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.help = help
        self.fill = fill
        self.action = action
    }

    var body: some View {
        Button(action: action) { SquircleIcon(systemImage: systemImage, fill: fill) }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(help)
    }
}

struct SquircleMenu<Content: View>: View {
    let systemImage: String
    let help: String
    var fill: Color?
    @ViewBuilder var content: Content

    init(_ systemImage: String, help: String, fill: Color? = nil, @ViewBuilder content: () -> Content) {
        self.systemImage = systemImage
        self.help = help
        self.fill = fill
        self.content = content()
    }

    var body: some View {
        Menu { content } label: { SquircleIcon(systemImage: systemImage, fill: fill) }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(help)
            .accessibilityLabel(help)
    }
}

extension ToolbarContent {
    // without the glass capsule macos draws behind toolbar items, for a squircle or a TabStrip
    func bare() -> some ToolbarContent { sharedBackgroundVisibility(.hidden) }
}

// small pieces

// small colored text in a capsule, white on a selected row
struct Pill: View {
    let text: String
    var tint: Color = .secondary
    @Environment(\.rowSelected) private var selected

    init(_ text: String, tint: Color = .secondary) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(selected ? Color.white : tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(selected ? Color.white.opacity(0.2) : tint.opacity(0.15)))
            .fixedSize()
    }
}

// a tinted box with something to know, and buttons for it
struct Notice<Actions: View>: View {
    let text: String
    let systemImage: String
    var tint: Color = .orange
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            actions
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.12)))
    }
}

extension Notice where Actions == EmptyView {
    init(_ text: String, systemImage: String, tint: Color = .orange) {
        self.init(text: text, systemImage: systemImage, tint: tint) { EmptyView() }
    }
}
