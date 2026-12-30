import CoreData
import Foundation
import Testing
@testable import BanktivityLib

// Runs on the main actor: see TestVaultHelper.
@Suite("Transaction import", .serialized)
@MainActor
struct TransactionImportTests {

    private struct Fixture {
        let vault: TestVaultHelper.TestVault
        let transactions: TransactionRepository
        let accounts: AccountRepository
        let checking: AccountDTO
        let savings: AccountDTO
    }

    private func fixture() throws -> Fixture {
        let vault = try TestVaultHelper.createFreshVault()
        _ = try TestVaultHelper.seedCurrencies(in: vault.container)
        let ctx = vault.container.viewContext
        for name in ["Deposit", "Withdrawal", "Transfer"] {
            let type = NSEntityDescription.insertNewObject(forEntityName: "TransactionType", into: ctx)
            type.setValue(name, forKey: "pName")
            type.setValue(try #require(TransactionRepository.transactionTypeBaseTypeCode(name.lowercased())), forKey: "pBaseType")
            type.setValue(UUID().uuidString, forKey: "pUniqueID")
        }
        try ctx.save()
        let lineItems = LineItemRepository(container: vault.container)
        let accounts = AccountRepository(container: vault.container)
        return Fixture(
            vault: vault,
            transactions: TransactionRepository(container: vault.container, lineItemRepo: lineItems),
            accounts: accounts,
            checking: try accounts.create(name: "Checking", accountClass: AccountClass.checking, currencyCode: "USD"),
            savings: try accounts.create(name: "Savings", accountClass: AccountClass.savings, currencyCode: "USD")
        )
    }

    private func decode(_ json: String) throws -> [ImportedTransaction] {
        try ImportedTransaction.decode(Data(json.utf8))
    }

    private struct Source: Sendable {
        let details, type, identifier: String
        let amount: Double
        let hasDates, permanent, matched: Bool
        let matchType: Int
    }

    /// A line's import record, or nil when it has none.
    private func source(_ f: Fixture, _ lineId: Int) throws -> Source? {
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            guard let line = try base.fetchByPK(entityName: "LineItem", pk: lineId, in: ctx),
                  let source = BaseRepository.relatedSet(line, "pSources").first else { return nil }
            return Source(
                details: BaseRepository.stringValue(source, "pDetails"),
                type: BaseRepository.stringValue(source, "pSourceType"),
                identifier: BaseRepository.stringValue(source, "pSourceIdentifier"),
                amount: BaseRepository.doubleValue(source, "pAmount"),
                hasDates: source.value(forKey: "pDate") != nil && source.value(forKey: "pSourceTime") != nil,
                permanent: BaseRepository.boolValue(source, "pPermanent"),
                matched: BaseRepository.boolValue(source, "pMatched"),
                matchType: BaseRepository.intValue(source, "pMatchType"))
        }
    }

    @Test("An imported line is cleared and has the import record of a new transaction")
    func newTransaction() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try f.transactions.importAll(decode("""
            [{"date":"2026-10-01","title":"coffee","line_items":[
              {"account_name":"Checking","amount":-4.5,"cleared":true,"details":"SQ *COFFEE 12","match":"new"}]}]
            """))

