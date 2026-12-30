import CoreData
import Foundation
import Testing
@testable import BanktivityLib

/// Importing a price for a date that already has one: skipped by default, replaced
/// when it differs and `updateExisting` is set.
// Runs on the main actor: see TestVaultHelper for why every suite that
// touches a view context has to.
@MainActor
@Suite("Price import over existing dates", .serialized)
struct PriceImportUpdateTests {

    private struct Fixture {
        let vault: TestVaultHelper.TestVault
        let repo: SecurityRepository

        func load(_ csv: String, updateExisting: Bool = false) throws -> PriceImportResultDTO {
            let file = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("prices-\(UUID().uuidString).csv")
            defer { try? FileManager.default.removeItem(at: file) }
            try csv.write(to: file, atomically: true, encoding: .utf8)
            return try repo.importPricesFromCSV(filePath: file.path, symbol: "UPDT", updateExisting: updateExisting)
        }

        func price(_ date: String) throws -> SecurityPriceDTO {
            let prices = try repo.getPrices(symbol: "UPDT").filter { $0.date == date }
            try #require(prices.count == 1)
            return prices[0]
        }
    }

    private func fixture() throws -> Fixture {
        let vault = try TestVaultHelper.createFreshVault()
        let (usd, _) = try TestVaultHelper.seedCurrencies(in: vault.container)
        _ = try TestVaultHelper.seedSecurity(in: vault.container, symbol: "UPDT", currency: usd)
        return Fixture(vault: vault, repo: SecurityRepository(container: vault.container))
    }

    @Test("without the option an existing price is kept")
    func keepsExistingByDefault() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.load("Date,Close\n2026-01-02,10.5")

        let result = try f.load("Date,Close\n2026-01-02,11.25")

        #expect(result.imported == 0)
        #expect(result.updated == 0)
        #expect(result.skipped == 1)
        #expect(try f.price("2026-01-02").closePrice == 10.5)
    }

    @Test("a different price replaces the existing one, an identical one is skipped")
    func updatesOnlyWhatDiffers() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.load("Date,Close\n2026-01-02,10.5\n2026-01-03,0.933")

        let result = try f.load(
            "Date,Close\n2026-01-02,11.25\n2026-01-03,0.933\n2026-01-04,12", updateExisting: true)

        #expect(result.imported == 1)
        #expect(result.updated == 1)
        #expect(result.skipped == 1)
        #expect(result.totalPrices == 3)
        let updated = try f.price("2026-01-02")
        #expect(updated.closePrice == 11.25)
        #expect(updated.adjustedClosePrice == 11.25)
        #expect(updated.openPrice == 11.25)
        #expect(updated.highPrice == 11.25)
        #expect(updated.lowPrice == 11.25)
        #expect(try f.price("2026-01-03").closePrice == 0.933)
        #expect(try f.price("2026-01-04").closePrice == 12)
    }

    @Test("a date,close file leaves a real open, high, low and volume alone")
    func closeOnlyKeepsOHLCV() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.load("Date,Open,High,Low,Close,Volume\n2026-01-02,10,12,9,11,500")

        let result = try f.load("Date,Close\n2026-01-02,11.5", updateExisting: true)

        #expect(result.updated == 1)
        let price = try f.price("2026-01-02")
        #expect(price.closePrice == 11.5)
        #expect(price.openPrice == 10)
        #expect(price.highPrice == 12)
        #expect(price.lowPrice == 9)
        #expect(price.volume == 500)
    }

    @Test("a full file replaces every field, even when only the high changed")
    func fullRowReplacesOHLCV() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.load("Date,Open,High,Low,Close,Volume\n2026-01-02,10,12,9,11,500")

        let result = try f.load(
            "Date,Open,High,Low,Close,Volume\n2026-01-02,10,13,9,11,800", updateExisting: true)

        #expect(result.updated == 1)
        #expect(try f.price("2026-01-02").highPrice == 13)
        #expect(try f.price("2026-01-02").volume == 800)
    }

    @Test("an update marks the security modified, so Banktivity uploads it")
    func updateMarksSecurityModified() throws {
        let f = try fixture()
        defer { TestVaultHelper.cleanup(f.vault) }
        _ = try f.load("Date,Close\n2026-01-02,10.5")
        let context = f.vault.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "Security")
        request.predicate = NSPredicate(format: "pSymbol == %@", "UPDT")
        func modified() throws -> Date? {
            context.refreshAllObjects()
            return try context.fetch(request).first?.value(forKey: "pModificationDate") as? Date
        }
        let old = Date(timeIntervalSince1970: 0)
        context.refreshAllObjects()
        try #require(try context.fetch(request).first).setValue(old, forKey: "pModificationDate")
        try context.save()

        _ = try f.load("Date,Close\n2026-01-02,11", updateExisting: true)

        #expect(try #require(try modified()) > old)
    }
}
