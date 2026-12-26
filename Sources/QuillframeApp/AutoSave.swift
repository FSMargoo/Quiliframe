import Foundation
import QuillframeWorkspace

extension WorkspaceModel {
    /// A fixed cadence per workspace, not a typing debounce. Continued typing
    /// cannot keep moving the deadline. Settings changes cancel the old clock.
    func restartAutoSaveTimer() {
        autoSaveTimer?.cancel()
        let settings = preferences.settings
        guard hasDocuments, settings.autoSaveEnabled else { autoSaveTimer = nil; return }
        let interval = autoSaveMinute * settings.autoSaveIntervalMinutes
        autoSaveTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, self != nil else { return }
                self?.autoSaveNow()
            }
        }
    }

    func autoSaveNow() {
        guard preferences.settings.autoSaveEnabled, !loadingProject, !finishingClose, window?.attachedSheet == nil else { return }
        for document in documents where document.isDirty && saveTasks[document.id] == nil {
            if let root, let snapshot = document.snapshot {
                _ = writeSource(document, root: root, snapshot: snapshot, automatic: true)
            } else {
                journal(document)
            }
        }
    }

    /// A task owns one immutable revision through publication. A ⌘S during
    /// autosave waits for that revision rather than racing the old inode.
    func writeSource(_ file: OpenDocument, root: URL, snapshot: FileSnapshot, automatic: Bool) -> Task<Bool, Never> {
        let session = sessionID
        let task = Task { () -> Bool in
            defer { saveTasks[file.id] = nil }
            let result = await Task.detached(priority: automatic ? .utility : .userInitiated) {
                Result { try ProjectStore.save(file.text, to: file.path, in: root, expected: snapshot) }
            }.value
            guard sessionID == session,
                  let index = documents.firstIndex(where: { $0.id == file.id }),
                  documents[index].snapshot == snapshot else { return false }
            switch result {
            case let .success(saved):
                // Update only the disk baseline, never the editable buffer. An
                // edit (including Undo) made during fsync remains unsaved.
                documents[index].snapshot = saved
                clearSavedState(file)
                window?.isDocumentEdited = hasUnsavedChanges
                return true
            case let .failure(error):
                if automatic {
                    if documents[index].isDirty {
                        reportSaveIssue("Auto Save failed: \(error.localizedDescription)", for: file.id)
                        journal(documents[index])
                    }
                } else {
                    showError(error, title: "Couldn’t save \(file.name)")
                }
                return false
            }
        }
        saveTasks[file.id] = task
        return task
    }

    private func reportSaveIssue(_ message: String, for id: UUID) {
        guard saveIssues[id] != message else { return }
        saveIssues[id] = message
        announce(message, icon: "exclamationmark.triangle")
    }

    func finishAutoSaveSession() {
        autoSaveTimer?.cancel()
        autoSaveTimer = nil
        for file in documents { clearSavedState(file) }
    }

    // MARK: Untitled and conflict recovery

    func refreshRecoveryRecords() async {
        let token = UUID()
        recoveryRefreshID = token
        do {
            let records = try await recoveryStore.records()
            guard recoveryRefreshID == token else { return }
            recoveryRecords = records.filter { record in !documents.contains(where: { $0.id == record.id }) }
            recoveryStoreMessage = nil
        } catch {
            if recoveryRefreshID == token { recoveryStoreMessage = error.localizedDescription }
        }
    }

    private func journal(_ file: OpenDocument) {
        let id = file.id
        guard journalGenerations[id] != file.generation else { return }
        let record = DraftRecoveryRecord(id: id, generation: file.generation, sourceName: file.name,
            sourceLocation: root.map { file.path.url(in: $0).path }, text: file.text, updatedAt: .now)
        journalGenerations[id] = file.generation
        enqueueRecovery {
            do {
                try await self.recoveryStore.write(record)
                if self.journalGenerations[id] == record.generation, file.snapshot == nil {
                    self.saveIssues[id] = nil
                }
            } catch {
                guard self.journalGenerations[id] == record.generation else { return }
                self.journalGenerations[id] = nil
                self.reportSaveIssue("Recovery copy failed: \(error.localizedDescription)", for: id)
            }
        }
    }

    func clearSavedState(_ file: OpenDocument) {
        if saveIssues[file.id] != nil { saveIssues[file.id] = nil }
        guard let generation = journalGenerations[file.id], generation <= file.generation else { return }
        journalGenerations[file.id] = nil
        enqueueRecovery {
            do { try await self.recoveryStore.discard(file.id, through: file.generation) }
            catch { self.recoveryStoreMessage = error.localizedDescription }
        }
    }

    func dismissRecovery(_ record: DraftRecoveryRecord) {
        guard !documents.contains(where: { $0.id == record.id }) else { return }
        recoveryRecords.removeAll { $0.id == record.id }
        enqueueRecovery {
            do { try await self.recoveryStore.dismiss(record); await self.refreshRecoveryRecords() }
            catch { self.recoveryStoreMessage = error.localizedDescription }
        }
    }

    /// Serialize cleanup with writes, including a save or explicit discard while
    /// a journal write is pending. App termination can await the tail of the queue.
    private func enqueueRecovery(_ action: @escaping @MainActor () async -> Void) {
        let previous = recoveryIO
        let id = UUID()
        recoveryCleanupID = id
        recoveryIO = Task {
            await previous?.value
            await action()
            if recoveryCleanupID == id { recoveryIO = nil }
        }
    }
}
