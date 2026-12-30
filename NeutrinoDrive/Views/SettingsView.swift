import SwiftUI
import NeutrinoAuth
import NeutrinoCrypto
import NeutrinoUI

struct SettingsView: View {
    @EnvironmentObject var authService: AuthService
    @EnvironmentObject var driveService: DriveService
    @EnvironmentObject var offlineService: OfflineService
    @EnvironmentObject var photoSyncService: PhotoSyncService
    @EnvironmentObject var biometricService: BiometricAuthService
    @EnvironmentObject var keyProvisioningService: KeyProvisioningService
    @EnvironmentObject var deviceKeyRepair: DeviceKeyRepairService
    @EnvironmentObject var spotlightService: SpotlightIndexService
    @EnvironmentObject var smartOffline: SmartOfflineSyncService

    @StateObject private var quotaService = QuotaService()

    @State private var hasKeys = KeyImportService.hasStoredKeys()
    @State private var showKeyImport = false
    @State private var showRecoveryKit = false
    @State private var showEncryptionSetup = false
    @State private var canProvisionKey = false
    @State private var showRemoveConfirmation = false
    @State private var showClearCacheConfirmation = false
    @State private var keyAccessDenied: String?

    @ViewBuilder
    private var deviceKeyStatusRow: some View {
        switch deviceKeyRepair.state {
        case .unknown, .current:
            EmptyView()
        case .stale:
            Label("This device's key is out of date. Uploads are paused while files it sealed are repaired.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .running(let examined, let rewrapped):
            Label("Repairing files sealed to this device's old key… \(rewrapped) repaired, \(examined) checked",
                  systemImage: "arrow.triangle.2.circlepath")
        case .repaired(let report):
            Label("Repaired: \(report.summary). Now remove this key and scan your current key code from the web to resume uploads.",
                  systemImage: "checkmark.circle")
                .foregroundStyle(report.failed > 0 ? .orange : .green)
            if report.failed > 0 {
                Button("Retry Repair") { Task { await deviceKeyRepair.checkAndRepair() } }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("Retry Repair") { Task { await deviceKeyRepair.checkAndRepair() } }
            }
        }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Spacer()
                    Text("Settings")
                        .font(.largeTitle)
                        .foregroundStyle(Color(.secondaryLabel))
                    Spacer()
                }
                .listRowBackground(Color.clear)
                .padding(.vertical, 32)
            }

