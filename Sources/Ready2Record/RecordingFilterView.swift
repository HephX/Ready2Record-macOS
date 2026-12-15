import SwiftUI

private extension RecordingFilter {
    static func timeLabel(_ seconds: Int) -> String {
        if seconds < 60 { return L("\(seconds) Sek.", "\(seconds) sec") }
        if seconds.isMultiple(of: 60) { return L("\(seconds / 60) Min.", "\(seconds / 60) min") }
        return formatTime(Double(seconds))
    }

    var durationLabel: String {
        if minimumSeconds == Self.overTwentyMinutes { return L("Über 20 Min.", "Over 20 min") }
        switch (minimumSeconds, maximumSeconds) {
        case let (a?, b?) where a == b: return Self.timeLabel(a)
        case let (a?, b?): return "\(formatTime(Double(a)))–\(formatTime(Double(b)))"
        case let (a?, nil): return L("Ab ", "From ") + Self.timeLabel(a)
        case let (nil, b?): return L("Bis ", "Up to ") + Self.timeLabel(b)
        default: return L("Beliebig", "Any length")
        }
    }
}

struct RecordingFilterSummary: View {
    @Binding var filter: RecordingFilter
    let count: Int
    let locale: Locale

    var body: some View {
        HStack(spacing: 5) {
            if let day = filter.days.first {
                let label = filter.days.count == 1
                    ? day.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
                    : L("\(filter.days.count) Tage", "\(filter.days.count) days")
                chip(label, icon: "calendar", help: L("Datumsfilter entfernen", "Remove date filter")) {
                    filter.days.removeAll()
                }
            }
            if filter.hasDuration {
                chip(filter.durationLabel, icon: "clock", help: L("Dauerfilter entfernen", "Remove duration filter")) {
                    filter.clearDuration()
                }
            }
            Spacer(minLength: 0)
            Text(L("\(count) Treffer", count == 1 ? "1 result" : "\(count) results"))
                .foregroundStyle(.secondary).fixedSize()
        }
        .font(.caption)
    }

    private func chip(_ title: String, icon: String, help: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).lineLimit(1)
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.13), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("\(title) · \(help)")
        .accessibilityLabel("\(title), \(help)")
    }
}

struct RecordingFilterPopover: View {
    @Environment(\.dismiss) private var dismiss
    let locale: Locale
    @Binding var filter: RecordingFilter
    @StateObject private var draft: Box<Draft>
    private let calendar = Calendar.current
    private let candidates: [RecordingItem]
    private let availableDays: Set<Date>

    private struct Draft {
        var filter: RecordingFilter
        var month: Date

        init(_ filter: RecordingFilter) {
            self.filter = filter
            let initial = filter.days.max() ?? Date()
            month = Calendar.current.dateInterval(of: .month, for: initial)?.start ?? initial
        }
    }

    init(filter: Binding<RecordingFilter>, locale: Locale, candidates: [RecordingItem]) {
        _filter = filter
        self.locale = locale
        _draft = StateObject(wrappedValue: Box(Draft(filter.wrappedValue)))
        self.candidates = candidates
        let calendar = Calendar.current
        availableDays = Set(candidates.map { calendar.startOfDay(for: $0.date) })
    }

