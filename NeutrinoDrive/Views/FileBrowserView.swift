import SwiftUI
import NeutrinoUI
import QuickLook
import NeutrinoCore
import NeutrinoAuth

// MARK: - FileBrowserView

/// Displays the contents of a Drive section, supporting folder navigation,
/// swipe actions, context menus, and sheet presentation for mutations.
struct FileBrowserView: View {

    // MARK: - Parameters

    let section: DriveSection
    let parentID: String?

    // MARK: - Environment

    @EnvironmentObject var driveService: DriveService
    @EnvironmentObject var authService: AuthService
    @EnvironmentObject var offlineService: OfflineService
    @EnvironmentObject var networkMonitor: NetworkMonitor

    // MARK: - State

    @State private var showCreateFolder = false
    @State private var showUpload = false
    @State private var showEmptyTrashConfirmation = false
    @State private var itemToRename: DriveItem?
    @State private var itemToMove: DriveItem?
    @State private var itemToShare: DriveItem?
    @State private var itemForVersionHistory: DriveItem?

    @StateObject private var downloadService = DownloadService()
    @State private var previewURL: URL?
    @State private var downloadError: String?
    @State private var nativeViewerItem: DriveItem?
    /// Non-nil while a large video/audio file plays by streaming rather than downloading in full.
    /// See `StreamingPlaybackService.shouldStream`.
    @State private var streamingItem: DriveItem?
    /// True while an external drag hovers the list, so the drop target can be shown.
    @State private var isDropTargeted = false
    /// Owned here, as `UploadSheet` owns its own: a drop is just another upload entry point.
    @StateObject private var dropUploadService = UploadService()
    @State private var dropError: String?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var zipDocument: ZipArchiveDocument?

    @StateObject private var searchService = SearchService()
    @State private var searchText = ""

    /// Set when a companion app was asked for and is not installed — see `CompanionPrompt`.
    @State private var companionPrompt: CompanionPrompt?

    private let companionLauncher = CompanionAppLauncher()

    // MARK: - CompanionPrompt

    /// The "…isn't installed" alert's payload. Carries the item as well as the kind so the
    /// "Open in Drive" button can fall through to the in-Drive path for the very file that was
    /// tapped.
    private struct CompanionPrompt: Identifiable {
        let item: DriveItem
        let kind: NeutrinoAppLink.Kind
        var id: String { item.id }
    }

    // MARK: - Computed

    private var currentItems: [DriveItem] {
        driveService.items(in: section, parentID: parentID)
    }

