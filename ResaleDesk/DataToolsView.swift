import SwiftUI
import ResaleDeskStore

struct DataToolsView: View {
    private enum ExportKind {
        case backup
        case csv
    }

    let model: InventoryModel
    @State private var exportRequest: ExportKind?
    @State private var exportURL: URL?
    @State private var importing = false
    @State private var restoreData: Data?
    @State private var restorePreview: RestorePreview?
    @State private var confirmingRestore = false
    @State private var notice: String?
    @State private var error: String?

    private var showingExportNotice: Binding<Bool> {
        Binding(get: { exportRequest != nil }, set: { if !$0 { exportRequest = nil } })
    }

    var body: some View {
        Form {
            Section("Export") {
                Text("JSON backup contains all local database records, including parcel tracking details and photo references. CSV contains items, listing drafts, parcels, and outcomes. Photo image files are never included. Shared files leave this iPhone, so choose a destination you trust.")
                    .font(.footnote)
                Button("Prepare versioned JSON backup") { exportRequest = .backup }
                    .accessibilityIdentifier("data-tools.backup")
                Button("Prepare multi-table CSV") { exportRequest = .csv }
                    .accessibilityIdentifier("data-tools.csv")
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share \(exportURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("data-tools.share")
                }
            }

            Section("Restore") {
                Text("Choose a backup file to inspect its entity counts and changes before applying it.")
                    .font(.footnote)
                Button("Choose JSON backup") {
                    restoreData = nil
                    restorePreview = nil
                    importing = true
                }
                    .accessibilityIdentifier("data-tools.import")
                if restoreData != nil {
                    Button("Preview merge") { preview(mode: .merge) }
                        .accessibilityIdentifier("data-tools.previewMerge")
                    Button("Preview replace all") { preview(mode: .replace) }
                        .accessibilityIdentifier("data-tools.previewReplace")
                }
                if let restorePreview {
                    Text(restorePreview.mode == .merge ? "Merge preview" : "Replace-all preview")
                        .font(.headline)
                    Text("Current records: \(restorePreview.currentCounts.items) items, \(restorePreview.currentCounts.drafts) drafts, \(restorePreview.currentCounts.parcels) parcels, \(restorePreview.currentCounts.outcomes) outcomes.")
                    Text("Backup records: \(restorePreview.backupCounts.items) items, \(restorePreview.backupCounts.drafts) drafts, \(restorePreview.backupCounts.parcels) parcels, \(restorePreview.backupCounts.outcomes) outcomes.")
                    ForEach(restorePreview.diffs) { diff in
                        Text("\(diff.entity): \(diff.added) added, \(diff.updated) updated, \(diff.removed) removed")
                            .font(.footnote)
                    }
                    Button(restorePreview.mode == .merge ? "Restore by merging" : "Replace all local records", role: restorePreview.mode == .replace ? .destructive : nil) {
                        confirmingRestore = true
                    }
                    .accessibilityIdentifier("data-tools.restore")
                }
            }

            if let notice {
                Section { Text(notice).foregroundStyle(.green).accessibilityIdentifier("data-tools.notice") }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("data-tools.error") }
            }
        }
        .navigationTitle("Data & privacy")
        .confirmationDialog("Review export privacy", isPresented: showingExportNotice, titleVisibility: .visible) {
            Button("Continue") { prepareExport() }
            Button("Cancel", role: .cancel) { exportRequest = nil }
        } message: {
            Text("Exports can contain private item, listing, parcel, and outcome details. The JSON backup also includes prices and photo references. Photo image files are not included. Anyone you share an export with can read its contents.")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            loadBackup(result)
        }
        .confirmationDialog("Restore this backup?", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button(restorePreview?.mode == .replace ? "Replace all local records" : "Merge backup", role: restorePreview?.mode == .replace ? .destructive : nil) {
                commitRestore()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(restorePreview?.mode == .replace
                 ? "This replaces all records in the local database with the validated backup."
                 : "Backup records will be merged into this database. Conflicting append-only history is rejected.")
        }
        .alert("Data operation failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func prepareExport() {
        guard let request = exportRequest else { return }
        exportRequest = nil
        exportURL = nil
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ResaleDeskExports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suffix = Int(Date().timeIntervalSince1970)
            let url: URL
            let data: Data
            switch request {
            case .backup:
                url = directory.appendingPathComponent("ResaleDesk-backup-\(suffix).json")
                data = try model.backupData()
            case .csv:
                url = directory.appendingPathComponent("ResaleDesk-export-\(suffix).csv")
                guard let csv = try model.csvExport().data(using: .utf8) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
                data = csv
            }
            try data.write(to: url, options: .atomic)
            exportURL = url
            notice = "Export is ready. Review the destination before sharing."
            error = nil
        } catch {
            self.error = "Could not prepare export: \(error.localizedDescription)"
        }
    }

    private func loadBackup(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            guard let data = try handle.readToEnd() else { throw CocoaError(.fileReadUnknown) }
            try handle.close()
            restoreData = data
            restorePreview = try model.restorePreview(data, mode: .merge)
            notice = "Backup loaded. Review the counts and changes before restoring."
            error = nil
        } catch {
            self.error = "Could not read this backup: \(error.localizedDescription)"
        }
    }

    private func preview(mode: RestoreMode) {
        do {
            guard let restoreData else { return }
            restorePreview = try model.restorePreview(restoreData, mode: mode)
            error = nil
        } catch {
            self.error = "Cannot preview this restore: \(error.localizedDescription)"
        }
    }

    private func commitRestore() {
        do {
            guard let restoreData, let restorePreview else { return }
            try model.restore(restoreData, mode: restorePreview.mode)
            self.restoreData = nil
            self.restorePreview = nil
            notice = "Backup restored successfully."
            error = nil
        } catch {
            self.error = "Restore or inventory refresh failed: \(error.localizedDescription). Check the local records before retrying."
        }
    }
}