    var body: some View {
        let value = draft.value.filter
        let count = candidates.lazy.filter { value.matches($0, calendar: calendar) }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Aufnahmen filtern", "Filter recordings")).font(.headline)
                Spacer()
                Text(L("\(count) Treffer", count == 1 ? "1 result" : "\(count) results"))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Divider()
            monthHeader
            calendarGrid
            HStack {
                if value.days.isEmpty {
                    Text(L("Einen oder mehrere Tage wählen", "Select one or more days")).foregroundStyle(.secondary)
                } else {
                    let n = value.days.count
                    Text(n == 1 ? L("1 Tag gewählt", "1 day selected") : L("\(n) Tage gewählt", "\(n) days selected"))
                    Button(L("Alle Tage", "All days")) { draft.value.filter.days.removeAll() }.buttonStyle(.link)
                }
                Spacer()
                Button(L("Heute", "Today")) {
                    let today = calendar.startOfDay(for: Date())
                    draft.value.month = calendar.dateInterval(of: .month, for: today)?.start ?? today
                    draft.value.filter.days.insert(today)
                }
            }
            .font(.callout)
            Divider()
            DurationRangeSlider(filter: $draft.value.filter)
            Divider()
            HStack {
                Button(L("Zurücksetzen", "Reset")) {
                    filter = RecordingFilter()
                    dismiss()
                }
                Spacer()
                Button(L("Abbrechen")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Anwenden", "Apply")) {
                    filter = draft.value.filter
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 314)
        .padding(16)
    }

    private var monthHeader: some View {
        HStack {
            monthButton(-1, title: L("Vorheriger Monat", "Previous month"))
            Spacer()
            Text(draft.value.month.formatted(.dateTime.month(.wide).year().locale(locale)))
                .font(.body.weight(.semibold))
            Spacer()
            monthButton(1, title: L("Nächster Monat", "Next month"))
        }
    }

    private func monthButton(_ delta: Int, title: String) -> some View {
        Button {
            if let date = calendar.date(byAdding: .month, value: delta, to: draft.value.month) {
                draft.value.month = date
            }
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right").frame(width: 18)
        }
        .accessibilityLabel(title).help(title)
    }

    private var calendarGrid: some View {
        let month = draft.value.month
        let offset = (calendar.component(.weekday, from: month) - calendar.firstWeekday + 7) % 7
        let days = calendar.range(of: .day, in: .month, for: month)?.count ?? 0
        let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 7)
        return LazyVGrid(columns: columns, spacing: 3) {
            ForEach(0..<7, id: \.self) { i in
                if let date = calendar.date(byAdding: .day, value: i - offset, to: month) {
                    Text(date.formatted(.dateTime.weekday(.short).locale(locale)))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            ForEach(0..<42, id: \.self) { slot in
                if (offset..<(offset + days)).contains(slot),
                   let date = calendar.date(byAdding: .day, value: slot - offset, to: month) {
                    dayButton(calendar.startOfDay(for: date))
                } else {
                    Color.clear.frame(height: 32)
                }
            }
        }
    }

    private func dayButton(_ day: Date) -> some View {
        let selected = draft.value.filter.days.contains(day)
        let available = availableDays.contains(day)
        let today = calendar.isDateInToday(day)
        let label = day.formatted(.dateTime.weekday(.wide).day().month(.wide).year().locale(locale))
        return Button {
            if selected { draft.value.filter.days.remove(day) } else { draft.value.filter.days.insert(day) }
        } label: {
            Text(String(calendar.component(.day, from: day)))
                .font(.body.weight(selected || available ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : available ? Color.primary : Color.secondary)
                .frame(width: 32, height: 32)
                .background(selected ? Color.accentColor : Color.clear, in: Circle())
                .overlay {
                    if today && !selected { Circle().strokeBorder(Color.accentColor, lineWidth: 1) }
                }
                .overlay(alignment: .bottom) {
                    if available {
                        Circle().fill(selected ? Color.white : Color.accentColor).frame(width: 4, height: 4).padding(.bottom, 3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(available ? label + L(" · Mit Aufnahmen", " · Has recordings") : label)
    }
}

private struct DurationRangeSlider: View {
    typealias Handle = RecordingFilter.Handle
    @Binding var filter: RecordingFilter
    @FocusState private var focused: Handle?
    @StateObject private var drag = Box<Drag?>(nil)
    private let steps = RecordingFilter.durationSteps

    private struct Drag {
        let handle: Handle
        let offset: CGFloat
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(L("Gesprächsdauer", "Duration")).fontWeight(.semibold)
                Spacer()
                Text(filter.durationLabel).monospacedDigit()
                    .foregroundStyle(filter.hasDuration ? Color.accentColor : Color.secondary)
                if filter.hasDuration {
                    Button { filter.clearDuration() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(L("Dauerfilter entfernen", "Remove duration filter"))
                        .help(L("Dauerfilter entfernen", "Remove duration filter"))
                }
            }
            GeometryReader { proxy in
                track(width: proxy.size.width)
            }
            .frame(height: 48)
        }
    }

    private func track(width: CGFloat) -> some View {
        let inset: CGFloat = 23
        let length = max(1, width - 2 * inset)
        let spacing = length / CGFloat(steps.count - 1)
        let low = inset + CGFloat(filter.step(for: .lower)) * spacing
        let high = inset + CGFloat(filter.step(for: .upper)) * spacing
        // Keep both handles reachable even when they point to the same step.
        let spread = max(0, (20 - (high - low)) / 2)
        return ZStack(alignment: .topLeading) {
            Capsule().fill(.quaternary)
                .frame(width: length, height: 5).offset(x: inset, y: 13)
            Capsule().fill(Color.accentColor)
                .frame(width: high - low + 2 * spread, height: 5).offset(x: low - spread, y: 13)
            ForEach([10, 120, 300, 600, RecordingFilter.overTwentyMinutes], id: \.self) { seconds in
                if let index = steps.firstIndex(of: seconds) {
                    let label = seconds == RecordingFilter.overTwentyMinutes
                        ? L("20+ Min.", "20+ min") : RecordingFilter.timeLabel(seconds)
                    VStack(spacing: 3) {
                        Rectangle().frame(width: 1, height: 4)
                        Text(label).font(.caption).fixedSize()
                    }
                    .foregroundStyle(.secondary)
                    .position(x: inset + CGFloat(index) * spacing, y: 36)
                    .accessibilityHidden(true)
                }
            }
            thumb(.lower).position(x: low - spread, y: 15.5)
            thumb(.upper).position(x: high + spread, y: 15.5)
        }
        .frame(width: width, height: 48, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { event in
                if drag.value == nil {
                    let x = event.startLocation.x
                    let lower = x < (low + high) / 2
                    let handle: Handle = lower ? .lower : .upper
                    let onThumb = abs(x - (lower ? low - spread : high + spread)) <= 10
                    drag.value = Drag(handle: handle, offset: onThumb ? x - (lower ? low : high) : 0)
                    focused = handle
                }
                guard let drag = drag.value else { return }
                let position = (event.location.x - drag.offset - inset) / spacing
                move(drag.handle, to: Int(position.rounded()))
            }
            .onEnded { _ in drag.value = nil })
    }

    private func move(_ handle: Handle, to index: Int) {
        var updated = filter
        updated.move(handle, to: index)
        if updated != filter { filter = updated }
    }

    private func thumb(_ handle: Handle) -> some View {
        let label = handle == .lower ? L("Mindestdauer", "Minimum duration") : L("Höchstdauer", "Maximum duration")
        let seconds = steps[filter.step(for: handle)]
        let value = seconds == RecordingFilter.overTwentyMinutes
            ? (handle == .lower ? L("Über 20 Min.", "Over 20 min") : L("Unbegrenzt", "No limit"))
            : RecordingFilter.timeLabel(seconds)
        return Circle().fill(.white)
            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            .frame(width: 18, height: 18)
            .focusable()
            .focused($focused, equals: handle)
            .onMoveCommand { direction in
                switch direction {
                case .left, .down: move(handle, to: filter.step(for: handle) - 1)
                case .right, .up: move(handle, to: filter.step(for: handle) + 1)
                default: break
                }
            }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { Double(filter.step(for: handle)) },
                                      set: { move(handle, to: Int($0.rounded())) }),
                       in: 0...Double(steps.count - 1), step: 1)
                    .accessibilityLabel(label)
                    .accessibilityValue(value)
            }
            .help("\(label) · \(value)")
    }
}