        let transaction = try #require(created.first)
        #expect(transaction.title == "coffee")
        #expect(transaction.transactionType == "Withdrawal")
        let line = try #require(transaction.lineItems.first { $0.accountId == f.checking.id })
        #expect(line.cleared)
        #expect(line.runningBalance == -4.5)
        let source = try #require(try self.source(f, line.id))
        #expect(source.details == "SQ *COFFEE 12")
        #expect(source.type == "ofx")
        #expect(source.amount == -4.5)
        #expect(!source.identifier.isEmpty)
        #expect(source.hasDates)
        #expect(source.matchType == 1)
        #expect(source.permanent)
        #expect(!source.matched)
        // the balancing line is not the bank's: no record, not cleared
        let other = try #require(transaction.lineItems.first { $0.id != line.id })
        #expect(other.amount == 4.5)
        #expect(!other.cleared)
        #expect(try self.source(f, other.id) == nil)
    }

    @Test("The second side of a transfer can be recorded as matched")
    func matchedTransfer() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try f.transactions.importAll(decode("""
            [{"date":"2026-10-01","title":"transfer","line_items":[
              {"account_name":"Checking","amount":-250,"cleared":true,"details":"OUT","match":"new"},
              {"account_id":\(f.savings.id),"amount":250,"cleared":true,"details":"IN","match":"matched"}]}]
            """))

        let transaction = try #require(created.first)
        #expect(transaction.transactionType == "Transfer")
        #expect(transaction.lineItems.count == 2)
        let types = try [f.checking.id, f.savings.id].map { account in
            let line = try #require(transaction.lineItems.first { $0.accountId == account })
            #expect(line.cleared)
            return try #require(try source(f, line.id)).matchType
        }
        #expect(types == [1, 2])
    }

    @Test("Cents are stored exactly", arguments: ["-4.35", "-1846.68", "0.07", "-28.88"])
    func exactCents(amount: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try f.transactions.importAll(decode("""
            [{"date":"2026-10-01","title":"x","line_items":[{"account_name":"Checking","amount":\(amount),"details":"X"}]}]
            """))

        let id = try #require(created.first?.lineItems.first { $0.accountId == f.checking.id }).id
        let base = BaseRepository(container: f.vault.container)
        let stored = try base.performRead { ctx in
            (try base.fetchByPK(entityName: "LineItem", pk: id, in: ctx)?.value(forKey: "pTransactionAmount") as? NSDecimalNumber)?.stringValue
        }
        #expect(stored == amount)
    }

    @Test("Several transactions keep their order and give the right balances")
    func severalInOrder() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try f.transactions.importAll(decode("""
            [{"date":"2026-10-03","title":"b","line_items":[{"account_name":"Checking","amount":-1,"details":"B"}]},
             {"date":"2026-10-01","title":"a","line_items":[{"account_name":"Checking","amount":10,"details":"A"}]}]
            """))

        #expect(created.map(\.title) == ["b", "a"])
        #expect(created.map { $0.lineItems.first { $0.accountId == f.checking.id }?.runningBalance } == [9, 10])
    }

    @Test("A line without details has no import record and is not cleared")
    func plainLine() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let created = try f.transactions.importAll(decode("""
            [{"date":"2026-10-01","title":"cash","line_items":[{"account_name":"Checking","amount":-20,"memo":"m"}]}]
            """))

        let line = try #require(created.first?.lineItems.first { $0.accountId == f.checking.id })
        #expect(line.memo == "m")
        #expect(!line.cleared)
        #expect(try source(f, line.id) == nil)
    }

    @Test("One bad transaction leaves the vault as it was", arguments: [
        #"{"date":"2026-10-02","title":"x","line_items":[{"account_name":"Nowhere","amount":-1}]}"#,
        #"{"date":"2026-13-45","title":"x","line_items":[{"account_name":"Checking","amount":-1}]}"#,
        #"{"date":"2026-10-02","title":"x","line_items":[]}"#,
        #"{"date":"2026-10-02","title":"x","line_items":[{"account_name":"Checking","amount":-1},{"account_name":"Euro","amount":1}]}"#,
    ])
    func allOrNothing(bad: String) throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.accounts.create(name: "Euro", accountClass: AccountClass.checking, currencyCode: "EUR")
        let good = #"{"date":"2026-10-01","title":"ok","line_items":[{"account_name":"Checking","amount":-1}]}"#

        let error = #expect(throws: ToolError.self) {
            _ = try f.transactions.importAll(try decode("[\(good),\(bad)]"))
        }
        #expect(error.map { "\($0)" }?.contains("Nothing was imported") == true)
        #expect(try f.transactions.list().isEmpty)
    }

    @Test("Input that can't be understood is refused", arguments: [
        "{}", "[", #"[{"title":"no date","line_items":[]}]"#,
        #"[{"date":"2026-10-01","title":"x","line_items":[{"account_name":"Checking","amount":-1,"match":"maybe"}]}]"#,
    ])
    func invalidInput(json: String) throws {
        #expect(throws: ToolError.self) { _ = try decode(json) }
    }
}
