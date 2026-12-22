import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The Library: pinned native search, existing filters and notices, then day groups or highlighted meeting results.
/// Import audio and Record stay at the bottom; no decorative privacy or meeting-progress card.
struct LibraryView: View {
    @Environment(LibraryScreenModel.self) private var model
    @Environment(ImportStore.self) private var imports
    @Environment(SettingsStore.self) private var settings
    @Environment(BackupModel.self) private var backup
    @Environment(TrashUndo.self) private var trashUndo
    @Environment(LibraryStore.self) private var library
    @Environment(Router.self) private var router
    @Environment(ErrorPresenter.self) private var errors
    @Environment(\.calendar) private var calendar
    @Environment(\.restoresSceneState) private var restoresSceneState
    @SceneStorage("library.query") private var savedQuery = ""
    /// The open dialog (Rename, Start over?, Transcribe again?) and the title typed into Rename, kept with the scene.
    @SceneStorage("library.dialog") private var savedDialog: Data?
    @State private var renameDraft: String?
    @State private var importing = false
    @State private var searchPresented = false
    @State private var listPosition = ScrollPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var searchGlass
    @State private var restored = false
    @State private var dialogRestored = false
    @State private var editMode: EditMode = .inactive
    @State private var selectedNotes: Set<UUID> = []
    @State private var rowGeometry = LibraryRowFrameStore()
    @State private var archiveExport = ArchiveExportModel()
    @State private var backupNoticeHeight: CGFloat = 0
    @State private var exportTarget: ExportTarget?
    @State private var confirmedExport: (UUID, ExportSheetState.Choice)?

