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

/// The fund or share behind an investment account's line. The line's amount is what the account's
/// cash changed by, so after the fee.
public struct ImportedSecurity: Codable, Sendable {
    public let symbol: String
    /// Units bought or sold, always positive: the transaction type says which. None for income.
    public let shares: Decimal?
    public let pricePerShare: Decimal?
    /// What the trade cost on top of (or was taken off) units x price, always positive.
    public let fee: Decimal?
    /// What the fund paid, when that went to another account: the line's amount is then 0. Income
    /// paid into the investment account itself is the line's amount instead.
    public let income: Decimal?

    enum CodingKeys: String, CodingKey {
        case symbol, shares, fee, income
        case pricePerShare = "price_per_share"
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
    /// Makes the transaction an investment one. Only on a line of an investment account.
    public let security: ImportedSecurity?

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case accountName = "account_name"
        case amount, memo, cleared, details, match, security
    }
}

public struct ImportedTransaction: Codable, Sendable {
    public let date: String
    public let title: String
    /// A cash type such as `withdrawal`, inferred from the lines when omitted. With a security:
    /// `buy`, `sell` or an income type such as `dividend`, which has to be given.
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
        let investmentType = try investmentBaseType(input)
        let isTrade = investmentType == 100 || investmentType == 101
        // its proceeds go to categories, such as a fee, and not to the account
        let isPaidOut = isTrade && input.lineItems.count > 1
        let isReinvested = input.lineItems.contains { $0.security.map(Self.isReinvested) ?? false } && !isTrade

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
        var lineAccounts: [NSManagedObjectID] = []
        var paidElsewhere: (income: Decimal, account: NSManagedObjectID, securityLine: NSManagedObject)?
        var categoryLine: NSManagedObject?
        var reinvestedLine: NSManagedObject?

        for item in input.lineItems {
            guard let id = item.accountId ?? item.accountName.flatMap({ accountIds[$0] }),
                  let account = try fetchByPK(entityName: "Account", pk: id, in: ctx) else {
                throw ToolError.notFound("Account not found: \(item.accountId.map(String.init) ?? item.accountName ?? "")")
            }
            lineAccounts.append(account.objectID)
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
            let isCategory = accountClass == AccountClass.income || accountClass == AccountClass.expense
            if item.security != nil {
                guard (AccountClass.investment...AccountClass.hsaInvestment).contains(accountClass) else {
                    throw ToolError.invalidInput("\(Self.stringValue(account, "pName")) is not an investment account")
                }
            } else if (isPaidOut || isReinvested) && !isCategory {
                throw ToolError.invalidInput(
                    "The other lines of a \(isPaidOut ? "sell" : "reinvested dividend") must be categories")
            }

            let line = insertLine(amount: item.amount, account: account, of: transaction, in: ctx)
            line.setValue(item.memo, forKey: "pMemo")
            line.setValue(item.cleared ?? false, forKey: "pCleared")
            if isCategory { categoryLine = categoryLine ?? line }
            if let security = item.security, let investmentType {
                let securityLine = try insertSecurityLine(
                    security, type: investmentType, cash: isPaidOut ? -item.amount : item.amount, of: line, in: ctx)
                if isPaidOut { securityLine.setValue(2 as NSNumber, forKey: "pDistributionType") }
                if isReinvested { reinvestedLine = securityLine }
                if let income = security.income { paidElsewhere = (income, account.objectID, securityLine) }
            }
            if let details = item.details {
                insertSource(details: details, match: item.match ?? .new, date: input.date, amount: item.amount, of: line, in: ctx)
            }
            total += item.amount
        }
        guard let currency else {
            throw ToolError.invalidInput("At least one line must be in a bank account that has a currency")
        }
        transaction.setValue(currency, forKey: "pCurrency")
        if isPaidOut {
            // The lines already balance, as Banktivity writes them: the account's is minus the proceeds.
        } else if isTrade {
            // Banktivity leaves a trade's balancing line at 0: cash comes from the security line.
            _ = insertLine(amount: 0, account: nil, of: transaction, in: ctx)
        } else if total != 0 {
            let balancingLine = insertLine(amount: -total, account: nil, of: transaction, in: ctx)
            categoryLine = categoryLine ?? balancingLine
        }
        reinvestedLine?.setValue(categoryLine?.value(forKey: "pUniqueID"), forKey: "pIncomeCategoryLineItemID")
        if let paidElsewhere {
            guard lineAccounts.filter({ $0 == paidElsewhere.account }).count == 1 else {
                throw ToolError.invalidInput(
                    "An income is paid into another account, so the investment account can only have one line")
            }
            // The investment account's own line is 0, so this is what the other accounts received.
            guard bankNet == paidElsewhere.income else {
                throw ToolError.invalidInput(
                    "The other accounts' amounts add up to \(bankNet), not to the income of \(paidElsewhere.income)")
            }
            paidElsewhere.securityLine.setValue(
                categoryLine?.value(forKey: "pUniqueID"), forKey: "pIncomeCategoryLineItemID")
        }

