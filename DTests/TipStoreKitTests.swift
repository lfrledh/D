import AppKit
import Foundation
import CryptoKit
import Security
import StoreKit
import StoreKitTest
import DWorkbench
import Testing
@testable import UI
@testable import DDesign
import SwiftUI

private typealias Transaction = StoreKit.Transaction

private final class TipStoreKitBundle: NSObject { }

/// Actual StoreKit APIs under an explicit Xcode local configuration. No App Store account or charge.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_TESTS"] == "1"), .serialized)
@MainActor struct TipStoreKitTests {
    /// Two local app-host processes. Read back the journal before any history reload.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_RENAME_STAGE"] != nil))
    func renamePreservesDownloadAndReceipt() async throws {
        let env = ProcessInfo.processInfo.environment
        let uuid = try #require(env["D_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)))
        let stage = try #require(env["D_RENAME_STAGE"])
        let bundle = try #require(Bundle.main.bundleIdentifier)
        let display = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        let executable = try #require(Bundle.main.executableURL).lastPathComponent
        try #require(bundle.hasPrefix("first-test.D.preview.") && bundle.hasSuffix(".D"))
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("Rename-" + uuid.uuidString)
        let file = root.appendingPathComponent("tips.json")
        let checkpoint = root.appendingPathComponent("checkpoint.json")
        let libraryState = root.appendingPathComponent("state")
        let destination = root.appendingPathComponent("files")
        if stage == "before" {
            try #require(!FileManager.default.fileExists(atPath: root.path))
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let library = try await ModelLibrary(stateDirectory: libraryState)
            try await library.configureRoot(at: destination)
            try await library.pauseQueue()
            let tasks = try await library.enqueueDownloads(["qwen35-9b-q4"], startIfIdle: false)
            let id = try #require(tasks.first).id
            try await library.pauseDownload(id)
            let snapshot = await library.snapshot()
            try #require(snapshot.downloads.count == 1 && snapshot.downloads.first?.state == .paused)
            try await library.shutdown()
            let session = try testSession(); defer { session.clearTransactions() }
            let store = owner(root); store.start(); await store.loadProducts()
            try #require(store.localTest)
            store.selectedID = try #require(store.products.first?.id)
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; defer { window.close() }
            await store.purchase(confirmIn: window)
            try #require(store.status == .thanked && store.attempts.count == 1)
            let receipt = try #require(receiptRecords(file).keys.first)
            let data = ["bundle":bundle, "display":display, "executable":executable, "id":id.uuidString, "receipt":receipt]
            try JSONEncoder().encode(data).write(to: checkpoint, options: .withoutOverwriting)
        } else {
            try #require(stage == "after")
            let data = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: checkpoint))
            try #require(data["bundle"] == bundle && data["display"] != display && data["executable"] != executable)
            let library = try await ModelLibrary(stateDirectory: libraryState)
            let tasks = await library.snapshot().downloads
            try #require(tasks.count == 1 && tasks[0].id.uuidString == data["id"])
            #expect(tasks[0].catalogID == "qwen35-9b-q4" && tasks[0].state == .paused)
            try await library.shutdown()
            let store = owner(root)
            #expect(store.attempts.count == 1 && store.attempts.values.first?.phase == .completed)
            let saved = try receiptRecords(file)
            #expect(saved.count == 1 && saved.keys.first == data["receipt"])
        }
        print("RENAME_HOST \(stage) \(display) \(executable) \(bundle) paused=1 savedTip=1")
    }

    @Test func explicitAdditionalPurchaseKeepsPendingAndDisplaysNewVerifiedResult() async throws {
        let session = try await liveTestSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-additional-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let url = root.appendingPathComponent("tips.json")
        // The local ID control must not satisfy the two-receipts assertion.
        // Keep it out of the test account's supported products, cold and warm.
        var tiers = Set((1...5).map { "d.localtest.tip.tier\($0)" })
        if ProcessInfo.processInfo.environment["D_STOREKIT_COMPARE_ID"] == "nonzero" {
            tiers.remove("d.localtest.tip.tier5")
        }
        let store = TipStore(productIDs: tiers, bundleID: Bundle.main.bundleIdentifier ?? "",
                             journalURL: url, localTest: true)
        store.start(); await store.loadProducts()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        store.selectedID = "d.localtest.tip.tier1"
        session.askToBuyEnabled = true
        await store.purchase(confirmIn: window)
        let old = try #require(session.allTransactions().first { $0.pendingAskToBuyConfirmation })
        try endIDControl(session, target: UInt64(old.identifier))
        try #require(store.status == .pending && store.attempts.count == 1)
        store.selectedID = "d.localtest.tip.tier2"
        let cancelled = try #require(store.additionalPurchaseConfirmation())
        store.cancelAdditionalConfirmation(cancelled)
        await store.purchase(confirmIn: window, confirmation: cancelled)
        #expect(session.allTransactions().count == 1 && store.attempts.count == 1)
        let confirmed = try #require(store.additionalPurchaseConfirmation())
        #expect(confirmed.displayPrice == store.selectedProduct?.displayPrice)
        session.askToBuyEnabled = false
        await store.purchase(confirmIn: window, confirmation: confirmed)
        try #require(session.allTransactions().count == 2 && store.attempts.count == 2)
        #expect(store.status == .thanked && store.hasConfirmedLatestPurchase && store.needsAdditionalConfirmation)
        await store.purchase(confirmIn: window, confirmation: confirmed)
        #expect(session.allTransactions().count == 2)
        var received = [UInt64](), rejected = 0
        let monitor = Task { @MainActor in
            for await event in Transaction.updates {
                if Task.isCancelled { return }
                switch event {
                case .verified(let transaction): received.append(transaction.id)
                case .unverified: rejected += 1
                }
            }
        }
        defer { monitor.cancel() }
        await Task.yield()
        try session.approveAskToBuyTransaction(identifier: old.identifier)
        try await wait("old pending verified update", store: store) {
            guard let live = try? receiptRecords(url), live.count == 2 else { return false }
            return live.values.contains { $0["transactionID"] as? String == String(old.identifier) }
        }
        let liveCount = try receiptRecords(url).count
        print("TIP_PENDING_UPDATES old=\(old.identifier) verified=\(received) unverified=\(rejected) receiptsBeforeHistory=\(liveCount)")
        await store.recoverHistory(recheckAccount: true)
        #expect(store.hasConfirmedLatestPurchase && store.attempts.values.filter { $0.phase == .pending }.count == 1)
        #expect(store.attempts.values.filter { $0.phase == .completed }.count == 1)
        let records = try receiptRecords(url)
        #expect(records.count == 2)
        #expect(records.values.contains { $0["transactionID"] as? String == String(old.identifier) })
        let cold = TipStore(productIDs: tiers, bundleID: Bundle.main.bundleIdentifier ?? "", journalURL: url, localTest: true)
        await cold.loadProducts()
        #expect(cold.attempts.count == 2 && cold.hasConfirmedLatestPurchase && cold.needsAdditionalConfirmation)
        #expect(try receiptRecords(url).keys.sorted() == records.keys.sorted())
        #expect(session.allTransactions().count == 2)
        print("TIP_ADDITIONAL_LOCAL cancelNewCalls=0 confirmNewCalls=1 attempts=\(store.attempts.count) receipts=\(records.count) coldNoRepurchase=\(session.allTransactions().count == 2)")
    }
    @Test(arguments: ["USD", "EUR", "GBP", "JPY", "CNY"])
    func localStorefrontReturnsApprovedTierAmountsWithItsOwnFormatting(currency: String) async throws {
        // Local configuration values are placeholders, not a readback of formal
        // price points. One representative EUR storefront is a formatting test.
        let cases: [String: (String, String, [String])] = [
            "USD": ("USA", "en_US", ["1", "5", "10", "50", "100"]),
            "EUR": ("DEU", "de_DE", ["1", "5", "10", "50", "100"]),
            "GBP": ("GBR", "en_GB", ["1", "5", "10", "50", "100"]),
            "JPY": ("JPN", "ja_JP", ["100", "500", "1000", "5000", "10000"]),
            "CNY": ("CHN", "zh_CN", ["5", "10", "20", "50", "100"])
        ]
        let (storefront, locale, amounts) = try #require(cases[currency])
        let original = try #require(Bundle(for: TipStoreKitBundle.self).url(forResource: "Tips", withExtension: "storekit"))
        var configuration = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: original)) as? [String: Any])
        var rows = try #require(configuration["products"] as? [[String: Any]])
        try #require(rows.count == 5)
        for index in rows.indices { rows[index]["displayPrice"] = amounts[index] }
        configuration["products"] = rows
        var settings = try #require(configuration["settings"] as? [String: Any])
        settings["_storefront"] = storefront; settings["_locale"] = locale; configuration["settings"] = settings
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-" + UUID().uuidString + ".storekit")
        try JSONSerialization.data(withJSONObject: configuration).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = try SKTestSession(contentsOf: file)
        session.resetToDefaultState(); session.clearTransactions(); session.disableDialogs = true
        session.storefront = storefront
        defer { session.clearTransactions() }
        let ids = Set((1...5).map { "d.localtest.tip.tier\($0)" })
        let products = try await Product.products(for: ids).sorted { $0.id < $1.id }
        try #require(products.count == 5)
        for (index, product) in products.enumerated() {
            #expect(product.id == "d.localtest.tip.tier\(index + 1)")
            #expect(product.price == Decimal(string: amounts[index]))
            #expect(product.priceFormatStyle.currencyCode == currency)
            #expect(!product.displayPrice.isEmpty)
            print("TIP_CURRENCY_LOCAL \(currency) \(product.id) \(product.displayPrice)")
        }
        #expect(session.allTransactions().isEmpty)
    }
    @Test func fiveActualTierSelectionsPurchaseExactProductsAndJournalReopenWithoutRepurchase() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-StoreKit-five-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let ids = Set((1...5).map { "d.localtest.tip.tier\($0)" })
        let store = TipStore(productIDs: ids, bundleID: Bundle.main.bundleIdentifier ?? "",
                             journalURL: root.appendingPathComponent("tips.json"), localTest: true)
        store.start(); await store.loadProducts()
        try #require(store.products.count == 5 && store.catalogStatus == .available && store.localTest)
        let expected = [Decimal(1), 5, 10, 50, 100]
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        for (index, product) in store.products.enumerated() {
            #expect(product.id == "d.localtest.tip.tier\(index + 1)" && product.type == .consumable)
            #expect(product.price == expected[index] && product.priceFormatStyle.currencyCode == "USD")
            #expect(!product.displayPrice.isEmpty)
            store.selectedID = product.id
            #expect(store.selectedProduct?.id == product.id && store.canPurchase)
            await store.purchase(confirmIn: window)
            try #require(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "Payment did not complete"))
            // Store's public purchase path can only acknowledge a verified SDK
            // result after persistence and finish. Finished consumables need not
            // appear in Transaction.latest; compare its exact durable receipt to
            // the independent local platform transaction instead.
            let journal = try receiptRecords(root.appendingPathComponent("tips.json"))
            let receipt = try #require(journal.values.first { $0["productID"] as? String == product.id })
            let transactionID = try #require((receipt["transactionID"] as? String).flatMap(UInt64.init))
            let transaction = try #require(session.allTransactions().first { UInt64($0.identifier) == transactionID })
            #expect(transaction.productIdentifier == product.id && transaction.state == .purchased)
            #expect(receipt["bundleID"] as? String == Bundle.main.bundleIdentifier)
            #expect(receipt["currency"] as? String == "USD" && receipt["environment"] as? String == AppStore.Environment.xcode.rawValue)
            let amount = try #require(receipt["amount"] as? NSNumber)
            #expect(amount.decimalValue == expected[index])
        }
        let records = try receiptRecords(root.appendingPathComponent("tips.json"))
        #expect(records.count == 5 && Set(records.values.compactMap { $0["productID"] as? String }) == ids)
        await store.recoverHistory(recheckAccount: true)
        let cold = TipStore(productIDs: ids, bundleID: Bundle.main.bundleIdentifier ?? "",
                            journalURL: root.appendingPathComponent("tips.json"), localTest: true)
        await cold.loadProducts()
        let after = try receiptRecords(root.appendingPathComponent("tips.json"))
        #expect(after.count == 5 && session.allTransactions().count == 5)
        #expect(Set(after.keys) == Set(records.keys))
        print("TIP_FIVE exactIDs=5 verifiedLocal=5 recordKeysUnchanged=true purchaseCount=5")
    }
    /// Explicit attended capture only; never a normal suite delay or a real payment.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_PANEL_CAPTURE"] == "1"))
    func localFiveTierPanelNativeCapture() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-panel-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = TipStore(productIDs: Set((1...5).map { "d.localtest.tip.tier\($0)" }),
                             bundleID: Bundle.main.bundleIdentifier ?? "", journalURL: root.appendingPathComponent("tips.json"), localTest: true)
        await store.loadProducts()
        try #require(store.products.count == 5 && store.localTest)
        let suite = "D.TipPanel." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let language = UILanguageStore(settings: defaults, directory: root.appendingPathComponent("LanguagePacks"))
        let window = NSWindow(contentRect: .init(x: 150, y: 150, width: 640, height: 640), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { store.presented = false; window.close() }
        window.contentView = NSHostingView(rootView: Text("StoreKit local test · no real charge").frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(TipPresenter(owner: store)).environment(\.dLanguageStore, language))
        let additional = ProcessInfo.processInfo.environment["D_STOREKIT_ADDITIONAL_CAPTURE"] == "1"
        if additional {
            store.start(); store.selectedID = "d.localtest.tip.tier1"
            session.askToBuyEnabled = true
            await store.purchase(confirmIn: window)
            try #require(store.status == .pending && session.allTransactions().count == 1)
            session.askToBuyEnabled = false
        }
        for locale in ["zh-Hans", "en"] {
            try language.select(locale); window.title = "D Tip QA " + locale
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            store.selectedID = "d.localtest.tip.tier4"; store.presented = true
            try await wait("visible tip panel", store: store) {
                window.isKeyWindow && WorkbenchChildPanels.isPresented(on: window) &&
                    ![.idle, .loading].contains(store.catalogStatus)
            }
            print("TIP_PANEL_READY language=\(locale) pid=\(ProcessInfo.processInfo.processIdentifier) window=\(window.windowNumber)")
            fflush(nil)
            if additional {
                // Attended native actions: cancel in Chinese, confirm once in
                // English, then close the panel. Never enabled in normal runs.
                for _ in 0..<120 {
                    if !store.presented { break }
                    try await Task.sleep(for: .seconds(1))
                }
                #expect(!store.presented, "Attended capture must close the actual panel")
                #expect(session.allTransactions().count == (locale == "zh-Hans" ? 1 : 2))
                print("TIP_PANEL_ACTION language=\(locale) actualTransactions=\(session.allTransactions().count) attempts=\(store.attempts.count)")
            } else {
                try await Task.sleep(for: .seconds(24))
            }
        }
        if additional {
            #expect(store.hasConfirmedLatestPurchase && store.needsAdditionalConfirmation)
        } else {
            #expect(session.allTransactions().isEmpty, "Ordinary visual capture never pays")
        }
    }
    @Test func catalogDefaultsToSecondAvailableTierAndPreservesExplicitChoiceOnRefresh() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-subset-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let ids = Set((1...5).map { "d.localtest.tip.tier\($0)" })
        let store = TipStore(productIDs: ids, bundleID: Bundle.main.bundleIdentifier ?? "",
                             journalURL: root.appendingPathComponent("tips.json"), localTest: true)
        await store.loadProducts()
        let products = store.products
        try #require(store.localTest && products.count == 5)
        #expect(store.selectedID == products[1].id)
        store.selectedID = products[3].id
        store.finishProductLoad([products[3], products[4]])
        #expect(store.catalogStatus == .partial && store.selectedID == products[3].id)
        store.finishProductLoad([products[4], products[0]])
        #expect(store.products.map(\.id) == [products[0].id, products[4].id])
        #expect(store.selectedID == products[4].id)
        store.finishProductLoad([products[0]])
        #expect(store.selectedID == products[0].id)
        store.finishProductLoad([])
        #expect(store.selectedID == nil && !store.canPurchase && session.allTransactions().isEmpty)
    }

    // Opt-in only. Run this test without a cold stage. The eighth case runs
    // in coldUnfinishedRecover, after the cross-process identity and finish checks.
    enum PanelCase: String, CaseIterable, Sendable {
        // Run the two Ask to Buy outcomes in separate Xcode processes for evidence.
        // Xcode may reuse transaction 0 across clearTransactions calls in the same process.
        case declined, success, cancelled, approved, offline, refund, twice
        static var requested: [Self] {
            switch ProcessInfo.processInfo.environment["D_STOREKIT_PANEL_CASE"] {
            case "declined": [.declined]
            case "others": allCases.filter { $0 != .declined }
            default: allCases
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_CLOSE04_CAPTURE"] == "1"
                   && ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == nil),
          arguments: PanelCase.requested)
    func localTipPanelEvidence(scenario: PanelCase) async throws {
        let session = try testSession()
        defer { session.resetToDefaultState(); session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-panel-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let journal = root.appendingPathComponent("tips.json")
        let ids = Set((1...5).map { "d.localtest.tip.tier\($0)" })
        let store = TipStore(productIDs: ids, bundleID: Bundle.main.bundleIdentifier ?? "",
                             journalURL: journal, localTest: true)
        if scenario == .offline {
            try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .loadProducts)
        }
        store.start()
        let window = try await openPanel(store)
        defer { store.presented = false; window.contentView = nil; window.close() }
        if scenario == .offline {
            try #require(store.catalogStatus == .unavailable && store.catalogDiagnostic != nil)
            try #require(store.products.isEmpty && store.selectedID == nil && !store.canPurchase)
            try await capturePanel(scenario.rawValue, store: store, window: window, session: session, journal: journal)
            try await session.setSimulatedError(nil, forAPI: .loadProducts)
            await store.loadProducts()
            #expect(store.catalogStatus == .available && store.canPurchase && store.catalogDiagnostic == nil)
            #expect(store.attempts.isEmpty && session.allTransactions().isEmpty)
            return
        }

        try #require(store.products.count == 5 && store.selectedID == store.products[1].id)
        try #require(store.canPurchase && !store.showsThanks)
        let product = try #require(store.selectedProduct)
        if scenario == .success {
            try await capturePanel("tiers", store: store, window: window, session: session, journal: journal)
        }
        if scenario == .cancelled {
            try await session.setSimulatedError(.generic(.userCancelled), forAPI: .purchase)
        }
        session.askToBuyEnabled = scenario == .approved || scenario == .declined
        await store.purchase(confirmIn: window)

        switch scenario {
        case .cancelled:
            try #require(store.status == .cancelled && !store.showsThanks)
            #expect(store.attempts.values.first?.phase == .cancelled)
            #expect(session.allTransactions().allSatisfy { $0.state == .failed })
            #expect(try receiptRecords(journal).isEmpty)
        case .approved, .declined:
            try #require(store.status == .pending && store.needsAdditionalConfirmation)
            let pending = try #require(session.allTransactions().first)
            try #require(pending.pendingAskToBuyConfirmation && pending.productIdentifier == product.id)
            try await capturePanel(scenario.rawValue + "-pending", store: store, window: window, session: session, journal: journal)
            if scenario == .approved {
                try session.approveAskToBuyTransaction(identifier: pending.identifier)
                try await wait("approval listener", store: store) {
                    store.currentSupportRecords.contains { $0.transactionID == String(pending.identifier) }
                }
                try #require(session.allTransactions().contains { $0.identifier == pending.identifier && $0.state == .purchased })
                let records = try receiptRecords(journal)
                try #require(records.count == 1 && records.values.first?["transactionID"] as? String == String(pending.identifier))
            } else {
                try session.declineAskToBuyTransaction(identifier: pending.identifier)
                try await wait("declined platform request", store: store) {
                    !session.allTransactions().contains { $0.identifier == pending.identifier && $0.pendingAskToBuyConfirmation }
                }
                #expect(session.allTransactions().allSatisfy { $0.state == .failed })
                // Test-harness state and StoreKit's signed history are separate sources.
                // Compare the same local test identity without logging receipt data.
                var verified = 0, revoked = 0, unfinished = 0
                for await case .verified(let item) in Transaction.all where item.id == UInt64(pending.identifier) {
                    verified += 1
                    if item.revocationDate != nil { revoked += 1 }
                }
                for await case .verified(let item) in Transaction.unfinished where item.id == UInt64(pending.identifier) {
                    unfinished += 1
                }
                print("TIP_LOCAL_DECLINE records=\(session.allTransactions().count) failed=\(session.allTransactions().filter { $0.state == .failed }.count) verified=\(verified) revoked=\(revoked) unfinished=\(unfinished) beforeRecovery=\(store.currentSupportRecords.count)")
                await store.recoverHistory(recheckAccount: true)
                #expect(store.currentSupportRecords.isEmpty)
                #expect(try receiptRecords(journal).isEmpty)
            }
            // The SDK's test identifier cannot be used by D to settle an anonymous attempt.
            try #require(store.needsAdditionalConfirmation && !store.showsThanks)
            await store.purchase(confirmIn: window)
            #expect(store.attempts.count == 1 && store.attempts.values.first?.phase == .pending)
            #expect(store.attempts.values.first?.receiptKey == nil)
        case .success, .twice, .refund:
            try #require(store.showsThanks && store.hasConfirmedLatestPurchase)
            if scenario == .twice {
                try #require(WorkbenchChildPanels.requestClose(on: window))
                try await wait("first form dismissed", store: store) {
                    !store.presented && !WorkbenchChildPanels.isPresented(on: window)
                }
                try #require(!store.showsThanks && !store.presented)
                store.presented = true
                try await wait("second form available", store: store) {
                    WorkbenchChildPanels.isPresented(on: window) && store.canPurchase
                }
                try #require(store.canPurchase && !store.showsThanks && store.selectedID == product.id)
                await store.purchase(confirmIn: window)
                try #require(store.showsThanks)
            }
            let expected = scenario == .twice ? 2 : 1
            let paid = session.allTransactions().filter { $0.state == .purchased && $0.productIdentifier == product.id }
            let records = try receiptRecords(journal)
            try #require(paid.count == expected && records.count == expected && store.attempts.count == expected)
            #expect(Set(records.values.compactMap { $0["transactionID"] as? String }) == Set(paid.map { String($0.identifier) }))
            #expect(store.attempts.values.allSatisfy { $0.phase == .completed })
            if scenario == .refund {
                let transaction = try #require(paid.first)
                try session.refundTransaction(identifier: transaction.identifier)
                // Explicit history recovery is separate from automatic refund delivery.
                for _ in 0..<10 {
                    await store.loadProducts()
                    if store.currentSupportRecords.first?.revoked == true { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                let refunded = try receiptRecords(journal)
                try #require(refunded.count == 1 && refunded.values.first?["revoked"] as? Bool == true)
                #expect(refunded.values.first?["transactionID"] as? String == String(transaction.identifier))
                #expect(!store.showsThanks && !store.hasConfirmedLatestPurchase)
                #expect(session.allTransactions().count == 1)
            }
        case .offline:
            Issue.record("Offline scenario must finish before calling purchase")
        }
        try await capturePanel(scenario.rawValue, store: store, window: window, session: session, journal: journal)
    }

    private func openPanel(_ store: TipStore) async throws -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 580),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var ready = false
        defer { if !ready { store.presented = false; window.close() } }
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        store.presented = true
        let container = NSView(frame: window.contentLayoutRect)
        let root = NSHostingView(rootView: Color.clear.modifier(TipPresenter(owner: store))
            .environment(\.dLanguageStore, language))
        window.contentView = container
        root.frame = container.bounds
        root.autoresizingMask = [.width, .height]
        container.addSubview(root)
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await wait("mounted TipPanel with local catalog response", store: store) {
            WorkbenchChildPanels.isPresented(on: window) && ![.idle, .loading].contains(store.catalogStatus)
        }
        try #require(store.localTest && store.recoveryStatus == .ready && WorkbenchChildPanels.isPresented(on: window))
        ready = true
        return window
    }

    private func capturePanel(_ name: String, store: TipStore, window: NSWindow,
                              session: SKTestSession, journal: URL) async throws {
        window.title = "D-CLOSE-04 · tip-" + name
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        print("CLOSE04_CAPTURE \(name) \(window.windowNumber) \(ProcessInfo.processInfo.processIdentifier)")
        fflush(nil)
        try await Task.sleep(for: .milliseconds(1850))
        window.contentView?.layoutSubtreeIfNeeded()
        let surface = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        let host = try #require(surface.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        try #require(!host.bounds.isEmpty && surface.bounds.contains(host.frame) && !host.isHiddenOrHasHiddenAncestor)
        host.layoutSubtreeIfNeeded()
        let saved = FileManager.default.fileExists(atPath: journal.path)
        let receipts = saved ? try receiptRecords(journal) : [:]
        let attempts = saved ? try attemptRecords(journal) : [:]
        let summary: [String: Any] = [
            "case": name, "status": store.status.rawValue, "catalog": store.catalogStatus.rawValue,
            "thanks": store.showsThanks, "protected": store.needsAdditionalConfirmation,
            "attempts": attempts.values.compactMap { $0["phase"] as? String }.sorted(),
            "receipts": receipts.count, "revoked": receipts.values.filter { $0["revoked"] as? Bool == true }.count,
            "platformStates": session.allTransactions().map { $0.state.rawValue }.sorted(),
            "width": host.bounds.width, "height": host.bounds.height
        ]
        let record = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        Testing.Attachment<[UInt8]>.record(Array(record), named: "tip-\(name).json")
        print("TIP_PANEL_LOCAL \(name) receipts=\(receipts.count) attempts=\(attempts.count) protected=\(store.needsAdditionalConfirmation)")
    }

    private func journalObject(_ file: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    private func receiptRecords(_ file: URL) throws -> [String: [String: Any]] {
        let object = try journalObject(file)
        if object["version"] != nil {
            try #require(object["version"] as? Int == 1)
            return try #require(object["receipts"] as? [String: [String: Any]])
        }
        return try #require(object as? [String: [String: Any]])
    }
    private func attemptRecords(_ file: URL) throws -> [String: [String: Any]] {
        try #require(journalObject(file)["attempts"] as? [String: [String: Any]])
    }

    @Test func requestWriteFailureMakesZeroActualStoreKitPurchasesThenOneExplicitRetry() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-request-failure-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        try Data("controlled file blocks journal directory".utf8).write(to: root)
        let store = owner(root); await store.loadProducts()
        store.selectedID = try #require(store.products.first?.id)
        try #require(store.canPurchase)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        #expect(store.status == .failed && session.allTransactions().isEmpty)
        try FileManager.default.removeItem(at: root)
        await store.purchase(confirmIn: window)
        #expect(store.status == .thanked && session.allTransactions().count == 1)
        let file = root.appendingPathComponent("tips.json")
        let receipts = try receiptRecords(file), attempts = try attemptRecords(file)
        let receiptKey = try #require(receipts.keys.first), attempt = try #require(attempts.values.first)
        #expect(receipts.count == 1 && attempts.count == 1 && attempt["phase"] as? String == "completed")
        #expect(attempt["receiptKey"] as? String == receiptKey)
        #expect(attempt["productID"] as? String == store.selectedID)
        print("TIP_REQUEST_WRITE_FAILURE actualPurchasesBeforeRepair=0 afterExplicitRetry=1 exactAssociation=true")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "pending-prepare"))
    func coldPendingRequestPrepare() async throws {
        let file = try coldCheckpoint(), root = file.deletingPathExtension().appendingPathExtension("request")
        try #require(!FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: root.path))
        let session = try testSession(); session.askToBuyEnabled = true
        var prepared = false
        defer { if !prepared { session.clearTransactions(); removeTestRecords(root) } }
        let store = owner(root); await store.loadProducts()
        store.selectedID = try #require(store.products.first?.id)
        try #require(store.localTest && store.canPurchase)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        try #require(store.status == .pending && !store.canPurchase)
        let journal = root.appendingPathComponent("tips.json"), attempts = try attemptRecords(journal)
        let id = try #require(attempts.keys.first), request = try #require(attempts[id])
        try #require(attempts.count == 1 && request["phase"] as? String == "pending" && request["receiptKey"] == nil)
        try #require(try receiptRecords(journal).isEmpty)
        let pending = try #require(session.allTransactions().last)
        try #require(pending.state == .deferred && pending.pendingAskToBuyConfirmation)
        let checkpoint: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier,
            "bundleID": Bundle.main.bundleIdentifier ?? "", "created": Date().timeIntervalSince1970,
            "attemptID": id, "productID": try #require(store.selectedID),
            "scope": try #require(request["scope"] as? [String: Any]), "platformTestIdentifier": pending.identifier]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: file, options: .atomic)
        prepared = true
        print("TIP_PENDING_PREPARE pid=\(ProcessInfo.processInfo.processIdentifier) attempt=\(id) durablePending=true")
        // No finish/clear/reset; the next host reads this exact request and platform session.
    }

    @Test(.enabled(if: ["pending-recover", "pending-refresh"].contains(ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] ?? "")))
    func coldPendingRequestRecover() async throws {
        let file = try coldCheckpoint(), root = file.deletingPathExtension().appendingPathExtension("request")
        let checkpoint = try journalObject(file), previousPID = try #require(checkpoint["pid"] as? Int)
        try #require(previousPID != Int(ProcessInfo.processInfo.processIdentifier))
        try #require(checkpoint["bundleID"] as? String == Bundle.main.bundleIdentifier)
        let created = try #require(checkpoint["created"] as? Double)
        try #require((0...1_800).contains(Date().timeIntervalSince1970 - created))
        let attemptID = try #require(checkpoint["attemptID"] as? String)
        let identifier = try #require((checkpoint["platformTestIdentifier"] as? NSNumber)?.uintValue)
        let configuration = try #require(Bundle(for: TipStoreKitBundle.self).url(forResource: "Tips", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: configuration) // No reset, clear, or new purchase.
        let approvedHistory = ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "pending-refresh"
        let retained = session.allTransactions().contains { $0.identifier == identifier && $0.productIdentifier == checkpoint["productID"] as? String }
        try #require(retained, "Platform cross-host precondition failed; never substitute another transaction")
        if approvedHistory {
            try #require(session.allTransactions().contains { $0.identifier == identifier && $0.state == .purchased }, "History recovery requires the previously approved platform transaction")
        } else {
            try #require(session.allTransactions().contains { $0.identifier == identifier && $0.state == .deferred && $0.pendingAskToBuyConfirmation }, "Approval requires the retained pending platform request")
        }
        let store = owner(root), journal = root.appendingPathComponent("tips.json")
        try #require(store.status == .pending && !store.canPurchase)
        let initial = try attemptRecords(journal)
        try #require(initial.count == 1 && initial[attemptID]?["phase"] as? String == "pending")
        try #require(initial[attemptID]?["productID"] as? String == checkpoint["productID"] as? String)
        let scope = try #require(initial[attemptID]?["scope"] as? [String: String])
        let previousScope = try #require(checkpoint["scope"] as? [String: String])
        try #require(scope == previousScope && scope["bundleID"] == Bundle.main.bundleIdentifier)
        try #require(scope["environment"] == AppStore.Environment.xcode.rawValue && scope["accountID"]?.isEmpty == false)
        // Match the App's listener-before-user-action order. Loading products
        // suspends after start, before this test sends the external approval.
        store.start(); await store.loadProducts(); store.selectedID = checkpoint["productID"] as? String
        try #require(store.localTest && !store.canPurchase)
        // The local test knows which platform request it approved. D's production
        // listener is deliberately not given that test-only association.
        if !approvedHistory {
            try #require(session.allTransactions().contains { $0.identifier == identifier && $0.state == .deferred && $0.pendingAskToBuyConfirmation }, "Recheck the exact pending request immediately before approval")
            print("TIP_PENDING_APPROVE_BEGIN uptime=\(ProcessInfo.processInfo.systemUptime) listenerStarted=true pendingQualified=true")
            try session.approveAskToBuyTransaction(identifier: identifier)
            print("TIP_PENDING_APPROVE_END uptime=\(ProcessInfo.processInfo.systemUptime)")
        }
        try await observeDelivery {
            guard let saved = try? receiptRecords(journal), saved.count == 1 else { return false }
            return saved.values.first?["transactionID"] as? String == String(identifier)
        }
        // Freeze the automatic path before reading history: Transaction.all is
        // an independent recovery observation and may itself synchronize StoreKit.
        let automaticReceipts = try? receiptRecords(journal)
        let automaticallyRecorded = automaticReceipts?.count == 1 &&
            automaticReceipts?.values.first?["transactionID"] as? String == String(identifier)
        print("TIP_PENDING_AUTOMATIC uptime=\(ProcessInfo.processInfo.systemUptime) exactRecorded=\(automaticallyRecorded) count=\(automaticReceipts?.count ?? -1) status=\(store.status) diagnostic=\(store.diagnostic != nil) recoveryDiagnostic=\(store.recoveryDiagnostic != nil)")
        var verifiedHistory = 0, unverifiedHistory = 0, exactHistory = false
        for await result in Transaction.all {
            switch result {
            case .verified(let transaction):
                verifiedHistory += 1
                if transaction.id == UInt64(identifier) { exactHistory = true }
            case .unverified: unverifiedHistory += 1
            }
        }
        print("TIP_PENDING_PLATFORM approvedStates=\(session.allTransactions().map { $0.state.rawValue }) verifiedHistory=\(verifiedHistory) unverifiedHistory=\(unverifiedHistory) exactHistory=\(exactHistory) journalReceipts=\((try? receiptRecords(journal))?.count ?? -1)")
        try #require(automaticallyRecorded, "Approval did not reach D's journal before history inspection; preserve the checkpoint, do not report automatic success or reset the platform session")
        let receipts = try receiptRecords(journal), after = try attemptRecords(journal)
        try #require(receipts.values.first?["transactionID"] as? String == String(identifier))
        try #require(after[attemptID]?["phase"] as? String == "pending" && after[attemptID]?["receiptKey"] == nil)
        try #require(!store.canPurchase && session.allTransactions().count == 1)
        var exactUnfinished = true, unfinishedCount = 0, unverifiedCount = 0
        for index in 0..<20 {
            exactUnfinished = false; unfinishedCount = 0; unverifiedCount = 0
            for await result in Transaction.unfinished {
                unfinishedCount += 1
                switch result {
                case .verified(let transaction): if transaction.id == UInt64(identifier) { exactUnfinished = true }
                case .unverified: unverifiedCount += 1
                }
            }
            if unfinishedCount == 0 { break }
            if index < 19 { try await Task.sleep(for: .milliseconds(100)) }
        }
        try #require(!exactUnfinished && unfinishedCount == 0 && unverifiedCount == 0)
        print("TIP_PENDING_RECOVER oldPID=\(previousPID) pid=\(ProcessInfo.processInfo.processIdentifier) route=\(approvedHistory ? "approved-history" : "approval-after-start") exactRequestRetained=true globalReceiptPersisted=true anonymousPendingStillProtected=true")
        session.clearTransactions(); removeTestRecords(root); try FileManager.default.removeItem(at: file)
    }

    /// Separates cross-host platform delivery from D's listener/history consumers.
    /// Run once after pending-prepare, then use pending-refresh to recover the same record.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "pending-raw-recover"))
    func coldPendingRawListenerWithoutOwner() async throws {
        let file = try coldCheckpoint(), checkpoint = try journalObject(file)
        let previousPID = try #require(checkpoint["pid"] as? Int)
        try #require(previousPID != Int(ProcessInfo.processInfo.processIdentifier))
        try #require(checkpoint["bundleID"] as? String == Bundle.main.bundleIdentifier)
        let created = try #require(checkpoint["created"] as? Double)
        try #require((0...1_800).contains(Date().timeIntervalSince1970 - created))
        let identifier = try #require((checkpoint["platformTestIdentifier"] as? NSNumber)?.uintValue)
        let productID = try #require(checkpoint["productID"] as? String)
        let root = file.deletingPathExtension().appendingPathExtension("request")
        let journal = root.appendingPathComponent("tips.json"), before = try Data(contentsOf: journal)
        let attemptID = try #require(checkpoint["attemptID"] as? String)
        let attempts = try attemptRecords(journal), attempt = try #require(attempts[attemptID])
        try #require(attempts.count == 1 && attempt["phase"] as? String == "pending" && attempt["receiptKey"] == nil)
        try #require(attempt["productID"] as? String == productID && (try receiptRecords(journal)).isEmpty)
        let scope = try #require(attempt["scope"] as? [String: String])
        try #require(scope == checkpoint["scope"] as? [String: String])
        try #require(scope["bundleID"] == Bundle.main.bundleIdentifier && scope["environment"] == AppStore.Environment.xcode.rawValue)
        let configuration = try #require(Bundle(for: TipStoreKitBundle.self).url(forResource: "Tips", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: configuration) // Never reset/clear or create a new purchase here.
        guard case .verified(let app) = try await AppTransaction.shared else {
            Issue.record("A verified local StoreKit app is required before observing pending approval"); return
        }
        try #require(app.environment == .xcode && app.bundleID == Bundle.main.bundleIdentifier)
        try #require(scope["accountID"] == app.appTransactionID,
                     "Cross-host observation must use the same verified local account scope")
        func exactPending() -> Bool {
            session.allTransactions().contains {
                $0.identifier == identifier && $0.productIdentifier == productID &&
                    $0.state == .deferred && $0.pendingAskToBuyConfirmation
            }
        }
        try #require(exactPending(), "Cross-host pending identity must still exist")
        var listening = false, events: [(UInt64, String, Double)] = [], rejected = 0
        let observer = Task { @MainActor in
            listening = true
            print("TIP_PENDING_RAW_LISTEN uptime=\(ProcessInfo.processInfo.systemUptime)")
            for await result in Transaction.updates {
                if Task.isCancelled { return }
                switch result {
                case .verified(let t) where t.environment == .xcode && t.appBundleID == app.bundleID:
                    events.append((t.id, t.productID, ProcessInfo.processInfo.systemUptime))
                default: rejected += 1
                }
            }
        }
        defer { observer.cancel() }
        await Task.yield(); try #require(listening)
        try await Task.sleep(for: .seconds(1))
        try #require(exactPending(), "Recheck the exact request immediately before approval")
        let approval = ProcessInfo.processInfo.systemUptime
        print("TIP_PENDING_RAW_APPROVE uptime=\(approval) identifier=\(identifier)")
        try session.approveAskToBuyTransaction(identifier: identifier)
        try await observeDelivery { events.contains(where: { $0.0 == UInt64(identifier) && $0.1 == productID && $0.2 >= approval }) }
        // Freeze before history: no TipStore, Product load, all/unfinished or finish in this window.
        let automatic = events, automaticRejected = rejected
        print("TIP_PENDING_RAW_FROZEN uptime=\(ProcessInfo.processInfo.systemUptime) events=\(automatic) rejectedOrUnverified=\(automaticRejected)")
        observer.cancel()
        try #require(try Data(contentsOf: journal) == before, "Raw observation must not mutate D's pending record")
        var exactHistory = false
        for await result in Transaction.all {
            if case .verified(let t) = result, t.id == UInt64(identifier), t.productID == productID { exactHistory = true }
        }
        print("TIP_PENDING_RAW_HISTORY exact=\(exactHistory) oldPID=\(previousPID) pid=\(ProcessInfo.processInfo.processIdentifier)")
        #expect(exactHistory)
        #expect(automatic.contains { $0.0 == UInt64(identifier) && $0.1 == productID && $0.2 >= approval },
                "Raw cross-host approval did not yield before history; preserve the checkpoint for exact recovery")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "pending-same-host"))
    func sameHostPendingApprovalHasIndependentListenerEvidence() async throws {
        let session = try testSession(); session.askToBuyEnabled = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-same-host-" + UUID().uuidString)
        var complete = false
        defer { if complete { session.clearTransactions(); removeTestRecords(root) } }
        let store = owner(root); store.start(); await store.loadProducts()
        store.selectedID = try #require(store.products.first?.id)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        let journal = root.appendingPathComponent("tips.json")
        try #require(store.status == .pending && !store.canPurchase)
        let before = try attemptRecords(journal), attemptID = try #require(before.keys.first)
        try #require(before.count == 1 && before[attemptID]?["phase"] as? String == "pending")
        try #require(try receiptRecords(journal).isEmpty)
        let pending = try #require(session.allTransactions().last)
        try #require(pending.state == .deferred && pending.pendingAskToBuyConfirmation)
        print("TIP_SAME_HOST_APPROVE_BEGIN uptime=\(ProcessInfo.processInfo.systemUptime) pendingQualified=true")
        try session.approveAskToBuyTransaction(identifier: pending.identifier)
        print("TIP_SAME_HOST_APPROVE_END uptime=\(ProcessInfo.processInfo.systemUptime)")
        try await observeDelivery {
            guard let saved = try? receiptRecords(journal), saved.count == 1 else { return false }
            return saved.values.first?["transactionID"] as? String == String(pending.identifier)
        }
        // Do not enumerate Transaction.all before freezing listener evidence.
        let automatic = try receiptRecords(journal)
        let exact = automatic.count == 1 && automatic.values.first?["transactionID"] as? String == String(pending.identifier)
        print("TIP_SAME_HOST_AUTOMATIC uptime=\(ProcessInfo.processInfo.systemUptime) exactRecorded=\(exact) count=\(automatic.count) status=\(store.status)")
        try #require(exact, "No exact listener receipt before independent history access; retain the isolated test records")
        let after = try attemptRecords(journal)
        try #require(after[attemptID]?["phase"] as? String == "pending" && after[attemptID]?["receiptKey"] == nil)
        try #require(!store.canPurchase && session.allTransactions().count == 1)
        print("TIP_SAME_HOST protectedAnonymousRequest=true exactGlobalReceipt=true actualPurchaseCount=1")
        complete = true
    }

    /// Isolate the signed history source from panel lifecycle and both listeners.
    /// The separate panel test still requires zero receipt rows after a refusal.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_CLOSE04_CAPTURE"] == "1"))
    func declinedHistorySource() async throws {
        let session = try testSession()
        defer { session.resetToDefaultState(); session.clearTransactions() }
        guard case .verified(let app) = try await AppTransaction.shared else {
            Issue.record("A verified local StoreKit app is required"); return
        }
        try #require(app.environment == .xcode && app.bundleID == Bundle.main.bundleIdentifier)
        let id = "d.localtest.tip.tier2"
        let product = try #require(try await Product.products(for: [id]).first)
        try #require(product.id == id && product.type == .consumable)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func history() async -> Set<String> {
            var result = Set<String>()
            for await case .verified(let row) in Transaction.all
                where row.environment == .xcode && row.productID == id && row.revocationDate == nil {
                result.insert(String(row.id))
            }
            return result
        }
        let initial = await history()
        try #require(initial.isEmpty)
        session.askToBuyEnabled = true
        guard case .pending = try await product.purchase(confirmIn: window) else {
            Issue.record("Expected pending local Ask to Buy"); return
        }
        let pending = try #require(session.allTransactions().first)
        try #require(pending.pendingAskToBuyConfirmation && pending.productIdentifier == id)
        let pendingHistory = await history()
        try session.declineAskToBuyTransaction(identifier: pending.identifier)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-decline-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let file = root.appendingPathComponent("history.json")
        let reader = TipStore(productIDs: [id], bundleID: app.bundleID, journalURL: file, localTest: true)
        try await wait("local refusal", store: reader) {
            session.allTransactions().contains { $0.identifier == pending.identifier && $0.state == .failed }
        }
        let after = await history()
        try #require(!FileManager.default.fileExists(atPath: file.path) && reader.currentSupportRecords.isEmpty)
        await reader.recoverHistory(recheckAccount: true)
        let read = Set(reader.currentSupportRecords.map(\.transactionID))
        let final = await history()
        let stored = FileManager.default.fileExists(atPath: file.path) ? try receiptRecords(file).count : 0
        print("TIP_LOCAL_ISOLATED initial=\(initial.count) pending=\(pendingHistory.count) failed=\(session.allTransactions().filter { $0.state == .failed }.count) after=\(after.count) final=\(final.count) sameID=\(final.contains(String(pending.identifier))) recovered=\(read.count) disk=\(stored)")
        #expect(read == final)
        #expect(read.count == stored)
        #expect(!reader.showsThanks)
    }

    /// Local StoreKit can number its first purchase zero. Reproduce that separately,
    /// then compare a nonzero target with the same assertions and observation window.
    private func liveTestSession() async throws -> SKTestSession {
        let session = try testSession()
        if ProcessInfo.processInfo.environment["D_STOREKIT_COMPARE_ID"] == "nonzero" {
            let tx = try await session.buyProduct(identifier: "d.localtest.tip.tier5")
            try #require(tx.environment == .xcode && tx.appBundleID == Bundle.main.bundleIdentifier)
            await tx.finish()
            // Keep this unrelated transaction until the target exists. Deleting the
            // last local transaction immediately makes StoreKit reuse id zero.
            try #require(session.allTransactions().count == 1)
        }
        return session
    }
    private func endIDControl(_ session: SKTestSession, target: UInt64) throws {
        guard ProcessInfo.processInfo.environment["D_STOREKIT_COMPARE_ID"] == "nonzero" else { return }
        let prior = try #require(session.allTransactions().first { $0.productIdentifier == "d.localtest.tip.tier5" })
        try #require(target > 0 && target != UInt64(prior.identifier))
        try session.deleteTransaction(identifier: prior.identifier)
        try #require(session.allTransactions().count == 1 && session.allTransactions().first.map { UInt64($0.identifier) } == target)
        print("TIP_ID_CONTROL target=\(target)")
    }
    private func testSession() throws -> SKTestSession {
        let file = try #require(Bundle(for: TipStoreKitBundle.self).url(forResource: "Tips", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: file)
        session.resetToDefaultState(); session.clearTransactions(); session.disableDialogs = true
        return session
    }
    private func owner(_ root: URL) -> TipStore {
        TipStore(productIDs:["d.localtest.tip.tier1"],bundleID:Bundle.main.bundleIdentifier ?? "",journalURL:root.appendingPathComponent("tips.json"),localTest:true)
    }
    private func coldCheckpoint() throws -> URL {
        let raw = ProcessInfo.processInfo.environment["D_UI_TEST_SESSION"] ?? ""
        let id = try #require(UUID(uuidString: raw))
        return FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-cold-" + id.uuidString + ".json")
    }

    // Explicitly run these two stages in different test hosts. Ordinary suite
    // runs do not create or consume a cross-process test transaction.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "prepare"))
    func coldUnfinishedPrepare() async throws {
        let file = try coldCheckpoint()
        try #require(!FileManager.default.fileExists(atPath: file.path))
        let session = try testSession()
        var prepared = false
        defer { if !prepared { session.clearTransactions() } }
        guard case .verified(let app) = try await AppTransaction.shared else {
            Issue.record("A verified local StoreKit app is required"); return
        }
        try #require(app.environment == .xcode && app.bundleID == Bundle.main.bundleIdentifier)
        let product = try #require(try await Product.products(for: ["d.localtest.tip.tier1"]).first)
        try #require(product.id == "d.localtest.tip.tier1" && product.type == .consumable)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        guard case .success(.verified(let transaction)) = try await product.purchase(confirmIn: window) else {
            Issue.record("Expected a verified local purchase"); return
        }
        try #require(transaction.environment == .xcode && transaction.appBundleID == app.bundleID && transaction.productID == product.id)
        try #require(session.allTransactions().contains { UInt64($0.identifier) == transaction.id })
        let checkpoint: [String: Any] = ["transactionID": String(transaction.id), "pid": ProcessInfo.processInfo.processIdentifier,
            "bundleID": app.bundleID, "created": Date().timeIntervalSince1970,
            "originalID": String(transaction.originalID), "purchaseDate": transaction.purchaseDate.timeIntervalSince1970,
            "productID": transaction.productID, "environment": transaction.environment.rawValue,
            "appTransactionID": transaction.appTransactionID]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: file, options: .atomic)
        prepared = true
        print("TIP_COLD_PREPARE pid=\(ProcessInfo.processInfo.processIdentifier) verifiedLocal=true acknowledged=false")
        // Intentionally neither finish nor clear. The next host must prove the
        // platform retained this transaction before testing D's recovery.
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_STOREKIT_COLD_STAGE"] == "recover"))
    func coldUnfinishedRecover() async throws {
        let file = try coldCheckpoint()
        let checkpoint = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        defer { try? FileManager.default.removeItem(at: file) }
        let previousPID = try #require(checkpoint["pid"] as? Int)
        try #require(previousPID != Int(ProcessInfo.processInfo.processIdentifier))
        try #require(checkpoint["bundleID"] as? String == Bundle.main.bundleIdentifier)
        let created = try #require(checkpoint["created"] as? Double)
        try #require((0...1_800).contains(Date().timeIntervalSince1970 - created))
        let id = try #require((checkpoint["transactionID"] as? String).flatMap(UInt64.init))
        func matches(_ t: Transaction) -> Bool {
            t.id == id && t.environment == .xcode && t.appBundleID == Bundle.main.bundleIdentifier
                && t.productID == "d.localtest.tip.tier1"
                && String(t.originalID) == checkpoint["originalID"] as? String
                && t.purchaseDate.timeIntervalSince1970 == checkpoint["purchaseDate"] as? Double
                && t.productID == checkpoint["productID"] as? String
                && t.environment.rawValue == checkpoint["environment"] as? String
                && t.appTransactionID == checkpoint["appTransactionID"] as? String
        }
        let config = try #require(Bundle(for: TipStoreKitBundle.self).url(forResource: "Tips", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: config)
        defer { session.clearTransactions() }
        // No reset, clear or new purchase before checking persistence.
        let retained = session.allTransactions().contains { UInt64($0.identifier) == id }
        var unfinishedMatch = false, unfinishedCount = 0
        for await result in Transaction.unfinished {
            unfinishedCount += 1
            if case .verified(let t) = result {
                unfinishedMatch = unfinishedMatch || matches(t)
            }
        }
        print("TIP_COLD_RECOVER oldPID=\(previousPID) pid=\(ProcessInfo.processInfo.processIdentifier) platformRetained=\(retained) unfinishedTotal=\(unfinishedCount) exactUnfinished=\(unfinishedMatch)")
        try #require(retained && unfinishedMatch, "Cross-host platform precondition failed; do not substitute or repurchase a transaction")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-cold-owner-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root); store.start()
        let journal = root.appendingPathComponent("tips.json")
        try await wait("cross-host recovery", store: store) { FileManager.default.fileExists(atPath: journal.path) }
        let records = try receiptRecords(journal)
        #expect(records.count == 1 && records.values.first?["transactionID"] as? String == String(id))
        var remainsUnfinished = true, remainingTotal = 0, remainingUnverified = 0
        for index in 0..<10 {
            remainsUnfinished = false; remainingTotal = 0; remainingUnverified = 0
            for await result in Transaction.unfinished {
                remainingTotal += 1
                switch result {
                case .verified(let t): if matches(t) { remainsUnfinished = true }
                case .unverified: remainingUnverified += 1
                }
            }
            if remainingTotal == 0 { break }
            if index < 9 { try await Task.sleep(for: .milliseconds(100)) }
        }
        print("TIP_COLD_ACK remainingTotal=\(remainingTotal) remainingUnverified=\(remainingUnverified) exactRemaining=\(remainsUnfinished)")
        #expect(!remainsUnfinished && remainingTotal == 0 && remainingUnverified == 0, "Journal recovery alone does not prove acknowledgement")
        #expect(session.allTransactions().count == 1, "Recovery must not purchase again")
        if ProcessInfo.processInfo.environment["D_STOREKIT_CLOSE04_CAPTURE"] == "1" {
            try #require(remainingTotal == 0 && records.count == 1 && records.values.first?["transactionID"] as? String == String(id))
            let window = try await openPanel(store)
            defer { store.presented = false; window.close() }
            try #require(!store.showsThanks && session.allTransactions().count == 1)
            try await capturePanel("cold-recover", store: store, window: window, session: session, journal: journal)
        }
    }
    private func removeTestRecords(_ root: URL) {
        let url = root.appendingPathComponent("tips.json")
        let scope = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "") + ".verified-support-receipts",
            kSecAttrAccount as String: scope]
        let status = SecItemDelete(query as CFDictionary)
        #expect(status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement)
        try? FileManager.default.removeItem(at: root)
    }
    // Do not look up history here. The caller must capture the listener outcome
    // before making any StoreKit call which could synchronize pending events.
    private func observeDelivery(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !condition() && clock.now < deadline {
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(50)))
        }
    }

    private func wait(_ label: String, store: TipStore, _ condition: () -> Bool) async throws {
        try await observeDelivery(condition)
        #expect(condition(), Comment(rawValue: label + ": " + store.status.rawValue + " / " + (store.diagnostic ?? "no diagnostic")))
    }
    @Test func actualProductsPurchaseAndOwnerUnfinishedRecovery() async throws {
        let session = try testSession()
        defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-StoreKit-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root)
        await store.loadProducts()
        #expect(store.products.count == 1 && store.products.first?.type == .consumable)
        #expect(store.localTest, "Local status requires verified StoreKit app environment")
        let product = try #require(store.products.first)
        #expect(!product.displayPrice.isEmpty)
        store.selectedID = product.id
        let window = NSWindow(contentRect:.init(x:0,y:0,width:600,height:400),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn:window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        let firstBytes = try Data(contentsOf:root.appendingPathComponent("tips.json"))
        #expect(try JSONSerialization.jsonObject(with:firstBytes) is [String:Any])
        // A second transaction for the same consumable remains a valid independent tip.
        await store.purchase(confirmIn:window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        let records = try receiptRecords(root.appendingPathComponent("tips.json"))
        #expect(records.count == 2)
        // Simulate process exit after StoreKit accepted but before D acknowledged.
        let result = try await product.purchase(confirmIn: window)
        guard case .success(.verified(let unfinished)) = result else {
            Issue.record("Expected a verified local transaction before simulated interruption"); return
        }
        #expect(!records.values.contains { ($0 as? [String: Any])?["transactionID"] as? String == String(unfinished.id) }, "The interruption must concern a new transaction, not a previously finished ID")
        print("TIP_LOCAL_THIRD id=\(unfinished.id) recorded=\(records.keys.sorted()) testTransactions=\(session.allTransactions().map { "\($0.identifier):\($0.state.rawValue)" })")
        var unfinishedCount = 0, unfinishedContainsCurrent = false
        for await item in Transaction.unfinished {
            unfinishedCount += 1
            if case .verified(let t) = item, t.id == unfinished.id { unfinishedContainsCurrent = true }
        }
        print("TIP_LOCAL_RECOVERY environment=\(unfinished.environment.rawValue) unfinished=\(unfinishedCount) containsCurrent=\(unfinishedContainsCurrent)")
        let cold = owner(root); cold.start()
        try await wait("unfinished recovery", store: cold) { (try? receiptRecords(root.appendingPathComponent("tips.json")))?.count == 3 }
        let recovered = try receiptRecords(root.appendingPathComponent("tips.json"))
        #expect(recovered.count == 3 && recovered.values.contains { ($0 as? [String: Any])?["transactionID"] as? String == String(unfinished.id) })
        #expect(session.allTransactions().count == 3, "Recovery must not purchase again")
    }
    @Test func actualCancellationPendingApprovalAndRefund() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-StoreKit-states-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root); store.start(); await store.loadProducts()
        store.selectedID = try #require(store.products.first?.id)
        let window = NSWindow(contentRect:.init(x:0,y:0,width:600,height:400),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        try await session.setSimulatedError(.generic(.userCancelled), forAPI: .purchase)
        await store.purchase(confirmIn:window)
        #expect(store.status == .cancelled)
        #expect(try receiptRecords(root.appendingPathComponent("tips.json")).isEmpty)
        try await session.setSimulatedError(nil, forAPI: .purchase)
        session.askToBuyEnabled = true
        await store.purchase(confirmIn:window)
        #expect(store.status == .pending && store.canPurchase && store.needsAdditionalConfirmation)
        #expect(try receiptRecords(root.appendingPathComponent("tips.json")).isEmpty)
        let pending = try #require(session.allTransactions().last)
        try session.approveAskToBuyTransaction(identifier:pending.identifier)
        try await wait("approved transaction persisted", store: store) {
            (try? receiptRecords(root.appendingPathComponent("tips.json")))?.count == 1
        }
        let accepted = try receiptRecords(root.appendingPathComponent("tips.json"))
        let acceptedID = try #require(accepted.values.compactMap { ($0 as? [String: Any])?["transactionID"] as? String }.first.flatMap(UInt64.init))
        #expect(acceptedID == UInt64(pending.identifier) && accepted.count == 1)
        let transaction = try #require(session.allTransactions().first { UInt64($0.identifier) == acceptedID })
        #expect(transaction.state == .purchased && transaction.productIdentifier == store.selectedID)
        try await wait("unresolved request stays protected", store: store) { store.status == .uncertain }
        try #require(store.canPurchase && store.needsAdditionalConfirmation)
        let before = store.attempts
        await store.purchase(confirmIn: window)
        #expect(store.attempts == before)
        var exactUnfinished = false, unverifiedUnfinished = 0
        for await result in Transaction.unfinished {
            switch result {
            case .verified(let value): exactUnfinished = exactUnfinished || value.id == acceptedID
            case .unverified: unverifiedUnfinished += 1
            }
        }
        let platformRows = session.allTransactions()
        #expect(!exactUnfinished && unverifiedUnfinished == 0)
        #expect(platformRows.filter { $0.state == .purchased }.count == 1)
        #expect(store.attempts.values.filter { $0.phase == .cancelled }.count == 1)
        #expect(platformRows.allSatisfy { UInt64($0.identifier) == acceptedID || $0.state == .failed })
        try session.refundTransaction(identifier:transaction.identifier)
        print("TIP_LOCAL_REFUND requested=\(acceptedID) facts=\(session.allTransactions().map { "\($0.identifier):\($0.state.rawValue):\($0.cancelDate != nil)" })")
        // Local refund notifications have a separately recorded delivery failure.
        // Qualify the platform's exact verified history before testing explicit Reload.
        var platformHasRevocation = false
        for index in 0..<5 {
            for await result in Transaction.all {
                if case .verified(let value) = result, value.id == acceptedID, value.revocationDate != nil { platformHasRevocation = true }
            }
            if platformHasRevocation { break }
            if index < 4 { try await Task.sleep(for: .milliseconds(200)) }
        }
        try #require(platformHasRevocation, "Platform history must expose the exact refund; no injected fact substitutes for it")
        await store.recoverHistory(recheckAccount: true)
        #expect(store.status == .uncertain && store.canPurchase && store.needsAdditionalConfirmation)
        await store.purchase(confirmIn: window)
        #expect(store.attempts == before && session.allTransactions().count == platformRows.count)
        try await wait("exact approved transaction refund persisted", store: store) {
            guard let records = try? receiptRecords(root.appendingPathComponent("tips.json")) else { return false }
            return records.values.contains { $0["transactionID"] as? String == String(acceptedID) && $0["revoked"] as? Bool == true }
        }
        if case .verified(let latest)? = await Transaction.latest(for: "d.localtest.tip.tier1") {
            print("TIP_LOCAL_REFUND latestRevoked=\(latest.revocationDate != nil) environment=\(latest.environment.rawValue)")
        } else { print("TIP_LOCAL_REFUND no verified latest transaction") }
    }

    // Run each isolated test in a fresh test host. These observers never acknowledge
    // transactions; they distinguish StoreKit delivery from D's journal handling.
    @Test func isolatedFirstUnfinishedRecovery() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-first-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root); await store.loadProducts()
        #expect(store.localTest)
        let product = try #require(store.products.first)
        var observed: [UInt64] = []
        let observer = Task { @MainActor in
            for await result in Transaction.updates {
                if Task.isCancelled { return }
                if case .verified(let t) = result { observed.append(t.id) }
            }
        }
        defer { observer.cancel() }
        await Task.yield()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        guard case .success(.verified(let first)) = try await product.purchase(confirmIn: window) else {
            Issue.record("Expected the first verified local purchase"); return
        }
        var unfinishedIDs: [UInt64] = [], unfinishedTotal = 0, unfinishedUnverified = 0
        for await result in Transaction.unfinished {
            unfinishedTotal += 1
            switch result {
            case .verified(let t): unfinishedIDs.append(t.id)
            case .unverified: unfinishedUnverified += 1
            }
        }
        print("TIP_ISOLATED_FIRST id=\(first.id) unfinished=\(unfinishedIDs) total=\(unfinishedTotal) unverified=\(unfinishedUnverified) rawUpdates=\(observed)")
        #expect(unfinishedIDs.contains(first.id))
        store.start()
        try await wait("isolated first recovery", store: store) { FileManager.default.fileExists(atPath: root.appendingPathComponent("tips.json").path) }
        let file = root.appendingPathComponent("tips.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        if FileManager.default.fileExists(atPath: file.path) {
            let records = try receiptRecords(file)
            #expect(records.count == 1 && records.values.contains { ($0 as? [String: Any])?["transactionID"] as? String == String(first.id) })
        }
        #expect(session.allTransactions().count == 1, "Recovery never purchases again")
    }

    @Test func isolatedRefundRecorded() async throws {
        let session = try await liveTestSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-refund-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root); store.start(); await store.loadProducts()
        #expect(store.localTest)
        store.selectedID = try #require(store.products.first?.id)
        var revokedIDs: [UInt64] = [], updateTotal = 0, updateUnverified = 0
        let observer = Task { @MainActor in
            for await result in Transaction.updates {
                if Task.isCancelled { return }
                updateTotal += 1
                switch result {
                case .verified(let t): if t.revocationDate != nil { revokedIDs.append(t.id) }
                case .unverified: updateUnverified += 1
                }
            }
        }
        defer { observer.cancel() }
        await Task.yield()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        let file = root.appendingPathComponent("tips.json")
        let initial = try receiptRecords(file)
        let id = try #require(initial.values.compactMap { ($0 as? [String: Any])?["transactionID"] as? String }.first.flatMap(UInt64.init))
        let transaction = try #require(session.allTransactions().first { UInt64($0.identifier) == id })
        try endIDControl(session, target: id)
        try session.refundTransaction(identifier: transaction.identifier)
        try await observeDelivery { revokedIDs.contains(id) && store.status == .idle }
        let records = try receiptRecords(file)
        let journalRevoked = records.values.first { $0["transactionID"] as? String == String(id) }?["revoked"] as? Bool
        let systemRevoked = session.allTransactions().first { UInt64($0.identifier) == id }?.cancelDate != nil
        // Freeze the automatic-listener result before explicit history reads,
        // which may themselves cause the local StoreKit service to synchronize.
        let automaticRevokedIDs = revokedIDs, automaticStatus = store.status
        let automaticUpdateTotal = updateTotal, automaticUpdateUnverified = updateUnverified
        var historyTotal = 0, historyUnverified = 0, historyTargetRevoked = false
        for await item in Transaction.all {
            historyTotal += 1
            switch item {
            case .verified(let t): if t.id == id { historyTargetRevoked = t.revocationDate != nil }
            case .unverified: historyUnverified += 1
            }
        }
        var latestVerified = false, latestTargetRevoked = false
        if case .verified(let t)? = await Transaction.latest(for: "d.localtest.tip.tier1") {
            latestVerified = true; latestTargetRevoked = t.id == id && t.revocationDate != nil
        }
        print("TIP_ISOLATED_REFUND id=\(id) rawRevoked=\(automaticRevokedIDs) updateTotal=\(automaticUpdateTotal) updateUnverified=\(automaticUpdateUnverified) journalRevoked=\(String(describing: journalRevoked)) systemRevoked=\(systemRevoked) historyTotal=\(historyTotal) historyUnverified=\(historyUnverified) historyTargetRevoked=\(historyTargetRevoked) latestVerified=\(latestVerified) latestTargetRevoked=\(latestTargetRevoked)")
        #expect(automaticRevokedIDs.contains(id))
        #expect(records.values.first { $0["transactionID"] as? String == String(id) }?["revoked"] as? Bool == true)
        #expect(automaticStatus == .idle)
    }
    /// A single platform observer, without a TipStore owner, bounds the local
    /// refund-delivery failure independently of D's merge and persistence path.
    @Test func isolatedRawRefundWithoutOwner() async throws {
        let session = try await liveTestSession(); defer { session.clearTransactions() }
        guard case .verified(let app) = try await AppTransaction.shared else {
            Issue.record("A verified local StoreKit app is required before purchasing"); return
        }
        try #require(app.environment == .xcode && app.bundleID == Bundle.main.bundleIdentifier)
        let product = try #require(try await Product.products(for: ["d.localtest.tip.tier1"]).first)
        try #require(product.id == "d.localtest.tip.tier1" && product.type == .consumable)
        var revokedIDs: [UInt64] = [], verifiedIDs: [UInt64] = [], updateTotal = 0, updateUnverified = 0
        let observer = Task { @MainActor in
            for await result in Transaction.updates {
                if Task.isCancelled { return }
                updateTotal += 1
                switch result {
                case .verified(let t): verifiedIDs.append(t.id); if t.revocationDate != nil { revokedIDs.append(t.id) }
                case .unverified: updateUnverified += 1
                }
            }
        }
        defer { observer.cancel() }
        await Task.yield()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        guard case .success(.verified(let purchase)) = try await product.purchase(confirmIn: window) else {
            Issue.record("Expected a verified local purchase without a D owner"); return
        }
        try #require(purchase.environment == .xcode && purchase.productID == product.id && purchase.appBundleID == app.bundleID)
        await purchase.finish()
        let transaction = try #require(session.allTransactions().first { UInt64($0.identifier) == purchase.id })
        try endIDControl(session, target: purchase.id)
        let beforeRefundTotal = updateTotal, beforeRefundUnverified = updateUnverified
        try session.refundTransaction(identifier: transaction.identifier)
        try await observeDelivery { revokedIDs.contains(purchase.id) }
        let automaticIDs = revokedIDs
        let automaticDelta = updateTotal - beforeRefundTotal
        let automaticUnverifiedDelta = updateUnverified - beforeRefundUnverified
        let systemRevoked = session.allTransactions().first { UInt64($0.identifier) == purchase.id }?.cancelDate != nil
        // History reads happen only after the automatic observation is frozen.
        #expect(automaticIDs.contains(purchase.id), "The raw automatic path must deliver the refund without explicit history reads")
        // Keep the captured refund window independent of a control event and history reads.
        // The same iterator should also see approval of a subsequent pending purchase.
        let control = try #require(try await Product.products(for: ["d.localtest.tip.tier2"]).first)
        session.askToBuyEnabled = true
        guard case .pending = try await control.purchase(confirmIn: window) else {
            Issue.record("Missing local pending approval control"); return
        }
        let pending = try #require(session.allTransactions().first { $0.pendingAskToBuyConfirmation })
        try session.approveAskToBuyTransaction(identifier: pending.identifier)
        try await observeDelivery { verifiedIDs.contains(UInt64(pending.identifier)) }
        print("TIP_LIVE_CONTROL pending=\(pending.identifier) seen=\(verifiedIDs) revoked=\(revokedIDs) unverified=\(updateUnverified)")
        #expect(verifiedIDs.contains(UInt64(pending.identifier)))
        var historyTargetRevoked = false
        for await result in Transaction.all {
            if case .verified(let t) = result, t.id == purchase.id { historyTargetRevoked = t.revocationDate != nil }
        }
        var latestTargetRevoked = false
        if case .verified(let t)? = await Transaction.latest(for: product.id) {
            latestTargetRevoked = t.id == purchase.id && t.revocationDate != nil
        }
        print("TIP_RAW_REFUND id=\(purchase.id) preTotal=\(beforeRefundTotal) updateDelta=\(automaticDelta) unverifiedDelta=\(automaticUnverifiedDelta) automaticRevoked=\(automaticIDs) systemRevoked=\(systemRevoked) historyRevoked=\(historyTargetRevoked) latestRevoked=\(latestTargetRevoked)")
        #expect(systemRevoked && historyTargetRevoked && latestTargetRevoked)
    }

    @Test func verifiedFinishedConsumablesRestoreFromStoreKitAfterLocalJournalLoss() async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-finished-history-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root); await store.loadProducts()
        #expect(store.localTest)
        store.selectedID = try #require(store.products.first?.id)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        await store.purchase(confirmIn: window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        let file = root.appendingPathComponent("tips.json")
        let initial = try receiptRecords(file)
        #expect(initial.count == 2)
        #expect(initial.values.allSatisfy { $0["purchaseDate"] != nil && $0["accountID"] != nil })
        let transactionCount = session.allTransactions().count
        let expectedIDs = Set(initial.values.compactMap { $0["transactionID"] as? String })
        var platformIDs: Set<String> = []
        // Establish the platform recovery source before removing local data. Xcode's first
        // immediate all-sequence has previously omitted the just-finished second purchase.
        for index in 0..<5 {
            platformIDs = []
            for await result in Transaction.all {
                if case .verified(let transaction) = result { platformIDs.insert(String(transaction.id)) }
            }
            if expectedIDs.isSubset(of: platformIDs) { break }
            if index < 4 { try await Task.sleep(for: .milliseconds(200)) }
        }
        try #require(expectedIDs.isSubset(of: platformIDs), "Verified platform history must contain the two finished transactions before testing local-data loss")
        try FileManager.default.removeItem(at: file)
        let cold = owner(root); await cold.loadProducts()
        #expect(cold.recoveryStatus == .ready)
        let restored = try receiptRecords(file)
        #expect(Set(restored.keys) == Set(initial.keys))
        #expect(cold.status != .thanked, "Historical recovery is not a new payment")
        #expect(session.allTransactions().count == transactionCount, "Recovery never starts another purchase")
    }

    @Test func verifiedRefundIsRecoveredByExplicitHistoryReload() async throws {
        try await checkRefundRecovery(onActivation: false)
    }

    @Test func verifiedRefundIsRecoveredWhenActiveWithoutPanel() async throws {
        try await checkRefundRecovery(onActivation: true)
    }

    private func checkRefundRecovery(onActivation: Bool) async throws {
        let session = try testSession(); defer { session.clearTransactions() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-Tip-refund-history-" + UUID().uuidString)
        defer { removeTestRecords(root) }
        let store = owner(root)
        // Isolate the foreground re-read from updates and startup recovery.
        if !onActivation { store.start() }
        await store.loadProducts()
        #expect(store.localTest)
        store.selectedID = try #require(store.products.first?.id)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        await store.purchase(confirmIn: window)
        #expect(store.status == .thanked, Comment(rawValue: store.diagnostic ?? "no diagnostic"))
        let transaction = try #require(session.allTransactions().first)
        try session.refundTransaction(identifier: transaction.identifier)
        var platformHasRevocation = false
        for index in 0..<5 {
            for await result in Transaction.all {
                if case .verified(let value) = result, value.id == UInt64(transaction.identifier), value.revocationDate != nil {
                    platformHasRevocation = true
                }
            }
            if platformHasRevocation { break }
            if index < 4 { try await Task.sleep(for: .milliseconds(200)) }
        }
        try #require(platformHasRevocation, "The verified platform history must expose revocation before testing D's explicit reload")
        if onActivation {
            try #require(!store.presented)
            let prior = try receiptRecords(root.appendingPathComponent("tips.json"))
            try #require(prior.count == 1)
            try #require(prior.values.first?["transactionID"] as? String == String(transaction.identifier))
            try #require(prior.values.first?["revoked"] as? Bool == false)
            store.observeActivation()
            store.observeActivation()
            let before = store.recoveryGeneration
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
            let deadline = ContinuousClock.now + .seconds(5)
            while (store.recoveryGeneration == before || store.recoveryStatus == .loading), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.recoveryGeneration == before + 1)
            #expect(!store.presented)
        } else {
            await store.loadProducts()
        }
        #expect(store.recoveryStatus == .ready)
        let records = try receiptRecords(root.appendingPathComponent("tips.json"))
        #expect(records.values.first?["transactionID"] as? String == String(transaction.identifier))
        #expect(records.count == 1 && records.values.first?["revoked"] as? Bool == true)
        #expect(records.values.first?["revocationDate"] != nil)
        #expect(session.allTransactions().count == 1, "Refund recovery never purchases again")
    }

}