    var body: some View {
        @Bindable var model = model
        let content = model.listContent
        let selectableIDs = LibrarySelection.selectableIDs(from: content, notes: library.notes)
        let selectable = Set(selectableIDs)
        let activeSelectedCount = LibrarySelection.reconcile(selectedNotes, selectable: selectable).count
        let showsBackupNotice = !model.isSearching && !searchPresented && !editMode.isEditing
            // Undo is time-limited and must remain reachable above the capture bar.
            && trashUndo.pending == nil && trashUndo.snackbar == nil
            && BackupPresentation(cloud: settings.cloudBackup, voices: settings.includeSavedVoicesInBackups)
                .showsNotice(notes: library.notes, loaded: library.isLoaded, ready: backup.ready,
                             dismissed: settings.backupNoticeDismissed)
        let showsHero = content.hero != nil && !model.favoritesOnly
        GeometryReader { viewport in
            ScrollView {
                libraryStack(content, showsHero: showsHero,
                             hasSelectable: !selectable.isEmpty,
                             selectedCount: activeSelectedCount,
                             minimumHeight: max(0, viewport.size.height - 40))
                // iOS 18 otherwise retains ordinary row bodies when the same notes become flat search results.
                .id(content.results != nil)
                .padding(.horizontal, 14).padding(.top, 6)
                // The notice floats over content, but the last row can still scroll fully above it.
                .padding(.bottom, 28 + (showsBackupNotice ? backupNoticeHeight + 12 : 0))
                .readableWidth()
            }
            .coordinateSpace(name: "libraryList")
            .overlay {
                if !showsHero && !selectable.isEmpty {
                    TwoFingerSelectOverlay(
                        frames: { rowGeometry.visibleFrames(selectable: selectable) },
                        selectable: selectable,
                        onBegin: { if !editMode.isEditing { editMode = .active } },
                        onTouchRow: { id in
                            guard selectable.contains(id) else { return }
                            if !selectedNotes.insert(id).inserted { selectedNotes.remove(id) }
                        })
                }
            }
            .accessibilityIdentifier("libraryScroll")
            .meetingScrollEdge()
            .scrollDismissesKeyboard(.immediately)
            .scrollPosition($listPosition)
        }
        .overlay(alignment: .topLeading) {
            UITestInteractiveMarker(loaded: library.isLoaded && !content.loading)
            if backup.ready {
                UITestStateMarker(identifier: "backupState", value:
                    "cloud=\(settings.cloudBackup);voices=\(settings.includeSavedVoicesInBackups);dismissed=\(settings.backupNoticeDismissed)")
            }
        }
        .trashUndoSnackbar()
        .background(router.isSplit && !showsHero ? Color.sidebar.opacity(0.35) : Color.paper)
        .overlay(alignment: .bottom) {
            if showsBackupNotice {
                GeometryReader { geometry in
                    VStack {
                        Spacer(minLength: 0)
                        BackupNoticeCard(maximumHeight: max(0, geometry.size.height - 24))
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { backupNoticeHeight = $0 }
                            .frame(maxWidth: ReadableWidth.content)
                            .padding(.horizontal, 14).padding(.bottom, 12)
                    }.frame(maxWidth: .infinity)
                }
            }
        }
        .libraryBottomBar {
            if editMode.isEditing {
                LibrarySelectionBar(selectableIDs: selectableIDs, selectedNotes: $selectedNotes,
                                    archiveExport: archiveExport) { ids in
                    editMode = .inactive
                    Task {
                        for id in ids { await model.perform(.moveToTrash, on: id) }
                    }
                }
            } else if !searchPresented && !model.isSearching {
                CaptureBar(unavailable: content.emptyState == .unavailable, gutter: 14) { importing = true }
            }
        }
        .librarySearchBar { searchHeader(showsHero: showsHero) }
        .navigationTitle(MeetingPhase1Copy.allMeetings)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear(perform: restoreSceneState)
        .environment(\.editMode, $editMode)
        .onChange(of: editMode) { _, mode in if !mode.isEditing { selectedNotes.removeAll() } }
        .onChange(of: selectable) { _, eligible in
            selectedNotes = LibrarySelection.reconcile(selectedNotes, selectable: eligible)
            rowGeometry.prune(selectable: eligible)
            if eligible.isEmpty { editMode = .inactive }
        }
        .shareSheet(item: $archiveExport.shareItem)
        .onChange(of: model.query) { _, query in
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { searchPresented = true }
            if restoresSceneState { savedQuery = query }
        }
        .onChange(of: searchPresented) { _, presented in
            if presented { model.beginSearch(); listPosition.scrollTo(edge: .top) } else { model.closeSearch() }
        }
        .onChange(of: model.searched) { _, _ in
            if searchPresented { listPosition.scrollTo(edge: .top) }
        }
        .onChange(of: model.dialog) { _, dialog in
            if dialog == nil { renameDraft = nil }
            keepDialog()
        }
        .onChange(of: renameDraft) { _, _ in keepDialog() }
        // The dialog's note must be read first.
        .task(id: library.isLoaded) { restoreDialog() }
        .task { await model.refreshSpeakerModels() }
        .fileImporter(isPresented: $importing, allowedContentTypes: ImportStore.contentTypes, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): imports.start(urls)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { errors.present(error.localizedDescription) }
            }
        }
        .libraryExportPresentation(item: $exportTarget, onDismiss: shareConfirmedExport) { target in
            if let note = model.note(target.id), let menu = model.menu(target.id) {
                ExportFormatSheet(note: note, jobPending: menu.transcribe == .stop || menu.transcribe == .removeFromQueue) {
                    confirmedExport = (target.id, $0)
                }
            }
        }
        .sheet(item: renaming) { RenameNoteDialog(noteID: $0.id, draft: renameDraft) { renameDraft = $0 } }
        .sheet(item: settingDateTime) { target in
            SetDateTimeSheet(noteID: target.id) { date, timeZone in
                model.setDateTime(target.id, to: date, timeZone: timeZone)
            }
        }
        .alert(LibraryCopy.startOverTitle, isPresented: confirming(\.startOver), presenting: model.dialog) { dialog in
            Button(LibraryCopy.startOver, role: .destructive) { confirm(dialog) }
            Button(LibraryCopy.cancel, role: .cancel) {}
        } message: { _ in Text(LibraryCopy.startOverBody) }
        .alert(LibraryCopy.freshTitle, isPresented: confirming(\.transcribeFresh), presenting: model.dialog) { dialog in
            Button(LibraryCopy.transcribeAgain) { confirm(dialog) }
            Button(LibraryCopy.cancel, role: .cancel) {}
        } message: { _ in Text(LibraryCopy.freshBody) }
    }

    // MARK: - Layout

    @ViewBuilder private func libraryStack(_ content: LibraryContent, showsHero: Bool,
                                           hasSelectable: Bool, selectedCount: Int,
                                           minimumHeight: CGFloat) -> some View {
        if showsHero {
            // Fill the viewport when the copy fits; at large text sizes the stack grows and scrolls.
            VStack(alignment: .leading, spacing: Spacing.row) {
                libraryHeader(content, hasSelectable: hasSelectable, selectedCount: selectedCount)
                Spacer(minLength: 0)
                FirstRunHeroView()
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: minimumHeight, alignment: .bottom)
        } else {
            LazyVStack(alignment: .leading, spacing: Spacing.row) {
                libraryHeader(content, hasSelectable: hasSelectable, selectedCount: selectedCount)
                libraryRows(content)
            }
        }
    }

    @ViewBuilder private func libraryHeader(_ content: LibraryContent,
                                            hasSelectable: Bool, selectedCount: Int) -> some View {
        if content.facts.liveNotes > 0 || model.favoritesOnly || searchPresented || model.isSearching {
            filters(hasSelectable: hasSelectable, selectedCount: selectedCount)
        }
        if model.isSearching, let count = content.facts.results {
            Text(LibraryPhase1Copy.template("format.searchCount.meetings", count: count))
                .font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("librarySearchCount")
        }
        activity.padding(.top, 6)
        ImportCardsView()
    }

    @ViewBuilder private func libraryRows(_ content: LibraryContent) -> some View {
        if !content.loading || content.emptyState == .unavailable {
            // Banners cover no-match and unavailable states; the empty Library uses the Wave 5 hero and Starred has its own.
            if content.emptyState == .noStarred { NoStarredState().padding(.top, 8) }
            // LazyVStack can retain a covered row body for an unchanged UUID even after the
            // model publishes new capture/job facts. The render key excludes live duration ticks
            // so they preserve taps and context menus; navigation and selection use the note UUID.
            if let results = content.results {
                ForEach(results, id: \.renderKey) { row($0, day: $0.day ?? .today) }
            } else {
                ForEach(content.sections) { section in
                    Text(LibraryFormat(calendar: calendar).day(section.key).uppercased())
                        .font(.caption.weight(.semibold)).tracking(1.6).foregroundStyle(Color.muted)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 14)
                    ForEach(section.rows, id: \.renderKey) { row($0, day: section.key) }
                }
            }
        }
    }

    // MARK: - Search & filters

    @ViewBuilder private func searchHeader(showsHero: Bool) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 8) {
                    searchControls(showsHero: showsHero)
                }
            } else {
                searchControls(showsHero: showsHero)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .padding(.horizontal, 14).padding(.vertical, 6)
        .readableWidth()
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: searchPresented)
    }

    private func searchControls(showsHero: Bool) -> some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            if showsHero {
                Spacer(minLength: 0)
            } else {
                SearchField(query: $model.query, isPresented: $searchPresented)
                    .frame(maxWidth: .infinity)
            }
            searchActions
        }
    }

    @ViewBuilder private var searchActions: some View {
        if #available(iOS 26.0, *) {
            searchButtons.glassEffect(.regular, in: Circle())
                .glassEffectID("libraryActions", in: searchGlass)
        } else {
            searchButtons.background(.regularMaterial, in: Circle())
        }
    }

    private var searchButtons: some View {
        ZStack {
            if searchPresented {
                Button(LibraryPhase1Copy.close, systemImage: "xmark") {
                    model.closeSearch()
                    searchPresented = false
                }
                .accessibilityIdentifier("closeLibrarySearch")
                .transition(.opacity)
            } else {
                Button(LibraryCopy.settings, systemImage: "gearshape") { router.show(.settings) }
                    .accessibilityIdentifier("settingsButton")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: searchPresented)
        .labelStyle(.iconOnly).font(.system(size: 19)).foregroundStyle(Color.ink)
        .buttonStyle(LibraryHeaderButtonStyle())
        .frame(width: 44, height: 44)
    }

    /// All real notices, the recording card, standalone downloads and import/export progress stay available.
    /// The Wave 5 first-run hero replaces the `LIB_EMPTY` banner (`L-27`).
    @ViewBuilder private var activity: some View {
        LibraryNotices(facts: model.listContent.facts) { importing = true }
        LibraryActivity()
        ImportBatchesView()
        ArchiveExportProgressView(model: archiveExport)
    }

    private func filters(hasSelectable: Bool, selectedCount: Int) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 8) {
            if searchPresented || model.isSearching {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterButton(LibraryPhase1Copy.searchStarred, symbol: "star", selected: model.searchStarred) {
                            model.searchStarred.toggle()
                        }
                        Menu {
                            Button(LibraryPhase1Copy.anySpeaker) { model.searchSpeaker = nil }
                            ForEach(model.searchSpeakers, id: \.self) { name in
                                Button(name) { model.searchSpeaker = name }
                            }
                        } label: {
                            chipLabel(model.searchSpeaker.map { LibraryPhase1Copy.speakerTemplate.replacingOccurrences(of: "{name}", with: $0) }
                                      ?? LibraryPhase1Copy.speakerNone, selected: model.searchSpeaker != nil)
                        }.accessibilityIdentifier("librarySearchSpeaker")
                        Menu {
                            ForEach(SearchDate.allCases, id: \.self) { date in
                                Button { model.searchDate = date } label: {
                                    if model.searchDate == date { Label(dateTitle(date), systemImage: "checkmark") }
                                    else { Text(dateTitle(date)) }
                                }
                            }
                        } label: {
                            chipLabel(dateTitle(model.searchDate), selected: model.searchDate != .any)
                        }.accessibilityIdentifier("librarySearchDate")
                        filterButton(LibraryPhase1Copy.recordedByMe, selected: model.recordedByMe) { model.recordedByMe.toggle() }
                            .accessibilityIdentifier("libraryRecordedByMe")
                    }
                }.accessibilityIdentifier("librarySearchFilters")
            } else if editMode.isEditing {
                LibrarySelectionHeader(selectedCount: selectedCount) {
                    editMode = .inactive
                }
            } else {
                HStack {
                    Picker(LibraryPhase1Copy.filtersAccessibilityLabel, selection: $model.favoritesOnly) {
                        Text(LibraryPhase1Copy.all).tag(false)
                        Text(LibraryPhase1Copy.starred).tag(true)
                    }.pickerStyle(.segmented).fixedSize()
                    Spacer(minLength: 8)
                    ArchiveExportControls(hasSelectable: hasSelectable, editMode: $editMode)
                }
                .frame(minHeight: HitTarget.minimum)
            }
        }
    }

    private func chipLabel(_ title: String, selected: Bool) -> some View {
        Text(title).font(.subheadline.weight(.medium)).fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 14).frame(minHeight: HitTarget.minimum)
            .foregroundStyle(selected ? Color.onAccent : Color.muted)
            .background(selected ? Color.ink : Color.ink.opacity(0.1), in: Capsule())
    }

    private func dateTitle(_ date: SearchDate) -> String {
        switch date {
        case .any: LibraryPhase1Copy.anyDate
        case .today: LibraryPhase1Copy.today
        case .week: LibraryPhase1Copy.pastWeek
        case .month: LibraryPhase1Copy.pastMonth
        case .year: LibraryPhase1Copy.thisYear
        }
    }

    private func filterButton(_ title: String, symbol: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) { if let symbol { Image(systemName: symbol) }; Text(title) }
                .font(.subheadline.weight(.medium)).fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14).frame(minHeight: HitTarget.minimum)
                .foregroundStyle(selected ? Color.onAccent : Color.muted)
                .background(selected ? Color.ink : Color.ink.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Rows & actions

    private func row(_ row: LibraryRow, day: DayKey) -> some View {
        LibraryNoteRow(
            row: row,
            day: day,
            selected: router.selectedNoteID == row.id,
            selecting: editMode.isEditing,
            isTicked: selectedNotes.contains(row.id),
            toggleTick: row.isRecording ? nil : {
                if !selectedNotes.insert(row.id).inserted { selectedNotes.remove(row.id) }
            }
        ) { action in
            switch action {
            case .open: model.open(row.id)
            case .resume: Task { await model.resume(row.id) }
            case .rename: Task { await model.perform(.rename, on: row.id) }
            case .trash: Task { await model.perform(.moveToTrash, on: row.id) }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("libraryList")) } action: { rect in
            rowGeometry.update(row.id, key: row.renderKey, rect: rect)
        }
        .onDisappear {
            rowGeometry.remove(row.id, ifKey: row.renderKey)
        }
        .contextMenu {
            NoteActionsMenu(noteID: row.id, startSelecting: row.isRecording ? nil : {
                selectedNotes = [row.id]
                editMode = .active
            }) {
                if #available(iOS 26.0, *) {
                    exportTarget = ExportTarget(id: row.id)
                } else {
                    // Like Rename, return from the context-menu action before presenting Export.
                    Task { @MainActor in exportTarget = ExportTarget(id: row.id) }
                }
            }
        }
    }


    // MARK: - Scene state & bindings

    /// The presented confirmation's action; the model clears the dialog.
    private func confirm(_ dialog: LibraryDialog) { Task { await model.confirm(dialog) } }

    private func restoreSceneState() {
        if model.isSearching { searchPresented = true }
        guard restoresSceneState, !restored else { return }
        restored = true
        if !savedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { searchPresented = true }
        model.query = savedQuery
    }

    /// Opens the dialog the scene kept, once the notes are read, unless its note has gone meanwhile.
    private func restoreDialog() {
        guard restoresSceneState, library.isLoaded, !dialogRestored else { return }
        dialogRestored = true
        guard model.dialog == nil else { return }
        guard let kept = SavedLibraryDialog(savedDialog)?.restored(over: library.notes) else {
            savedDialog = nil
            return
        }
        renameDraft = kept.draft
        model.dialog = kept.dialog
    }

    private func keepDialog() {
        guard restoresSceneState, dialogRestored else { return }
        savedDialog = model.dialog.flatMap { SavedLibraryDialog($0, draft: renameDraft).encoded }
    }

    // Present on the persistent Library, since the context menu disappears before the selector opens.
    private func shareConfirmedExport() {
        guard let (id, choice) = confirmedExport else { return }
        confirmedExport = nil
        let action: NoteAction
        if let format = choice.transcriptFormat { action = .export(format) }
        else if choice == .originalAudio { action = .shareAudio }
        else { action = .exportDocument }
        Task { await model.perform(action, on: id) }
    }

    private struct ExportTarget: Identifiable { let id: UUID }

    private struct RenameTarget: Identifiable { let id: UUID }

    private var renaming: Binding<RenameTarget?> {
        Binding(get: { if case .rename(let id) = model.dialog { RenameTarget(id: id) } else { nil } },
                set: { if $0 == nil, case .rename = model.dialog { model.dismissDialog() } })
    }

    private var settingDateTime: Binding<RenameTarget?> {
        Binding(get: { if case .setDateTime(let id) = model.dialog { RenameTarget(id: id) } else { nil } },
                set: { if $0 == nil, case .setDateTime = model.dialog { model.dismissDialog() } })
    }

    private func confirming(_ kind: KeyPath<LibraryDialog, Bool>) -> Binding<Bool> {
        Binding(get: { model.dialog?[keyPath: kind] ?? false }, set: { if !$0, model.dialog?[keyPath: kind] == true { model.dismissDialog() } })
    }
}

