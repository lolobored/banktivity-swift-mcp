import CoreData
import Foundation
import Testing
@testable import BanktivityLib

// Runs on the main actor: see TestVaultHelper.
@Suite("Investment import", .serialized)
@MainActor
struct TransactionImportInvestmentTests {

    private struct Fixture {
        let vault: TestVaultHelper.TestVault
        let transactions: TransactionRepository
        let securities: SecurityRepository
        let accounts: AccountRepository
        let funds: AccountDTO
        let dividends: Int
    }

    /// Everything seeded through the view context comes before the accounts: they are created in the
    /// background and change the currency too, so a later save here could conflict with them.
    private func fixture(fundTwice: Bool = false) throws -> Fixture {
        let vault = try TestVaultHelper.createFreshVault()
        let (usd, _) = try TestVaultHelper.seedCurrencies(in: vault.container)
        _ = try TestVaultHelper.seedTransactionTypes(in: vault.container)
        _ = try TestVaultHelper.seedSecurity(in: vault.container, symbol: "FUND", currency: usd)
        if fundTwice {
            _ = try TestVaultHelper.seedSecurity(in: vault.container, symbol: "FUND", currency: usd)
        }
        let ctx = vault.container.viewContext
        for (name, baseType) in [("Deposit", 1), ("Withdrawal", 2), ("Transfer", 3), ("Dividend", 301)] {
            let type = NSEntityDescription.insertNewObject(forEntityName: "TransactionType", into: ctx)
            type.setValue(name, forKey: "pName")
            type.setValue(baseType, forKey: "pBaseType")
            type.setValue(UUID().uuidString, forKey: "pUniqueID")
        }
        let category = NSEntityDescription.insertNewObject(forEntityName: "Category", into: ctx)
        category.setValue("Investment Income", forKey: "pName")
        category.setValue(UUID().uuidString, forKey: "pUniqueID")
        category.setValue(Int16(AccountClass.income), forKey: "pAccountClass")
        category.setValue(false, forKey: "pHidden")
        category.setValue(Date(), forKey: "pCreationTime")
        category.setValue(Date(), forKey: "pModificationDate")
        try ctx.save()
        let accounts = AccountRepository(container: vault.container)
        _ = try accounts.create(name: "Checking", accountClass: AccountClass.checking, currencyCode: "USD")
        return Fixture(
            vault: vault,
            transactions: TransactionRepository(
                container: vault.container, lineItemRepo: LineItemRepository(container: vault.container)),
            securities: SecurityRepository(container: vault.container),
            accounts: accounts,
            funds: try accounts.create(name: "Funds", accountClass: AccountClass.investment, currencyCode: "USD"),
            dividends: BaseRepository.extractPK(from: category.objectID)
        )
    }

    private func importJSON(_ f: Fixture, _ json: String) throws -> [TransactionDTO] {
        try f.transactions.importAll(try ImportedTransaction.decode(Data(json.utf8)))
    }

    private nonisolated static func trade(
        _ type: String, amount: String, account: String = "Funds",
        security: String = #"{"symbol":"fund","shares":100,"price_per_share":10.5,"fee":5}"#
    ) -> String {
        """
        {"date":"2026-11-24","title":"trade","transaction_type":"\(type)","line_items":[
          {"account_name":"\(account)","amount":\(amount),"cleared":true,"details":"REF1","match":"new","security":\(security)}]}
        """
    }

