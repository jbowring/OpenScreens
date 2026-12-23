import Foundation
import Observation

/// The saved library of computers and groups.
///
/// The store owns the on-disk document. Views read ``computers`` and
/// ``groups`` and call the mutating methods; every change is written back
/// atomically and announced through ``onChange`` so iCloud sync can follow.
@MainActor
@Observable
public final class LibraryStore {

    public private(set) var computers: [Computer] = []
    public private(set) var groups: [ComputerGroup] = []

    /// Called after every local change with the document that was saved.
    /// Not called for changes that arrive through ``merge(_:)``.
    @ObservationIgnored
    public var onChange: (@MainActor (LibraryDocument) -> Void)?

    /// Called with the computers that another copy of the library took away:
    /// they were deleted on another device. What this device keeps about
    /// them outside the library has to go as well.
    @ObservationIgnored
    public var onRemoval: (@MainActor (Set<Computer.ID>) -> Void)?

    /// What keeps the library from being saved.
    public enum Problem: Equatable, Sendable {
        /// The file is there and cannot be opened, for this reason. What is
        /// in it is not known, and it is left as it is.
        case cannotBeOpened(String)
        /// The file could not be written, for this reason.
        case cannotBeSaved(String)
    }

    /// What keeps the library from being saved, for as long as it does.
    public private(set) var problem: Problem?

    /// The library's file as it was when the app started, if it was damaged
    /// and has been put aside: the library began again without what is in
    /// it. Until ``dismissDamagedFile()``, as the user has to hear of it, and
    /// saving what comes after does not make it good.
    public private(set) var damagedFile: URL?

    /// Why the last automatic backup could not be written; `nil` when it was.
    public private(set) var backupError: String?

    @ObservationIgnored private var tombstones: [String: Date] = [:]
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let backupsDirectory: URL?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Whether the file may be written over: what it held when the app
    /// started has been taken in, or put aside, or is not wanted.
    @ObservationIgnored private var hasTakenInFile = false

    /// Creates a store backed by a file. Pass `nil` for an in-memory store.
    public init(
        fileURL: URL? = StorageLocation.libraryFile,
        backupsDirectory: URL? = StorageLocation.backupsDirectory
    ) {
        self.fileURL = fileURL
        self.backupsDirectory = backupsDirectory
        takeInFile()
    }

    // MARK: - Reading

    public var document: LibraryDocument {
        LibraryDocument(computers: computers, groups: groups, tombstones: tombstones)
    }

    public func computer(_ id: Computer.ID) -> Computer? {
        computers.first { $0.id == id }
    }

    public func group(_ id: ComputerGroup.ID) -> ComputerGroup? {
        groups.first { $0.id == id }
    }

    public var favorites: [Computer] {
        computers.filter(\.isFavorite)
    }

    /// Computers that have been connected to, most recent first.
    public var recents: [Computer] {
        computers
            .filter { $0.lastConnectedAt != nil }
            .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
    }

    /// The group a computer is in. A computer can name a group that is not
    /// here — deleted elsewhere, or not synced yet — and is then in none.
    public func group(of computer: Computer) -> ComputerGroup? {
        computer.groupID.flatMap(group)
    }

    /// The computers in a group, or those in no group for `nil`.
    public func computers(in group: ComputerGroup.ID?) -> [Computer] {
        computers.filter { self.group(of: $0)?.id == group }
    }

    public var allTags: [String] {
        Self.sortedUniqueTags(computers.flatMap(\.tags))
    }

    /// Tags that belong to `groupID` and only appear inside it.
    public func groupTags(for groupID: ComputerGroup.ID) -> [String] {
        guard let group = group(groupID) else { return [] }
        return Self.sortedUniqueTags(group.tags)
    }

    /// Every tag relevant inside `groupID`: the group's own tags plus any
    /// tags already carried by computers in that group.
    public func tags(in groupID: ComputerGroup.ID) -> [String] {
        let defined = group(groupID)?.tags ?? []
        let used = computers(in: groupID).flatMap(\.tags)
        return Self.sortedUniqueTags(defined + used)
    }