private extension View {
    /// iOS 18 can loop in lazy-stack layout when a sheet resizes the Library after Star changes.
    /// A full-screen selector avoids that resize; confirmation still shares only after dismissal.
    @ViewBuilder func libraryExportPresentation<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: @escaping () -> Void, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        if #available(iOS 26.0, *) {
            sheet(item: item, onDismiss: onDismiss, content: content)
        } else {
            fullScreenCover(item: item, onDismiss: onDismiss, content: content)
        }
    }

    /// Native bars let content fade beneath the glass; older systems keep their material inset.
    @ViewBuilder func librarySearchBar<Header: View>(@ViewBuilder content: () -> Header) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .top, spacing: 0, content: content)
        }
    }
}

private extension LibraryDialog {
    var startOver: Bool { if case .startOver = self { true } else { false } }
    var transcribeFresh: Bool { if case .transcribeFresh = self { true } else { false } }
}

/// Native Edit/Done keeps its system localization, with a full target inside the button label.

/// Non-observable cache of live row frames for \`TwoFingerSelectOverlay\`. Keeping geometry out of
/// \`@State\` avoids re-evaluating \`LibraryView.body\` on every scroll frame (which starves the main
/// run loop on iOS 18 at large text sizes).
@MainActor private final class LibraryRowFrameStore {
    private var frames: [UUID: CGRect] = [:]
    private var keys: [UUID: LibraryRow.RenderKey] = [:]

    func update(_ id: UUID, key: LibraryRow.RenderKey, rect: CGRect) {
        keys[id] = key
        frames[id] = rect
    }

    func remove(_ id: UUID, ifKey key: LibraryRow.RenderKey) {
        if keys[id] == key {
            keys.removeValue(forKey: id)
            frames.removeValue(forKey: id)
        }
    }

    func prune(selectable: Set<UUID>) {
        frames = LibrarySelection.pruneFrames(frames, selectable: selectable)
        keys = keys.filter { selectable.contains($0.key) }
    }

    func visibleFrames(selectable: Set<UUID>) -> [UUID: CGRect] {
        LibrarySelection.pruneFrames(frames, selectable: selectable)
    }
}
