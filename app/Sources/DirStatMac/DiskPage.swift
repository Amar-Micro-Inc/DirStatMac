// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import Interface
import SwiftUI

/// Everything the Disk page shows, for one scan of the startup disk and one reading of macOS's figures.
struct DiskDetails {
    let space: StartupSpace
    let folders: Report.BlockedFolders
    let administrator: Bool, denied: Bool, stopped: Bool
    /// The two halves are read at different times, and the page says so.
    let scanned: Date?, read: Date?
    /// The attached disk images. Not read yet, or read without an answer from macOS, or the list.
    var images: DiskImages?? = nil

    struct Line: Identifiable {
        let id: Part
        let name: String, bytes: UInt64, source: String
    }

    /// The parts of the disk, each byte once. They add up to the disk's size. Nil when macOS's figures do not fit together.
    @MainActor var lines: [Line]? {
        guard let capacity = space.capacity, let free = space.free, let used = space.used, let files = space.files,
              let measured = space.measured, let difference = space.difference, free <= capacity, used <= capacity - free else { return nil }
        // The scan's own figure cannot stand here when it is more than there is room for. What shows is worked out, and says so.
        var lines = [difference < 0 ? Line(id: .files, name: "Files", bytes: files, source: "Left for files by macOS’s figures. The scan measured \(Format.size(measured)).")
                                    : Line(id: .files, name: "Files", bytes: measured, source: "Measured by the scan")]
        if space.held > 0 { lines.append(Line(id: .snapshots, name: "Snapshots", bytes: space.held, source: "Reported by macOS")) }
        if difference > 0 { lines.append(Line(id: .unaccounted, name: "Unaccounted Space", bytes: UInt64(difference), source: "What is left over")) }
        if capacity - free > used { lines.append(Line(id: .volumes, name: "Other Volumes", bytes: capacity - free - used, source: "Reported by macOS")) }
        lines.append(Line(id: .free, name: "Free Space", bytes: free, source: "Reported by macOS"))
        return lines
    }

    struct Step {
        let name: String, start: UInt64
        /// Nil for a figure macOS did not give, which is not the same as zero.
        let length: UInt64?
        let part: Part?
    }

    /// The subtraction as amounts on one scale, each as it was reported or measured. Nothing is clipped to fit.
    var steps: (total: UInt64, rows: [Step])? {
        guard let used = space.used, let measured = space.measured, let difference = space.difference, used > 0 else { return nil }
        let (end, overflow) = measured.addingReportingOverflow(space.held)
        guard !overflow else { return nil }
        return (max(used, end), [
            Step(name: "In use, says macOS", start: 0, length: used, part: nil),
            Step(name: "Files the scan measured", start: 0, length: measured, part: .files),
            Step(name: "Snapshots, says macOS", start: measured, length: space.snapshotsKnown ? space.held : nil, part: .snapshots),
            difference < 0 ? Step(name: "Scan exceeds use by", start: used, length: difference.magnitude, part: .unaccounted)
                           : Step(name: "Left over", start: end, length: UInt64(difference), part: .unaccounted),
        ])
    }

    /// What stands out about this disk, in a sentence or two. A sum that balances proves nothing about what was not read.
    @MainActor var insight: String {
        let difference = space.difference ?? 0
        var parts: [String] = []
        if space.held > 0 { parts.append("Snapshots hold \(Format.size(space.held)) that no current file uses.") }
        if difference > 0 { parts.append("\(Format.size(UInt64(difference))) is in use but unaccounted for.") }
        if difference < 0 { parts.append("The scan found \(Format.size(difference.magnitude)) more than macOS’s figures leave for files.") }
        if space.difference == 0 { parts.append("The measured totals balance.") }
        if stopped { parts.append("The scan was stopped early.") }
        if denied || folders.incomplete || !folders.rows.isEmpty { parts.append("Some folders could not be read.") }
        if !space.snapshotsKnown { parts.append("What snapshots hold is not known.") }
        return parts.joined(separator: " ")
    }

