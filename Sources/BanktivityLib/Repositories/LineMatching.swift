import CoreData
import Foundation

/// A bank download that confirms a line already in the vault.
public struct LineToMatch: Codable, Sendable {
    public let lineItemId: Int
    /// What the bank shows, in the account's currency. Has to be the line's amount.
    public let amount: Decimal
    /// The bank's date. The transaction keeps its own.
    public let date: String
    /// The bank's own description.
    public let details: String

    enum CodingKeys: String, CodingKey {
        case lineItemId = "line_item_id"
        case amount, date, details
    }

    public static func decode(_ data: Data) throws -> [LineToMatch] {
        do {
            return try JSONDecoder().decode([LineToMatch].self, from: data)
        } catch {
            throw ToolError.invalidInput("Not a list of lines to match: \(error)")
        }
    }
}

/// A line to give back the state it had before it was matched.
public struct LineToUnmatch: Codable, Sendable {
    public let lineItemId: Int
    /// The description it was matched with.
    public let details: String

    enum CodingKeys: String, CodingKey {
        case lineItemId = "line_item_id"
        case details
    }

    public static func decode(_ data: Data) throws -> [LineToUnmatch] {
        do {
            return try JSONDecoder().decode([LineToUnmatch].self, from: data)
        } catch {
            throw ToolError.invalidInput("Not a list of lines to unmatch: \(error)")
        }
    }
}

extension TransactionRepository {
    /// Clears lines entered before the bank showed them, and gives them the import record that
    /// shows them as matched. Nothing else of the transaction changes. Everything is saved
    /// together: on an error, nothing is matched.
    public func match(_ lines: [LineToMatch]) throws -> [LineItemDTO] {
        try change(lines.map(\.lineItemId), refusal: "Nothing was matched") { [self] line, index, ctx in
            let input = lines[index]
            guard DateConversion.fromDateOnly(input.date) != nil else {
                throw ToolError.invalidInput("The date must be YYYY-MM-DD")
            }
            guard !input.details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolError.invalidInput("The details can't be empty")
            }
            guard !Self.boolValue(line, "pCleared") else {
                throw ToolError.invalidInput("It is already cleared")
            }
            guard Self.relatedSet(line, "pSources").isEmpty else {
                throw ToolError.invalidInput("It already has an import record")
            }
            guard Self.relatedObject(line, "pSecurityLineItem") == nil else {
                throw ToolError.invalidInput("It is an investment line")
            }
            let amount = Self.doubleValue(line, "pTransactionAmount") * Self.doubleValue(line, "pExchangeRate")
            guard abs(amount - NSDecimalNumber(decimal: input.amount).doubleValue) < 0.005 else {
                throw ToolError.invalidInput("Its amount isn't \(input.amount)")
            }
            line.setValue(true, forKey: "pCleared")
            insertSource(
                details: input.details, match: .matched, date: input.date, amount: input.amount,
                of: line, in: ctx)
        }
    }

    /// Reverses `match`: removes the import record it wrote and the cleared mark.
    public func unmatch(_ lines: [LineToUnmatch]) throws -> [LineItemDTO] {
        try change(lines.map(\.lineItemId), refusal: "Nothing was unmatched") { line, index, ctx in
            let sources = Self.relatedSet(line, "pSources")
            guard let source = sources.first else {
                throw ToolError.invalidInput("It has no import record")
            }
            guard sources.count == 1,
                  Self.intValue(source, "pMatchType") == Int(ImportMatch.matched.matchType),
                  Self.stringValue(source, "pDetails") == lines[index].details
            else {
                throw ToolError.invalidInput("Its import record isn't the one to remove")
            }
            ctx.delete(source)
            line.setValue(false, forKey: "pCleared")
        }
    }

    private func change(
        _ lineIds: [Int], refusal: String,
        _ apply: @escaping @Sendable (NSManagedObject, Int, NSManagedObjectContext) throws -> Void
    ) throws -> [LineItemDTO] {
        try performWriteReturning { [self] ctx in
            for (index, id) in lineIds.enumerated() {
                do {
                    guard let line = try fetchByPK(entityName: "LineItem", pk: id, in: ctx) else {
                        throw ToolError.notFound("It doesn't exist")
                    }
                    guard Self.relatedObject(line, "pStatement") == nil else {
                        throw ToolError.invalidInput("It is in a statement")
                    }
                    try apply(line, index, ctx)
                } catch let error as ToolError {
                    throw ToolError.invalidInput("\(refusal), because of line item \(id): \(error)")
                }
            }
        }
        let lines = LineItemRepository(container: container)
        return try lineIds.compactMap { try lines.get(lineItemId: $0) }
    }
}