        let type = input.transactionType ?? (bankAccounts.count > 1 ? "transfer" : bankNet < 0 ? "withdrawal" : "deposit")
        let typeRow = try investmentType.map { try transactionType(type, baseType: $0, in: ctx) }
            ?? cashTransactionType(type, in: ctx)
        transaction.setValue(typeRow, forKey: "pTransactionType")
        return uniqueID
    }

    /// The base type of an investment transaction, after checking that its figures agree. Nil for a
    /// cash transaction.
    /// A dividend with units is one that bought them, rather than being paid out.
    private static func isReinvested(_ security: ImportedSecurity) -> Bool {
        security.income == nil && (security.shares != nil || security.pricePerShare != nil)
    }

    /// How far units x price can be from the real amount: funds are priced to 4 decimals, and their units
    /// often have 2.
    private static func rounding(shares: Decimal, price: Decimal) -> Decimal {
        Decimal(string: "0.01")! + shares * Decimal(string: "0.00005")! + price * Decimal(string: "0.005")!
    }

    private func validateReinvested(
        _ input: ImportedTransaction, line: ImportedLine, security: ImportedSecurity
    ) throws {
        guard let shares = security.shares, shares > 0, let price = security.pricePerShare, price > 0 else {
            throw ToolError.invalidInput("A reinvested dividend needs positive shares and price_per_share")
        }
        guard (security.fee ?? 0) == 0 else {
            throw ToolError.invalidInput("A reinvested dividend has no fee")
        }
        guard line.amount > 0 else {
            throw ToolError.invalidInput("The amount of a reinvested dividend must be positive")
        }
        guard abs(line.amount - shares * price) <= Self.rounding(shares: shares, price: price) else {
            throw ToolError.invalidInput("The amount \(line.amount) doesn't agree with \(shares) x \(price)")
        }
        let categories = input.lineItems.filter { $0.security == nil }.reduce(Decimal.zero) { $0 + $1.amount }
        guard categories == -line.amount else {
            throw ToolError.invalidInput(
                "The categories of a reinvested dividend must add up to \(-line.amount), not to \(categories)")
        }
    }

    private func investmentBaseType(_ input: ImportedTransaction) throws -> Int? {
        let lines = input.lineItems.filter { $0.security != nil }
        guard let line = lines.first, let security = line.security else { return nil }
        guard lines.count == 1 else {
            throw ToolError.invalidInput("Only one line can have a security")
        }
        let name = input.transactionType?.lowercased() ?? ""
        if name == "dividend", Self.isReinvested(security) {
            try validateReinvested(input, line: line, security: security)
            return 301
        }
        if let incomeType = SecurityRepository.incomeBaseTypes[name] {
            if let income = security.income {
                guard line.amount == 0 else {
                    throw ToolError.invalidInput("The amount of a line with an income must be 0")
                }
                guard income > 0 else { throw ToolError.invalidInput("The income must be positive") }
            } else {
                guard line.amount > 0 else {
                    throw ToolError.invalidInput("The amount of a \(name) must be positive")
                }
            }
            guard security.shares == nil, security.pricePerShare == nil, security.fee == nil else {
                throw ToolError.invalidInput("A \(name) has no shares, price or fee")
            }
            return Int(incomeType)
        }

        guard name == "buy" || name == "sell" else {
            throw ToolError.invalidInput(
                "A line with a security needs transaction_type buy, sell or one of: \(SecurityRepository.incomeTypeNames)")
        }
        guard security.income == nil else {
            throw ToolError.invalidInput("A \(name) has no income")
        }
        let isPaidOut = name == "sell" && input.lineItems.count > 1
        guard isPaidOut || input.lineItems.count == 1 else {
            throw ToolError.invalidInput("A \(name) has a single line: its fee goes in the security")
        }
        guard let shares = security.shares, shares > 0, let price = security.pricePerShare, price > 0 else {
            throw ToolError.invalidInput("A \(name) needs positive shares and price_per_share")
        }
        let fee = security.fee ?? 0
        guard fee >= 0 else { throw ToolError.invalidInput("The fee must be positive") }
        // what the trade is worth to whoever receives or pays its cash
        var cash = line.amount
        if isPaidOut {
            cash = input.lineItems.filter { $0.security == nil }.reduce(Decimal.zero) { $0 + $1.amount }
            guard fee == 0 else { throw ToolError.invalidInput("A sell paid out to categories has no fee") }
            guard cash > 0 else {
                throw ToolError.invalidInput("What a sell pays out to categories must be positive")
            }
            guard line.amount == -cash else {
                throw ToolError.invalidInput(
                    "The amount \(line.amount) must be minus what the categories received, \(cash)")
            }
        }
        let expected = (name == "sell" ? shares * price : -(shares * price)) - fee
        guard abs(cash - expected) <= Self.rounding(shares: shares, price: price) else {
            throw ToolError.invalidInput(
                "The amount \(cash) doesn't agree with \(shares) x \(price) and a fee of \(fee)")
        }
        return name == "sell" ? 101 : 100
    }

    /// Holds what an investment line is about. For a trade, its amount is what moves the account's
    /// cash, and a fee is stored negative, as Banktivity does for a buy and a sell alike. Income paid into
    /// another account has distribution type 2, and a reinvested dividend 3: both stay out of the account's cash.
    private func insertSecurityLine(
        _ input: ImportedSecurity, type: Int, cash: Decimal,
        of line: NSManagedObject, in ctx: NSManagedObjectContext
    ) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Security")
        request.predicate = NSPredicate(format: "pSymbol ==[c] %@", input.symbol)
        let found = try ctx.fetch(request)
        guard let security = found.first else {
            throw ToolError.notFound("Security not found: \(input.symbol)")
        }
        guard found.count == 1 else {
            throw ToolError.invalidInput("\(found.count) securities have the symbol \(input.symbol)")
        }

        let isTrade = type == 100 || type == 101
        let isReinvested = !isTrade && Self.isReinvested(input)
        let shares = input.shares ?? 0
        let securityLine = Self.createObject(entityName: "SecurityLineItem", in: ctx)
        func set(_ value: Decimal, _ key: String) {
            securityLine.setValue(value as NSDecimalNumber, forKey: key)
        }
        if let income = input.income {
            // Banktivity leaves these empty, and the model's default is 0: see the price below.
            for key in ["pShares", "pAmount", "pCommission", "pPricePerShare"] {
                securityLine.setValue(nil, forKey: key)
            }
            set(income, "pIncome")
            securityLine.setValue(2 as NSNumber, forKey: "pDistributionType")
        } else {
            set(type == 101 ? -shares : shares, "pShares")
            // what a reinvested dividend earned was spent on its units
            set(isTrade ? cash : isReinvested ? -cash : 0, "pAmount")
            set(isTrade ? 0 : cash, "pIncome")
            set(0 - (input.fee ?? 0), "pCommission")
            if isReinvested { securityLine.setValue(3 as NSNumber, forKey: "pDistributionType") }
            // Never 0: other devices write it into the security's price history.
            securityLine.setValue(input.pricePerShare.map { $0 as NSDecimalNumber }, forKey: "pPricePerShare")
        }
        set(1, "pPriceMultiplier")
        securityLine.setValue(security, forKey: "pSecurity")
        securityLine.setValue(line, forKey: "pLineItem")
        return securityLine
    }

    private func cashTransactionType(_ name: String, in ctx: NSManagedObjectContext) throws -> NSManagedObject {
        // Types from 100 on are investments, which need a security.
        guard let baseType = Self.transactionTypeBaseTypeCode(name), baseType < 100 else {
            throw ToolError.invalidInput("\(name) is not a cash transaction type")
        }
        return try transactionType(name, baseType: baseType, in: ctx)
    }

    /// The vault's row for a type. Several can share a base type ("Withdrawal" and "POS"): the one
    /// named like the type wins, then the oldest.
    private func transactionType(
        _ name: String, baseType: Int, in ctx: NSManagedObjectContext
    ) throws -> NSManagedObject {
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
