import Foundation
import Observation
import os
import BBReceiptKit

/// Drives the on-device scan of a single camera-captured receipt: run
/// `OcrSession.scan` off the main thread and publish the result for SwiftUI.
/// The photo-library batch has its own driver (`ReceiptBatch`) but shares the
/// session and `ReceiptCaptureStore`.
@Observable
@MainActor
final class ReceiptPipeline {
    enum Status {
        case idle
        case scanning
        case done(ReceiptResult)
        case failed(String)
    }

    private(set) var status: Status = .idle

    /// 0...1 estimated progress through the scan, animated against hardcoded
    /// per-stage duration guesses (see `StepEstimate`) since we don't get a real
    /// progress signal across the FFI boundary. Caps below 1 until the actual
    /// result arrives, so a slow scan never looks falsely complete.
    private(set) var scanProgress: Double = 0

    /// Human-readable label for whichever stage the estimate currently sits in.
    private(set) var scanStepLabel: String = StepEstimate.steps[0].label

    /// The exact JPEG bytes in durable capture storage, for review and export.
    private(set) var capturedImageURL: URL?

    /// Swift-observed wall time (ms) of the last `OcrSession.scan` call —
    /// includes image decode + FFI marshalling, so it's ≥ the Rust `total_ms`
    /// in `ReceiptResult.timings`. The user-perceived scan latency.
    private(set) var lastWallMs: Double?

    /// Default credit-card account for the placeholder posting; tweak in UI later.
    var creditCardAccount = "Liabilities:CreditCard"

    private let scanner: any ReceiptScanning
    private let store: SpendStore
    private let captureDirectory: URL
    private var scanID: UUID?
    private(set) var recordID: UUID?

    init(scanner: any ReceiptScanning = ReceiptScanService.shared,
         store: SpendStore? = nil, captureDirectory: URL = ReceiptCaptureStore.directory) {
        self.scanner = scanner
        self.store = store ?? .shared
        self.captureDirectory = captureDirectory
    }

    private var progressTask: Task<Void, Never>?

    /// Instruments signpost: a "scan" interval per `OcrSession.scan`, so the
    /// on-device latency shows up in the Time Profiler / os_signpost track.
    private static let signposter = OSSignposter(
        subsystem: "com.beanbeaver.BeanBeaver", category: "scan")

    /// What happened to each scan request, including the ones refused before
    /// any visible state changes. Pairs with `Logger.scanner`, which logs the
    /// camera handing the photo over.
    private static let log = Logger(subsystem: "com.beanbeaver.BeanBeaver", category: "scan")

    /// Run the pipeline on a JPEG bundled in the app, bypassing the camera and
    /// photo picker. Shipped (not DEBUG-only) so anyone without a receipt in
    /// hand — an App Review tester, a curious first-time user — can still see
    /// the whole scan → beancount flow.
    func scanBundledSample(named name: String, options: ParseOptions? = nil) async {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
              let data = try? Data(contentsOf: url) else {
            status = .failed("Bundled sample \(name).jpg not found")
            return
        }
        await scan(imageData: data, options: options)
    }

    /// Show a corrected parse in place of the one that was just scanned
    /// (`ReceiptEditorView`), leaving the photo, the timings and the progress
    /// state alone — nothing was re-scanned, only re-rendered.
    ///
    /// Here rather than at the call site because `status`'s setter is private;
    /// same reason as the preview factory at the foot of this file. Ignored
    /// unless a result is actually showing, so a correction can't resurrect a
    /// dismissed scan.
    func replaceResult(with result: ReceiptResult) {
        guard case .done = status else { return }
        if let recordID { store.updateResult(recordID, to: result) }
        status = .done(result)
    }

    /// Throw away the receipt on screen: its saved record, its photo, and the
    /// result itself, then return to idle. The scan-result menu's Delete.
    ///
    /// `recordID` can name an *older* record. `SpendStore.record` dedups on
    /// `beanbeaverId`, which is derived from the image's sha256, so that only
    /// happens when this photo is byte-identical to one already saved — the
    /// same receipt, so deleting that record is right. Its photo is a different
    /// file from this scan's, which is why the capture is removed separately
    /// rather than left to `SpendStore.remove`; the same line covers a scan
    /// that never got a record at all.
    ///
    /// Returns false, and changes nothing, when there is no result showing or
    /// the store refuses writes. Deleting the photo of a record that stays
    /// would leave a receipt pointing at a missing file.
    @discardableResult
    func deleteCurrentScan() -> Bool {
        guard case .done = status else { return false }
        if let recordID {
            guard store.canModify else { return false }
            store.remove(recordID)
        }
        if let capturedImageURL { try? FileManager.default.removeItem(at: capturedImageURL) }
        reset()
        return true
    }

