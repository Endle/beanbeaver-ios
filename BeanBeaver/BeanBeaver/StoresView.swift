import SwiftUI
import BBReceiptKit

/// Home → Stores: every merchant the user has receipts from, and the branches
/// those receipts came from. Grouping is mobile-util's (`store-locations`);
/// this screen only lists and searches the cached directory.
///
/// Three questions it answers:
/// - "my receipts from this chain, any branch" — a merchant's All receipts row;
/// - "my receipts from that one branch" — a location row;
/// - "which branch did I buy this at" — the item search on a merchant or
///   branch page, from the price history every receipt already feeds.
struct StoresView: View {
    @State private var store = SpendStore.shared
    @State private var backfill = StoreLocationBackfill.shared
    @State private var query = ""

    var body: some View {
        let merchants = store.storeDirectory.filter { $0.matches(query) }
        List {
            BackfillSection(backfill: backfill, store: store)
            Section {
                ForEach(merchants, id: \.key) { merchant in
                    NavigationLink {
                        MerchantStoresView(merchantKey: merchant.key)
                    } label: {
                        MerchantRow(merchant: merchant, query: query)
                    }
                }
                if merchants.isEmpty {
                    Text(query.isEmpty ? "Scan a receipt to see your stores." : "No matching stores.")
                        .foregroundStyle(Color.bbInkSecondary)
                }
            } footer: {
                Text("Branches are grouped from the address, phone and store number printed on each receipt. Nothing is looked up online.")
            }
            .listRowBackground(Color.bbCardFill)
        }
        .scrollContentBackground(.hidden)
        .background(Color.bbCanvas)
        .navigationTitle("Stores")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Store, street, city or store #")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { AmountPrivacyEye() } }
    }
}

private struct MerchantRow: View {
    let merchant: SpendMerchantStores
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(merchant.displayName).foregroundStyle(Color.bbInk)
            Text(merchant.summary)
                .font(.subheadline).foregroundStyle(Color.bbInkSecondary)
            // A search that matched a branch rather than the name says which.
            let matched = query.isEmpty || StoreText.fold(merchant.merchant).contains(StoreText.fold(query))
                ? [] : merchant.locations.filter { $0.matches(query) }
            ForEach(matched, id: \.id) { location in
                Label(location.displayLabel, systemImage: "mappin.and.ellipse")
                    .font(.caption).foregroundStyle(Color.bbInkSecondary)
            }
        }
        .padding(.vertical, 3)
    }
}

/// Offers to read branch details off the photos of receipts saved before the
/// app stored them, and reports progress while it does.
private struct BackfillSection: View {
    let backfill: StoreLocationBackfill
    let store: SpendStore

    var body: some View {
        let waiting = backfill.candidates(in: store).count
        if backfill.isRunning {
            Section {
                ProgressView(value: Double(backfill.done), total: Double(max(backfill.total, 1))) {
                    Text("Reading store addresses… \(backfill.done) of \(backfill.total)")
                        .font(.subheadline)
                }
                Button("Stop", role: .cancel) { backfill.cancel() }
            }
            .listRowBackground(Color.bbCardFill)
        } else if waiting > 0 {
            Section {
                Text("\(StoreText.receipts(waiting)) saved before stores were tracked \(waiting == 1 ? "has" : "have") no address yet. It can be read again from the saved \(waiting == 1 ? "photo" : "photos"), on this phone. Items and edits stay as they are.")
                    .font(.footnote).foregroundStyle(Color.bbInkSecondary)
                Button("Find Store Addresses") { backfill.start(store: store) }
            }
            .listRowBackground(Color.bbCardFill)
        } else if backfill.total > 0 {
            Section {
                Text("Found an address on \(backfill.found) of \(StoreText.receipts(backfill.total)).")
                    .font(.footnote).foregroundStyle(Color.bbInkSecondary)
            }
            .listRowBackground(Color.bbCardFill)
        }
    }
}

// MARK: - One merchant

struct MerchantStoresView: View {
    let merchantKey: String
    @State private var store = SpendStore.shared
    @State private var itemQuery = ""

