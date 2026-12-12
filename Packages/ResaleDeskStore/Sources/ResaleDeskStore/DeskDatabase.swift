import Foundation
import GRDB
import ResaleDeskKit

public enum StoreError: Error, LocalizedError {
    case missingRubric, referencedRubric, terminalItem, corruptPayload, packedParcel, unknownParcel, unknownItem, assignedParcel
    case invalidBackup, unsupportedBackupVersion, backupConflict

    public var errorDescription: String? {
        switch self {
        case .missingRubric: return "The condition rubric is missing."
        case .referencedRubric: return "A rubric used by existing condition records cannot be changed."
        case .terminalItem: return "This item already has a final outcome."
        case .corruptPayload: return "A saved record is inconsistent."
        case .packedParcel: return "A parcel with packing history cannot change its items."
        case .unknownParcel: return "The parcel does not exist."
        case .unknownItem: return "The item does not exist."
        case .assignedParcel: return "An item is already assigned to another parcel."
        case .invalidBackup: return "The backup is invalid or internally inconsistent."
        case .unsupportedBackupVersion: return "This backup format version is not supported."
        case .backupConflict: return "The backup conflicts with append-only history already on this device."
        }
    }
}

/// Synchronous local store. GRDB serializes writes; every multi-row operation is atomic.
public final class DeskDatabase {
    let queue: DatabaseQueue
    public init(path: String = ":memory:") throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        queue = try DatabaseQueue(path: path, configuration: config)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { try $0.execute(sql: Self.v1SQL) }
        migrator.registerMigration("v2-ledger-guards") { db in
            for table in ["price", "outcome", "packing"] {
                for operation in ["UPDATE", "DELETE"] {
                    try db.execute(sql: "CREATE TRIGGER \(table)_no_\(operation.lowercased()) BEFORE \(operation) ON \(table) BEGIN SELECT RAISE(ABORT, 'append-only ledger'); END")
                }
            }
            try db.execute(sql: "CREATE INDEX price_item_time ON price(itemID, recordedAt); CREATE INDEX packing_parcel_time ON packing(parcelID, recordedAt)")
        }
        try migrator.migrate(queue)
    }

    static let v1SQL = """
        CREATE TABLE item (id TEXT PRIMARY KEY NOT NULL, payload TEXT NOT NULL);
        CREATE TABLE rubric (id TEXT PRIMARY KEY NOT NULL, payload TEXT NOT NULL);
        CREATE TABLE condition (itemID TEXT PRIMARY KEY NOT NULL REFERENCES item(id) ON DELETE RESTRICT,
            rubricID TEXT NOT NULL REFERENCES rubric(id) ON DELETE RESTRICT, payload TEXT NOT NULL);
        CREATE TABLE draft (id TEXT PRIMARY KEY NOT NULL, itemID TEXT NOT NULL UNIQUE REFERENCES item(id) ON DELETE RESTRICT, payload TEXT NOT NULL);
        CREATE TABLE parcel (id TEXT PRIMARY KEY NOT NULL, payload TEXT NOT NULL);
        CREATE TABLE parcel_item (parcelID TEXT NOT NULL REFERENCES parcel(id) ON DELETE RESTRICT,
            itemID TEXT NOT NULL REFERENCES item(id) ON DELETE RESTRICT, PRIMARY KEY(parcelID, itemID));
        CREATE TABLE packing (id TEXT PRIMARY KEY NOT NULL, parcelID TEXT NOT NULL REFERENCES parcel(id) ON DELETE RESTRICT,
            recordedAt INTEGER NOT NULL CHECK(recordedAt >= 0), payload TEXT NOT NULL);
        CREATE TABLE price (id TEXT PRIMARY KEY NOT NULL, itemID TEXT NOT NULL REFERENCES item(id) ON DELETE RESTRICT,
            recordedAt INTEGER NOT NULL CHECK(recordedAt >= 0), payload TEXT NOT NULL);
        CREATE TABLE outcome (id TEXT PRIMARY KEY NOT NULL, itemID TEXT NOT NULL UNIQUE REFERENCES item(id) ON DELETE RESTRICT, payload TEXT NOT NULL);
        """

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ row: Row) throws -> T {
        let text: String = row["payload"]
        return try JSONDecoder().decode(type, from: Data(text.utf8))
    }
    private static func check(_ value: String, _ row: Row, column: String = "id") throws {
        guard value == row[column] as String else { throw StoreError.corruptPayload }
    }
    private static func active(_ id: String, _ db: Database) throws {
        guard try Row.fetchOne(db, sql: "SELECT id FROM outcome WHERE itemID = ?", arguments: [id]) == nil else { throw StoreError.terminalItem }
    }

    public func save(_ item: Item) throws {
        try item.validate()
        try queue.write { db in
            try Self.active(item.id, db)
            try db.execute(sql: "INSERT INTO item VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload", arguments: [item.id, try Self.encode(item)])
        }
    }
    public func updateMetadata(itemID: String, title: String, category: String?) throws {
        try queue.write { db in
            try Self.active(itemID, db)
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM item WHERE id = ?", arguments: [itemID]) else {
                throw StoreError.corruptPayload
            }
            var current = try Self.decode(Item.self, row)
            current.title = title
            current.category = category
            try current.validate()
            try db.execute(sql: "UPDATE item SET payload = ? WHERE id = ?", arguments: [try Self.encode(current), itemID])
        }
    }
    public func save(_ rubric: RubricTemplate) throws {
        try rubric.validate()
        try queue.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM rubric WHERE id = ?", arguments: [rubric.id]),
               try Self.decode(RubricTemplate.self, row) != rubric,
               try Row.fetchOne(db, sql: "SELECT itemID FROM condition WHERE rubricID = ?", arguments: [rubric.id]) != nil {
                throw StoreError.referencedRubric
            }
            try db.execute(sql: "INSERT INTO rubric VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload", arguments: [rubric.id, try Self.encode(rubric)])
        }
    }
    public func saveAnswers(itemID: String, rubricID: String, answers: [ConditionAnswer]) throws {
        try queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM rubric WHERE id = ?", arguments: [rubricID]) else { throw StoreError.missingRubric }
            let rubric = try Self.decode(RubricTemplate.self, row)
            try Self.check(rubric.id, row)
            _ = try rubric.grade(answers)
            try db.execute(sql: "INSERT INTO condition VALUES (?, ?, ?) ON CONFLICT(itemID) DO UPDATE SET rubricID = excluded.rubricID, payload = excluded.payload", arguments: [itemID, rubricID, try Self.encode(answers)])
        }
    }
    public func condition(itemID: String) throws -> ItemCondition? {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM condition WHERE itemID = ?", arguments: [itemID]) else { return nil }
            let rubricID: String = row["rubricID"]
            guard let templateRow = try Row.fetchOne(db, sql: "SELECT * FROM rubric WHERE id = ?", arguments: [rubricID]) else { throw StoreError.missingRubric }
            let template = try Self.decode(RubricTemplate.self, templateRow)
            try Self.check(template.id, templateRow)
            let answers = try Self.decode([ConditionAnswer].self, row)
            _ = try template.grade(answers)
            return ItemCondition(rubricID: rubricID, answers: answers)
        }
    }
    public func grade(itemID: String) throws -> ConditionGrade {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM condition WHERE itemID = ?", arguments: [itemID]) else { return .unknown }
            let rubricID: String = row["rubricID"]
            guard let templateRow = try Row.fetchOne(db, sql: "SELECT * FROM rubric WHERE id = ?", arguments: [rubricID]) else { throw StoreError.missingRubric }
            let template = try Self.decode(RubricTemplate.self, templateRow)
            try Self.check(template.id, templateRow)
            return try template.grade(Self.decode([ConditionAnswer].self, row))
        }
    }
    public func save(_ draft: ListingDraft) throws {
        try draft.validate()
        try queue.write { db in
            try Self.active(draft.itemID, db)
            try db.execute(sql: "INSERT INTO draft VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET itemID = excluded.itemID, payload = excluded.payload", arguments: [draft.id, draft.itemID, try Self.encode(draft)])
        }
    }
    /// Draft and price snapshot commit together. Identical prices do not add ledger noise.
    public func saveListing(_ draft: ListingDraft, askingCents: Int64?, minimumCents: Int64?, recordedAt: Int64) throws {
        try draft.validate()
        try PriceEvent(id: "validation", itemID: draft.itemID, askingCents: askingCents, minimumCents: minimumCents, recordedAt: recordedAt).validate()
        try queue.write { db in
            try Self.active(draft.itemID, db)
            let prior = try Self.prices(db).filter { $0.itemID == draft.itemID }
            let latest = prior.last
            try db.execute(sql: "INSERT INTO draft VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET itemID = excluded.itemID, payload = excluded.payload", arguments: [draft.id, draft.itemID, try Self.encode(draft)])
            if latest == nil || latest?.askingCents != askingCents || latest?.minimumCents != minimumCents {
                let event = PriceEvent(id: UUID().uuidString, itemID: draft.itemID, askingCents: askingCents, minimumCents: minimumCents,
                    recordedAt: max(recordedAt, latest?.recordedAt ?? 0))
                try PriceEvent.validateHistory(prior + [event])
                try db.execute(sql: "INSERT INTO price VALUES (?, ?, ?, ?)", arguments: [event.id, event.itemID, event.recordedAt, try Self.encode(event)])
            }
        }
    }
    public func save(_ parcel: Parcel) throws {
        try parcel.validate()
        try queue.write { db in
            guard try parcel.itemIDs.allSatisfy({ try Row.fetchOne(db, sql: "SELECT id FROM item WHERE id = ?", arguments: [$0]) != nil }) else { throw StoreError.unknownItem }
            for itemID in parcel.itemIDs {
                guard try Row.fetchOne(db, sql: "SELECT itemID FROM parcel_item WHERE parcelID != ? AND itemID = ?", arguments: [parcel.id, itemID]) == nil else { throw StoreError.assignedParcel }
            }
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM parcel WHERE id = ?", arguments: [parcel.id]),
               try Self.decode(Parcel.self, row).itemIDs != parcel.itemIDs,
               try Row.fetchOne(db, sql: "SELECT id FROM packing WHERE parcelID = ?", arguments: [parcel.id]) != nil { throw StoreError.packedParcel }
            try db.execute(sql: "INSERT INTO parcel VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload", arguments: [parcel.id, try Self.encode(parcel)])
            try db.execute(sql: "DELETE FROM parcel_item WHERE parcelID = ?", arguments: [parcel.id])
            for itemID in parcel.itemIDs {
                try db.execute(sql: "INSERT INTO parcel_item VALUES (?, ?)", arguments: [parcel.id, itemID])
            }
        }
    }
    public func append(_ price: PriceEvent) throws {
        try price.validate()
        try queue.write { db in
            try Self.active(price.itemID, db)
            let prior = try Self.prices(db).filter { $0.itemID == price.itemID }
            try PriceEvent.validateHistory(prior + [price])
            try db.execute(sql: "INSERT INTO price VALUES (?, ?, ?, ?)", arguments: [price.id, price.itemID, price.recordedAt, try Self.encode(price)])
        }
    }
    public func append(_ event: OutcomeEvent) throws {
        try event.validate()
        try queue.write { db in
            try Self.active(event.itemID, db)
            try db.execute(sql: "INSERT INTO outcome VALUES (?, ?, ?)", arguments: [event.id, event.itemID, try Self.encode(event)])
        }
    }
    public func append(_ event: PackingEvent) throws {
        try event.validate()
        try queue.write { db in
            guard try Row.fetchOne(db, sql: "SELECT id FROM parcel WHERE id = ?", arguments: [event.parcelID]) != nil else { throw StoreError.unknownParcel }
            let latest = try Int64.fetchOne(db, sql: "SELECT MAX(recordedAt) FROM packing WHERE parcelID = ?", arguments: [event.parcelID])
            guard latest.map({ event.recordedAt >= $0 }) ?? true else { throw DomainError.invalidHistory }
            try db.execute(sql: "INSERT INTO packing VALUES (?, ?, ?, ?)", arguments: [event.id, event.parcelID, event.recordedAt, try Self.encode(event)])
        }
    }
    /// Checklist state is derived from the append-only packing ledger, never stored mutably.
    public func parcelChecklist(parcelID: String) throws -> Set<String> {
        try queue.read { try PackingChecklist.completed(Self.packing($0), parcelID: parcelID) }
    }
    /// Recording an outcome closes the item for further staging work and any open parcel containing it.
    public func record(_ outcome: OutcomeEvent) throws {
        try outcome.validate()
        try queue.write { db in
            try Self.active(outcome.itemID, db)
            try db.execute(sql: "INSERT INTO outcome VALUES (?, ?, ?)", arguments: [outcome.id, outcome.itemID, try Self.encode(outcome)])
        }
    }
    public func outcome(itemID: String) throws -> OutcomeEvent? {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM outcome WHERE itemID = ?", arguments: [itemID]) else { return nil }
            return try Self.decode(OutcomeEvent.self, row)
        }
    }
    public func items() throws -> [Item] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM item ORDER BY id").map { row in
                let value = try Self.decode(Item.self, row); try value.validate(); try Self.check(value.id, row); return value
            }
        }
    }
    public func rubrics() throws -> [RubricTemplate] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM rubric ORDER BY id").map { row in
                let value = try Self.decode(RubricTemplate.self, row); try value.validate(); try Self.check(value.id, row); return value
            }
        }
    }
    public func drafts() throws -> [ListingDraft] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM draft ORDER BY id").map { row in
                let value = try Self.decode(ListingDraft.self, row); try value.validate(); try Self.check(value.id, row); try Self.check(value.itemID, row, column: "itemID"); return value
            }
        }
    }
    public func parcels() throws -> [Parcel] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM parcel ORDER BY id").map { row in
                let value = try Self.decode(Parcel.self, row); try value.validate(); try Self.check(value.id, row)
                let ids = try String.fetchAll(db, sql: "SELECT itemID FROM parcel_item WHERE parcelID = ? ORDER BY itemID", arguments: [value.id])
                guard ids == value.itemIDs.sorted() else { throw StoreError.corruptPayload }; return value
            }
        }
    }
    private static func prices(_ db: Database) throws -> [PriceEvent] {
        try Row.fetchAll(db, sql: "SELECT * FROM price ORDER BY recordedAt, rowid").map { row in
            let value = try decode(PriceEvent.self, row); try value.validate(); try check(value.id, row); try check(value.itemID, row, column: "itemID")
            guard value.recordedAt == row["recordedAt"] as Int64 else { throw StoreError.corruptPayload }; return value
        }
    }
    public func prices() throws -> [PriceEvent] { try queue.read { try Self.prices($0) } }
    private static func outcomes(_ db: Database) throws -> [OutcomeEvent] {
        try Row.fetchAll(db, sql: "SELECT * FROM outcome ORDER BY rowid").map { row in
            let value = try decode(OutcomeEvent.self, row); try value.validate(); try check(value.id, row); try check(value.itemID, row, column: "itemID"); return value
        }
    }
    public func outcomes() throws -> [OutcomeEvent] { try queue.read { try Self.outcomes($0) } }
    public func total(season: String) throws -> MoneyTotal { try queue.read { try OutcomeEvent.total(Self.outcomes($0), season: season) } }
    private static func packing(_ db: Database) throws -> [PackingEvent] {
        try Row.fetchAll(db, sql: "SELECT * FROM packing ORDER BY recordedAt, rowid").map { row in
            let value = try decode(PackingEvent.self, row); try value.validate(); try check(value.id, row); try check(value.parcelID, row, column: "parcelID")
            guard value.recordedAt == row["recordedAt"] as Int64 else { throw StoreError.corruptPayload }; return value
        }
    }
    public func packingEvents() throws -> [PackingEvent] { try queue.read { try Self.packing($0) } }

    public func backupData() throws -> Data {
        let backup = try queue.read { try Self.backup($0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    public func restorePreview(_ data: Data, mode: RestoreMode) throws -> RestorePreview {
        let incoming = try Self.decodeBackup(data)
        return try queue.read { db in
            let current = try Self.backup(db)
            let target = try Self.combined(current, incoming, mode: mode)
            return Self.preview(current: current, incoming: incoming, target: target, mode: mode)
        }
    }

    public func restore(_ data: Data, mode: RestoreMode) throws {
        let incoming = try Self.decodeBackup(data)
        try queue.write { db in
            let current = try Self.backup(db)
            let target = try Self.combined(current, incoming, mode: mode)
            try Self.write(target, to: db, replacing: mode == .replace)
        }
    }

    public func csvExport() throws -> String {
        let backup = try queue.read { try Self.backup($0) }
        let header = [
            "record_type", "id", "item_id", "title", "category", "photo_count",
            "description", "parcel_id", "item_ids", "carrier", "tracking",
            "kind", "net_cents", "season", "recorded_at"
        ]
        var rows = [header]
        rows += backup.items.map {
            ["item", $0.id, "", $0.title, $0.category ?? "", String($0.photoPaths.count),
             "", "", "", "", "", "", "", "", ""]
        }
        rows += backup.drafts.map {
            ["listing_draft", $0.id, $0.itemID, $0.title, "", "",
             $0.description, "", "", "", "", "", "", "", ""]
        }
        rows += backup.parcels.map {
            ["parcel", $0.id, "", "", "", "", "",
             $0.id, $0.itemIDs.joined(separator: ";"), $0.carrier, $0.tracking,
             "", "", "", ""]
        }
        rows += backup.outcomes.map {
            ["outcome", $0.id, $0.itemID, "", "", "", "", "", "", "", "",
             $0.kind.rawValue, $0.netCents.map { String($0) } ?? "", $0.season, ""]
        }
        return rows.map { $0.map(Self.csvField).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    private static func backup(_ db: Database) throws -> DeskBackup {
        let conditions = try Row.fetchAll(db, sql: "SELECT * FROM condition ORDER BY itemID").map { row in
            let condition = BackupCondition(
                itemID: row["itemID"],
                rubricID: row["rubricID"],
                answers: try decode([ConditionAnswer].self, row)
            )
            try check(condition.itemID, row, column: "itemID")
            try check(condition.rubricID, row, column: "rubricID")
            return condition
        }
        let result = DeskBackup(
            items: try items(db),
            rubrics: try rubrics(db),
            conditions: conditions,
            drafts: try drafts(db),
            parcels: try parcels(db),
            packingEvents: try packing(db),
            prices: try prices(db),
            outcomes: try outcomes(db)
        )
        try validate(result)
        return result
    }

    private static func items(_ db: Database) throws -> [Item] {
        try Row.fetchAll(db, sql: "SELECT * FROM item ORDER BY id").map { row in
            let value = try decode(Item.self, row); try value.validate(); try check(value.id, row); return value
        }
    }

    private static func rubrics(_ db: Database) throws -> [RubricTemplate] {
        try Row.fetchAll(db, sql: "SELECT * FROM rubric ORDER BY id").map { row in
            let value = try decode(RubricTemplate.self, row); try value.validate(); try check(value.id, row); return value
        }
    }

    private static func drafts(_ db: Database) throws -> [ListingDraft] {
        try Row.fetchAll(db, sql: "SELECT * FROM draft ORDER BY id").map { row in
            let value = try decode(ListingDraft.self, row); try value.validate(); try check(value.id, row)
            try check(value.itemID, row, column: "itemID"); return value
        }
    }

    private static func parcels(_ db: Database) throws -> [Parcel] {
        try Row.fetchAll(db, sql: "SELECT * FROM parcel ORDER BY id").map { row in
            let value = try decode(Parcel.self, row); try value.validate(); try check(value.id, row)
            let ids = try String.fetchAll(db, sql: "SELECT itemID FROM parcel_item WHERE parcelID = ? ORDER BY itemID", arguments: [value.id])
            guard ids == value.itemIDs.sorted() else { throw StoreError.corruptPayload }
            return value
        }
    }

    private static func decodeBackup(_ data: Data) throws -> DeskBackup {
        let value: DeskBackup
        do {
            value = try JSONDecoder().decode(DeskBackup.self, from: data)
        } catch {
            throw StoreError.invalidBackup
        }
        guard value.formatVersion == 1 else { throw StoreError.unsupportedBackupVersion }
        try validate(value)
        return value
    }

    private static func validate(_ backup: DeskBackup) throws {
        guard backup.formatVersion == 1 else { throw StoreError.unsupportedBackupVersion }
        func unique<T>(_ values: [T], key: (T) -> String) -> Bool {
            Set(values.map(key)).count == values.count
        }
        guard unique(backup.items, key: \.id), unique(backup.rubrics, key: \.id),
              unique(backup.conditions, key: \.itemID), unique(backup.drafts, key: \.id),
              unique(backup.drafts, key: \.itemID), unique(backup.parcels, key: \.id),
              unique(backup.packingEvents, key: \.id), unique(backup.prices, key: \.id),
              unique(backup.outcomes, key: \.id), unique(backup.outcomes, key: \.itemID) else {
            throw StoreError.invalidBackup
        }
        do {
            try backup.items.forEach { try $0.validate() }
            try backup.rubrics.forEach { try $0.validate() }
            try backup.drafts.forEach { try $0.validate() }
            try backup.parcels.forEach { try $0.validate() }
            try backup.packingEvents.forEach { try $0.validate() }
            try backup.prices.forEach { try $0.validate() }
            try backup.outcomes.forEach { try $0.validate() }
            let itemIDs = Set(backup.items.map(\.id))
            let rubrics = Dictionary(uniqueKeysWithValues: backup.rubrics.map { ($0.id, $0) })
            guard backup.drafts.allSatisfy({ itemIDs.contains($0.itemID) }),
                  backup.parcels.allSatisfy({ $0.itemIDs.allSatisfy(itemIDs.contains) }),
                  backup.packingEvents.allSatisfy({ event in backup.parcels.contains { $0.id == event.parcelID } }),
                  backup.prices.allSatisfy({ itemIDs.contains($0.itemID) }),
                  backup.outcomes.allSatisfy({ itemIDs.contains($0.itemID) }) else {
                throw StoreError.invalidBackup
            }
            var assignedItems = Set<String>()
            for parcel in backup.parcels {
                guard parcel.itemIDs.allSatisfy({ assignedItems.insert($0).inserted }) else { throw StoreError.invalidBackup }
            }
            for condition in backup.conditions {
                guard itemIDs.contains(condition.itemID), let rubric = rubrics[condition.rubricID] else {
                    throw StoreError.invalidBackup
                }
                _ = try rubric.grade(condition.answers)
            }
            for itemEvents in Dictionary(grouping: backup.prices, by: \.itemID).values {
                _ = try PriceEvent.validateHistory(itemEvents.sorted { $0.recordedAt < $1.recordedAt })
            }
            for parcelEvents in Dictionary(grouping: backup.packingEvents, by: \.parcelID).values {
                let sorted = parcelEvents.sorted { $0.recordedAt < $1.recordedAt }
                for pair in zip(sorted, sorted.dropFirst()) where pair.1.recordedAt < pair.0.recordedAt {
                    throw StoreError.invalidBackup
                }
            }
            _ = try OutcomeEvent.total(backup.outcomes, season: "backup-validation")
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.invalidBackup
        }
    }

    private static func combined(_ current: DeskBackup, _ incoming: DeskBackup, mode: RestoreMode) throws -> DeskBackup {
        try validate(incoming)
        guard mode == .merge else { return incoming }
        let result = DeskBackup(
            items: merged(current.items, incoming.items, key: \.id),
            rubrics: merged(current.rubrics, incoming.rubrics, key: \.id),
            conditions: merged(current.conditions, incoming.conditions, key: \.itemID),
            drafts: merged(current.drafts, incoming.drafts, key: \.itemID),
            parcels: merged(current.parcels, incoming.parcels, key: \.id),
            packingEvents: try mergedLedger(current.packingEvents, incoming.packingEvents, key: \.id),
            prices: try mergedLedger(current.prices, incoming.prices, key: \.id),
            outcomes: try mergedLedger(current.outcomes, incoming.outcomes, key: \.id)
        )
        try validate(result)
        return result
    }

    private static func merged<T>(_ current: [T], _ incoming: [T], key: (T) -> String) -> [T] {
        var values = Dictionary(uniqueKeysWithValues: current.map { (key($0), $0) })
        for value in incoming { values[key(value)] = value }
        return values.values.sorted { key($0) < key($1) }
    }

    private static func mergedLedger<T: Encodable & Equatable>(
        _ current: [T], _ incoming: [T], key: (T) -> String
    ) throws -> [T] {
        var values = Dictionary(uniqueKeysWithValues: current.map { (key($0), $0) })
        var result = current
        for value in incoming {
            if let existing = values[key(value)], existing != value { throw StoreError.backupConflict }
            if values[key(value)] == nil {
                values[key(value)] = value
                result.append(value)
            }
        }
        return result
    }

    private static func preview(current: DeskBackup, incoming: DeskBackup, target: DeskBackup, mode: RestoreMode) -> RestorePreview {
        func diff<T: Equatable>(_ name: String, _ old: [T], _ new: [T], key: (T) -> String) -> RestoreEntityDiff {
            let oldValues = Dictionary(uniqueKeysWithValues: old.map { (key($0), $0) })
            let newValues = Dictionary(uniqueKeysWithValues: new.map { (key($0), $0) })
            let added = newValues.keys.filter { oldValues[$0] == nil }.count
            let updated = newValues.keys.filter { oldValues[$0] != nil && oldValues[$0] != newValues[$0] }.count
            let removed = oldValues.keys.filter { newValues[$0] == nil }.count
            return RestoreEntityDiff(entity: name, added: added, updated: updated, removed: removed)
        }
        let diffs = [
            diff("Items", current.items, target.items, key: \.id),
            diff("Rubrics", current.rubrics, target.rubrics, key: \.id),
            diff("Condition records", current.conditions, target.conditions, key: \.itemID),
            diff("Listing drafts", current.drafts, target.drafts, key: \.itemID),
            diff("Parcels", current.parcels, target.parcels, key: \.id),
            diff("Packing events", current.packingEvents, target.packingEvents, key: \.id),
            diff("Price events", current.prices, target.prices, key: \.id),
            diff("Outcome events", current.outcomes, target.outcomes, key: \.id)
        ]
        return RestorePreview(mode: mode, currentCounts: BackupEntityCounts(current), backupCounts: BackupEntityCounts(incoming), diffs: diffs)
    }

    private static func write(_ backup: DeskBackup, to db: Database, replacing: Bool) throws {
        for table in ["price", "outcome", "packing"] {
            for operation in ["update", "delete"] {
                try db.execute(sql: "DROP TRIGGER IF EXISTS \(table)_no_\(operation)")
            }
        }
        if replacing {
            for table in ["packing", "outcome", "price", "parcel_item", "draft", "condition", "parcel", "rubric", "item"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        for item in backup.items {
            try db.execute(sql: "INSERT INTO item VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload",
                arguments: [item.id, try encode(item)])
        }
        for rubric in backup.rubrics {
            try db.execute(sql: "INSERT INTO rubric VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload",
                arguments: [rubric.id, try encode(rubric)])
        }
        for condition in backup.conditions {
            try db.execute(sql: """
                INSERT INTO condition VALUES (?, ?, ?)
                ON CONFLICT(itemID) DO UPDATE SET rubricID = excluded.rubricID, payload = excluded.payload
                """, arguments: [condition.itemID, condition.rubricID, try encode(condition.answers)])
        }
        for draft in backup.drafts {
            try db.execute(sql: "DELETE FROM draft WHERE itemID = ? AND id != ?", arguments: [draft.itemID, draft.id])
            try db.execute(sql: """
                INSERT INTO draft VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET itemID = excluded.itemID, payload = excluded.payload
                """, arguments: [draft.id, draft.itemID, try encode(draft)])
        }
        for parcel in backup.parcels {
            try db.execute(sql: "INSERT INTO parcel VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload",
                arguments: [parcel.id, try encode(parcel)])
        }
        try db.execute(sql: "DELETE FROM parcel_item")
        for parcel in backup.parcels {
            for itemID in parcel.itemIDs {
                try db.execute(sql: "INSERT INTO parcel_item VALUES (?, ?)", arguments: [parcel.id, itemID])
            }
        }
        for event in backup.packingEvents {
            try db.execute(sql: "INSERT INTO packing VALUES (?, ?, ?, ?) ON CONFLICT(id) DO NOTHING",
                arguments: [event.id, event.parcelID, event.recordedAt, try encode(event)])
        }
        for event in backup.prices {
            try db.execute(sql: "INSERT INTO price VALUES (?, ?, ?, ?) ON CONFLICT(id) DO NOTHING",
                arguments: [event.id, event.itemID, event.recordedAt, try encode(event)])
        }
        for event in backup.outcomes {
            try db.execute(sql: "INSERT INTO outcome VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING",
                arguments: [event.id, event.itemID, try encode(event)])
        }
        for table in ["price", "outcome", "packing"] {
            for operation in ["UPDATE", "DELETE"] {
                try db.execute(sql: """
                    CREATE TRIGGER \(table)_no_\(operation.lowercased()) BEFORE \(operation) ON \(table)
                    BEGIN SELECT RAISE(ABORT, 'append-only ledger'); END
                    """)
            }
        }
    }

    private static func csvField(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}
