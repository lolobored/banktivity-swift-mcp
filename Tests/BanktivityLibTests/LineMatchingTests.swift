import CoreData
import Foundation
import Testing
@testable import BanktivityLib

// Runs on the main actor: see TestVaultHelper.
@Suite("Line matching", .serialized)
@MainActor
struct LineMatchingTests {

    private struct Fixture {
        let vault: TestVaultHelper.TestVault
        let transactions: TransactionRepository
        let lines: LineItemRepository
        let checking: AccountDTO
        let entry: TransactionDTO

        var line: LineItemDTO { entry.lineItems.first { $0.accountId == checking.id }! }
    }

    /// A transfer of 12.50 entered by hand from Checking to Savings.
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
        let lines = LineItemRepository(container: vault.container)
        let accounts = AccountRepository(container: vault.container)
        let transactions = TransactionRepository(container: vault.container, lineItemRepo: lines)
        let checking = try accounts.create(name: "Checking", accountClass: AccountClass.checking, currencyCode: "USD")
        _ = try accounts.create(name: "Savings", accountClass: AccountClass.savings, currencyCode: "USD")
        let entry = try #require(try transactions.importAll(ImportedTransaction.decode(Data("""
            [{"date":"2026-11-24","title":"loan","line_items":[
              {"account_name":"Checking","amount":-12.50},{"account_name":"Savings","amount":12.50}]}]
            """.utf8))).first)
        return Fixture(vault: vault, transactions: transactions, lines: lines, checking: checking, entry: entry)
    }

    private func match(_ f: Fixture, _ id: Int? = nil, amount: String = "-12.50", details: String = "ECH LOAN 1") throws -> [LineItemDTO] {
        try f.transactions.match(LineToMatch.decode(Data("""
            [{"line_item_id":\(id ?? f.line.id),"amount":\(amount),"date":"2026-11-23","details":"\(details)"}]
            """.utf8)))
    }

    private func unmatch(_ f: Fixture, details: String = "ECH LOAN 1") throws -> [LineItemDTO] {
        try f.transactions.unmatch(LineToUnmatch.decode(Data("""
            [{"line_item_id":\(f.line.id),"details":"\(details)"}]
            """.utf8)))
    }

    /// Details, match type and amount of each of the line's import records.
    private func records(_ f: Fixture, _ id: Int? = nil) throws -> [String] {
        let lineId = id ?? f.line.id
        let base = BaseRepository(container: f.vault.container)
        return try base.performRead { ctx in
            let line = try #require(try base.fetchByPK(entityName: "LineItem", pk: lineId, in: ctx))
            return BaseRepository.relatedSet(line, "pSources").map {
                "\(BaseRepository.stringValue($0, "pDetails")) \(BaseRepository.intValue($0, "pMatchType")) \(BaseRepository.doubleValue($0, "pAmount"))"
            }
        }
    }

    private func change(_ f: Fixture, _ id: Int, _ apply: @escaping @Sendable (NSManagedObject) -> Void) throws {
        let base = BaseRepository(container: f.vault.container)
        try base.performWriteReturning { ctx in
            apply(try #require(try base.fetchByPK(entityName: "LineItem", pk: id, in: ctx)))
        }
    }

    private func refusal(_ call: () throws -> Any) -> String {
        do {
            _ = try call()
            return "accepted"
        } catch {
            return "\(error)"
        }
    }

    @Test("A matched line is cleared and has a matched import record; the rest stays as it was")
    func matches() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let matched = try match(f)

        #expect(matched.map(\.id) == [f.line.id])
        #expect(matched.first?.cleared == true)
        #expect(try records(f) == ["ECH LOAN 1 2 -12.5"])
        let after = try #require(try f.transactions.get(transactionId: f.entry.id))
        #expect(after.title == "loan")
        #expect(after.date == f.entry.date)
        #expect(after.lineItems.map(\.amount) == f.entry.lineItems.map(\.amount))
        let other = try #require(after.lineItems.first { $0.id != f.line.id })
        #expect(!other.cleared)
        #expect(try records(f, other.id).isEmpty)
    }

    @Test("Unmatching gives the line back as it was")
    func unmatches() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try match(f)

        let restored = try unmatch(f)

        #expect(restored.first?.cleared == false)
        #expect(try records(f).isEmpty)
        #expect(refusal { try unmatch(f) }.contains("has no import record"))
    }

    @Test("Matching and unmatching mark the transaction as modified")
    func modified() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        let id = f.entry.id
        let base = BaseRepository(container: f.vault.container)
        func modification() throws -> Date {
            try base.performRead { ctx in
                try #require(try base.fetchByPK(entityName: "Transaction", pk: id, in: ctx)?.value(forKey: "pModificationDate") as? Date)
            }
        }
        let before = try modification()
        Thread.sleep(forTimeInterval: 0.02)
        _ = try match(f)
        let matched = try modification()
        Thread.sleep(forTimeInterval: 0.02)
        _ = try unmatch(f)

        #expect(matched > before)
        #expect(try modification() > matched)
    }

    @Test("A line that can't be matched is refused, and keeps its state")
    func refused() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        #expect(refusal { try match(f, 999_999) }.contains("Nothing was matched"))
        #expect(refusal { try match(f, amount: "-12.51") }.contains("amount"))
        #expect(refusal { try match(f, details: " ") }.contains("details"))
        #expect(try f.lines.get(lineItemId: f.line.id)?.cleared == false)
        #expect(try records(f).isEmpty)

        _ = try match(f)
        #expect(refusal { try match(f) }.contains("already cleared"))
        try change(f, f.line.id) { $0.setValue(false, forKey: "pCleared") }
        #expect(refusal { try match(f) }.contains("import record"))
        #expect(try records(f).count == 1)
    }

    @Test("One refused line keeps the others from being matched")
    func allOrNone() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }

        let message = refusal {
            try f.transactions.match(LineToMatch.decode(Data("""
                [{"line_item_id":\(f.line.id),"amount":-12.50,"date":"2026-11-23","details":"A"},
                 {"line_item_id":999999,"amount":1,"date":"2026-11-23","details":"B"}]
                """.utf8)))
        }

        #expect(message.contains("Nothing was matched"))
        #expect(try f.lines.get(lineItemId: f.line.id)?.cleared == false)
        #expect(try records(f).isEmpty)
    }

    @Test("The amount is compared in the line's own account")
    func otherCurrency() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        try change(f, f.line.id) { $0.setValue(0.9 as NSNumber, forKey: "pExchangeRate") }

        #expect(refusal { try match(f) }.contains("amount"))
        #expect(try match(f, amount: "-11.25").first?.cleared == true)
    }

    @Test("Unmatching refuses a record with another text, or one Banktivity made for a new line")
    func otherRecord() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try match(f)

        #expect(refusal { try unmatch(f, details: "OTHER") }.contains("Nothing was unmatched"))
        #expect(try f.lines.get(lineItemId: f.line.id)?.cleared == true)

        try change(f, f.line.id) { line in
            BaseRepository.relatedSet(line, "pSources").forEach { $0.setValue(Int16(1), forKey: "pMatchType") }
        }
        #expect(refusal { try unmatch(f) }.contains("Nothing was unmatched"))
        #expect(try records(f).count == 1)
    }

    @Test("A line in a statement is neither matched nor unmatched")
    func inStatement() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try match(f)
        let statements = StatementRepository(container: f.vault.container, lineItemRepo: f.lines)
        let statement = try statements.create(
            accountId: f.checking.id, startDate: "2026-11-01", endDate: "2026-11-30",
            beginningBalance: 0, endingBalance: -12.5)
        _ = try statements.reconcileLineItems(statementId: statement.id, lineItemIds: [f.line.id])

        #expect(refusal { try unmatch(f) }.contains("statement"))
        try change(f, f.line.id) { $0.setValue(false, forKey: "pCleared") }
        #expect(refusal { try match(f) }.contains("statement"))
    }

    @Test("An investment line is refused")
    func investment() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        try change(f, f.line.id) { line in
            let security = NSEntityDescription.insertNewObject(forEntityName: "SecurityLineItem", into: line.managedObjectContext!)
            line.setValue(security, forKey: "pSecurityLineItem")
        }

        #expect(refusal { try match(f) }.contains("investment line"))
        #expect(try f.lines.get(lineItemId: f.line.id)?.cleared == false)
    }
}