    var body: some View {
        if let merchant = store.storeDirectory.first(where: { $0.key == merchantKey }) {
            List {
                if itemQuery.isEmpty {
                    overview(merchant)
                } else {
                    StoreItemResults(items: StoreItem.at(merchant, in: store.itemHistories),
                                     query: itemQuery, showsBranches: true)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.bbCanvas)
            .navigationTitle(merchant.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $itemQuery, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Find an item bought here")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { AmountPrivacyEye() } }
        } else {
            ContentUnavailableView("Store no longer available", systemImage: "storefront",
                                   description: Text("Its receipts changed. Return to Stores to see the current list."))
        }
    }

    @ViewBuilder
    private func overview(_ merchant: SpendMerchantStores) -> some View {
        Section {
            NavigationLink {
                StoreReceiptsView(title: merchant.displayName, subtitle: "All locations",
                                  receiptIds: merchant.receiptIds)
            } label: {
                SummaryRow(title: "All locations", detail: merchant.summary,
                           spent: merchant.spent, last: merchant.lastVisit)
            }
        }
        .listRowBackground(Color.bbCardFill)

        if !merchant.locations.isEmpty || !merchant.unlocatedReceiptIds.isEmpty {
            Section("Locations") {
                ForEach(merchant.locations, id: \.id) { location in
                    NavigationLink {
                        StoreLocationView(merchantKey: merchant.key, locationId: location.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(location.displayLabel).foregroundStyle(Color.bbInk)
                            Text(location.summary())
                                .font(.caption).foregroundStyle(Color.bbInkSecondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                if !merchant.unlocatedReceiptIds.isEmpty {
                    NavigationLink {
                        StoreReceiptsView(title: merchant.displayName, subtitle: "Location unknown",
                                          receiptIds: merchant.unlocatedReceiptIds)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Location unknown").foregroundStyle(Color.bbInkSecondary)
                            Text("\(StoreText.receipts(merchant.unlocatedReceiptIds.count)) with no address read")
                                .font(.caption).foregroundStyle(Color.bbInkSecondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listRowBackground(Color.bbCardFill)
        }

        Section {
            Text("Search above to see which of these locations you bought an item at, and what you paid there.")
                .font(.footnote).foregroundStyle(Color.bbInkSecondary)
        }
        .listRowBackground(Color.bbCardFill)
    }
}

/// "12 receipts · $345.67 spent · last Dec 3, 2026".
private struct SummaryRow: View {
    let title: String
    let detail: String
    let spent: Double
    let last: SpendDate?
    @State private var privacy = AmountPrivacy.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(Color.bbInk)
            Text(detail).font(.subheadline).foregroundStyle(Color.bbInkSecondary)
            HStack(spacing: 6) {
                Text("\(privacy.text(PriceFormat.currency(spent))) spent")
                    .font(.bbMono(13)).foregroundStyle(Color.bbInk)
                if let last = StoreText.date(last) {
                    Text("· last \(last)").font(.caption).foregroundStyle(Color.bbInkSecondary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - One branch

struct StoreLocationView: View {
    let merchantKey: String
    let locationId: String
    @State private var store = SpendStore.shared
    @State private var itemQuery = ""

    var body: some View {
        if let merchant = store.storeDirectory.first(where: { $0.key == merchantKey }),
           let location = merchant.locations.first(where: { $0.id == locationId }) {
            List {
                if itemQuery.isEmpty {
                    Section {
                        SummaryRow(title: merchant.displayName, detail: location.summary(withDate: false),
                                   spent: location.spent, last: location.lastVisit)
                        let d = location.details
                        detail("Street", d.streetAddress.map(StoreText.display))
                        detail("City", d.city.map(StoreText.display))
                        detail("Province / state", d.region)
                        detail("Postal code", d.postalCode)
                        detail("Phone", d.phoneNumber)
                        detail("Store number", d.storeNumber)
                    } footer: {
                        Text("As printed on your receipts. A field read differently on different receipts shows its most common reading.")
                    }
                    .listRowBackground(Color.bbCardFill)

                    StoreReceiptRows(records: store.records(withIds: location.receiptIds))
                } else {
                    StoreItemResults(items: StoreItem.at(location, of: merchant, in: store.itemHistories),
                                     query: itemQuery, showsBranches: false)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.bbCanvas)
            .navigationTitle(location.displayLabel)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $itemQuery, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Find an item bought here")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { AmountPrivacyEye() } }
        } else {
            ContentUnavailableView("Location no longer available", systemImage: "mappin.slash",
                                   description: Text("Its receipts changed. Return to Stores to see the current list."))
        }
    }

    @ViewBuilder
    private func detail(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(label, value: value)
        }
    }
}

// MARK: - Receipts

/// A plain list of receipts, newest scanned first, each opening the saved
/// receipt — the same detail view Receipts and Items open.
struct StoreReceiptsView: View {
    let title: String
    let subtitle: String
    let receiptIds: [String]
    @State private var store = SpendStore.shared

    var body: some View {
        List {
            StoreReceiptRows(records: store.records(withIds: receiptIds), header: subtitle)
        }
        .scrollContentBackground(.hidden)
        .background(Color.bbCanvas)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { AmountPrivacyEye() } }
    }
}

private struct StoreReceiptRows: View {
    let records: [SpendRecord]
    var header: String = "Receipts"
    @State private var store = SpendStore.shared

    var body: some View {
        Section(header) {
            ForEach(records) { record in
                NavigationLink {
                    BatchReceiptDetailView(result: record.result, wallMs: record.wallMs,
                                           imageURL: store.photoURL(for: record),
                                           exportedAt: record.exportedAt,
                                           exportedTargets: record.exportedTargets,
                                           onClearPhoto: { store.clearPhoto(record.id) },
                                           onSaveEdits: { store.updateResult(record.id, to: $0) })
                } label: {
                    ParsedRow(result: record.result, status: record.exportStatus,
                              detail: record.isExcluded ? "excluded from totals" : nil)
                }
            }
            if records.isEmpty {
                Text("No receipts.").foregroundStyle(Color.bbInkSecondary)
            }
        }
        .listRowBackground(Color.bbCardFill)
    }
}

// MARK: - Items bought at a store

private struct StoreItemResults: View {
    let items: [StoreItem]
    let query: String
    /// On a merchant page each item lists the branches it was bought at; on a
    /// branch page there is only the one.
    let showsBranches: Bool
    @State private var privacy = AmountPrivacy.shared

    var body: some View {
        let matching = items.filter { $0.history.matches(query) }
        Section {
            ForEach(matching) { item in
                NavigationLink {
                    ItemHistoryView(historyID: item.history.historyID)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.history.name).foregroundStyle(Color.bbInk)
                        ForEach(item.locations, id: \.location?.id) { branch in
                            branchLine(branch)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            if matching.isEmpty {
                Text("No matching items bought here.")
                    .foregroundStyle(Color.bbInkSecondary)
            }
        } footer: {
            Text("Where you bought it, from your saved receipts — not what a store has in stock today. Amounts are as printed, before separate discounts.")
        }
        .listRowBackground(Color.bbCardFill)
    }

    /// "100 Main Street, Springfield · $24.95 · Mar 4, 2026 · 3×".
    private func branchLine(_ branch: SpendLocationPrices) -> some View {
        var parts: [String] = []
        if showsBranches { parts.append(branch.displayLabel) }
        if let paid = branch.paid {
            parts.append(paid.low == paid.high
                ? privacy.text(PriceFormat.currency(paid.low))
                : "\(privacy.text(PriceFormat.currency(paid.low)))–\(privacy.text(PriceFormat.currency(paid.high)))")
        }
        parts.append(StoreText.date(branch.lastBought) ?? "date unknown")
        if branch.receiptCount > 1 { parts.append("\(branch.receiptCount)×") }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if showsBranches {
                Image(systemName: branch.location == nil ? "questionmark.circle" : "mappin.and.ellipse")
                    .font(.caption)
            }
            Text(parts.joined(separator: " · ")).font(.caption)
        }
        .foregroundStyle(Color.bbInkSecondary)
    }
}