    /// The import record's description and match type, or nil when the line has none.
    private func record(_ f: Fixture, _ lineId: Int) throws -> (details: String, matchType: Int)? {
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            guard let line = try base.fetchByPK(entityName: "LineItem", pk: lineId, in: ctx),
                  let source = BaseRepository.relatedSet(line, "pSources").first else { return nil }
            return (BaseRepository.stringValue(source, "pDetails"), BaseRepository.intValue(source, "pMatchType"))
        }
    }

    /// A figure of the only security line, as stored: reading it as a Double can change the last digit.
    private func stored(_ key: String, _ f: Fixture) throws -> String? {
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            let lines = try ctx.fetch(NSFetchRequest<NSManagedObject>(entityName: "SecurityLineItem"))
            return (lines.first?.value(forKey: key) as? NSDecimalNumber)?.stringValue
        }
    }

    /// Every figure of the only security line that has a value, and the unique ID it links to.
    private func storedValues(_ f: Fixture) throws -> [String: String] {
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            let lines = try ctx.fetch(NSFetchRequest<NSManagedObject>(entityName: "SecurityLineItem"))
            guard lines.count == 1, let line = lines.first else { return [:] }
            let keys = ["pShares", "pAmount", "pPricePerShare", "pCommission", "pIncome", "pPriceMultiplier",
                        "pDistributionType", "pIncomeCategoryLineItemID"]
            return keys.reduce(into: [:]) { values, key in
                values[key] = line.value(forKey: key).map { "\($0)" }
            }
        }
    }

    private func uniqueID(_ f: Fixture, _ lineId: Int) throws -> String? {
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            try base.fetchByPK(entityName: "LineItem", pk: lineId, in: ctx)?.value(forKey: "pUniqueID") as? String
        }
    }

    /// A dividend of the fund, without the category's line.
    private nonisolated static func paidElsewhere(
        type: String = "dividend", bank: String? = "50.25", funds: String = "0",
        security: String = #"{"symbol":"FUND","income":50.25}"#, category: String? = nil
    ) -> String {
        let lines = [
            bank.map { #"{"account_name":"Checking","amount":\#($0),"cleared":true,"details":"GIRO","match":"new"}"# },
            #"{"account_name":"Funds","amount":\#(funds),"cleared":true,"security":\#(security)}"#,
            category,
        ].compactMap { $0 }.joined(separator: ",")
        return #"[{"date":"2026-12-31","title":"Dividend FUND","transaction_type":"\#(type)","line_items":[\#(lines)]}]"#
    }

    @Test("A dividend reaches the account's cash and the fund's income, and is shown as new")
    func dividend() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, """
            [{"date":"2026-12-10","title":"","transaction_type":"dividend","line_items":[
              {"account_name":"Funds","amount":123.45,"cleared":true,"details":"REF0","match":"new",
               "security":{"symbol":"FUND"}},
              {"account_id":\(f.dividends),"amount":-123.45}]}]
            """)

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Dividend")
        #expect(transaction.lineItems.count == 2)
        let line = try #require(transaction.lineItems.first { $0.accountId == f.funds.id })
        #expect(line.cleared)
        #expect(line.runningBalance == 123.45)
        let record = try #require(try self.record(f, line.id))
        #expect(record.details == "REF0")
        #expect(record.matchType == 1)
        let income = try #require(try f.securities.getIncome(accountId: f.funds.id).first)
        #expect(income.amount == 123.45)
        #expect(income.symbol == "FUND")
        #expect(try stored("pPricePerShare", f) == nil)
        let values = try storedValues(f)
        #expect(values == [
            "pShares": "0", "pAmount": "0", "pCommission": "0", "pIncome": "123.45", "pPriceMultiplier": "1",
            "pDistributionType": "0",
        ])
    }

    @Test("A dividend paid into another account is stored as Banktivity does")
    func dividendPaidElsewhere() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(
            f, Self.paidElsewhere(category: #"{"account_id":\#(f.dividends),"amount":-50.25}"#))

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Dividend")
        #expect(transaction.lineItems.count == 3)
        let checking = try #require(transaction.lineItems.first { $0.accountName == "Checking" })
        let funds = try #require(transaction.lineItems.first { $0.accountId == f.funds.id })
        let category = try #require(transaction.lineItems.first { $0.accountId == f.dividends })
        #expect(checking.runningBalance == 50.25)
        #expect(funds.amount == 0)
        #expect(funds.runningBalance == 0)
        #expect(funds.cleared)
        #expect(category.amount == -50.25)
        #expect(try stored("pIncome", f) == "50.25")
        // no shares, amount, price or fee at all, not even 0
        let categoryID = try #require(try uniqueID(f, category.id))
        let values = try storedValues(f)
        #expect(values == [
            "pIncome": "50.25", "pPriceMultiplier": "1", "pDistributionType": "2",
            "pIncomeCategoryLineItemID": categoryID,
        ])
        let record = try #require(try self.record(f, checking.id))
        #expect(record.details == "GIRO")
        #expect(record.matchType == 1)
        #expect(try self.record(f, funds.id) == nil)
        let income = try #require(try f.securities.getIncome(accountId: f.funds.id).first)
        #expect(income.amount == 50.25)
        #expect(income.symbol == "FUND")
    }

    @Test("Income paid into another account that doesn't add up is refused", arguments: [
        (paidElsewhere(funds: "50.25"), "must be 0"),
        (paidElsewhere(bank: "0", security: #"{"symbol":"FUND","income":0}"#), "income must be positive"),
        (paidElsewhere(bank: "-50.25", security: #"{"symbol":"FUND","income":-50.25}"#), "income must be positive"),
        (paidElsewhere(bank: "50.24"), "add up"),
        (paidElsewhere(bank: nil), "add up"),
        (paidElsewhere(bank: nil, category: #"{"account_name":"Funds","amount":50.25}"#), "another account"),
        (paidElsewhere(security: #"{"symbol":"FUND","income":50.25,"shares":1}"#), "no shares"),
        (paidElsewhere(security: #"{"symbol":"FUND","income":50.25,"price_per_share":1}"#), "no shares"),
        (paidElsewhere(security: #"{"symbol":"FUND","income":50.25,"fee":1}"#), "no shares"),
        (paidElsewhere(type: "sell"), "has no income"),
        (paidElsewhere(type: "deposit"), "needs transaction_type"),
    ])
    func refusedPaidElsewhere(bad: String, reason: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let error = #expect(throws: ToolError.self) { _ = try importJSON(f, bad) }
        #expect(error.map { "\($0)" }?.contains(reason) == true)
        #expect(try f.transactions.list().isEmpty)
    }

    @Test("Without a category line, the income points to the balancing line")
    func paidElsewhereUncategorized() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, Self.paidElsewhere())

        let transaction = try #require(created.first)
        #expect(transaction.lineItems.count == 3)
        let checking = try #require(transaction.lineItems.first { $0.accountName == "Checking" })
        let balancing = try #require(
            transaction.lineItems.first { $0.id != checking.id && $0.accountId != f.funds.id })
        #expect(balancing.amount == -50.25)
        let balancingID = try #require(try uniqueID(f, balancing.id))
        #expect(try storedValues(f)["pIncomeCategoryLineItemID"] == balancingID)
    }

    /// A sale whose proceeds go to a category, such as a policy's fee.
    private nonisolated static func paidOut(
        _ type: String = "sell", funds: String = "-50", fees: String = #"{"account_name":"Fees","amount":50}"#,
        fee: String = "0"
    ) -> String {
        """
        [{"date":"2026-12-14","title":"Policy fee FUND","transaction_type":"\(type)","line_items":[
          {"account_name":"Funds","amount":\(funds),"cleared":true,"details":"Policy Fee","match":"new",
           "security":{"symbol":"FUND","shares":40,"price_per_share":1.25,"fee":\(fee)}},
          \(fees)]}]
        """
    }

    private func seedFees(_ f: Fixture) throws {
        let ctx = f.vault.container.viewContext
        let category = NSEntityDescription.insertNewObject(forEntityName: "Category", into: ctx)
        category.setValue("Fees", forKey: "pName")
        category.setValue(UUID().uuidString, forKey: "pUniqueID")
        category.setValue(Int16(AccountClass.expense), forKey: "pAccountClass")
        category.setValue(false, forKey: "pHidden")
        category.setValue(Date(), forKey: "pCreationTime")
        category.setValue(Date(), forKey: "pModificationDate")
        try ctx.save()
    }

    @Test("A sale paid out to a category is stored as Banktivity does")
    func sellPaidOut() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        try seedFees(f)

        let created = try importJSON(f, Self.paidOut())

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Sell")
        // no balancing line
        #expect(transaction.lineItems.count == 2)
        let funds = try #require(transaction.lineItems.first { $0.accountId == f.funds.id })
        let fees = try #require(transaction.lineItems.first { $0.accountName == "Fees" })
        #expect(funds.amount == -50)
        #expect(funds.cleared)
        // the account's cash doesn't move
        #expect(funds.runningBalance == 0)
        #expect(fees.amount == 50)
        let values = try storedValues(f)
        #expect(values == [
            "pShares": "-40", "pAmount": "50", "pPricePerShare": "1.25", "pCommission": "0", "pIncome": "0",
            "pPriceMultiplier": "1", "pDistributionType": "2",
        ])
        #expect(try #require(try self.record(f, funds.id)).details == "Policy Fee")
        let trade = try #require(try f.securities.getTrades(accountId: f.funds.id).first)
        #expect(trade.shares == -40)
        #expect(trade.amount == 50)
    }

    @Test("A sale paid out to a category whose figures disagree is refused", arguments: [
        (paidOut(fees: #"{"account_name":"Fees","amount":49}"#), "must be minus"),
        (paidOut(funds: "0"), "must be minus"),
        (paidOut(funds: "-60", fees: #"{"account_name":"Fees","amount":60}"#), "doesn't agree"),
        (paidOut(funds: "50", fees: #"{"account_name":"Fees","amount":-50}"#), "must be positive"),
        (paidOut(fee: "1"), "no fee"),
        (paidOut(fees: #"{"account_name":"Checking","amount":50}"#), "categories"),
        (paidOut("buy"), "has a single line"),
    ])
    func refusedPaidOut(bad: String, reason: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        try seedFees(f)

        let error = #expect(throws: ToolError.self) { _ = try importJSON(f, bad) }
        #expect(error.map { "\($0)" }?.contains(reason) == true)
        #expect(try f.transactions.list().isEmpty)
    }

    /// A dividend that bought units of the fund itself.
    private nonisolated static func reinvested(
        _ type: String = "dividend", amount: String = "30",
        security: String = #"{"symbol":"FUND","shares":25,"price_per_share":1.2}"#,
        category: String? = #"{"account_name":"Investment Income","amount":-30}"#
    ) -> String {
        let funds = #"{"account_name":"Funds","amount":\#(amount),"cleared":true,"details":"Regular AMC","#
            + #""match":"new","security":\#(security)}"#
        let lines = [funds, category].compactMap { $0 }.joined(separator: ",")
        return #"[{"date":"2026-12-31","title":"Dividend FUND","transaction_type":"\#(type)","line_items":[\#(lines)]}]"#
    }

    @Test("A reinvested dividend is stored as Banktivity does")
    func reinvestedDividend() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, Self.reinvested())

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Dividend")
        // no balancing line
        #expect(transaction.lineItems.count == 2)
        let funds = try #require(transaction.lineItems.first { $0.accountId == f.funds.id })
        let category = try #require(transaction.lineItems.first { $0.accountId == f.dividends })
        #expect(funds.amount == 30)
        #expect(funds.cleared)
        // the account's cash doesn't move
        #expect(funds.runningBalance == 0)
        #expect(category.amount == -30)
        let categoryID = try #require(try uniqueID(f, category.id))
        let values = try storedValues(f)
        #expect(values == [
            "pShares": "25", "pAmount": "-30", "pPricePerShare": "1.2", "pCommission": "0", "pIncome": "30",
            "pPriceMultiplier": "1", "pDistributionType": "3", "pIncomeCategoryLineItemID": categoryID,
        ])
        #expect(try #require(try self.record(f, funds.id)).details == "Regular AMC")
        let trade = try #require(try f.securities.getTrades(accountId: f.funds.id).first)
        #expect(trade.type == "Dividend")
        #expect(trade.shares == 25)
        #expect(trade.amount == -30)
        #expect(try f.securities.getIncome(accountId: f.funds.id).first?.amount == 30)
    }

    @Test("A reinvested dividend whose figures disagree is refused", arguments: [
        (reinvested(security: #"{"symbol":"FUND","shares":25}"#), "positive shares and price_per_share"),
        (reinvested(security: #"{"symbol":"FUND","price_per_share":1.2}"#), "positive shares and price_per_share"),
        (reinvested(security: #"{"symbol":"FUND","shares":0,"price_per_share":1.2}"#), "positive shares"),
        (reinvested(security: #"{"symbol":"FUND","shares":-25,"price_per_share":1.2}"#), "positive shares"),
        (reinvested(security: #"{"symbol":"FUND","shares":25,"price_per_share":1.2,"fee":1}"#), "no fee"),
        (reinvested(amount: "31", category: #"{"account_name":"Investment Income","amount":-31}"#), "doesn't agree"),
        (reinvested(amount: "-30", category: #"{"account_name":"Investment Income","amount":30}"#), "must be positive"),
        (reinvested(category: #"{"account_name":"Investment Income","amount":-29}"#), "must add up to -30"),
        (reinvested(category: nil), "must add up to -30"),
        (reinvested(category: #"{"account_name":"Checking","amount":-30}"#), "must be categories"),
        (reinvested("interest-income"), "no shares"),
    ])
    func refusedReinvested(bad: String, reason: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let error = #expect(throws: ToolError.self) { _ = try importJSON(f, bad) }
        #expect(error.map { "\($0)" }?.contains(reason) == true)
        #expect(try f.transactions.list().isEmpty)
    }

    @Test("A sale's cash is net of the fee, which is stored negative")
    func sell() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, "[\(Self.trade("sell", amount: "1045"))]")

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Sell")
        let line = try #require(transaction.lineItems.first { $0.accountId == f.funds.id })
        #expect(line.runningBalance == 1045)
        #expect(try record(f, line.id)?.matchType == 1)
        #expect(transaction.lineItems.count == 2)
        #expect(transaction.lineItems.first { $0.id != line.id }?.amount == 0)
        let trade = try #require(try f.securities.getTrades(accountId: f.funds.id).first)
        #expect(trade.shares == -100)
        #expect(trade.pricePerShare == 10.5)
        #expect(trade.amount == 1045)
        #expect(trade.commission == -5)
    }

    @Test("A purchase costs the fee on top of the units")
    func buy() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, "[\(Self.trade("buy", amount: "-1055"))]")

        let line = try #require(created.first?.lineItems.first { $0.accountId == f.funds.id })
        #expect(line.runningBalance == -1055)
        let trade = try #require(try f.securities.getTrades(accountId: f.funds.id).first)
        #expect(trade.type == "Buy")
        #expect(trade.shares == 100)
        #expect(trade.amount == -1055)
        #expect(trade.commission == -5)
    }

    @Test("A price rounded to 4 decimals is accepted")
    func roundedPrice() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let security = #"{"symbol":"FUND","shares":1234.57,"price_per_share":80.9999}"#
        _ = try importJSON(f, "[\(Self.trade("buy", amount: "-100000", security: security))]")

        #expect(try stored("pAmount", f) == "-100000")
        #expect(try stored("pShares", f) == "1234.57")
        #expect(try stored("pPricePerShare", f) == "80.9999")
    }

    @Test("Shares rounded to 2 decimals are accepted")
    func roundedShares() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        // 15.92 x 3.14 is 49.9888
        let security = #"{"symbol":"FUND","shares":15.92,"price_per_share":3.14}"#
        _ = try importJSON(f, "[\(Self.trade("sell", amount: "50", security: security))]")

        #expect(try stored("pShares", f) == "-15.92")
    }

    @Test("Cash and investments can be imported together")
    func mixed() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try importJSON(f, """
            [\(Self.trade("sell", amount: "1045")),
             {"date":"2026-11-25","title":"transfer","line_items":[
               {"account_name":"Funds","amount":-45,"details":"FT1","match":"new"},
               {"account_name":"Checking","amount":45,"details":"IN","match":"matched"}]}]
            """)

        #expect(created.map(\.transactionType) == ["Sell", "Transfer"])
        #expect(created.last?.lineItems.first { $0.accountId == f.funds.id }?.runningBalance == 1000)
    }

    @Test("Figures that don't agree are refused, and nothing is created", arguments: [
        // the fee was forgotten
        trade("sell", amount: "1045", security: #"{"symbol":"FUND","shares":100,"price_per_share":10.5}"#),
        // the wrong direction
        trade("buy", amount: "1055"),
        trade("sell", amount: "-1045"),
        trade("sell", amount: "1045", security: #"{"symbol":"FUND","shares":-100,"price_per_share":10.5,"fee":5}"#),
        trade("sell", amount: "1045", security: #"{"symbol":"FUND","shares":100,"price_per_share":0,"fee":5}"#),
        trade("sell", amount: "1055", security: #"{"symbol":"FUND","shares":100,"price_per_share":10.5,"fee":-5}"#),
        trade("sell", amount: "1045", security: #"{"symbol":"FUND"}"#),
        trade("sell", amount: "1045", security: #"{"symbol":"NOWHERE","shares":100,"price_per_share":10.5,"fee":5}"#),
        trade("sell", amount: "1045", account: "Checking"),
        trade("withdrawal", amount: "1045"),
        trade("dividend", amount: "10"),
        trade("dividend", amount: "-10", security: #"{"symbol":"FUND"}"#),
    ])
    func refused(bad: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let error = #expect(throws: ToolError.self) {
            _ = try importJSON(f, "[\(Self.trade("sell", amount: "1045")),\(bad)]")
        }
        #expect(error.map { "\($0)" }?.contains("Nothing was imported") == true)
        #expect(try f.transactions.list().isEmpty)
    }

    @Test("Two securities with the same symbol are refused")
    func ambiguousSymbol() throws {
        let f = try fixture(fundTwice: true)
        defer { TestVaultHelper.cleanup(f.vault) }

        let error = #expect(throws: ToolError.self) {
            _ = try importJSON(f, "[\(Self.trade("sell", amount: "1045"))]")
        }
        #expect(error.map { "\($0)" }?.contains("2 securities have the symbol") == true)
        #expect(try f.transactions.list().isEmpty)
    }

    @Test("An imported trade can be deleted")
    func delete() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        let id = try #require(try importJSON(f, "[\(Self.trade("sell", amount: "1045"))]").first).id

        #expect(try f.transactions.delete(transactionId: id))
        #expect(try f.transactions.list().isEmpty)
        #expect(try f.securities.getTrades(accountId: f.funds.id).isEmpty)
    }
}