            Section("Encryption Key") {
                if hasKeys {
                    Label("Encryption Key: Imported \u{2713}", systemImage: "key.fill")
                        .foregroundStyle(.primary)

                    deviceKeyStatusRow

                    Button(role: .destructive) {
                        showRemoveConfirmation = true
                    } label: {
                        Text("Remove Keys")
                    }
                    // While this device holds the only key that opens some of its uploads,
                    // removing it destroys them. Wait for the repair to move them first.
                    .disabled(deviceKeyRepair.state.keyMustBeKept)
                    .alert("Remove Encryption Keys?", isPresented: $showRemoveConfirmation) {
                        Button("Remove", role: .destructive) {
                            // Key access is the second target mvp.md names alongside app
                            // launch. Removing the keys is irreversible without the original
                            // key file, so it goes behind the biometric gate; the gate
                            // short-circuits when the feature is off or the user unlocked
                            // within the grace period.
                            Task {
                                guard await biometricService.authenticateForKeyAccess() else {
                                    keyAccessDenied = biometricService.lastError?.message
                                        ?? "Authentication is required to remove your keys."
                                    return
                                }
                                KeyImportService.removeKeys()
                                hasKeys = false
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This will delete your stored encryption keys. You will need to re-import them to access encrypted files.")
                    }
                } else {
                    // Offered only to an account with nothing published — a new one, or one whose
                    // first-run setup was skipped. Without it an account that has never had a key
                    // cannot get one from this app at all; the two routes below both assume an
                    // identity that already exists.
                    if canProvisionKey {
                        Button {
                            showEncryptionSetup = true
                        } label: {
                            Label("Set Up Encryption Key", systemImage: "checkmark.shield")
                        }
                        .fullScreenCover(isPresented: $showEncryptionSetup) {
                            EncryptionSetupView(service: keyProvisioningService) {
                                showEncryptionSetup = false
                                hasKeys = KeyImportService.hasStoredKeys()
                                Task {
                                    canProvisionKey = await keyProvisioningService.canProvision()
                                }
                            }
                        }
                    }

                    // Preferred path: the recovery kit printed when encryption was
                    // set up. There is no server-side key vault to unlock any more —
                    // the web app creates the key on the device and never transmits
                    // it — so the kit and the mobile key code are the two ways in.
                    Button {
                        showRecoveryKit = true
                    } label: {
                        Label("Enter Recovery Kit", systemImage: "doc.text")
                    }
                    .sheet(isPresented: $showRecoveryKit) {
                        hasKeys = KeyImportService.hasStoredKeys()
                    } content: {
                        RecoveryKitImportView(isPresented: $showRecoveryKit) {
                            hasKeys = KeyImportService.hasStoredKeys()
                        }
                    }

                    // The mobile key code lives behind this, alongside the exported
                    // key file that older accounts may still have.
                    Button {
                        showKeyImport = true
                    } label: {
                        Label("Scan Key Code", systemImage: "key")
                    }
                    .sheet(isPresented: $showKeyImport) {
                        hasKeys = KeyImportService.hasStoredKeys()
                    } content: {
                        KeyImportView(isPresented: $showKeyImport)
                    }
                }
            }

            if FeatureFlags.biometricLock {
                Section("Security") {
                    NavigationLink {
                        BiometricSettingsView(biometricService: biometricService)
                    } label: {
                        HStack {
                            Label("App Lock", systemImage: "lock.shield")
                            Spacer()
                            Text(biometricService.isEnabled ? "On" : "Off")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        }
                    }
                }
            }

            if FeatureFlags.photoAutoSync {
                Section("Photo Sync") {
                    NavigationLink {
                        PhotoSyncSettingsView(photoSyncService: photoSyncService)
                    } label: {
                        HStack {
                            Label("Back Up My Photos", systemImage: "photo.badge.arrow.down")
                            Spacer()
                            Text(photoSyncSummary)
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        }
                    }
                }
            }

            if FeatureFlags.smartOfflineSync {
                SmartOfflineSettingsView()
            }

            if FeatureFlags.spotlightSearch {
                Section("Search") {
                    NavigationLink {
                        SpotlightSettingsView(spotlightService: spotlightService)
                    } label: {
                        HStack {
                            Label("Spotlight Indexing", systemImage: "magnifyingglass")
                            Spacer()
                            Text(spotlightService.isEnabled ? "On" : "Off")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        }
                    }
                }
            }

            Section("Storage") {
                storageContent
            }

            Section("Cache") {
                Label("Offline Cache: \(formattedCacheSize)", systemImage: "arrow.down.circle")

                Button(role: .destructive) {
                    showClearCacheConfirmation = true
                } label: {
                    Text("Clear Offline Cache")
                }
                .disabled(offlineService.offlineFiles.isEmpty)
                .confirmationDialog(
                    "Clear Offline Cache?",
                    isPresented: $showClearCacheConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Clear Cache", role: .destructive) {
                        offlineService.removeAll()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This will delete all files you've made available offline from this device. They remain in My Drive.")
                }
            }

            Section("Sync") {
                Label(syncStatusText, systemImage: syncStatusIcon)
                    .foregroundStyle(syncStatusColor)
            }

            Section {
                ServerRow()
                Button(role: .destructive) {
                    authService.logout()
                } label: {
                    HStack {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                        Text("Sign Out")
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .task {
            quotaService.authService = authService
            await quotaService.refresh()
            // One request, and only while this device has no key — an account that publishes one
            // never sees the button, so there is nothing to re-check.
            if !hasKeys { canProvisionKey = await keyProvisioningService.canProvision() }
        }
        .alert("Authentication Required", isPresented: Binding(
            get: { keyAccessDenied != nil },
            set: { if !$0 { keyAccessDenied = nil } }
        )) {
            Button("OK") { keyAccessDenied = nil }
        } message: {
            Text(keyAccessDenied ?? "")
        }
    }

    // MARK: - Photo Sync

    private var photoSyncSummary: String {
        guard photoSyncService.isEnabled else { return "Off" }
        return photoSyncService.pendingCount > 0
            ? "On \u{00B7} \(photoSyncService.pendingCount) waiting"
            : "On"
    }

    // MARK: - Storage

    @ViewBuilder
    private var storageContent: some View {
        if let quota = quotaService.quota {
            VStack(alignment: .leading, spacing: 8) {
                Text(storageUsageText(quota))
                    .font(.subheadline)
                if let quotaBytes = quota.quotaBytes, quotaBytes > 0 {
                    ProgressView(value: usageRatio(used: quota.usedBytes, total: quotaBytes))
                }
            }
            .padding(.vertical, 4)
        } else if quotaService.isLoading {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else {
            Text("Storage usage unavailable.")
                .foregroundStyle(.secondary)
        }
    }

    private func storageUsageText(_ quota: StorageQuota) -> String {
        let used = Self.byteCountFormatter.string(fromByteCount: quota.usedBytes)
        if let quotaBytes = quota.quotaBytes {
            let total = Self.byteCountFormatter.string(fromByteCount: quotaBytes)
            return "\(used) of \(total) used"
        } else {
            return "\(used) used of Unlimited"
        }
    }

    private func usageRatio(used: Int64, total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(total)))
    }

    // MARK: - Cache

    private var formattedCacheSize: String {
        Self.byteCountFormatter.string(fromByteCount: offlineService.cacheSizeBytes())
    }

    // MARK: - Sync
    //
    // No real background-sync engine exists in this app — this is a lightweight status row
    // derived from DriveService's existing isLoading/error state, per the plan's scope.

    private var syncStatusText: String {
        if driveService.isLoading { return "Syncing\u{2026}" }
        if let error = driveService.error { return "Sync error: \(error)" }
        return "All changes synced"
    }

    private var syncStatusIcon: String {
        if driveService.isLoading { return "arrow.triangle.2.circlepath" }
        if driveService.error != nil { return "exclamationmark.triangle" }
        return "checkmark.circle"
    }

    private var syncStatusColor: Color {
        driveService.error != nil ? .red : .primary
    }

    // MARK: - Formatting

    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        return formatter
    }()
}

#Preview {
    NavigationStack {
        SettingsView()
            .environmentObject(AuthService())
            .environmentObject(DriveService())
            .environmentObject(OfflineService())
            .environmentObject(PhotoSyncService())
            .environmentObject(BiometricAuthService())
            .environmentObject(DeviceKeyRepairService())
    }
}
