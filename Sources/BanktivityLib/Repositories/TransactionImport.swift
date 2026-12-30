import CoreData
import Foundation

/// How Banktivity shows a downloaded line, stored in its import record (`pMatchType`).
public enum ImportMatch: String, Codable, Sendable {
    /// The download created the transaction.
    case new
    /// The download was matched to a transaction that was already there.
    case matched

    var matchType: Int16 {
        switch self {
        case .new: 1
        case .matched: 2
        }
    }
}

public struct ImportedLine: Codable, Sendable {
    public let accountId: Int?
    public let accountName: String?
    public let amount: Decimal
    public let memo: String?
    public let cleared: Bool?
    /// The bank's own description. A line that has one gets an import record.
    public let details: String?
    /// `new` when omitted. Only used with `details`.
    public let match: ImportMatch?

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case accountName = "account_name"
        case amount, memo, cleared, details, match
    }
}

public struct ImportedTransaction: Codable, Sendable {
    public let date: String
    public let title: String
    /// A cash type such as `withdrawal`. Inferred from the lines when omitted.
    public let transactionType: String?
    public let lineItems: [ImportedLine]

    enum CodingKeys: String, CodingKey {
        case date, title
        case transactionType = "transaction_type"
        case lineItems = "line_items"
    }

    public static func decode(_ data: Data) throws -> [ImportedTransaction] {
        do {
            return try JSONDecoder().decode([ImportedTransaction].self, from: data)
        } catch {
            throw ToolError.invalidInput("Not a list of transactions to import: \(error)")
        }
    }
}

extension TransactionRepository {
    /// The source type Banktivity gives the lines of a file it imports.
    static let importSourceType = "ofx"

    /// Creates bank downloads as Banktivity's own import does, with the import record that shows
    /// where a line came from. Everything is saved together: on an error, nothing is created.
    ///
    /// - Returns: the created transactions, in the order given.
    public func importAll(_ transactions: [ImportedTransaction]) throws -> [TransactionDTO] {
        let accounts = AccountRepository(container: container)
        var idsByName: [String: Int] = [:]
        for name in Set(transactions.flatMap(\.lineItems).compactMap(\.accountName)) {
            // an unknown name is reported with its transaction below
            idsByName[name] = try accounts.findByName(name)?.id
        }
        let accountIds = idsByName

        let uniqueIDs: [String] = try performWriteReturning { [self] ctx in
            try transactions.map { transaction in
                do {
                    return try insert(transaction, accountIds: accountIds, in: ctx)
                } catch let error as ToolError {
                    throw ToolError.invalidInput(
                        "Nothing was imported, because of \(transaction.date) \(transaction.title): \(error)")
                }
            }
        }
        return try uniqueIDs.map { uniqueID in
            guard let created = try get(uniqueID: uniqueID) else {
                throw ToolError.notFound("Failed to retrieve an imported transaction")
            }
            return created
        }
    }