    /// What limits the figures of this scan.
    var notes: [Fact] {
        let positive = (space.difference ?? 0) > 0
        // Only a balance above zero has room for what is missing.
        let where_ = positive ? "is part of Unaccounted Space." : "could not be taken into account."
        var notes: [Fact] = []
        if stopped { notes.append(Fact(.caution, "The scan was stopped early", positive ? "Files it did not reach are part of Unaccounted Space." : "Files it did not reach are not counted.")) }
        if denied {
            notes.append(Fact(.caution, "macOS blocked access even with administrator permission", "Some folders stay protected even with Full Disk Access. They are listed under Blocked Folders."))
        } else if !administrator && positive {
            notes.append(Fact(.note, "To measure more", "Choose Scan as Administrator in the File menu. With an administrator password it can also measure most private folders."))
        }
        if administrator && positive {
            notes.append(Fact(.note, "Cloud folders skipped", "Administrator scans skip standard cloud folders. Choose Scan From Here on a skipped folder to see its local Physical Size."))
        }
        switch space.snapshotSpace {
        case .known: break
        case .unavailable: notes.append(Fact(.caution, "Snapshot space not reported", "macOS did not say how much space snapshots hold. Whatever they hold \(where_)"))
        case .invalid: notes.append(Fact(.caution, "Snapshot space not usable", "macOS reported more space for snapshots than their volume uses. The figure is left out, so whatever they hold \(where_)"))
        }
        return notes
    }
}

extension Part {
    var icon: String {
        switch self {
        case .files: "doc.on.doc.fill"
        case .snapshots: "clock.arrow.circlepath"
        case .unaccounted: "questionmark.circle.fill"
        case .volumes, .volume, .unlisted: "square.stack.3d.up.fill"
        case .free: "circle.dashed"
        }
    }
    var tint: Color { Color(red: Double(color >> 16 & 255) / 255, green: Double(color >> 8 & 255) / 255, blue: Double(color & 255) / 255) }
}

/// The second view of a whole-disk scan: what macOS reports about the disk, beside what the scan measured.
struct DiskPage: View {
    enum Section: Hashable {
        case top, files, snapshots, unaccounted, volumes, free, reclaimable, images, folders

        init(_ part: Part) {
            self = switch part {
            case .files: .files
            case .snapshots: .snapshots
            case .unaccounted: .unaccounted
            case .volumes, .volume, .unlisted: .volumes
            case .free: .free
            }
        }
    }

    var details: DiskDetails?
    /// Where the page opens. It scrolls there once for each `opening`.
    var section = Section.top
    /// The one row the page was opened for, such as a single volume.
    var marked: Part?
    var opening = 0
    var back: () -> Void = {}
    var openDiskUtility: () -> Void = {}

    private var base: CGFloat { Preferences.shared.fontSize }
    private func heading(_ scale: CGFloat = 1.25) -> Font { .system(size: base * scale, weight: .semibold) }