    /// Return to the home screen (idle state) so the user can scan another receipt.
    func reset() {
        scanID = nil
        recordID = nil
        status = .idle
        capturedImageURL = nil
        lastWallMs = nil
        progressTask?.cancel()
        scanProgress = 0
        scanStepLabel = StepEstimate.steps[0].label
    }

    func scan(imageData: Data, options: ParseOptions? = nil) async {
        guard scanID == nil else {
            Self.log.error("scan ignored: another scan is still running")
            return
        }
        guard store.canModify else {
            Self.log.error("scan refused: receipt storage unavailable")
            status = .failed(store.storageIssue ?? "Receipt storage is unavailable.")
            return
        }
        Self.log.notice("scan started (\(imageData.count, privacy: .public) bytes)")
        let id = UUID()
        scanID = id
        recordID = nil
        defer { if scanID == id { scanID = nil } }
        let opts = options ?? ItemRuleStore.shared.parseOptions
        status = .scanning
        capturedImageURL = persistCapture(imageData)
        let capture = capturedImageURL
        lastWallMs = nil
        scanProgress = 0
        scanStepLabel = StepEstimate.steps[0].label
        progressTask?.cancel()
        progressTask = Task { await self.animateEstimatedProgress() }
        let account = creditCardAccount
        let currency = LedgerFormatPrefs.currency
        let taxAccount = LedgerFormatPrefs.taxAccount
        do {
            let signpost = Self.signposter.beginInterval("scan")
            defer { Self.signposter.endInterval("scan", signpost) }
            let started = Date()
            let result = try await scanner.scan(ReceiptScanRequest(
                imageData: imageData, creditCardAccount: account, currency: currency,
                taxAccount: taxAccount, options: opts))
            guard scanID == id else {
                Self.log.notice("scan finished after it was dismissed; result dropped")
                if let capture { try? FileManager.default.removeItem(at: capture) }
                return
            }
            lastWallMs = Date().timeIntervalSince(started) * 1000
            Self.log.notice("scan done in \(Int(self.lastWallMs ?? 0), privacy: .public) ms")
            lastWallMs.map(rememberScanDuration)
            progressTask?.cancel()
            scanProgress = 1
            status = .done(result)
            DebugInfoStore.recordSuccess(result: result, wallMs: lastWallMs)
            recordID = store.record(result: result, captureFilename: capture?.lastPathComponent,
                                    wallMs: lastWallMs)
        } catch {
            guard scanID == id else {
                Self.log.notice("scan failed after it was dismissed; error dropped")
                if let capture { try? FileManager.default.removeItem(at: capture) }
                return
            }
            Self.log.error("scan failed: \(String(describing: error), privacy: .public)")
            progressTask?.cancel()
            status = .failed(String(describing: error))
            DebugInfoStore.recordFailure(error)
        }
    }

    /// The *shape* of a scan — relative per-phase weights, not absolute times.
    /// The absolute total comes from the last real scan (`estimatedTotalMs`), so
    /// only the proportions live here; recognize is ~half, which keeps the bar
    /// moving through the long ONNX step instead of parking at the cap. Weights
    /// are a measured release split (mirrors the Android client).
    private enum StepEstimate {
        static let defaultTotalMs = 2500.0
        static let minTotalMs = 500.0
        static let maxTotalMs = 20000.0
        static let steps: [(label: String, weight: Double)] = [
            ("Preparing image…", 380),
            ("Detecting text…", 600),
            ("Checking orientation…", 1450),
            ("Recognizing text…", 3450),
            ("Parsing receipt…", 780),
        ]
        /// Label-boundary times: the weights scaled to fill `totalMs`.
        static func cumulativeMs(totalMs: Double) -> [Double] {
            let sum = steps.reduce(0) { $0 + $1.weight }
            var acc = 0.0
            return steps.map { acc += $0.weight; return acc / sum * totalMs }
        }
    }

