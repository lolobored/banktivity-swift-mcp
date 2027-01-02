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
