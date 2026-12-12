import Foundation
import ResaleDeskKit

public struct BackupCondition: Codable, Equatable, Sendable {
    public let itemID: String
    public let rubricID: String
    public let answers: [ConditionAnswer]

    public init(itemID: String, rubricID: String, answers: [ConditionAnswer]) {
        self.itemID = itemID
        self.rubricID = rubricID
        self.answers = answers
    }
}

public struct DeskBackup: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let items: [Item]
    public let rubrics: [RubricTemplate]
    public let conditions: [BackupCondition]
    public let drafts: [ListingDraft]
    public let parcels: [Parcel]
    public let packingEvents: [PackingEvent]
    public let prices: [PriceEvent]
    public let outcomes: [OutcomeEvent]

    public init(
        formatVersion: Int = 1,
        items: [Item],
        rubrics: [RubricTemplate],
        conditions: [BackupCondition],
        drafts: [ListingDraft],
        parcels: [Parcel],
        packingEvents: [PackingEvent],
        prices: [PriceEvent],
        outcomes: [OutcomeEvent]
    ) {
        self.formatVersion = formatVersion
        self.items = items
        self.rubrics = rubrics
        self.conditions = conditions
        self.drafts = drafts
        self.parcels = parcels
        self.packingEvents = packingEvents
        self.prices = prices
        self.outcomes = outcomes
    }
}

public enum RestoreMode: String, Codable, Equatable, Sendable, CaseIterable {
    case merge
    case replace
}

public struct BackupEntityCounts: Equatable, Sendable {
    public let items: Int
    public let rubrics: Int
    public let conditions: Int
    public let drafts: Int
    public let parcels: Int
    public let packingEvents: Int
    public let prices: Int
    public let outcomes: Int

    init(_ backup: DeskBackup) {
        items = backup.items.count
        rubrics = backup.rubrics.count
        conditions = backup.conditions.count
        drafts = backup.drafts.count
        parcels = backup.parcels.count
        packingEvents = backup.packingEvents.count
        prices = backup.prices.count
        outcomes = backup.outcomes.count
    }
}

public struct RestoreEntityDiff: Equatable, Sendable, Identifiable {
    public let entity: String
    public let added: Int
    public let updated: Int
    public let removed: Int

    public var id: String { entity }
}

public struct RestorePreview: Equatable, Sendable {
    public let mode: RestoreMode
    public let currentCounts: BackupEntityCounts
    public let backupCounts: BackupEntityCounts
    public let diffs: [RestoreEntityDiff]
}
