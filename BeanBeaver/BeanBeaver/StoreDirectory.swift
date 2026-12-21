import Foundation
import BBReceiptKit

// MARK: - Projection

extension SpendRecord {
    /// The receipt as mobile-util's store directory reads it. The grouping —
    /// which receipts are one merchant, which are one branch — lives there, so
    /// android groups the same receipts the same way when it adopts it.
    var storeInput: SpendStoreReceipt {
        let d = result.merchantDetails
        return SpendStoreReceipt(
            id: id.uuidString, merchant: result.merchant,
            merchantFamily: result.merchantMatch.canonical,
            details: SpendStoreDetails(streetAddress: d.streetAddress, city: d.city,
                                       region: d.region, postalCode: d.postalCode,
                                       phoneNumber: d.phoneNumber, storeNumber: d.storeNumber),
            dateIso: result.date, dateIsPlaceholder: result.dateIsPlaceholder,
            total: result.total, isExcluded: isExcluded)
    }
}

// MARK: - Display

enum StoreText {
    /// Uppercase receipt text in reading case, leaving alone what casing would
    /// damage: a word with a digit in it (`L3P-1W2`, `#7`) or one the receipt
    /// already printed in mixed case (`McNicoll`).
    static func display(_ printed: String) -> String {
        printed.split(separator: " ", omittingEmptySubsequences: false).map { word in
            let text = String(word)
            if text.contains(where: \.isNumber) || text.contains(where: \.isLowercase) { return text }
            return text.capitalized
        }.joined(separator: " ")
    }

    /// The same fold mobile-util keys merchants by: uppercase, whitespace runs
    /// collapsed. A price-history merchant folded this way equals a directory
    /// merchant's `key`.
    static func fold(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").uppercased()
    }

    static func date(_ date: SpendDate?) -> String? {
        guard let date else { return nil }
        return ReceiptDateFormat.friendly(String(format: "%04d-%02d-%02d", date.year, date.month, date.day))
    }

    static func receipts(_ count: Int) -> String {
        count == 1 ? "1 receipt" : "\(count) receipts"
    }
}

extension MerchantDetails {
    /// One line naming the branch, for under a merchant's name: the street and
    /// city, else the store number. Nil when core found neither.
    var branchLine: String? {
        if let street = streetAddress?.trimmingCharacters(in: .whitespaces), !street.isEmpty {
            let city = city?.trimmingCharacters(in: .whitespaces) ?? ""
            return StoreText.display(city.isEmpty ? street : "\(street), \(city)")
        }
        if let store = storeNumber?.trimmingCharacters(in: .whitespaces), !store.isEmpty {
            return "Store #\(store)"
        }
        return nil
    }
}

extension SpendStoreLocation {
    var displayLabel: String { StoreText.display(label) }

    /// "Store #123 · 5 receipts · Mar 4, 2026", each part only when known.
    /// The store number only when the label is a street, which does not
    /// already say it.
    func summary(withDate: Bool = true) -> String {
        var parts: [String] = []
        if let store = details.storeNumber, details.streetAddress != nil { parts.append("Store #\(store)") }
        parts.append(StoreText.receipts(receiptIds.count))
        if withDate, let last = StoreText.date(lastVisit) { parts.append(last) }
        return parts.joined(separator: " · ")
    }

    func matches(_ query: String) -> Bool {
        let needle = StoreText.fold(query)
        guard !needle.isEmpty else { return true }
        let d = details
        return [label, d.streetAddress, d.city, d.postalCode, d.phoneNumber, d.storeNumber]
            .compactMap { $0 }
            .contains { StoreText.fold($0).contains(needle) }
    }
}

extension SpendMerchantStores {
    var displayName: String { merchant.isEmpty ? "Unknown merchant" : merchant.capitalized }

    /// "3 locations · 12 receipts".
    var summary: String {
        var parts: [String] = []
        switch locations.count {
        case 0: break
        case 1: parts.append("1 location")
        default: parts.append("\(locations.count) locations")
        }
        parts.append(StoreText.receipts(receiptIds.count))
        return parts.joined(separator: " · ")
    }

    /// Swift twin of `store_locations::matches`, so typing filters the cached
    /// directory instead of crossing the FFI per keystroke (as `ItemsView`
    /// does with `SpendItemHistory.matches`).
    func matches(_ query: String) -> Bool {
        let needle = StoreText.fold(query)
        guard !needle.isEmpty else { return true }
        return StoreText.fold(merchant).contains(needle) || key.contains(needle)
            || locations.contains { $0.matches(query) }
    }
}

