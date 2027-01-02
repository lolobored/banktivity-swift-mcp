// Copyright (c) 2026 Steve Flinter. MIT License.

import ArgumentParser
import BanktivityLib
import CoreData
import Foundation

struct Transactions: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Transaction operations",
        subcommands: [List.self, Search.self, Get.self, Create.self, Import.self, Match.self, Unmatch.self, RepairForex.self, Update.self, Delete.self, SyncInfo.self]
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List transactions")

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "Filter by account ID")
        var accountId: Int?

        @Option(name: .long, help: "Filter by account name (alternative to --account-id)")
        var accountName: String?

        @Option(name: .long, help: "Start date (YYYY-MM-DD)")
        var startDate: String?

        @Option(name: .long, help: "End date (YYYY-MM-DD)")
        var endDate: String?

        @Option(name: .long, help: "Maximum number of transactions")
        var limit: Int?

        @Option(name: .long, help: "Number of transactions to skip")
        var offset: Int?

        @Flag(name: .long, help: "Also report the instant each date is stored at. A date-only value is anchored at 10:00 UTC, so an anchored row reads exactly T10:00:00Z and anything else was written before the anchor or around it.")
        var showInstant: Bool = false

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let accounts = AccountRepository(container: container)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo)

            let resolvedAccountId: Int?
            if accountId != nil || accountName != nil {
                resolvedAccountId = try accounts.resolveAccountId(id: accountId, name: accountName)
            } else {
                resolvedAccountId = nil
            }

            let results = try transactions.list(
                accountId: resolvedAccountId,
                startDate: startDate,
                endDate: endDate,
                limit: limit,
                offset: offset,
                includeInstant: showInstant
            )
            try outputJSON(results, format: parent.format)
        }
    }

    struct Search: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Search transactions")

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "Search query")
        var query: String

        @Option(name: .long, help: "Maximum number of results")
        var limit: Int = 50

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo)

            let results = try transactions.search(query: query, limit: limit)
            try outputJSON(results, format: parent.format)
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Get a transaction by ID")

        @OptionGroup var parent: GlobalOptions

        @Argument(help: "Transaction ID")
        var id: Int

        @Flag(name: .long, help: "Also report the instant each date is stored at. A date-only value is anchored at 10:00 UTC, so an anchored row reads exactly T10:00:00Z and anything else was written before the anchor or around it.")
        var showInstant: Bool = false

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo)

            guard let tx = try transactions.get(transactionId: id, includeInstant: showInstant) else {
                throw ToolError.notFound("Transaction not found: \(id)")
            }
            try outputJSON(tx, format: parent.format)
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a transaction")

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "Account ID for the primary line item")
        var accountId: Int?

        @Option(name: .long, help: "Account name (alternative to --account-id)")
        var accountName: String?

        @Option(name: .long, help: "Transaction date (YYYY-MM-DD)")
        var date: String

        @Option(name: .long, help: "Transaction title/payee")
        var title: String

        @Option(name: .long, parsing: .unconditional, help: "Transaction amount (required unless --line-items is provided)")
        var amount: Double?

        @Option(name: .long, help: "Category ID for the second line item")
        var categoryId: Int?

        @Option(name: .long, help: "Category name (alternative to --category-id)")
        var categoryName: String?

        @Option(name: .long, help: "Optional note")
        var note: String?

        @Option(name: .long, help: "JSON array of line items, e.g. '[{\"account_id\":1,\"amount\":-50},{\"account_name\":\"Food\",\"amount\":50}]'")
        var lineItems: String?

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let writeGuard = BanktivityCLI.createWriteGuard(vaultPath: path)
            try await guardWrite(writeGuard)

            let accounts = AccountRepository(container: container)
            let syncBlobUpdater = SyncBlobUpdater(container: container)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo, syncBlobUpdater: syncBlobUpdater)

            let resolvedLineItems: [(accountId: Int, amount: Double, memo: String?)]

            if let lineItemsJSON = lineItems {
                // Multi-line-item mode
                guard let data = lineItemsJSON.data(using: .utf8),
                      let parsed = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    throw ToolError.invalidInput("--line-items must be a valid JSON array")
                }

                resolvedLineItems = try parsed.map { item in
                    let acctId = try accounts.resolveAccountId(
                        id: item["account_id"] as? Int,
                        name: item["account_name"] as? String
                    )
                    guard let amt = item["amount"] as? Double ?? (item["amount"] as? Int).map(Double.init) else {
                        throw ToolError.missingParameter("Each line item requires an 'amount'")
                    }
                    let memo = item["memo"] as? String
                    return (accountId: acctId, amount: amt, memo: memo)
                }
            } else {
                // Simple mode — require account and amount
                let resolvedAccountId = try accounts.resolveAccountId(id: accountId, name: accountName)
                guard let amount = amount else {
                    throw ToolError.missingParameter("--amount is required (or use --line-items for multi-line-item transactions)")
                }

                var items: [(accountId: Int, amount: Double, memo: String?)] = [
                    (accountId: resolvedAccountId, amount: amount, memo: nil)
                ]

                if categoryId != nil || categoryName != nil {
                    let catId = try accounts.resolveAccountId(id: categoryId, name: categoryName)
                    items.append((accountId: catId, amount: -amount, memo: nil))
                }

                resolvedLineItems = items
            }

            let result = try transactions.create(
                date: date,
                title: title,
                note: note,
                lineItems: resolvedLineItems
            )
            try outputJSON(result, format: parent.format)
        }
    }

    struct Import: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create bank downloads, shown as new or matched like Banktivity's own imports",
            discussion: """
            Reads a JSON array:
              [{"date": "2026-01-31", "title": "payee", "transaction_type": "withdrawal",
                "line_items": [{"account_name": "Checking", "amount": -4.5, "cleared": true,
                                "details": "the bank's description", "match": "new", "memo": null},
                               {"account_id": 12, "amount": 4.5}]}]
            A line with "details" gets an import record; "match" is new (default) or matched.
            A dividend, buy or sell adds a "security" to the investment account's line, whose amount
            is what the account's cash changed by:
              {"transaction_type": "sell", ...
                "line_items": [{"account_name": "Funds", "amount": 995.0, ...
                                "security": {"symbol": "ABC", "shares": 100,
                                             "price_per_share": 10.0, "fee": 5.0}}]}
            Shares and fee are always positive. Income paid into the account itself only has a symbol, and
            may have a category line.
            A dividend paid into another account has an "income", and an amount of 0. The lines of the
            other accounts must add up to it:
              {"transaction_type": "dividend", ...
                "line_items": [{"account_name": "Checking", "amount": 50.25, ...},
                               {"account_name": "Funds", "amount": 0, "cleared": true,
                                "security": {"symbol": "ABC", "income": 50.25}},
                               {"account_id": 12, "amount": -50.25}]}
            A reinvested dividend has the shares it bought and their price. Its other lines are
            categories, and the account's cash doesn't change:
              {"transaction_type": "dividend", ...
                "line_items": [{"account_name": "Funds", "amount": 30.0, ...
                                "security": {"symbol": "ABC", "shares": 25, "price_per_share": 1.2}},
                               {"account_id": 12, "amount": -30.0}]}
            A sell whose proceeds go to a category, such as a fee, has that category's line. The
            investment account's amount is then minus the proceeds, and its cash doesn't change:
              {"transaction_type": "sell", ...
                "line_items": [{"account_name": "Funds", "amount": -50.0, ...
                                "security": {"symbol": "ABC", "shares": 40, "price_per_share": 1.25}},
                               {"account_name": "Fees", "amount": 50.0}]}
            Everything is saved together: on an error, nothing is created.
            """)

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "JSON file to import, or - for standard input")
        var file: String

        func run() async throws {
            let imported = try ImportedTransaction.decode(Transactions.readInput(file))
            try outputJSON(
                try await Transactions.writableTransactions(vault: parent.vault).importAll(imported), format: parent.format)
        }
    }

    struct Match: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Mark lines entered by hand as matched with the bank's download",
            discussion: """
            The input is a JSON array with, for each line, its id, what the bank shows (the amount
            in the account's currency and the date), and the bank's own description:
              [{"line_item_id": 1234, "amount": -4.5, "date": "2026-06-15", "details": "CARD 1234 COFFEE SHOP"}]
            Each line is cleared and gets the import record that shows it as matched. Nothing else of
            its transaction changes. A line that is cleared, in a statement, an investment one, or has
            an import record or another amount is refused.
            Everything is saved together: on an error, nothing is matched.
            """)

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "JSON file with the lines, or - for standard input")
        var file: String

        func run() async throws {
            let lines = try LineToMatch.decode(Transactions.readInput(file))
            try outputJSON(try await Transactions.writableTransactions(vault: parent.vault).match(lines), format: parent.format)
        }
    }

    struct Unmatch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reverse 'transactions match'",
            discussion: """
            The input is a JSON array with each line's id and the description it was matched with:
              [{"line_item_id": 1234, "details": "CARD 1234 COFFEE SHOP"}]
            The import record is removed and the line is no longer cleared. A line in a statement, or
            whose import record is another one, is refused.
            Everything is saved together: on an error, nothing is unmatched.
            """)

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "JSON file with the lines, or - for standard input")
        var file: String

        func run() async throws {
            let lines = try LineToUnmatch.decode(Transactions.readInput(file))
            try outputJSON(try await Transactions.writableTransactions(vault: parent.vault).unmatch(lines), format: parent.format)
        }
    }

    private static func readInput(_ file: String) throws -> Data {
        file == "-"
            ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: (file as NSString).expandingTildeInPath))
    }

    /// Refuses while Banktivity has the vault open.
    private static func writableTransactions(vault: String?) async throws -> TransactionRepository {
        let path = try BanktivityCLI.resolveVaultPath(vault: vault)
        let container = try BanktivityCLI.createContainer(vaultPath: path)
        try await guardWrite(BanktivityCLI.createWriteGuard(vaultPath: path))
        return TransactionRepository(
            container: container, lineItemRepo: LineItemRepository(container: container))
    }

    struct RepairForex: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "repair-forex",
            abstract: "Repair an existing cross-currency transfer"
        )

        @OptionGroup var parent: GlobalOptions

        @Option(name: .long, help: "Existing transaction ID to repair")
        var transactionId: Int

        @Option(name: .long, help: "Source account ID, in the source currency")
        var sourceAccountId: Int

        @Option(name: .long, help: "Target account ID, in the target currency")
        var targetAccountId: Int

        @Option(name: .long, help: "Expense category/account ID for the source-currency fee")
        var feeCategoryId: Int

        @Option(name: .long, help: "Gross source amount debited from the source account")
        var grossSourceAmount: Double

        @Option(name: .long, help: "Fee in the source currency")
        var sourceFeeAmount: Double

        @Option(name: .long, help: "Amount received in the target account currency")
        var targetAmount: Double

        @Option(name: .long, help: "Exchange rate from source-after-fee to target currency")
        var exchangeRate: Double

        @Option(name: .long, help: "Optional replacement title")
        var title: String?

        @Option(name: .long, help: "Optional replacement note")
        var note: String?

        @Option(name: .long, help: "Optional replacement date (YYYY-MM-DD)")
        var date: String?

        @Option(name: .long, help: "Optional source line memo")
        var sourceMemo: String?

        @Option(name: .long, help: "Optional target line memo")
        var targetMemo: String?

        @Option(name: .long, help: "Optional fee line memo")
        var feeMemo: String?

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let writeGuard = BanktivityCLI.createWriteGuard(vaultPath: path)
            try await guardWrite(writeGuard)

            let syncBlobUpdater = SyncBlobUpdater(container: container)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo, syncBlobUpdater: syncBlobUpdater)

            guard let repaired = try transactions.repairForexTransfer(
                transactionId: transactionId,
                sourceAccountId: sourceAccountId,
                targetAccountId: targetAccountId,
                feeCategoryId: feeCategoryId,
                grossSourceAmount: grossSourceAmount,
                sourceFeeAmount: sourceFeeAmount,
                targetAmount: targetAmount,
                exchangeRate: exchangeRate,
                title: title,
                note: note,
                date: date,
                sourceMemo: sourceMemo,
                targetMemo: targetMemo,
                feeMemo: feeMemo
            ) else {
                throw ToolError.notFound("Transaction not found after repair: \(transactionId)")
            }

            try outputJSON(repaired, format: parent.format)
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Update a transaction")

        @OptionGroup var parent: GlobalOptions

        @Argument(help: "Transaction ID")
        var id: Int

        @Option(name: .long, help: "New title")
        var title: String?

        @Option(name: .long, help: "New note")
        var note: String?

        @Option(name: .long, help: "New date (YYYY-MM-DD)")
        var date: String?

        @Flag(name: .long, help: "Mark as cleared")
        var cleared: Bool = false

        @Flag(name: .long, help: "Mark as uncleared")
        var uncleared: Bool = false

        @Option(name: .long, help: "New transaction type. Accepts: \(TransactionRepository.transactionTypeNames). These are the write slugs; a read returns the vault's display name, so `move-shares-out` writes what `Move Shares Out` reads back.")
        var transactionType: String?

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let writeGuard = BanktivityCLI.createWriteGuard(vaultPath: path)
            try await guardWrite(writeGuard)

            let syncBlobUpdater = SyncBlobUpdater(container: container)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo, syncBlobUpdater: syncBlobUpdater)

            let clearedValue: Bool? = cleared ? true : (uncleared ? false : nil)

            guard let updated = try transactions.update(
                transactionId: id,
                title: title,
                note: note,
                date: date,
                cleared: clearedValue,
                transactionType: transactionType
            ) else {
                throw ToolError.notFound("Transaction not found: \(id)")
            }
            try outputJSON(updated, format: parent.format)
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a transaction")

        @OptionGroup var parent: GlobalOptions

        @Argument(help: "Transaction ID")
        var id: Int

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)
            let writeGuard = BanktivityCLI.createWriteGuard(vaultPath: path)
            try await guardWrite(writeGuard)

            let syncBlobUpdater = SyncBlobUpdater(container: container)
            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo, syncBlobUpdater: syncBlobUpdater)

            let deleted = try transactions.delete(transactionId: id)
            if !deleted {
                throw ToolError.notFound("Transaction not found: \(id)")
            }
            try outputJSON(["message": "Transaction \(id) deleted"] as [String: Any], format: parent.format)
        }
    }

    struct SyncInfo: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sync-info",
            abstract: "Show sync record details for a transaction"
        )

        @OptionGroup var parent: GlobalOptions

        @Argument(help: "Transaction ID")
        var id: Int

        func run() async throws {
            let path = try BanktivityCLI.resolveVaultPath(vault: parent.vault)
            let container = try BanktivityCLI.createContainer(vaultPath: path)

            let lineItemRepo = LineItemRepository(container: container)
            let transactions = TransactionRepository(container: container, lineItemRepo: lineItemRepo)
            let syncBlobUpdater = SyncBlobUpdater(container: container)

            // Get the transaction's UUID
            guard let tx = try transactions.get(transactionId: id) else {
                throw ToolError.notFound("Transaction \(id) not found")
            }

            // Look up UUID via Core Data — use pUniqueID predicate search
            let ctx = container.newBackgroundContext()
            nonisolated(unsafe) var uuid: String?
            ctx.performAndWait {
                // Fetch all transactions and find by PK (extracted from objectID URI)
                let request = NSFetchRequest<NSManagedObject>(entityName: "Transaction")
                if let results = try? ctx.fetch(request) {
                    for obj in results {
                        let uri = obj.objectID.uriRepresentation().absoluteString
                        if uri.hasSuffix("/p\(id)") {
                            uuid = obj.value(forKey: "pUniqueID") as? String
                            break
                        }
                    }
                }
            }
            guard let uuid else {
                throw ToolError.notFound("Could not get UUID for transaction \(id)")
            }

            var output: [String: Any] = [
                "transactionId": id,
                "transactionUUID": uuid,
                "title": tx.title,
                "date": tx.date
            ]

            if let syncInfo = syncBlobUpdater.inspectSyncRecord(entityUUID: uuid) {
                output["syncRecord"] = syncInfo
            } else {
                output["syncRecord"] = "NOT FOUND — no SyncedHostedEntity for this UUID"
            }

            let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8)!)
        }
    }
}