    /// Tags that span groups (or are not confined to any group's own tags).
    ///
    /// A tag declared on a group stays inside that group unless a computer
    /// outside every group that owns it carries the same tag.
    public var globalTags: [String] {
        var ownersByTag: [String: Set<UUID>] = [:]
        for group in groups {
            for tag in group.tags {
                ownersByTag[tag.lowercased(), default: []].insert(group.id)
            }
        }
        var globals: [String] = []
        for computer in computers {
            let groupID = self.group(of: computer)?.id
            for tag in computer.tags {
                let owners = ownersByTag[tag.lowercased()]
                if let owners, let groupID, owners.contains(groupID) {
                    continue
                }
                globals.append(tag)
            }
        }
        return Self.sortedUniqueTags(globals)
    }

    /// Tags offered for one computer: its own group's tags first, followed by
    /// global tags (and any other tag already on the computer so it can still
    /// be removed).
    public func availableTags(for computer: Computer) -> (group: [String], global: [String]) {
        let groupTags = group(of: computer).map { self.groupTags(for: $0.id) } ?? []
        let groupLower = Set(groupTags.map { $0.lowercased() })
        let extras = computer.tags.filter { !groupLower.contains($0.lowercased()) }
        let globals = Self.sortedUniqueTags(globalTags + extras)
            .filter { !groupLower.contains($0.lowercased()) }
        return (group: groupTags, global: globals)
    }