    /// True while a My Drive search is active and should replace `currentItems` in the list.
    private var isSearchActive: Bool {
        FeatureFlags.search && section == .myDrive
            && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var navigationTitle: String {
        if let parentID {
            return driveService.allItems.first(where: { $0.id == parentID })?.name ?? section.rawValue
        }
        return section.rawValue
    }

    // MARK: - Body

    var body: some View {
        Group {
            if isSearchActive {
                if searchService.isSearching && searchService.results.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if searchService.results.isEmpty {
                    CenteredScrollView { searchEmptyStateView }
                } else {
                    searchResultsList
                }
            } else if driveService.isLoading && currentItems.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if currentItems.isEmpty {
                CenteredScrollView { emptyStateView }
            } else {
                fileList
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.large)
        .toolbar { toolbarContent }
        // Connectivity is part of the id so the folder reloads when the connection comes back.
        // Offline it is not loaded at all: what is on screen stays, and the connectivity banner
        // says why, rather than an "Error" alert for every folder opened.
        .task(id: "\(section.rawValue)-\(parentID ?? "root")-\(networkMonitor.isOnline)") {
            guard networkMonitor.isOnline else { return }
            await driveService.loadSection(section, parentID: parentID)
        }
        .modifier(MyDriveSearchModifier(isEnabled: FeatureFlags.search && section == .myDrive, searchText: $searchText))
        .task(id: searchText) {
            guard FeatureFlags.search else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await searchService.search(query: searchText)
        }
        .task {
            guard FeatureFlags.search, section == .myDrive else { return }
            SearchIndexSyncService.shared.attach(driveService: driveService, authService: authService)
            await SearchIndexSyncService.shared.syncIfDue()
        }
        .alert("Error", isPresented: Binding(
            get: { driveService.error != nil },
            set: { if !$0 { driveService.error = nil } }
        )) {
            Button("OK") { driveService.error = nil }
        } message: {
            Text(driveService.error ?? "")
        }
        .sheet(isPresented: $showCreateFolder) {
            CreateFolderSheet(isPresented: $showCreateFolder, parentID: parentID) { folderName in
                driveService.createFolder(name: folderName, parentID: parentID)
            }
        }
        .sheet(isPresented: $showUpload) {
            UploadSheet(
                isPresented: $showUpload,
                parentFolderID: parentID,
                stampImportMetadata: { [driveService] fileID, metadata in
                    try await driveService.setImportMetadata(fileID: fileID, metadata: metadata)
                }
            ) { result in
                driveService.fileWasUploaded(result)
            }
        }
        .sheet(item: $itemToRename) { item in
            RenameSheet(item: item) { newName in
                driveService.rename(itemID: item.id, to: newName)
            }
        }
        .sheet(item: $itemToMove) { item in
            MoveSheet(item: item) { newParentID in
                driveService.move(itemID: item.id, to: newParentID)
            }
            .environmentObject(driveService)
        }
        .sheet(item: $itemToShare) { item in
            ShareSheet(item: item)
                .environmentObject(authService)
        }
        .sheet(item: $itemForVersionHistory) { item in
            VersionHistorySheet(item: item)
                .environmentObject(authService)
        }
        .quickLookPreview($previewURL)
        // Drop in. Each dropped file is encrypted locally by the same `E2EEUploader` every other
        // upload path uses.
        .if(FeatureFlags.dragAndDrop && FeatureFlags.uploadFiles && section == .myDrive) { view in
            view.onDrop(of: [.data, .item], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
                return true
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .alert("Couldn't add file", isPresented: .constant(dropError != nil)) {
            Button("OK") { dropError = nil }
        } message: {
            Text(dropError ?? "")
        }
        .fullScreenCover(item: $streamingItem) { item in
            MediaPlayerView(item: item)
        }
        .sheet(item: $nativeViewerItem) { item in
            NeutrinoFileViewer(item: item)
        }
        .sheet(item: $zipDocument) { document in
            ZipViewerView(document: document)
        }
        .alert(
            companionPrompt.map { "\($0.kind.appName) Isn\u{2019}t Installed" } ?? "",
            isPresented: Binding(
                get: { companionPrompt != nil },
                set: { if !$0 { companionPrompt = nil } }
            ),
            presenting: companionPrompt
        ) { prompt in
            if CompanionAppStore.hasListing(for: prompt.kind) {
                Button("Get \(prompt.kind.appName)") {
                    companionPrompt = nil
                    installCompanionApp(prompt.kind)
                }
            }
            Button("Open in Drive") {
                companionPrompt = nil
                openInDrive(prompt.item)
            }
            Button("Cancel", role: .cancel) { companionPrompt = nil }
        } message: { prompt in
            Text(companionPromptMessage(for: prompt))
        }
        .alert("Download Failed", isPresented: Binding(
            get: { downloadError != nil },
            set: { if !$0 { downloadError = nil } }
        )) {
            Button("OK") { downloadError = nil }
        } message: {
            Text(downloadError ?? "")
        }
        .confirmationDialog(
            "Empty Trash?",
            isPresented: $showEmptyTrashConfirmation,
            titleVisibility: .visible
        ) {
            Button("Empty Trash", role: .destructive) {
                driveService.emptyTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently delete all items in the Trash. This action cannot be undone.")
        }
    }

    // MARK: - File List

    private var fileList: some View {
        List {
            ForEach(currentItems) { item in
                fileRow(for: item)
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if downloadService.isDownloading {
                downloadingOverlay
            }
        }
    }

    // MARK: - Search Results List

    private var searchResultsList: some View {
        List {
            ForEach(searchService.results) { item in
                fileRow(for: item)
            }
        }
        .listStyle(.insetGrouped)
    }

    private var searchEmptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 60))
                .accessibilityHidden(true)
                .foregroundStyle(.secondary)
            Text("No Results")
                .font(.title2)
                .fontWeight(.semibold)
            Text("No files match \u{201C}\(searchText)\u{201D}.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }

    private var downloadingOverlay: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView(value: downloadService.progress)
                    .progressViewStyle(.linear)
                    .frame(width: 180)
                    .tint(.white)
                Text("Downloading\u{2026}")
                    .foregroundStyle(.white)
                    .font(.subheadline)
            }
            .padding(24)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder
    private func fileRow(for item: DriveItem) -> some View {
        rowContent(for: item)
            // Drag out. The provider decrypts lazily, on drop rather than on drag, so dragging a
            // large file and releasing it over nothing costs nothing. See `DriveItemTransfer`.
            .if(DriveItemTransfer.canDrag(item: item)) { view in
                view.onDrag {
                    DriveItemTransfer.makeItemProvider(for: item) { item in
                        try await downloadService.download(fileID: item.id,
                                                           fileName: item.name,
                                                           mimeType: item.mimeType)
                    }
                }
            }
    }

    @ViewBuilder
    private func rowContent(for item: DriveItem) -> some View {
        Group {
            if item.type == .folder {
                NavigationLink(value: item) {
                    FileRowView(item: item)
                }
            } else if companionKind(for: item) != nil {
                Button {
                    openInCompanionApp(item)
                } label: {
                    FileRowView(item: item)
                }
                .buttonStyle(.plain)
            } else if FeatureFlags.viewNeutrinoFiles && item.isNeutrinoNativeFormat {
                Button {
                    nativeViewerItem = item
                } label: {
                    FileRowView(item: item)
                }
                .buttonStyle(.plain)
            } else if FeatureFlags.downloadFiles {
                Button {
                    startDownload(for: item)
                } label: {
                    FileRowView(item: item)
                }
                .buttonStyle(.plain)
                .disabled(downloadService.isDownloading)
            } else {
                FileRowView(item: item)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            trailingSwipeActions(for: item)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            leadingSwipeActions(for: item)
        }
        .contextMenu {
            contextMenuItems(for: item)
        }
    }

    // MARK: - Swipe Actions

    @ViewBuilder
    private func trailingSwipeActions(for item: DriveItem) -> some View {
        switch section {
        case .myDrive:
            Button(role: .destructive) {
                driveService.delete(itemID: item.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        case .trash:
            Button(role: .destructive) {
                driveService.delete(itemID: item.id)
            } label: {
                Label("Delete Forever", systemImage: "trash.slash")
            }
        case .shared, .recents, .starred:
            EmptyView()
        }
    }

    @ViewBuilder
    private func leadingSwipeActions(for item: DriveItem) -> some View {
        switch section {
        case .myDrive:
            Button {
                itemToRename = item
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.orange)
        case .trash:
            Button {
                driveService.restore(itemID: item.id)
            } label: {
                Label("Restore", systemImage: "arrow.uturn.backward")
            }
            .tint(.green)
        case .starred:
            // Unstarring from the Starred list removes the row, which is the natural
            // swipe affordance here.
            if FeatureFlags.favorites {
                Button {
                    driveService.setStarred(itemID: item.id, isStarred: false)
                } label: {
                    Label("Unstar", systemImage: "star.slash")
                }
                .tint(.yellow)
            }
        case .shared, .recents:
            EmptyView()
        }
    }

    // MARK: - Context Menu

    /// Actions that apply to an item wherever it is listed — My Drive, Starred, Recents, or
    /// Shared. Factored out so the Starred section is not a second-class list missing the very
    /// action (unstar) users will reach for there most.
    @ViewBuilder
    private func sharedItemActions(for item: DriveItem) -> some View {
        // iPad only in practice: `supportsMultipleWindows` is false on iPhone, so the action is
        // absent rather than present-and-doing-nothing.
        if canOpenInNewWindow && item.type == .file {
            Button {
                openInNewWindow(item)
            } label: {
                Label("Open in New Window", systemImage: "macwindow.badge.plus")
            }
        }
        if FeatureFlags.favorites {
            Button {
                driveService.setStarred(itemID: item.id, isStarred: !item.isStarred)
            } label: {
                if item.isStarred {
                    Label("Remove Star", systemImage: "star.slash")
                } else {
                    Label("Add Star", systemImage: "star")
                }
            }
        }
        if FeatureFlags.sharing {
            Button {
                itemToShare = item
            } label: {
                Label("Share\u{2026}", systemImage: "person.badge.plus")
            }
        }
        if FeatureFlags.versionHistory && item.type == .file {
            Button {
                itemForVersionHistory = item
            } label: {
                Label("Version History", systemImage: "clock.arrow.circlepath")
            }
        }
    }

    /// The "how do I open this" actions, identical wherever a file is listed. Factored out so the
    /// companion-app entry cannot end up on My Drive but missing from Starred, Shared, or Recents.
    @ViewBuilder
    private func openActions(for item: DriveItem) -> some View {
        if item.type == .file, let kind = companionKind(for: item) {
            Button {
                openInCompanionApp(item)
            } label: {
                Label("Open in \(kind.appName)", systemImage: "arrow.up.forward.app")
            }
            Divider()
        } else if item.type == .file && FeatureFlags.viewNeutrinoFiles && item.isNeutrinoNativeFormat {
            Button {
                nativeViewerItem = item
            } label: {
                Label("Open", systemImage: "doc.text.magnifyingglass")
            }
            Divider()
        } else if item.type == .file && FeatureFlags.downloadFiles {
            Button {
                startDownload(for: item)
            } label: {
                Label("Download & Open", systemImage: "arrow.down.circle")
            }
            Divider()
        }
    }

    @ViewBuilder
    private func contextMenuItems(for item: DriveItem) -> some View {
        switch section {
        case .starred, .shared, .recents:
            openActions(for: item)
            sharedItemActions(for: item)
        case .myDrive:
            openActions(for: item)
            if item.type == .file && FeatureFlags.offlineFiles {
                Button {
                    toggleOffline(for: item)
                } label: {
                    if offlineService.isOffline(fileID: item.id) {
                        Label("Remove Offline", systemImage: "arrow.down.circle.fill")
                    } else {
                        Label("Make Available Offline", systemImage: "arrow.down.circle")
                    }
                }
                Divider()
            }
            Button {
                itemToRename = item
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                itemToMove = item
            } label: {
                Label("Move", systemImage: "folder")
            }
            Divider()
            sharedItemActions(for: item)
            Divider()
            Button(role: .destructive) {
                driveService.delete(itemID: item.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        case .trash:
            Button {
                driveService.restore(itemID: item.id)
            } label: {
                Label("Restore", systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) {
                driveService.delete(itemID: item.id)
            } label: {
                Label("Delete Forever", systemImage: "trash.slash")
            }
        case .shared, .recents:
            EmptyView()
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if section == .myDrive {
            if FeatureFlags.uploadFiles {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showUpload = true
                    } label: {
                        Label("Upload", systemImage: "plus")
                    }
                }
            }
            if parentID == nil {
                ToolbarItem(placement: .secondaryAction) {
                    Button {
                        showCreateFolder = true
                    } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }
                }
            }
        }

        if section == .trash {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showEmptyTrashConfirmation = true
                } label: {
                    Text("Empty Trash")
                        .foregroundStyle(.red)
                }
                .disabled(currentItems.isEmpty)
            }
        }

        // Every section, unlike New Folder above. A bug gets reported from whichever screen is
        // misbehaving, and that is rarely the root of My Drive.
        ToolbarItem(placement: .secondaryAction) {
            ReportBugButton()
        }
    }

    // MARK: - Companion Apps

    /// The sibling app that owns this file's format, or nil when Drive should open it itself.
    ///
    /// This is what routes a `.docx`, `.xlsx`, or `.pptx` out of Drive: those are the formats Docs,
    /// Sheets, and Slides store their files in, so an Office file here is a Neutrino document that
    /// happens to also open in Word — not an attachment to download. Diagrams and Drawings are
    /// web-only and return nil, as does every ordinary upload.
    private func companionKind(for item: DriveItem) -> NeutrinoAppLink.Kind? {
        guard FeatureFlags.companionAppLinks, item.type == .file else { return nil }
        guard let kind = NeutrinoAppLink.kind(forMIME: item.mimeType), kind.hasCompanionApp else {
            return nil
        }
        return kind
    }

    /// Hands the file to its companion app, falling back to a prompt when that app is missing.
    ///
    /// Only the file id crosses the boundary — the companion fetches the current version from the
    /// server, so nothing is downloaded twice and the user never opens a stale copy.
    private func openInCompanionApp(_ item: DriveItem) {
        guard let kind = companionKind(for: item) else { return }
        Task {
            let outcome = await companionLauncher.open(fileID: item.id, mimeType: item.mimeType)
            if outcome != .opened {
                companionPrompt = CompanionPrompt(item: item, kind: kind)
            }
        }
    }

    /// Sends the user to the App Store listing for the app they are missing.
    ///
    /// Only reachable when `CompanionAppStore` has an id for the kind — the button is not shown
    /// otherwise — so there is no failure to report back to the user here.
    private func installCompanionApp(_ kind: NeutrinoAppLink.Kind) {
        Task {
            await companionLauncher.openAppStore(for: kind)
        }
    }

    /// What the "isn't installed" alert says, which depends on whether the app can be installed.
    ///
    /// An app with no App Store listing yet gets no "Get …" button, so promising one ("Install X
    /// to edit this") would name a step the alert does not offer. That wording is kept for the
    /// case where the button is actually there.
    private func companionPromptMessage(for prompt: CompanionPrompt) -> String {
        let fileName = "\u{201C}\(prompt.item.name)\u{201D}"
        guard CompanionAppStore.hasListing(for: prompt.kind) else {
            return "\(prompt.kind.appName) isn\u{2019}t available on this device yet. You can open \(fileName) here in Drive."
        }
        return "Get \(prompt.kind.appName) from the App Store to edit \(fileName), or open it here in Drive."
    }

    /// The pre-companion-app behaviour, used as the fallback when the sibling app is missing.
    private func openInDrive(_ item: DriveItem) {
        if FeatureFlags.viewNeutrinoFiles && item.isNeutrinoNativeFormat {
            nativeViewerItem = item
        } else if FeatureFlags.downloadFiles {
            startDownload(for: item)
        }
    }

    // MARK: - Download

    /// Opens a file: streamed if it is large media, downloaded and previewed otherwise. The
    /// choice is made here because the two produce different things to present — a live player
    /// versus a decrypted file on disk.
    private func startDownload(for item: DriveItem) {
        if StreamingPlaybackService.shouldStream(mimeType: item.mimeType, sizeBytes: item.size) {
            streamingItem = item
            recordAccess(item)
            return
        }
        Task {
            do {
                let url = try await downloadService.download(
                    fileID: item.id,
                    fileName: item.name,
                    mimeType: item.mimeType
                )
                recordAccess(item)
                // QuickLook shows a zip as an icon; the zip viewer shows what is in it.
                if ZipArchiveReader.isZip(mimeType: item.mimeType, name: item.name) {
                    zipDocument = ZipArchiveDocument(url: url, name: item.name)
                } else {
                    previewURL = url
                }
            } catch {
                downloadError = error.localizedDescription
            }
        }
    }

    /// Feeds the local recency/frequency signal smart offline sync prefetches by. Local on
    /// purpose: which files a user opens, and how often, is exactly the behavioural metadata an
    /// E2EE product exists to withhold from its server.
    private func recordAccess(_ item: DriveItem) {
        FileAccessTracker.shared.recordAccess(item: item)
    }

    // MARK: - Drag and Drop

    /// Uploads every dropped file into the folder being browsed. Failures are reported per drop
    /// rather than aborting the batch.
    private func handleDrop(_ providers: [NSItemProvider]) {
        Task {
            for provider in providers {
                do {
                    guard let dropped = try await DriveItemTransfer.loadDroppedFile(from: provider)
                    else { continue }
                    defer { try? FileManager.default.removeItem(at: dropped.url.deletingLastPathComponent()) }

                    let data = try Data(contentsOf: dropped.url)
                    _ = try await dropUploadService.upload(data: data,
                                                           fileName: dropped.fileName,
                                                           mimeType: dropped.mimeType,
                                                           parentFolderID: parentID)
                } catch {
                    dropError = error.localizedDescription
                }
            }
            await driveService.loadSection(section, parentID: parentID)
        }
    }

    // MARK: - Multi-Window

    /// Guarded on `supportsMultipleWindows` rather than on the idiom: it reflects whether the
    /// running platform will honour `openWindow`.
    private var canOpenInNewWindow: Bool {
        FeatureFlags.multiWindow && supportsMultipleWindows
    }

    private func openInNewWindow(_ item: DriveItem) {
        openWindow(id: DocumentWindowScene.identifier, value: DocumentWindowValue(item: item))
    }

    // MARK: - Offline

    private func toggleOffline(for item: DriveItem) {
        if offlineService.isOffline(fileID: item.id) {
            offlineService.removeOffline(fileID: item.id)
        } else {
            Task {
                do {
                    try await offlineService.makeAvailableOffline(item: item, downloadService: downloadService)
                } catch {
                    downloadError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: emptyStateIcon)
                .font(.system(size: 60))
                .accessibilityHidden(true)
                .foregroundStyle(.secondary)
            Text(emptyStateTitle)
                .font(.title2)
                .fontWeight(.semibold)
            Text(emptyStateSubtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }

    private var emptyStateIcon: String {
        switch section {
        case .myDrive: return "folder"
        case .starred: return "star"
        case .shared:  return "person.2"
        case .recents: return "clock"
        case .trash:   return "trash"
        }
    }

    private var emptyStateTitle: String {
        switch section {
        case .myDrive: return "No Files Here"
        case .starred: return "No Starred Items"
        case .shared:  return "Nothing Shared Yet"
        case .recents: return "No Recent Files"
        case .trash:   return "Trash is Empty"
        }
    }

    private var emptyStateSubtitle: String {
        switch section {
        case .myDrive: return "Tap the folder button to create your first folder."
        case .starred: return "Touch and hold a file or folder, then choose Add Star to keep it here."
        case .shared:  return "Files shared with you will appear here."
        case .recents: return "Files you open or modify will appear here."
        case .trash:   return "Deleted files are moved here before being permanently removed."
        }
    }
}

// MARK: - MyDriveSearchModifier

/// Applies `.searchable(text:)` only when `isEnabled` — keeps the search field scoped to the
/// My Drive list (gated by `FeatureFlags.search`) without affecting other sections.
private struct MyDriveSearchModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String

    func body(content: Content) -> some View {
        if isEnabled {
            content.searchable(text: $searchText, prompt: "Search My Drive")
        } else {
            content
        }
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        FileBrowserView(section: .myDrive, parentID: nil)
            .environmentObject(DriveService())
            .environmentObject(AuthService())
            .environmentObject(OfflineService())
            .environmentObject(NetworkMonitor(autoStart: false))
    }
}