    /// Inserts one transaction with its balancing line, and returns its unique ID.
    private func insert(
        _ input: ImportedTransaction, accountIds: [String: Int], in ctx: NSManagedObjectContext
    ) throws -> String {
        guard DateConversion.fromDateOnly(input.date) != nil else {
            throw ToolError.invalidInput("The date must be YYYY-MM-DD")
        }
        guard !input.lineItems.isEmpty else {
            throw ToolError.missingParameter("At least one line item is required")
        }

        let transaction = Self.createObject(entityName: "Transaction", in: ctx)
        let uniqueID = Self.generateUUID()
        transaction.setValue(uniqueID, forKey: "pUniqueID")
        transaction.setValue(input.title, forKey: "pTitle")
        for flag in ["pCleared", "pVoid", "pAdjustment"] { transaction.setValue(false, forKey: flag) }
        Self.setNow(transaction, "pCreationTime")
        Self.setNow(transaction, "pModificationDate")
        Self.setDate(transaction, "pDate", isoString: input.date)

        var total = Decimal.zero
        var bankNet = Decimal.zero
        var bankAccounts: Set<NSManagedObjectID> = []
        var currency: NSManagedObject?

        for item in input.lineItems {
            guard let id = item.accountId ?? item.accountName.flatMap({ accountIds[$0] }),
                  let account = try fetchByPK(entityName: "Account", pk: id, in: ctx) else {
                throw ToolError.notFound("Account not found: \(item.accountId.map(String.init) ?? item.accountName ?? "")")
            }
            let accountClass = Self.intValue(account, "pAccountClass")
            if assetClasses.contains(accountClass) || liabilityClasses.contains(accountClass) {
                bankNet += item.amount
                bankAccounts.insert(account.objectID)
                // Lines are written at an exchange rate of 1.
                let accountCurrency = Self.relatedObject(account, "currency")
                if let currency, let accountCurrency, currency != accountCurrency {
                    throw ToolError.invalidInput("A transfer between two currencies can't be imported")
                }
                currency = currency ?? accountCurrency
            }

            let line = insertLine(amount: item.amount, account: account, of: transaction, in: ctx)
            line.setValue(item.memo, forKey: "pMemo")
            line.setValue(item.cleared ?? false, forKey: "pCleared")
            if let details = item.details {
                insertSource(details: details, match: item.match ?? .new, date: input.date, amount: item.amount, of: line, in: ctx)
            }
            total += item.amount
        }
        guard let currency else {
            throw ToolError.invalidInput("At least one line must be in a bank account that has a currency")
        }
        transaction.setValue(currency, forKey: "pCurrency")
        if total != 0 {
            _ = insertLine(amount: -total, account: nil, of: transaction, in: ctx)
        }

        let type = input.transactionType ?? (bankAccounts.count > 1 ? "transfer" : bankNet < 0 ? "withdrawal" : "deposit")
        transaction.setValue(try cashTransactionType(type, in: ctx), forKey: "pTransactionType")
        return uniqueID
    }

    /// The vault's row for a cash type. Several can share a base type ("Withdrawal" and "POS"): the
    /// one named like the type wins, then the oldest.
    private func cashTransactionType(_ name: String, in ctx: NSManagedObjectContext) throws -> NSManagedObject {
        // Types from 100 on are investments, which need a security.
        guard let baseType = Self.transactionTypeBaseTypeCode(name), baseType < 100 else {
            throw ToolError.invalidInput("\(name) is not a cash transaction type")
        }
        let request = NSFetchRequest<NSManagedObject>(entityName: "TransactionType")
        request.predicate = NSPredicate(format: "pBaseType == %d", baseType)
        let rows = try ctx.fetch(request).sorted { Self.extractPK(from: $0.objectID) < Self.extractPK(from: $1.objectID) }
        guard let row = rows.first(where: { Self.stringValue($0, "pName").lowercased() == name.lowercased() }) ?? rows.first else {
            throw ToolError.notFound("The vault has no transaction type \(name)")
        }
        return row
    }

    private func insertLine(
        amount: Decimal, account: NSManagedObject?, of transaction: NSManagedObject, in ctx: NSManagedObjectContext
    ) -> NSManagedObject {
        let line = Self.createObject(entityName: "LineItem", in: ctx)
        line.setValue(Self.generateUUID(), forKey: "pUniqueID")
        line.setValue(amount as NSDecimalNumber, forKey: "pTransactionAmount")
        line.setValue(1 as NSNumber, forKey: "pExchangeRate")
        line.setValue(0 as NSNumber, forKey: "pRunningBalance")
        line.setValue(false, forKey: "pCleared")
        Self.setNow(line, "pCreationTime")
        line.setValue(account, forKey: "pAccount")
        line.setValue(transaction, forKey: "pTransaction")
        return line
    }

    private func insertSource(
        details: String, match: ImportMatch, date: String, amount: Decimal,
        of line: NSManagedObject, in ctx: NSManagedObjectContext
    ) {
        let source = Self.createObject(entityName: "LineItemSource", in: ctx)
        source.setValue(Self.importSourceType, forKey: "pSourceType")
        source.setValue(Self.generateUUID(), forKey: "pSourceIdentifier")
        source.setValue(details, forKey: "pDetails")
        source.setValue(amount as NSDecimalNumber, forKey: "pAmount")
        Self.setDate(source, "pDate", isoString: date)
        // whole seconds, as Banktivity writes it
        source.setValue(
            Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down)),
            forKey: "pSourceTime")
        source.setValue(match.matchType, forKey: "pMatchType")
        source.setValue(false, forKey: "pMatched")
        source.setValue(true, forKey: "pPermanent")
        source.setValue(line, forKey: "pLineItem")
    }
}