// MARK: - Items bought at a store

/// One item as bought at one merchant or one branch — what "which store did I
/// buy this at" reads. Built from the cached histories in Swift: every figure
/// on it is one `price-history` already computed, only filtered.
struct StoreItem: Identifiable {
    let history: SpendItemHistory
    /// The merchant's own figures for the item.
    let prices: SpendMerchantPrices
    /// The branches it was bought at — one when scoped to a branch.
    let locations: [SpendLocationPrices]

    var id: HistoryID { history.historyID }

    /// Items bought at `merchant`, most recently bought first.
    static func at(_ merchant: SpendMerchantStores, in histories: [SpendItemHistory]) -> [StoreItem] {
        histories.compactMap { history in
            guard let prices = history.merchants.first(where: { StoreText.fold($0.merchant) == merchant.key })
            else { return nil }
            return StoreItem(history: history, prices: prices, locations: prices.locations)
        }
    }

    /// Items bought at one branch.
    static func at(_ location: SpendStoreLocation, of merchant: SpendMerchantStores,
                   in histories: [SpendItemHistory]) -> [StoreItem] {
        at(merchant, in: histories).compactMap { item in
            let here = item.locations.filter { $0.location?.id == location.id }
            return here.isEmpty ? nil : StoreItem(history: item.history, prices: item.prices, locations: here)
        }
    }
}

extension SpendLocationPrices {
    var displayLabel: String { location.map { StoreText.display($0.label) } ?? "Location unknown" }

    /// What was paid here, for a line about this branch: the latest dated
    /// price; else — every purchase undated — the one price, or the range.
    var paid: (low: Double, high: Double)? {
        if let latest = latest?.unitPrice { return (latest, latest) }
        guard let lowest, let highest else { return nil }
        return (lowest, highest)
    }
}

// MARK: - Reading older receipts' branches

/// Receipts saved before the app stored branch details have none. Their photos
/// usually still exist, and the address is printed on them, so Stores offers
/// to read it again: one on-device scan per photo, on the same serial worker
/// camera and batch scans use, keeping **only** the branch details. Items,
/// totals and any edit the user made are left exactly as they are.
@Observable
@MainActor
final class StoreLocationBackfill {
    static let shared = StoreLocationBackfill()

    private(set) var isRunning = false
    private(set) var done = 0
    private(set) var total = 0
    private(set) var found = 0
    private var task: Task<Void, Never>?
    private let photoURL: @MainActor (SpendStore, SpendRecord) -> URL?

    /// `photoURL` is the store's own lookup; tests hand in a temporary file.
    init(photoURL: @escaping @MainActor (SpendStore, SpendRecord) -> URL? = { $0.photoURL(for: $1) }) {
        self.photoURL = photoURL
    }

    /// Receipts saved before branch details were stored — never read for them,
    /// none on record — that still have a photo to read.
    func candidates(in store: SpendStore) -> [SpendRecord] {
        store.records.filter {
            $0.locationReadAt == nil && $0.result.merchantDetails.isEmpty && photoURL(store, $0) != nil
        }
    }

    /// Re-read each candidate's photo, one at a time on the shared OCR worker,
    /// and keep only what the header says about the branch. A read that fails
    /// — photo gone, scan error — leaves the receipt unread, so it is offered
    /// again; a read that finds no branch marks it read, so it is not.
    func start(store: SpendStore = .shared, scanner: any ReceiptScanning = ReceiptScanService.shared) {
        guard !isRunning else { return }
        let queue = candidates(in: store)
        guard !queue.isEmpty else { return }
        isRunning = true
        done = 0
        found = 0
        total = queue.count
        task = Task {
            for record in queue {
                if Task.isCancelled { break }
                if let url = photoURL(store, record), let data = try? Data(contentsOf: url),
                   let reread = try? await scanner.scan(ReceiptScanRequest(
                       imageData: data, creditCardAccount: "Liabilities:CreditCard",
                       currency: LedgerFormatPrefs.currency, taxAccount: LedgerFormatPrefs.taxAccount,
                       options: ItemRuleStore.shared.parseOptions)) {
                    if !reread.merchantDetails.isEmpty { found += 1 }
                    store.setLocationRead(reread.merchantDetails, for: record.id)
                }
                done += 1
            }
            isRunning = false
        }
    }

    func cancel() { task?.cancel() }

    /// Waits for the current run; tests only.
    func finish() async { await task?.value }
}