    private static let lastScanKey = "lastScanWallMs"

    /// Last real scan's wall time (persisted), clamped to a sane range — the seed
    /// for the next scan's progress estimate, so the bar tracks *this device*
    /// instead of a stale constant. Defaults before the first scan.
    private func estimatedTotalMs() -> Double {
        let stored = UserDefaults.standard.double(forKey: Self.lastScanKey)
        let total = stored > 0 ? stored : StepEstimate.defaultTotalMs
        return min(max(total, StepEstimate.minTotalMs), StepEstimate.maxTotalMs)
    }

    private func rememberScanDuration(_ wallMs: Double) {
        UserDefaults.standard.set(wallMs, forKey: Self.lastScanKey)
    }

    /// Ticks `scanProgress`/`scanStepLabel` against `estimatedTotalMs` (the last
    /// real scan), since there's no live progress signal across the FFI boundary.
    /// Caps at 96% so a scan that runs longer than the estimate doesn't look
    /// finished before the result arrives; `scan(imageData:)` snaps it to 100%.
    private func animateEstimatedProgress() async {
        let total = estimatedTotalMs()
        let cumulative = StepEstimate.cumulativeMs(totalMs: total)
        let started = Date()
        while !Task.isCancelled {
            let elapsedMs = Date().timeIntervalSince(started) * 1000
            let stepIndex = cumulative.firstIndex { elapsedMs < $0 }
                ?? StepEstimate.steps.count - 1
            scanStepLabel = StepEstimate.steps[stepIndex].label
            scanProgress = min(elapsedMs / total, 0.96)
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    /// Keep the exact JPEG in durable capture storage for later export.
    private func persistCapture(_ data: Data) -> URL? {
        let url = captureDirectory.appendingPathComponent("\(ReceiptCaptureStore.filenamePrefix)\(UUID().uuidString).jpg")
        do {
            try data.write(to: url)
            return url
        } catch {
            Self.log.error("capture not saved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

#if DEBUG
extension ReceiptPipeline {
    /// Preview/screenshot-only factory pinned to a given status, so SwiftUI
    /// previews can render every UI state without running OCR. Must live in this
    /// file: `status`'s setter is `private`.
    static func preview(_ status: Status) -> ReceiptPipeline {
        let pipeline = ReceiptPipeline()
        pipeline.status = status
        return pipeline
    }
}

/// Headless on-device E2E harness. Launched via
/// `simctl launch booted <bid> -autoRunBatch`, it runs every JPEG in the app's
/// `Documents/batch_in/` through the real on-device pipeline (Rust ocr-paddle →
/// receipt-core, exactly as a user scan would) and writes structured results to
/// `Documents/batch_out.json`. A host script pushes the images into the app
/// container and pulls the JSON back to diff against ground-truth fixtures — the
/// "device sim live mode" counterpart to the desktop pytest suite (image bytes
/// in, parsed `ReceiptResult` out, no screenshots, which truncate).
enum BatchRunner {
    struct Item: Codable {
        let description: String
        let price: String
        let account: String?
    }

    /// One raw OCR detection box, mirrored from the Rust `OcrDetection` so the
    /// headless batch output carries the on-device OCR geometry — enough to diff
    /// live boxes against the frozen `.ocr.json` snapshots.
    struct Detection: Codable {
        let pointsXy: [Double]
        let text: String
        let confidence: Double
    }

    /// Per-stage on-device timings (ms) for one scan, mirrored from the Rust
    /// `ScanTimings`, so the headless batch output carries the stage breakdown
    /// (not just wall time) for latency profiling.
    struct Timings: Codable {
        let prepMs: Double
        let detectMs: Double
        let classifyMs: Double
        let recognizeMs: Double
        let parseMs: Double
        let totalMs: Double
    }

    struct Result: Codable {
        let name: String          // stem of the input image (maps to <stem>.expected.json)
        let merchant: String
        let date: String?
        let dateIsPlaceholder: Bool
        let total: String
        let subtotal: String?
        let tax: String?
        let items: [Item]
        let warnings: [String]
        let wallMs: Double
        let timings: Timings?     // nil only when the scan itself failed
        let error: String?
        // Debug / E2E extras (nil on a failed scan): the full merchant
        // resolution plus the raw OCR text and detection boxes, so live output
        // can be diffed against the frozen `.ocr.json` snapshots. `var` + `nil`
        // default keeps the `.failure` factory below valid.
        var merchantRaw: String? = nil
        var merchantCanonical: String? = nil
        var merchantStatus: String? = nil
        var rawText: String? = nil
        var detections: [Detection]? = nil
    }

    struct Output: Codable {
        let count: Int
        let results: [Result]
    }

    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-autoRunBatch")
    }

    /// Value following a launch flag, e.g. `-batchDelaySec 2` → "2".
    static func argValue(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Load the OCR session once, scan every `Documents/batch_in/*.jpg` in sorted
    /// order, then atomically write `Documents/batch_out.json`.
    static func run() async {
        let inDir = documents.appendingPathComponent("batch_in", isDirectory: true)
        let outURL = documents.appendingPathComponent("batch_out.json")
        // Clear any prior run's output up front so a host harness that can't
        // delete the file remotely (devicectl) can treat its reappearance as an
        // unambiguous "this run finished" signal.
        try? FileManager.default.removeItem(at: outURL)

        let images = (try? FileManager.default.contentsOfDirectory(
            at: inDir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

        // Optional cooldown between scans (`-batchDelaySec N`): run each scan
        // closer to real single-scan conditions (cold SoC) instead of back to
        // back, so the timings aren't skewed by sustained-load throttling.
        let delaySec = argValue("-batchDelaySec").flatMap(Double.init) ?? 0
        NSLog("[Batch] \(images.count) image(s), delay=\(delaySec)s")

        let session = try? OcrSession.load(modelsDirectory: Bundle.main.resourceURL!,
                                           useOrientationCls: OcrSessionProvider.useOrientationCls)
        var results: [Result] = []
        for (i, url) in images.enumerated() {
            let name = url.deletingPathExtension().lastPathComponent
            guard let session, let data = try? Data(contentsOf: url) else {
                results.append(.failure(name, "load failed"))
                continue
            }
            if delaySec > 0 && i > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
            }
            let started = Date()
            do {
                let r = try session.scan(imageData: data,
                                         creditCardAccount: "Liabilities:CreditCard",
                                         currency: LedgerFormatPrefs.currency,
                                         taxAccount: LedgerFormatPrefs.taxAccount)
                results.append(Result(
                    name: name, merchant: r.merchant, date: r.date,
                    dateIsPlaceholder: r.dateIsPlaceholder, total: r.total,
                    subtotal: r.subtotal, tax: r.tax,
                    items: r.items.map { Item(description: $0.description,
                                              price: $0.price, account: $0.account) },
                    // Schema unchanged for compare-e2e.py: the messages, and
                    // only the kinds this list carried before v0.8.0.
                    warnings: r.warnings.worthShowing.map(\.message),
                    wallMs: Date().timeIntervalSince(started) * 1000,
                    timings: Timings(
                        prepMs: r.timings.ms(.prep), detectMs: r.timings.ms(.detect),
                        classifyMs: r.timings.ms(.classify), recognizeMs: r.timings.ms(.recognize),
                        parseMs: r.timings.ms(.parse), totalMs: r.timings.totalMs),
                    error: nil,
                    merchantRaw: r.merchantMatch.raw,
                    merchantCanonical: r.merchantMatch.canonical,
                    merchantStatus: "\(r.merchantMatch.status)",
                    rawText: r.rawText,
                    detections: r.detections.map {
                        Detection(pointsXy: $0.pointsXy, text: $0.text, confidence: $0.confidence)
                    }))
            } catch {
                results.append(.failure(name, String(describing: error)))
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let bytes = try? encoder.encode(Output(count: results.count, results: results))
        else { return }
        // Write to a temp file then rename so the host never reads a partial file.
        let tmp = outURL.appendingPathExtension("tmp")
        try? bytes.write(to: tmp)
        try? FileManager.default.removeItem(at: outURL)
        try? FileManager.default.moveItem(at: tmp, to: outURL)
    }
}

private extension BatchRunner.Result {
    static func failure(_ name: String, _ message: String) -> BatchRunner.Result {
        BatchRunner.Result(name: name, merchant: "", date: nil, dateIsPlaceholder: false,
                           total: "", subtotal: nil, tax: nil, items: [], warnings: [],
                           wallMs: 0, timings: nil, error: message)
    }
}
#endif
