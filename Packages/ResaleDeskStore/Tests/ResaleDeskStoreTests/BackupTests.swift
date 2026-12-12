import Foundation
import GRDB
import Testing
import ResaleDeskKit
@testable import ResaleDeskStore

@Suite struct BackupTests {
    private func populatedStore() throws -> DeskDatabase {
        let store = try DeskDatabase()
        try store.save(Item(id: "item-1", title: "Book, \"first\"", photoPaths: ["photos/book.jpg"], category: "Books"))
        try store.save(RubricTemplate(id: "rubric-1", questions: [RubricQuestion(id: "pages", required: true)]))
        try store.saveAnswers(itemID: "item-1", rubricID: "rubric-1",
                              answers: [ConditionAnswer(questionID: "pages", value: .fail, note: "Mark on page 2")])
        try store.save(ListingDraft(id: "draft-1", itemID: "item-1", title: "Book", description: "Used\r\ncopy"))
        try store.save(Parcel(id: "parcel-1", itemIDs: ["item-1"], carrier: "Carrier", tracking: "track-1"))
        try store.append(PackingEvent(id: "packing-1", parcelID: "parcel-1", checklistKey: "sealed", completed: true, recordedAt: 10))
        try store.append(PriceEvent(id: "price-1", itemID: "item-1", askingCents: 500, minimumCents: 200, recordedAt: 11))
        try store.record(OutcomeEvent(id: "outcome-1", itemID: "item-1", kind: .sold, netCents: 450, season: "2026"))
        return store
    }

    @Test func backupRoundTripsEveryDatabaseEntityAndCSVQuotesCells() throws {
        let original = try populatedStore()
        let data = try original.backupData()
        let restored = try DeskDatabase()
        let preview = try restored.restorePreview(data, mode: .replace)

        #expect(preview.backupCounts.items == 1)
        #expect(preview.backupCounts.rubrics == 1)
        #expect(preview.backupCounts.conditions == 1)
        #expect(preview.backupCounts.drafts == 1)
        #expect(preview.backupCounts.parcels == 1)
        #expect(preview.backupCounts.packingEvents == 1)
        #expect(preview.backupCounts.prices == 1)
        #expect(preview.backupCounts.outcomes == 1)

        try restored.restore(data, mode: .replace)
        #expect(try restored.backupData() == data)
        let csv = try restored.csvExport()
        #expect(csv.contains("\"Book, \"\"first\"\"\""))
        #expect(csv.contains("\"Used\r\ncopy\""))
        #expect(csv.contains("\"track-1\""))
        #expect(csv.contains("\"450\""))
        #expect(!csv.contains("photos/book.jpg"))
    }

    @Test func mergePreservesExistingRowsAndRejectsConflictingLedgerEvents() throws {
        let current = try DeskDatabase()
        try current.save(Item(id: "existing", title: "Keep me"))
        try current.save(Item(id: "item-1", title: "Older title"))
        try current.record(OutcomeEvent(id: "zz-local", itemID: "existing", kind: .donated, netCents: nil, season: "2026"))
        let source = try populatedStore()
        let backup = try source.backupData()
        let preview = try current.restorePreview(backup, mode: .merge)
        #expect(preview.diffs.first(where: { $0.entity == "Items" })?.added == 0)
        #expect(preview.diffs.first(where: { $0.entity == "Items" })?.updated == 1)

        try current.restore(backup, mode: .merge)
        #expect(try current.items().map(\.id).sorted() == ["existing", "item-1"])
        #expect(try current.outcomes().map(\.id) == ["zz-local", "outcome-1"])

        let conflict = try populatedStore()
        try conflict.queue.write {
            try $0.execute(sql: "DROP TRIGGER outcome_no_update")
            try $0.execute(sql: "UPDATE outcome SET payload = ? WHERE id = ?",
                           arguments: [#"{"id":"outcome-1","itemID":"item-1","kind":"sold","netCents":451,"season":"2026"}"#, "outcome-1"])
        }
        #expect(throws: StoreError.self) { try current.restore(conflict.backupData(), mode: .merge) }
        #expect(try current.items().map(\.id).sorted() == ["existing", "item-1"])
        #expect(try current.outcomes().first(where: { $0.id == "outcome-1" })?.netCents == 450)
    }

    @Test func failedReplaceRollsBackAndUnsupportedVersionsAreRejected() throws {
        let current = try DeskDatabase()
        try current.save(Item(id: "old", title: "Keep after failure"))
        let incoming = try populatedStore().backupData()
        try current.queue.write {
            try $0.execute(sql: """
                CREATE TRIGGER reject_restore BEFORE INSERT ON outcome
                BEGIN SELECT RAISE(ABORT, 'injected restore failure'); END
                """)
        }
        #expect(throws: (any Error).self) { try current.restore(incoming, mode: .replace) }
        #expect(try current.items() == [Item(id: "old", title: "Keep after failure")])
        #expect(try current.outcomes().isEmpty)

        var object = try #require(JSONSerialization.jsonObject(with: incoming) as? [String: Any])
        object["formatVersion"] = 2
        let unsupported = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: StoreError.self) { try current.restorePreview(unsupported, mode: .replace) }
    }
}