    private static func sortedUniqueTags(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for tag in raw {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A saved computer that points at the same address, if there is one.
    public func existingComputer(host: String, port: Int) -> Computer? {
        let needle = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return computers.first {
            $0.port == port
                && $0.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == needle
        }
    }

    // MARK: - Stamping changes

    /// A modification time for a change made now to something last stamped at
    /// `previous`.
    ///
    /// Merging trusts timestamps, and clocks disagree: the copy being changed
    /// may have been stamped by a device whose clock runs ahead, or this
    /// clock may have been set back. A change stamped with the bare time of
    /// day could then be older than what it replaced, and the next merge
    /// would quietly put the old version back. So a change is always stamped
    /// later than what it was made from — by the smallest step there is when
    /// the clock does not already say so, to keep the true order of changes
    /// that follow closely on one another.
    private static func stamp(after previous: Date?, now: Date = .now) -> Date {
        guard let previous else { return now }
        return max(now, previous.nextMoment)
    }

    /// A modification time for a change to where something is kept, and not
    /// to what it says: its place in the list, its group having gone, the
    /// record of when it was last connected to having been cleared.
    ///
    /// Such a change reaches a good many items at once, most of which nobody
    /// was looking at. Stamped with the time of day by a device that has not
    /// caught up, it would outrank everything done to them elsewhere since:
    /// one card dragged on an iPad that had been away put back every address
    /// changed on the Mac in the meantime, and every computer deleted there.
    /// So it is stamped just after the copy it was made from. It counts for
    /// that copy, wherever it is, and for nothing newer.
    private static func stampForArranging(after previous: Date) -> Date {
        previous.nextMoment
    }

    // MARK: - Computers

    @discardableResult
    public func add(_ computer: Computer) -> Computer {
        var copy = computer
        let now = Date.now
        copy.createdAt = now
        // Outrank the deletion of an earlier computer with the same identity.
        copy.modifiedAt = Self.stamp(after: tombstones[copy.id.uuidString], now: now)
        copy.sortIndex = Computer.sortIndex(after: computers.map(\.sortIndex))
        tombstones[copy.id.uuidString] = nil
        computers.append(copy)
        didChange()
        return copy
    }

    public func update(_ computer: Computer) {
        guard let index = computers.firstIndex(where: { $0.id == computer.id }) else {
            add(computer)
            return
        }
        var copy = computer
        copy.sortIndex = Computer.clampedSortIndex(copy.sortIndex)
        copy.settings.answerWhat(computers[index].settings)
        guard computers[index] != copy else { return }
        copy.modifiedAt = Self.stamp(after: computers[index].modifiedAt)
        computers[index] = copy
        didChange()
    }

    /// Applies an in-place edit to one computer.
    public func update(_ id: Computer.ID, _ edit: (inout Computer) -> Void) {
        guard var computer = computer(id) else { return }
        edit(&computer)
        update(computer)
    }

    public func delete(_ ids: Set<Computer.ID>) {
        guard !ids.isEmpty else { return }
        let now = Date.now
        for computer in computers where ids.contains(computer.id) {
            tombstones[computer.id.uuidString] = Self.stamp(after: computer.modifiedAt, now: now)
        }
        computers.removeAll { ids.contains($0.id) }
        didChange()
    }

    public func delete(_ id: Computer.ID) {
        delete([id])
    }

    @discardableResult
    public func duplicate(_ id: Computer.ID) -> Computer? {
        guard var copy = computer(id) else { return nil }
        copy.id = UUID()
        copy.name = String(localized: "\(copy.displayName) Copy")
        copy.lastConnectedAt = nil
        copy.isFavorite = false
        return add(copy)
    }

    public func toggleFavorite(_ id: Computer.ID) {
        update(id) { $0.isFavorite.toggle() }
    }

    public func addTag(_ tag: String, to id: Computer.ID) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id) { computer in
            guard !computer.tags.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                return
            }
            computer.tags.append(trimmed)
        }
    }

    public func removeTag(_ tag: String, from id: Computer.ID) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id) { computer in
            computer.tags.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        }
    }

    public func toggleTag(_ tag: String, on id: Computer.ID) {
        guard let computer = computer(id) else { return }
        if computer.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            removeTag(tag, from: id)
        } else {
            addTag(tag, to: id)
        }
    }

    /// Moves one computer in a manually ordered grid or list onto another's slot.
    public func move(_ visible: [Computer.ID], moving sourceID: Computer.ID, to targetID: Computer.ID) {
        guard sourceID != targetID,
              let sourceIndex = visible.firstIndex(of: sourceID),
              let targetIndex = visible.firstIndex(of: targetID) else { return }
        let destination = sourceIndex < targetIndex ? targetIndex + 1 : targetIndex
        move(visible, fromOffsets: IndexSet(integer: sourceIndex), toOffset: destination)
    }

    /// Records that a computer was connected to just now.
    ///
    /// This is not an edit and leaves `modifiedAt` alone. Otherwise simply
    /// connecting from a device that had not synced yet would outrank, and
    /// undo, a change made to the computer on another device.
    public func markConnected(_ id: Computer.ID) {
        guard let index = computers.firstIndex(where: { $0.id == id }) else { return }
        // Later than the last clearing, or it would not count.
        computers[index].lastConnectedAt = Self.stamp(after: computers[index].connectionsClearedAt)
        didChange()
    }

    public func clearRecents() {
        var changed = false
        let now = Date.now
        for index in computers.indices {
            guard let connected = computers[index].lastConnectedAt else { continue }
            computers[index].lastConnectedAt = nil
            // Remembered, so that a copy elsewhere that still has the
            // connection does not bring it back.
            computers[index].connectionsClearedAt = Self.stamp(after: connected, now: now)
            computers[index].modifiedAt = Self.stampForArranging(after: computers[index].modifiedAt)
            changed = true
        }
        if changed { didChange() }
    }

    /// Reorders the computers shown in a manually sorted list.
    ///
    /// `visible` is the list as displayed; the move is expressed in its
    /// indices, exactly as SwiftUI's `onMove` reports it.
    public func move(_ visible: [Computer.ID], fromOffsets: IndexSet, toOffset: Int) {
        var order = visible
        let moving = fromOffsets.map { order[$0] }
        let adjustedTarget = toOffset - fromOffsets.filter { $0 < toOffset }.count
        order.removeAll { moving.contains($0) }
        order.insert(contentsOf: moving, at: min(max(0, adjustedTarget), order.count))

        let slots = visible
            .compactMap { id in computers.first { $0.id == id }?.sortIndex }
            .sorted()
        guard slots.count == order.count, order != visible else { return }

        var positions: [Computer.ID: Int] = [:]
        if zip(slots, slots.dropFirst()).allSatisfy({ $0 < $1 }) {
            // The moved computers trade places among the slots they held.
            positions = Dictionary(uniqueKeysWithValues: zip(order, slots))
        } else {
            // Some share a slot — routine after a sync, since every device
            // numbers its own computers from zero — and trading equal numbers
            // would change nothing. Number the whole library afresh, with the
            // visible computers taking their new order in the places the
            // visible ones occupy.
            let visibleIDs = Set(visible)
            var reordered = order.makeIterator()
            for (position, computer) in computers.enumerated() {
                let id = visibleIDs.contains(computer.id) ? reordered.next() ?? computer.id : computer.id
                positions[id] = position
            }
        }
        for index in computers.indices {
            guard let position = positions[computers[index].id],
                  computers[index].sortIndex != position else { continue }
            computers[index].sortIndex = position
            computers[index].modifiedAt = Self.stampForArranging(after: computers[index].modifiedAt)
        }
        computers.sort(by: Computer.precedesInLibrary)
        didChange()
    }

    // MARK: - Groups

    @discardableResult
    public func addGroup(named name: String, symbolName: String = "folder") -> ComputerGroup {
        let group = ComputerGroup(
            name: name,
            symbolName: symbolName,
            sortIndex: Computer.sortIndex(after: groups.map(\.sortIndex)))
        groups.append(group)
        didChange()
        return group
    }

    public func update(_ group: ComputerGroup) {
        var copy = group
        copy.sortIndex = Computer.clampedSortIndex(copy.sortIndex)
        guard let index = groups.firstIndex(where: { $0.id == group.id }),
              groups[index] != copy else { return }
        copy.modifiedAt = Self.stamp(after: groups[index].modifiedAt)
        groups[index] = copy
        didChange()
    }

    public func addGroupTag(_ tag: String, to groupID: ComputerGroup.ID) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var group = group(groupID) else { return }
        guard !group.tags.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        group.tags.append(trimmed)
        update(group)
    }

    public func removeGroupTag(_ tag: String, from groupID: ComputerGroup.ID) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var group = group(groupID) else { return }
        group.tags.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        update(group)
    }

    /// Deletes a group. Its computers are kept and become ungrouped.
    public func deleteGroup(_ id: ComputerGroup.ID) {
        guard let group = group(id) else { return }
        tombstones[id.uuidString] = Self.stamp(after: group.modifiedAt)
        groups.removeAll { $0.id == id }
        for index in computers.indices where computers[index].groupID == id {
            computers[index].groupID = nil
            computers[index].modifiedAt = Self.stampForArranging(after: computers[index].modifiedAt)
        }
        didChange()
    }

    public func moveGroups(fromOffsets: IndexSet, toOffset: Int) {
        var order = groups
        let moving = fromOffsets.map { order[$0] }
        let adjustedTarget = toOffset - fromOffsets.filter { $0 < toOffset }.count
        order.removeAll { group in moving.contains { $0.id == group.id } }
        order.insert(contentsOf: moving, at: min(max(0, adjustedTarget), order.count))
        for index in order.indices where order[index].sortIndex != index {
            order[index].sortIndex = index
            order[index].modifiedAt = Self.stampForArranging(after: order[index].modifiedAt)
        }
        groups = order
        didChange()
    }

    // MARK: - Sync and backup

    /// Folds another copy of the library into this one. Used by iCloud sync;
    /// the result is saved but not re-announced through ``onChange``.
    /// - Returns: `true` when the merge changed anything locally.
    @discardableResult
    public func merge(_ remote: LibraryDocument) -> Bool {
        let merged = LibraryDocument.merge(document, remote)
        guard merged != document else { return false }
        apply(merged)
        scheduleSave()
        return true
    }

    public func exportBackup() throws -> Data {
        try document.encoded()
    }

    public enum ImportStrategy: Sendable {
        /// Keep what is here and add or update from the backup.
        case merge
        /// Discard what is here and use the backup as is.
        case replace
    }

    /// Brings a backup into the library.
    ///
    /// Restoring is a deliberate act, so what the backup holds outranks
    /// whatever happened to those computers and groups since it was made —
    /// later edits and later deletions alike, here and, once synced, on the
    /// user's other devices. That goes for what it leaves out as well: tags a
    /// group did not have then are not kept from now.
    public func importBackup(_ data: Data, strategy: ImportStrategy) throws {
        var incoming = try LibraryDocument.decode(data)
        let now = Date.now
        let current = document

        // What is known about each item so far, to stamp the restored copy
        // later than all of it.
        var latest = current.tombstones.merging(incoming.tombstones) { max($0, $1) }
        for computer in current.computers {
            latest[computer.id.uuidString] = max(latest[computer.id.uuidString] ?? .distantPast, computer.modifiedAt)
        }
        for group in current.groups {
            latest[group.id.uuidString] = max(latest[group.id.uuidString] ?? .distantPast, group.modifiedAt)
        }
        let settingsNow = Dictionary(
            current.computers.map { ($0.id, $0.settings) }, uniquingKeysWith: { first, _ in first })
        for index in incoming.computers.indices {
            let id = incoming.computers[index].id.uuidString
            incoming.computers[index].modifiedAt = Self.stamp(
                after: max(latest[id] ?? .distantPast, incoming.computers[index].modifiedAt), now: now)
            if let settings = settingsNow[incoming.computers[index].id] {
                incoming.computers[index].settings.answerWhat(settings)
            }
        }
        for index in incoming.groups.indices {
            let id = incoming.groups[index].id.uuidString
            incoming.groups[index].modifiedAt = Self.stamp(
                after: max(latest[id] ?? .distantPast, incoming.groups[index].modifiedAt), now: now)
            if let group = current.groups.first(where: { $0.id.uuidString == id }) {
                incoming.groups[index].answerWhat(group)
            }
        }
        let restored = Set(incoming.computers.map(\.id.uuidString) + incoming.groups.map(\.id.uuidString))

        switch strategy {
        case .merge:
            apply(LibraryDocument.merge(current, incoming, now: now))
        case .replace:
            var replaced = incoming
            // Deletions made here still stand for anything the backup does
            // not bring back, and everything it leaves out is deleted too.
            replaced.tombstones.merge(current.tombstones) { max($0, $1) }
            for computer in current.computers where !restored.contains(computer.id.uuidString) {
                replaced.tombstones[computer.id.uuidString] = Self.stamp(after: computer.modifiedAt, now: now)
            }
            for group in current.groups where !restored.contains(group.id.uuidString) {
                replaced.tombstones[group.id.uuidString] = Self.stamp(after: group.modifiedAt, now: now)
            }
            for id in restored {
                replaced.tombstones[id] = nil
            }
            apply(replaced)
        }
        didChange()
    }

    /// Removes every computer and group, here and — through sync — on the
    /// user's other devices. The automatic backups go with them on this
    /// device; each of the others has its own.
    public func eraseAll() {
        removeCopies()
        let now = Date.now
        for computer in computers {
            tombstones[computer.id.uuidString] = Self.stamp(after: computer.modifiedAt, now: now)
        }
        for group in groups {
            tombstones[group.id.uuidString] = Self.stamp(after: group.modifiedAt, now: now)
        }
        computers = []
        groups = []
        hasTakenInFile = true
        didChange()
    }

    /// Forgets the library on this device only: nothing is recorded as
    /// deleted, so nothing is removed from the user's other devices. Sync has
    /// to be off first, or the next pass brings everything back.
    public func eraseThisDeviceOnly() {
        removeCopies()
        computers = []
        groups = []
        tombstones = [:]
        hasTakenInFile = true
        saveNow()
    }

    /// Removes what was kept of the library besides its own file: automatic
    /// backups, and damaged files that were put aside. Whoever erases the
    /// library does not expect it to be in either, or to be offered back.
    private func removeCopies() {
        damagedFile = nil
        backupError = nil
        if let backupsDirectory {
            for name in Self.automaticBackupNames(in: backupsDirectory) {
                try? FileManager.default.removeItem(at: backupsDirectory.appending(path: name))
            }
        }
        if let fileURL {
            let directory = fileURL.deletingLastPathComponent()
            let start = fileURL.deletingPathExtension().lastPathComponent + ".unreadable-"
            for name in Self.names(in: directory) where name.hasPrefix(start) && name.hasSuffix(".json") {
                try? FileManager.default.removeItem(at: directory.appending(path: name))
            }
        }
    }

    // MARK: - Automatic backups

    public static let maximumAutomaticBackups = 10

    public struct BackupFile: Identifiable, Hashable, Sendable {
        public let url: URL
        public let date: Date
        public let computerCount: Int
        public var id: URL { url }
    }

    /// Writes a dated copy of the library, at most once per calendar day, and
    /// trims the oldest copies beyond ``maximumAutomaticBackups``.
    public func writeAutomaticBackupIfNeeded(now: Date = .now) {
        guard let backupsDirectory, !computers.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let url = backupsDirectory.appending(path: "Library \(formatter.string(from: now)).json")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try document.encoded().write(to: url, options: .atomic)
        } catch {
            backupError = error.localizedDescription
            return
        }
        backupError = nil
        trimAutomaticBackups(in: backupsDirectory)
    }

    /// Removes the oldest of the copies written here, going by the date in
    /// their names. None has to be read for that, and one that is damaged
    /// goes when its time has come. Other files are not the store's to
    /// remove.
    private func trimAutomaticBackups(in directory: URL) {
        let written = Self.automaticBackupNames(in: directory).sorted(by: >)
        for stale in written.dropFirst(Self.maximumAutomaticBackups) {
            try? FileManager.default.removeItem(at: directory.appending(path: stale))
        }
    }

    /// The files in `directory` that are named as the store names its copies.
    private static func automaticBackupNames(in directory: URL) -> [String] {
        names(in: directory).filter { $0.wholeMatch(of: /Library \d{4}-\d{2}-\d{2}\.json/) != nil }
    }

    private static func names(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    /// Automatic backups, newest first.
    public func automaticBackups() -> [BackupFile] {
        guard let backupsDirectory,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: backupsDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> BackupFile? in
                guard let data = try? Data(contentsOf: url),
                      let document = try? LibraryDocument.decode(data) else { return nil }
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return BackupFile(url: url, date: date, computerCount: document.computers.count)
            }
            .sorted { $0.date > $1.date }
    }

    // MARK: - Persistence

    private func apply(_ document: LibraryDocument) {
        let removed = Set(computers.map(\.id)).subtracting(document.computers.map(\.id))
        computers = document.computers.sorted(by: Computer.precedesInLibrary)
        groups = document.groups.sorted(by: ComputerGroup.precedesInLibrary)
        tombstones = document.tombstones
        if !removed.isEmpty {
            onRemoval?(removed)
        }
    }

    /// Takes in what the file holds, along with what has been changed here
    /// in the meantime, if this is not the first attempt.
    ///
    /// A file we could not read is never written over. A damaged one is put
    /// aside, so that what is in it can still be recovered by hand. One that
    /// cannot be opened may be as good as ever, and stays where it is until
    /// it can be: an iPhone keeps its files shut after a restart until it is
    /// unlocked, and may have started the app before that.
    private func takeInFile() {
        guard !hasTakenInFile, let fileURL else { return }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Nothing has been saved yet.
            hasTakenInFile = true
            return
        } catch {
            note(.cannotBeOpened(error.localizedDescription))
            return
        }
        guard let saved = try? LibraryDocument.decode(data) else {
            let aside = fileURL.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
            do {
                try FileManager.default.moveItem(at: fileURL, to: aside)
                damagedFile = aside
                hasTakenInFile = true
            } catch {
                note(.cannotBeSaved(error.localizedDescription))
            }
            return
        }
        hasTakenInFile = true
        if document == LibraryDocument() {
            apply(saved)
        } else {
            apply(LibraryDocument.merge(saved, document))
        }
    }

    /// Set only when it was not so before: whoever shows this is told of
    /// every value it is given, and most saves change nothing about it.
    private func note(_ problem: Problem?) {
        if self.problem != problem { self.problem = problem }
    }

    /// The user has been told that the library's file was damaged.
    public func dismissDamagedFile() {
        damagedFile = nil
    }

    private func didChange() {
        scheduleSave()
        onChange?(document)
    }

    private func scheduleSave() {
        guard fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes any pending change immediately. Call before the app suspends.
    public func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        if !hasTakenInFile {
            takeInFile()
            guard hasTakenInFile else { return }
            onChange?(document)
        }
        do {
            try document.encoded().write(to: fileURL, options: .atomic)
            note(nil)
        } catch {
            note(.cannotBeSaved(error.localizedDescription))
        }
    }
}
