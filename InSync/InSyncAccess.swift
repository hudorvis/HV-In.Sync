import StoreKit
import SwiftUI

@MainActor
final class InSyncAccess: ObservableObject {
    private static let firstFreeBuild = 35
    private static let trialDuration: TimeInterval = 14 * 24 * 60 * 60

    static let trialID = "au.h-v.in.sync.trial14"
    static let unlockID = "au.h-v.in.sync.fullunlock"

    enum Status: Equatable {
        case checking
        case unavailable
        case ready
        case trial(until: Date)
        case expired
        case unlocked
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var trialProduct: Product?
    @Published private(set) var unlockProduct: Product?
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    private var refreshGeneration = 0
    private var latestObservedDate = Date.distantPast

    func run() async {
        async let store: Void = loadProducts()
        await refresh()
        await store
        for await result in Transaction.updates {
            guard case .verified(let transaction) = result,
                  transaction.productID == Self.trialID || transaction.productID == Self.unlockID
            else { continue }
            await refresh()
            await transaction.finish()
        }
    }

    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        var hasUnlock = false
        var trialStart: Date?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  transaction.productType == .nonConsumable,
                  transaction.revocationDate == nil else { continue }
            switch transaction.productID {
            case Self.unlockID:
                hasUnlock = true
            case Self.trialID:
                // A restored transaction must preserve the original start date.
                trialStart = min(trialStart ?? .distantFuture, transaction.originalPurchaseDate)
                latestObservedDate = max(latestObservedDate, transaction.signedDate)
            default:
                break
            }
        }

        let newStatus: Status
        if hasUnlock {
            newStatus = .unlocked
        } else if let activation = try? await AppTransaction.shared,
                  case .verified(let appTransaction) = activation {
            if appTransaction.environment == .production,
               let build = Int(appTransaction.originalAppVersion),
               build > 0, build < Self.firstFreeBuild {
                newStatus = .unlocked
            } else if let trialStart {
                let end = trialStart.addingTimeInterval(Self.trialDuration)
                newStatus = observedNow < end ? .trial(until: end) : .expired
            } else {
                newStatus = .ready
            }
        } else if let trialStart {
            let end = trialStart.addingTimeInterval(Self.trialDuration)
            newStatus = observedNow < end ? .trial(until: end) : .unavailable
        } else {
            newStatus = .unavailable
        }

        guard generation == refreshGeneration, !Task.isCancelled else { return }
        status = newStatus
    }

    private var observedNow: Date {
        latestObservedDate = max(latestObservedDate, Date())
        return latestObservedDate
    }

    func monitorExpiration(_ status: Status) async {
        guard case .trial(let end) = status else { return }
        while !Task.isCancelled {
            let remaining = end.timeIntervalSince(observedNow)
            if remaining <= 0 {
                if self.status == status { self.status = .expired }
                return
            }
            do {
                try await Task.sleep(for: .seconds(min(remaining, 15)))
            } catch {
                return
            }
        }
    }

    func loadProducts() async {
        do {
            let products = try await Product.products(for: [Self.trialID, Self.unlockID])
            trialProduct = products.first { $0.id == Self.trialID && $0.type == .nonConsumable }
            unlockProduct = products.first { $0.id == Self.unlockID && $0.type == .nonConsumable }
        } catch {
            message = "The App Store is unavailable. Please try again."
        }
    }

    func purchase(_ product: Product) async {
        guard !busy, status == .ready || status == .expired else { return }
        // Even when a storefront omits prices, show the permanent unlock price before starting a trial.
        if product.id == Self.trialID {
            guard status == .ready, product.price == .zero, unlockProduct != nil else { return }
        }
        busy = true
        message = nil
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                guard case .verified(let transaction) = result,
                      transaction.productID == product.id else {
                    message = "The App Store transaction could not be verified."
                    return
                }
                await refresh()
                await transaction.finish()
            case .pending:
                message = "Waiting for App Store purchase approval."
            case .userCancelled:
                break
            @unknown default:
                message = "The App Store hasn’t confirmed the purchase yet."
            }
        } catch {
            message = "The purchase could not be completed. Please try again."
        }
    }

    func restore() async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await AppStore.sync()
            if status == .unavailable {
                _ = try? await AppTransaction.refresh()
            }
            await refresh()
            await loadProducts()
            if status == .ready { message = "No previous In.Sync purchase or trial was found." }
        } catch {
            message = "The App Store could not restore purchases. Please try again."
        }
    }
}

struct InSyncAccessView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var access = InSyncAccess()

    var body: some View {
        Group {
#if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["INSYNC_SCREENSHOT"] != nil {
                ContentView()
            } else {
                gatedContent
            }
#else
            gatedContent
#endif
        }
    }

    private var gatedContent: some View {
        Group {
            switch access.status {
            case .unlocked, .trial:
                ContentView()
            case .checking:
                ProgressView("Checking App Store access…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
            case .unavailable, .ready, .expired:
                purchaseScreen
            }
        }
        .task { await access.run() }
        .task(id: access.status) { await access.monitorExpiration(access.status) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, access.status != .checking {
                Task { await access.refresh() }
            }
        }
    }

    private var purchaseScreen: some View {
        ScrollView {
            VStack(spacing: 18) {
                (Text("In") + Text(".").foregroundColor(.yellow) + Text("Sync"))
                    .font(.system(size: 44, weight: .light))
                    .accessibilityLabel("In.Sync")

                switch access.status {
                case .expired:
                    Text("Your 14-day trial has ended").font(.title2.bold())
                    Text("Unlock Reference, Measure and Device Calibration to continue using In.Sync.")
                case .unavailable:
                    Text("App Store access is unavailable").font(.title2.bold())
                    Text("Connect to the App Store to check your access. If you already bought In.Sync, you can restore it here.")
                default:
                    Text("Try In.Sync free for 14 days").font(.title2.bold())
                    Text("Use Reference, Measure and Device Calibration for 14 days. These features lock when the trial ends.")
                }

                if let unlock = access.unlockProduct, access.status != .unavailable {
                    Text("Full access is a one-time purchase of \(unlock.displayPrice). The trial never charges automatically.")
                    if access.status == .ready, let trial = access.trialProduct, trial.price == .zero {
                        Button("Start Free Trial") { Task { await access.purchase(trial) } }
                            .buttonStyle(.borderedProminent)
                            .tint(.yellow)
                            .foregroundStyle(.black)
                    }
                    Button("Unlock In.Sync · \(unlock.displayPrice)") {
                        Task { await access.purchase(unlock) }
                    }
                    .buttonStyle(.bordered)
                }

                Button("Restore Purchases") { Task { await access.restore() } }
                if access.unlockProduct == nil || access.status == .unavailable ||
                    (access.status == .ready && access.trialProduct == nil) {
                    Button("Retry App Store") {
                        Task {
                            await access.refresh()
                            await access.loadProducts()
                        }
                    }
                }
                if access.busy { ProgressView() }
                if let message = access.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .disabled(access.busy)
            .frame(maxWidth: 440)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background { Color.black.ignoresSafeArea() }
    }
}