    var body: some View {
        if let details {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button(action: back) { Label("Files", systemImage: "chevron.backward") }
                        .keyboardShortcut(.cancelAction)
                        .help("Back to the files and the map")
                    Text("Disk: \(details.space.name)").font(heading(1.3)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(times(details)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            hero(details, proxy).id(Section.top)
                            sections(details, proxy)
                        }
                        .padding(24)
                        .frame(maxWidth: max(820, base * 66), alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: opening, initial: true) {
                        // After the page has its size.
                        DispatchQueue.main.async { [section] in if section != .top { proxy.scrollTo(section, anchor: .top) } }
                    }
                }
            }
            .font(.system(size: base))
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func times(_ details: DiskDetails) -> String {
        func time(_ date: Date?) -> String { date?.formatted(date: .omitted, time: .shortened) ?? "unknown" }
        return "Files scanned \(time(details.scanned))  ·  " + (details.read == nil ? "Disk figures being read again" : "Disk figures read \(time(details.read))")
    }

    private func jump(_ proxy: ScrollViewProxy, _ section: Section) { withAnimation { proxy.scrollTo(section, anchor: .top) } }

    // MARK: The sum

    @ViewBuilder private func hero(_ details: DiskDetails, _ proxy: ScrollViewProxy) -> some View {
        if let lines = details.lines, let capacity = details.space.capacity, let free = details.space.free {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Format.size(free)) free of \(Format.size(capacity))").font(.system(size: base * 2.1, weight: .bold)).monospacedDigit()
                    Text(details.insight).font(.system(size: base * 1.1)).foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
                GeometryReader { area in
                    HStack(spacing: 2) {
                        ForEach(lines) { line in
                            let width = max(5, (area.size.width - CGFloat(lines.count - 1) * 2) * CGFloat(line.bytes) / CGFloat(capacity))
                            Button { jump(proxy, Section(line.id)) } label: {
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(line.id.tint.gradient)
                                    if width > base * 9 {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(line.name).bold()
                                            Text(Format.size(line.bytes)).monospacedDigit()
                                        }
                                        .foregroundStyle(line.id == .free ? Color.black.opacity(0.75) : Color.white)
                                        .padding(.horizontal, 10)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .frame(width: width)
                            .help("\(line.name): \(Format.size(line.bytes)). Click for details.")
                        }
                    }
                }
                .frame(height: base * 4.6)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
                // One row when it fits, else as many rows as it takes.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) { ForEach(lines) { tile($0, capacity, proxy).frame(minWidth: base * 11.5) } }
                        .fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: base * 13.5), spacing: 10)], alignment: .leading, spacing: 10) {
                        ForEach(lines) { tile($0, capacity, proxy) }
                    }
                }
                Label("These parts add up to the disk’s \(Format.size(capacity)). Every part is counted once.", systemImage: "equal.circle")
                    .foregroundStyle(.secondary)
            }
        } else {
            note(Fact(.caution, "macOS’s figures for this disk are incomplete", "The parts cannot be added up to the disk’s size. What is known is shown below."))
        }
    }

    private func tile(_ line: DiskDetails.Line, _ capacity: UInt64, _ proxy: ScrollViewProxy) -> some View {
        Button { jump(proxy, Section(line.id)) } label: {
            HStack(alignment: .top, spacing: 9) {
                badge(line.id.icon, line.id.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(line.name).bold().lineLimit(1)
                    Text(Format.size(line.bytes)).font(heading(1.35)).monospacedDigit()
                    Text(Format.percent(Double(line.bytes) / Double(capacity)) + "  ·  " + line.source)
                        .font(.system(size: base * 0.9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show the details below")
        .accessibilityElement(children: .combine)
    }

    // MARK: The parts

    @ViewBuilder private func sections(_ details: DiskDetails, _ proxy: ScrollViewProxy) -> some View {
        let space = details.space, difference = space.difference ?? 0
        card(.files, .files, "Files", space.measured) {
            Text("Everything the scan could read on the startup disk, by physical size. This is what the Files view and the map show.")
            if difference < 0 {
                note(Fact(.caution, "Scan exceeds what is left for files by \(Format.size(difference.magnitude))",
                          "The scan measured \(Format.size(space.measured)). macOS’s figures leave \(Format.size(space.files)) for files. Files that share space on the disk are each counted in full, and files change during a scan. In the Files view the top rows marked ≈ are scaled to what is left."))
            } else {
                Text("Files that share space on the disk are each counted in full, so this figure can be somewhat too large.").foregroundStyle(.secondary)
            }
            Button(action: back) { Label("Show the files", systemImage: "chevron.backward") }.buttonStyle(.link)
        }
        card(.snapshots, .snapshots, "Snapshots", space.held > 0 ? space.held : nil) {
            SnapshotTimeline(snapshots: space.snapshots, total: space.snapshotSpace, limit: space.data, generation: details.read)
        }
        card(.unaccounted, .unaccounted, difference < 0 ? "No Unaccounted Space" : "Unaccounted Space", difference > 0 ? UInt64(difference) : nil) {
            Text("What is left when snapshots and the scanned files are taken from what macOS reports in use. It is a difference, not a list of files, and nothing here says what it consists of.")
            if let steps = details.steps { Waterfall(total: steps.total, rows: steps.rows) }
            DisclosureGroup("The calculation in bytes") {
                Text(space.equation).font(.system(size: base, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
            Text("It can include folders the scan could not read, space outside the file tree, and the disk’s own bookkeeping. Files that changed during the scan also shift it.").foregroundStyle(.secondary)
            ForEach(Array(details.notes.enumerated()), id: \.offset) { note($0.element) }
            if !details.folders.rows.isEmpty {
                Button("Show the \(details.folders.rows.count) blocked folders") { jump(proxy, .folders) }.buttonStyle(.link)
            }
        }
        if let capacity = space.capacity, let free = space.free, let shares = space.volumes {
            card(.volumes, .volumes, "Other Volumes", shares.total) {
                Text("The volumes that share this disk with System and Data. Most belong to macOS itself. They are not scanned, so what they hold is not shown as files.")
                if shares.fits {
                    Bars(rows: shares.rows.map { Bars.Row(name: $0.name, bytes: $0.bytes, marked: marked == .volume($0.id)) }
                         + (shares.rest > 0 ? [Bars.Row(name: shares.restName, bytes: shares.rest, marked: marked == .unlisted)] : []), tint: Part.volumes.tint)
                } else {
                    note(Fact(.caution, "The single volumes are not broken down", "macOS’s figures for \(shares.rows.map(\.name).formatted(.list(type: .and))) come to more than the disk has left for them, so none is shown by itself. The figures may have been read at different moments."))
                }
            }
            card(.free, .free, "Free Space", free) {
                Text("Not in use by anything. Deleting a file can add less than its size to this while a snapshot still holds some of it.")
                if let reclaimable = space.reclaimable, reclaimable > 0 {
                    GeometryReader { area in
                        let scale = area.size.width / CGFloat(capacity)
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                            HStack(spacing: 0) {
                                Rectangle().fill(Color.green.gradient).frame(width: max(3, CGFloat(free) * scale))
                                Rectangle().fill(Color.green.opacity(0.3)).frame(width: min(CGFloat(reclaimable), CGFloat(capacity - free)) * scale)
                                    .overlay(Rectangle().strokeBorder(Color.green, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                            }
                        }
                    }
                    .frame(height: base * 1.7)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                    .id(Section.reclaimable)
                    HStack(spacing: 18) {
                        key(Color.green, "Free now", free)
                        key(Color.green.opacity(0.35), "macOS may reclaim", reclaimable)
                        if let available = space.available { key(nil, "Available for important use, says macOS", available) }
                    }
                    note(Fact(.note, "The lighter part is not in the sum", "It is macOS’s own estimate of what it could clear when an app needs room. It overlaps snapshots and caches that are already counted above, so adding it to anything would count space twice."))
                } else if let available = space.available {
                    key(nil, "Available for important use, says macOS", available)
                }
            }
        }
        card(.images, nil, "Disk Images", nil, count: (details.images ?? nil)?.items.count, icon: "externaldrive.fill", tint: Color.teal) { images(details.images) }
        card(.folders, nil, "Blocked Folders", nil, count: details.folders.rows.count) {
            Text("Folders the scan was refused at. What they hold is unknown, so no size is given, and none of the Unaccounted Space is assigned to them. Folders skipped by the scan’s own rules are not listed.")
            if details.folders.incomplete { Text("The scan stopped or some refusals could not be recorded. This list may be incomplete.").bold() }
            if details.folders.rows.isEmpty { Label("No folder was refused.", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            ForEach(Self.places(details.folders.rows), id: \.place) { group in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(group.rows) { row in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: row.path).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                Text(row.reason.words).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                } label: {
                    HStack {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(verbatim: group.place).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(group.rows.count)").monospacedDigit().foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 1).background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
            }
        }
        HStack {
            Button("Open Disk Utility", action: openDiskUtility)
            Text("To compare: choose View > Show APFS Snapshots there and select the Data volume.").foregroundStyle(.secondary)
        }
    }

    /// The disk images explain space that is already in the sum, or that is not on this disk at all. Nothing here is added to anything.
    @ViewBuilder private func images(_ images: DiskImages??) -> some View {
        Text("Disk images that are attached now, such as Xcode’s simulators or a Time Machine backup. They are not part of the sum above. An image on this disk is a file, already counted in Files if the scan read it. An image somewhere else takes no space here.")
        switch images {
        case .none: Label("Reading the list…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .some(.none): Label("macOS did not list the disk images.", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        case .some(.some(let found)):
            if found.items.isEmpty { Label("No disk image is attached.", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            ForEach(found.groups, id: \.kind) { group in
                Text(group.kind.title).bold().padding(.top, 2)
                Bars(rows: group.items.map { Bars.Row(name: $0.name, bytes: $0.shown, text: $0.words) }, tint: Color.teal)
                if group.kind == .simulator, group.items.contains(where: \.isDeletableInXcode) {
                    Text("To remove a simulator, use Xcode > Settings > Components. Xcode keeps its own record of them, so do not delete the files themselves.").foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The blocked folders by where they are, most first. Inside a home folder, by that home.
    static func places(_ rows: [Report.BlockedFolders.Row]) -> [(place: String, rows: [Report.BlockedFolders.Row])] {
        var groups: [String: [Report.BlockedFolders.Row]] = [:]
        for row in rows {
            var parts = row.path.split(separator: "/")[...]
            if parts.starts(with: ["System", "Volumes", "Data"]) { parts = parts.dropFirst(3) }
            groups["/" + parts.prefix(parts.first == "Users" || parts.first == "private" ? 3 : 2).joined(separator: "/"), default: []].append(row)
        }
        return groups.map { (place: $0.key, rows: $0.value) }.sorted { $0.rows.count != $1.rows.count ? $0.rows.count > $1.rows.count : $0.place < $1.place }
    }

    private func key(_ tint: Color?, _ name: String, _ bytes: UInt64) -> some View {
        HStack(spacing: 6) {
            if let tint { RoundedRectangle(cornerRadius: 3).fill(tint).frame(width: base * 0.9, height: base * 0.9).accessibilityHidden(true) }
            Text(name).foregroundStyle(.secondary)
            Text(Format.size(bytes)).bold().monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func badge(_ icon: String, _ tint: Color) -> some View {
        Image(systemName: icon).font(.system(size: base * 1.05, weight: .semibold)).foregroundStyle(.white)
            .frame(width: base * 2.1, height: base * 2.1)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    private func card<Content: View>(_ section: Section, _ part: Part?, _ title: String, _ bytes: UInt64?, count: Int? = nil,
                                     icon: String = "lock.fill", tint: Color = Color.gray, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                badge(part?.icon ?? icon, part?.tint ?? tint)
                Text(title).font(heading(1.3))
                Spacer()
                if let bytes { Text(Format.size(bytes)).font(heading(1.5)).monospacedDigit() }
                if let count { Text("\(count)").font(heading(1.5)).monospacedDigit() }
            }
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
        .id(section)
    }

    private func note(_ fact: Fact) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(fact.title).bold()
                Text(fact.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: fact.level == .note ? "info.circle" : "exclamationmark.triangle.fill")
                .foregroundStyle(fact.level == .note ? Color.secondary : Color.orange)
                .accessibilityLabel(fact.level == .note ? "Note" : "Caution")
        }
        .accessibilityElement(children: .combine)
    }
}

extension DiskImages.Kind {
    var title: String {
        switch self {
        case .simulator: "Xcode simulators"
        case .backup: "Time Machine backups"
        case .developer: "Developer tools"
        case .other: "Other disk images"
        }
    }
}

extension DiskImages.Item {
    /// A bar is drawn only for space on this disk. Everything else is said in words.
    var shown: UInt64? { location == .startupDisk ? allocated : nil }
    @MainActor var words: String {
        switch location {
        case .startupDisk: "size not known"
        case .otherDisk: "on another disk" + (allocated.map { ", " + Format.size($0) } ?? "")
        case .network: "on a network, not measured"
        case .unknown: "place not known"
        }
    }
}

extension DiskImages {
    /// By kind in a fixed order, the largest on this disk first.
    var groups: [(kind: Kind, items: [Item])] {
        [Kind.simulator, .backup, .developer, .other].compactMap { kind in
            let found = items.filter { $0.kind == kind }.sorted { ($0.shown ?? 0, $1.name) > ($1.shown ?? 0, $0.name) }
            return found.isEmpty ? nil : (kind, found)
        }
    }
}

/// Named amounts as bars on one scale.
private struct Bars: View {
    struct Row {
        let name: String
        /// Nil draws no bar and shows `text`. An unknown amount never shows as zero.
        var bytes: UInt64?
        var text = "not reported"
        var marked = false
    }
    let rows: [Row]
    let tint: Color

    var body: some View {
        let most = max(rows.compactMap(\.bytes).max() ?? 1, 1)
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    HStack(spacing: 4) {
                        if row.marked { Image(systemName: "arrowtriangle.right.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Selected") }
                        Text(row.name).bold(row.marked)
                    }
                    GeometryReader { area in
                        if let bytes = row.bytes {
                            RoundedRectangle(cornerRadius: 3).fill(tint.gradient).frame(width: max(2, area.size.width * CGFloat(bytes) / CGFloat(most)))
                        }
                    }
                    .frame(height: 10).accessibilityHidden(true)
                    Text(row.bytes.map { Format.size($0) } ?? row.text).monospacedDigit().bold(row.marked)
                        .foregroundStyle(row.bytes == nil ? Color.secondary : Color.primary).gridColumnAlignment(.trailing)
                }
            }
        }
    }
}

/// A subtraction as a picture: each row starts where the one before ended.
private struct Waterfall: View {
    let total: UInt64
    let rows: [DiskDetails.Step]

    private func tint(_ part: Part?) -> Color {
        switch part {
        case .none: Color.secondary.opacity(0.45)
        case .unaccounted: Color.orange
        case .some(let part): part.tint
        }
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.name)
                    GeometryReader { area in
                        let scale = area.size.width / CGFloat(total)
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.secondary.opacity(0.08))
                            let length = row.length ?? 0
                            RoundedRectangle(cornerRadius: 3).fill(tint(row.part).gradient)
                                .frame(width: length == 0 ? 0 : max(2, CGFloat(length) * scale))
                                .offset(x: min(CGFloat(row.start) * scale, area.size.width - 2))
                        }
                    }
                    .frame(height: 14).clipShape(RoundedRectangle(cornerRadius: 3)).accessibilityHidden(true)
                    Text(row.length.map { Format.size($0) } ?? "not reported").monospacedDigit()
                        .foregroundStyle(row.length == nil ? Color.secondary : Color.primary).gridColumnAlignment(.trailing)
                }
            }
        }
    }
}

/// The snapshots in order of time. A stretch of neighbors can be chosen, and macOS's figure for it shows.
/// Only neighbors can be chosen together, because macOS answers for nothing else.
struct SnapshotTimeline: View {
    let snapshots: Snapshots?
    let total: StartupSpace.Held
    /// No part of the snapshots can hold more than all of them, or than their volume uses. An answer above this is not shown.
    var limit: UInt64?
    /// Changes with every reading of macOS's figures. The sizes here are asked again with it.
    var generation: Date?
    var ask: @Sendable (UInt64, UInt64) async -> UInt64? = Snapshots.ask

    /// An answer belongs to the reading it was asked in. One from an earlier reading is never found again.
    private struct Run: Hashable { let first: UInt64, last: UInt64, generation: Date? }
    private struct Sample: Hashable { let ids: [UInt64], generation: Date? }
    private struct Choice: Hashable { let range: ClosedRange<Int>?, generation: Date? }
    private var ceiling: UInt64? { if case .known(let bytes) = total { bytes } else { limit } }
    private func checked(_ answer: UInt64?) -> UInt64? { answer.flatMap { bytes in ceiling.map { bytes <= $0 } ?? true ? bytes : nil } }
    private func isNamesOnly(_ item: Snapshots.Item) -> Bool { snapshots?.namesOnly.contains(item.SnapshotName) == true }
    /// Not asked yet, not answered, and a measured amount are three things.
    private func size(_ item: Snapshots.Item) -> String {
        guard let answer = alone[item.id] else { return "not read yet" }
        return answer.map { Format.size($0) } ?? "not reported by macOS"
    }
    /// The two ends of the chosen stretch, as places in the list.
    @State private var anchor: Int?
    @State private var end: Int?
    /// A key with no figure means macOS gave no answer. No key means not asked yet.
    @State private var alone: [UInt64: UInt64?] = [:]
    @State private var groups: [Run: UInt64?] = [:]
    private var base: CGFloat { Preferences.shared.fontSize }
    private var tint: Color { Part.snapshots.tint }

    private func chosen(_ count: Int) -> ClosedRange<Int>? {
        guard let anchor, anchor < count else { return nil }
        let other = min(end ?? anchor, count - 1)
        return min(anchor, other)...max(anchor, other)
    }

    var body: some View {
        let items = snapshots?.items ?? [], range = chosen(items.count)
        VStack(alignment: .leading, spacing: 11) {
            if items.isEmpty {
                Label(snapshots == nil ? "macOS did not list the snapshots of the Data volume." : "There are no snapshots of the Data volume.",
                      systemImage: snapshots == nil ? "questionmark.circle" : "checkmark.circle")
            } else {
                switch total {
                case .known(let bytes): Text("macOS reports that these \(items.count) snapshots of the Data volume hold \(Format.size(bytes)) that no current file uses.").bold()
                case .unavailable, .invalid: Text("There are \(items.count) snapshots of the Data volume. macOS gave no usable figure for what they hold together.").bold()
                }
                Text("A snapshot keeps files as they were, also after you change or delete them. So deleting a file can free little or nothing while a snapshot still holds its contents.")
                    .foregroundStyle(.secondary)
                strip(items, range)
                HStack {
                    Text(items.first!.label)
                    Spacer()
                    Text("Oldest to newest. A taller bar holds more by itself." + (items.allSatisfy { (alone[$0.id] ?? nil) != nil } ? "" : " Dashed: size not known.") + (items.contains(where: isNamesOnly) ? " Ring: names only." : ""))
                    Spacer()
                    Text(items.last!.label)
                }
                .font(.system(size: base * 0.9)).foregroundStyle(.secondary)
                readout(items, range)
                DisclosureGroup("All \(items.count) snapshots") {
                    Bars(rows: items.map { item in
                        Bars.Row(name: item.label + (isNamesOnly(item) ? "  ·  names only" : ""), bytes: alone[item.id] ?? nil, text: size(item))
                    }, tint: tint).padding(.top, 4)
                    if items.contains(where: isNamesOnly) {
                        Text("macOS marks a snapshot as names only when it keeps the list of files but none of their contents.").foregroundStyle(.secondary)
                    }
                }
                Text("Snapshots share contents, so the figures for single snapshots do not add up to the total. macOS removes Time Machine snapshots by itself as they age or when space runs low.")
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        // A new list makes the choice meaningless, and every new reading makes the earlier answers old.
        .onChange(of: items.map(\.id)) { (anchor, end) = (nil, nil) }
        .task(id: Sample(ids: items.map(\.id), generation: generation)) {
            // The answers for stretches are told apart by their reading, so the order of these two tasks does not matter.
            alone = [:]
            groups = groups.filter { $0.key.generation == generation }
            for item in items {
                let answer = await ask(item.id, item.id)
                if Task.isCancelled { return }
                alone.updateValue(checked(answer), forKey: item.id)
            }
        }
        .task(id: Choice(range: range, generation: generation)) {
            guard let range, range.count > 1, range.count < items.count else { return }
            let key = Run(first: items[range.lowerBound].id, last: items[range.upperBound].id, generation: generation)
            guard groups[key] == nil, (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
            let answer = await ask(key.first, key.last)
            if Task.isCancelled { return }
            groups.updateValue(checked(answer), forKey: key)
        }
    }

    private func strip(_ items: [Snapshots.Item], _ range: ClosedRange<Int>?) -> some View {
        let most = max(items.compactMap { alone[$0.id] ?? nil }.max() ?? 0, 1), height = base * 6
        return HStack(alignment: .bottom, spacing: items.count > 40 ? 1 : 3) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isChosen = range?.contains(index) == true, bytes = alone[item.id] ?? nil
                Button { click(index) } label: {
                    VStack(spacing: 4) {
                        Spacer(minLength: 0)
                        if let bytes {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(isChosen ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(tint.opacity(0.6)))
                                .frame(height: 5 + (height - 28) * CGFloat((Double(bytes) / Double(most)).squareRoot()))
                        } else {
                            // No size is not a small size: an empty dashed frame, never a short bar.
                            RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                                .frame(height: (height - 28) / 2)
                        }
                        // The choice shows by shape as well as by color.
                        Image(systemName: isChosen ? "checkmark.circle.fill" : isNamesOnly(item) ? "circle" : "circle.fill")
                            .font(.system(size: isChosen ? 11 : isNamesOnly(item) ? 8 : 6)).frame(height: 12)
                            .foregroundStyle(isChosen ? Color.accentColor : Color.secondary.opacity(0.45))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(isChosen ? Color.accentColor.opacity(0.12) : Color.clear)
                    .overlay { if isChosen { Rectangle().strokeBorder(Color.accentColor.opacity(0.6)) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(item.label): \(size(item)) alone" + (isNamesOnly(item) ? ". Names only, says macOS: it keeps no file contents." : ""))
                .accessibilityLabel("\(item.label), \(size(item)) alone" + (isNamesOnly(item) ? ", names only" : ""))
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .frame(height: height)
        .padding(6)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    /// One click starts a stretch, the next sets its other end, and a third starts again.
    private func click(_ index: Int) {
        if anchor == nil || end != nil { (anchor, end) = (index, nil) }
        else if index == anchor { anchor = nil }
        else { end = index }
    }

    @ViewBuilder private func readout(_ items: [Snapshots.Item], _ range: ClosedRange<Int>?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let range {
                VStack(alignment: .leading, spacing: 2) {
                    Text(range.count == 1 ? items[range.lowerBound].label : "\(items[range.lowerBound].label)  →  \(items[range.upperBound].label)").bold()
                    Text(range.count == 1 ? (isNamesOnly(items[range.lowerBound]) ? "Names only, says macOS: it keeps no file contents. " : "") + "Click another snapshot to select everything between them." : "\(range.count) snapshots in a row. macOS’s figure, not a promise of what deleting would free.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(figure(items, range)).font(.system(size: base * 1.5, weight: .semibold)).monospacedDigit()
                Button("Clear") { (anchor, end) = (nil, nil) }
            } else {
                Text("Click a snapshot, then another, to see what macOS reports for that stretch.").foregroundStyle(.secondary)
                Spacer()
                Button("Select All") { (anchor, end) = (0, items.count - 1) }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(range == nil ? 0 : 0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    /// The whole list uses the figure already shown above, so the two cannot disagree.
    private func figure(_ items: [Snapshots.Item], _ range: ClosedRange<Int>) -> String {
        let answer: UInt64??
        if range.count == items.count {
            if case .known(let bytes) = total { answer = .some(bytes) } else { answer = .some(nil) }
        } else if range.count == 1 {
            answer = alone[items[range.lowerBound].id]
        } else {
            answer = groups[Run(first: items[range.lowerBound].id, last: items[range.upperBound].id, generation: generation)]
        }
        return answer.map { $0.map { Format.size($0) } ?? "not reported" } ?? "reading…"
    }
}
