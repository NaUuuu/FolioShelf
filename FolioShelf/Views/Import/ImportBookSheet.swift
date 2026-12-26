import SwiftUI
import UniformTypeIdentifiers

enum ImportTargetMode: String, CaseIterable, Identifiable {
    case newBook = "new_book"
    case existingBook = "existing_book"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newBook: return "作为新书上传"
        case .existingBook: return "添加到现有书籍"
        }
    }
}

enum AttachFormatAction: String, CaseIterable, Identifiable {
    case addFormat = "add"
    case replaceFormat = "replace"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .addFormat: return "添加新格式"
        case .replaceFormat: return "替换原有文件"
        }
    }
}

struct ImportBookSheet: View {
    var preselectedBook: BookDetail? = nil
    var onCompleted: (() -> Void)? = nil

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var stagedFiles: [IncomingBookFile] = []
    @State private var showFileImporter: Bool = false

    @State private var targetMode: ImportTargetMode = .newBook
    @State private var attachAction: AttachFormatAction = .addFormat
    @State private var selectedTargetBook: BookDetail?
    @State private var formatToReplace: String = ""

    // Existing book search
    @State private var bookSearchQuery: String = ""
    @State private var searchResults: [BookSummary] = []
    @State private var isSearchingBooks: Bool = false
    @State private var searchTask: Task<Void, Never>?

    // Upload / Ingest Progress & Result
    @State private var isUploading: Bool = false
    @State private var uploadProgress: Double = 0
    @State private var statusText: String = ""
    @State private var errorMessage: String?

    @State private var completedNewBook: BookSummary?
    @State private var completedQueuedNames: [String] = []
    @State private var completedAttachMessage: String?
    @State private var editBookIdAfterUpload: Int?

    private var canSubmit: Bool {
        guard !stagedFiles.isEmpty, !isUploading else { return false }
        if targetMode == .existingBook {
            return selectedTargetBook != nil && stagedFiles.count == 1
        }
        return true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                FolioTheme.canvasBackground(for: colorScheme)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if completedNewBook != nil || !completedQueuedNames.isEmpty || completedAttachMessage != nil {
                            completionResultCard
                        } else {
                            filesSelectionCard
                            if preselectedBook == nil {
                                modeSelectorCard
                            }
                            if targetMode == .existingBook {
                                existingBookSection
                            }
                            if let errorMessage {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                    Text(errorMessage)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .liquidGlassCard(cornerRadius: 16, padding: 14)
                            }
                            if isUploading {
                                progressCard
                            }
                            submitButton
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(preselectedBook != nil ? "添加或替换书籍文件" : "导入电子书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        cleanupAndDismiss()
                    }
                    .disabled(isUploading)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: EbookUTTypes.allowedImportTypes,
                allowsMultipleSelection: preselectedBook == nil
            ) { result in
                handleFileImporterResult(result)
            }
            .sheet(item: Binding(
                get: { editBookIdAfterUpload.map { IdentifiableInt(id: $0) } },
                set: { editBookIdAfterUpload = $0?.id }
            )) { item in
                BookMetadataEditorView(bookId: item.id) {
                    appState.notifyCatalogMutated()
                    onCompleted?()
                }
                .environmentObject(appState)
            }
            .onAppear {
                bootstrapInitialState()
            }
            .onDisappear {
                if preselectedBook == nil && appState.activeModalSheet == nil {
                    appState.clearStagedImportFiles()
                }
            }
            .onChange(of: appState.pendingImportFiles) { _, newFiles in
                if !newFiles.isEmpty {
                    for f in newFiles where !stagedFiles.contains(where: { $0.id == f.id }) {
                        stagedFiles.append(f)
                    }
                    syncDefaultReplaceFormat()
                }
            }
            .onChange(of: bookSearchQuery) { _, newValue in
                debounceBookSearch(newValue)
            }
        }
    }

    // MARK: - 1. File Selection Card

    private var filesSelectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("选择电子书文件", systemImage: "folder.badge.plus")
                    .font(.system(.headline, design: .serif, weight: .bold))
                Spacer()
                if !stagedFiles.isEmpty {
                    Text("已选 \(stagedFiles.count) 个")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                }
            }

            if stagedFiles.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 34))
                        .foregroundStyle(FolioTheme.accent.opacity(0.85))
                    Text("支持从 iCloud 云盘、文件 App 选择\n或在其他 App 中「共享 / 拷贝到 FolioShelf」")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                VStack(spacing: 8) {
                    ForEach(stagedFiles) { file in
                        HStack(spacing: 10) {
                            FormatBadgePill(text: file.formatBadge)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.fileName)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                Text(file.formattedSize)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                FolioHaptics.light()
                                stagedFiles.removeAll { $0.id == file.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(isUploading)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.08)))
                        .copyableText(file.fileName, label: "文件名")
                    }
                }
            }

            Button {
                FolioHaptics.light()
                showFileImporter = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.plus")
                        .font(.subheadline.weight(.semibold))
                    Text(stagedFiles.isEmpty ? "从 iCloud / 文件 App 选取" : "继续添加或更换文件")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(FolioTheme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .liquidGlassCapsule()
            }
            .buttonStyle(.plain)
            .disabled(isUploading)
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 2. Mode Selector Card

    private var modeSelectorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("导入方式")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("导入方式", selection: $targetMode) {
                ForEach(ImportTargetMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isUploading)

            if targetMode == .existingBook && stagedFiles.count > 1 {
                Text("添加到现有书籍时一次仅支持 1 个文件，请保留需要的 1 个文件。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .liquidGlassCard(cornerRadius: 20, padding: 14)
    }

    // MARK: - 3. Existing Book Picker & Add/Replace Action

    private var existingBookSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("目标书籍与操作", systemImage: "books.vertical")
                .font(.system(.headline, design: .serif, weight: .bold))

            if let target = selectedTargetBook {
                HStack(spacing: 12) {
                    BookCoverView(
                        coverPath: target.coverUrl,
                        title: target.title,
                        author: target.authorsDisplay,
                        cornerRadius: 8,
                        alignment: .center
                    )
                    .frame(width: 48, height: 72)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(target.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Text(target.authorsDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        FlowLayout(spacing: 5) {
                            ForEach(target.formats) { fmt in
                                FormatBadgePill(text: fmt.format.uppercased())
                            }
                        }
                    }
                    Spacer()

                    if preselectedBook == nil {
                        Button("更换") {
                            selectedTargetBook = nil
                            formatToReplace = ""
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.secondary.opacity(0.08)))

                // Add vs Replace Selector
                Picker("操作类型", selection: $attachAction) {
                    ForEach(AttachFormatAction.allCases) { act in
                        Text(act.title).tag(act)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isUploading)

                if attachAction == .replaceFormat {
                    if target.formats.isEmpty {
                        Text("该书暂无已有格式，将直接作为新格式添加。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("选择要被替换的原有格式")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            FlowLayout(spacing: 8) {
                                ForEach(target.formats) { fmt in
                                    let isSelected = formatToReplace.uppercased() == fmt.format.uppercased()
                                    Button {
                                        FolioHaptics.light()
                                        formatToReplace = fmt.format.uppercased()
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .font(.caption2)
                                            Text("\(fmt.format.uppercased())\(fmt.formattedSize.isEmpty ? "" : " · \(fmt.formattedSize)")")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .foregroundStyle(isSelected ? .white : .primary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 7)
                                        .liquidGlassCapsule(isSelected: isSelected)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            if let file = stagedFiles.first {
                                let newExt = file.fileExtension.uppercased()
                                if newExt == formatToReplace.uppercased() {
                                    Text("将用新文件覆盖替换原有的 \(newExt) 文件，书籍元数据保持不变。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else if !formatToReplace.isEmpty {
                                    Text("将先上传新格式 \(newExt)，待服务器确认入库后再安全删除旧格式 \(formatToReplace.uppercased())。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if let file = stagedFiles.first {
                    let newExt = file.fileExtension.uppercased()
                    if target.formats.contains(where: { $0.format.uppercased() == newExt }) {
                        Text("提示：该书已存在 \(newExt) 格式，上传后服务器将自动用新文件覆盖原 \(newExt) 文件。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else {
                        Text("将保留现有格式，并把 \(newExt) 作为新增格式附加到本书。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                // Search existing books
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索书名或作者以选择目标书籍…", text: $bookSearchQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if isSearchingBooks {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                if !searchResults.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(searchResults.prefix(8)) { book in
                            Button {
                                FolioHaptics.light()
                                Task { await selectTargetBook(book.id) }
                            } label: {
                                HStack(spacing: 10) {
                                    BookCoverView(
                                        coverPath: book.coverUrl,
                                        title: book.title,
                                        author: book.authorsDisplay,
                                        cornerRadius: 6,
                                        showSpineEffect: false,
                                        alignment: .center
                                    )
                                    .frame(width: 34, height: 50)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(book.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(book.authorsDisplay)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if let fmt = book.formats.first {
                                        FormatBadgePill(text: fmt.uppercased())
                                    }
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 4. Progress & Submit

    private var progressCard: some View {
        VStack(spacing: 8) {
            HStack {
                Text(statusText.isEmpty ? "正在上传…" : statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(uploadProgress * 100))%")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(FolioTheme.accent)
            }
            ProgressView(value: uploadProgress)
                .tint(FolioTheme.accent)
        }
        .liquidGlassCard(cornerRadius: 18, padding: 14)
    }

    private var submitButton: some View {
        Button {
            FolioHaptics.medium()
            Task { await startUpload() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: targetMode == .newBook ? "icloud.and.arrow.up.fill" : "doc.badge.arrow.up.fill")
                    .font(.body.weight(.semibold))
                Text(submitButtonTitle)
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .liquidGlassCapsule(isSelected: true)
            .opacity(canSubmit ? 1.0 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
    }

    private var submitButtonTitle: String {
        if isUploading { return "正在处理…" }
        if targetMode == .newBook {
            return stagedFiles.count > 1 ? "上传 \(stagedFiles.count) 本新书" : "上传为新书"
        }
        return attachAction == .replaceFormat ? "上传并替换书籍文件" : "添加为新格式"
    }

    // MARK: - 5. Completion Result Card

    private var completionResultCard: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 46))
                .foregroundStyle(.green)

            if let newBook = completedNewBook {
                Text("新书已入库")
                    .font(.system(.title3, design: .serif, weight: .bold))

                HStack(spacing: 14) {
                    BookCoverView(
                        coverPath: newBook.coverUrl,
                        title: newBook.title,
                        author: newBook.authorsDisplay,
                        cornerRadius: 9,
                        alignment: .center
                    )
                    .frame(width: 60, height: 90)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(newBook.title)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(2)
                        Text(newBook.authorsDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.secondary.opacity(0.08)))

                Button {
                    FolioHaptics.light()
                    editBookIdAfterUpload = newBook.id
                } label: {
                    Label("立即编辑元数据与封面", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.plain)
            } else if let attachMsg = completedAttachMessage {
                Text("文件处理完成")
                    .font(.system(.title3, design: .serif, weight: .bold))
                Text(attachMsg)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let target = selectedTargetBook {
                    Button {
                        editBookIdAfterUpload = target.id
                    } label: {
                        Label("编辑本书元数据", systemImage: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .liquidGlassCapsule(isSelected: true)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("已提交至服务器入库")
                    .font(.system(.title3, design: .serif, weight: .bold))
                Text("共提交 \(completedQueuedNames.count) 个文件，服务器后台正在完成解析入库，稍后下拉刷新书库即可查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                cleanupAndDismiss()
            } label: {
                Text("完成")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .liquidGlassCapsule()
            }
            .buttonStyle(.plain)
        }
        .liquidGlassCard(cornerRadius: 24, padding: 20)
    }

    // MARK: - Logic

    private func bootstrapInitialState() {
        if let pre = preselectedBook {
            targetMode = .existingBook
            selectedTargetBook = pre
            formatToReplace = pre.formats.first?.format.uppercased() ?? ""
        }
        if !appState.pendingImportFiles.isEmpty {
            stagedFiles = appState.pendingImportFiles
            syncDefaultReplaceFormat()
        }
    }

    private func syncDefaultReplaceFormat() {
        guard let target = selectedTargetBook, !target.formats.isEmpty else { return }
        if let ext = stagedFiles.first?.fileExtension.uppercased(),
           target.formats.contains(where: { $0.format.uppercased() == ext }) {
            formatToReplace = ext
            attachAction = .replaceFormat
        } else if formatToReplace.isEmpty {
            formatToReplace = target.formats.first?.format.uppercased() ?? ""
        }
    }

    private func handleFileImporterResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            errorMessage = nil
            var added: [IncomingBookFile] = []
            for url in urls {
                if let staged = appState.stageIncomingFile(from: url) {
                    added.append(staged)
                }
            }
            if preselectedBook != nil, let first = added.first {
                stagedFiles = [first]
            } else {
                stagedFiles.append(contentsOf: added)
            }
            syncDefaultReplaceFormat()
        case .failure(let error):
            errorMessage = "文件读取失败：\(error.localizedDescription)"
        }
    }

    private func debounceBookSearch(_ query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            isSearchingBooks = true
            defer { isSearchingBooks = false }
            if let resp = try? await appState.api.fetchBooks(page: 1, perPage: 10, sort: .newest, search: trimmed) {
                searchResults = resp.items
            }
        }
    }

    private func selectTargetBook(_ bookId: Int) async {
        if let detail = try? await appState.api.fetchBookDetail(id: bookId, forceRefresh: true) {
            selectedTargetBook = detail
            bookSearchQuery = ""
            searchResults = []
            syncDefaultReplaceFormat()
        }
    }

    private func startUpload() async {
        guard canSubmit else { return }
        isUploading = true
        uploadProgress = 0.05
        errorMessage = nil
        defer { isUploading = false }

        do {
            if targetMode == .newBook {
                statusText = "正在上传新书至服务器…"
                let previousTopId = (try? await appState.api.fetchBooks(page: 1, perPage: 1, sort: .newest, forceRefresh: true).items.first?.id)
                let resp = try await appState.api.uploadNewBooks(fileURLs: stagedFiles.map(\.url)) { p in
                    uploadProgress = max(0.05, p * 0.75)
                }
                if resp.queued.isEmpty {
                    let errMsg = resp.errors.map { "\($0.filename): \($0.error)" }.joined(separator: "\n")
                    throw APIError.httpStatus(400, errMsg.isEmpty ? "服务器未接收任何文件" : errMsg)
                }

                completedQueuedNames = resp.queued
                if stagedFiles.count == 1 {
                    statusText = "上传完成，正在等待服务器解析入库…"
                    uploadProgress = 0.85
                    if let ingested = await appState.api.waitForNewlyIngestedBook(previousTopBookId: previousTopId) {
                        completedNewBook = ingested
                    }
                }
                uploadProgress = 1.0
                FolioHaptics.success()
                appState.notifyCatalogMutated()
                onCompleted?()
            } else if let target = selectedTargetBook, let file = stagedFiles.first {
                let newExt = file.fileExtension.uppercased()
                statusText = "正在上传 \(newExt) 文件…"
                _ = try await appState.api.uploadFormatToBook(bookId: target.id, fileURL: file.url) { p in
                    uploadProgress = max(0.05, p * 0.72)
                }

                statusText = "上传完成，等待服务器写入书籍格式…"
                uploadProgress = 0.82
                let updatedDetail = await appState.api.waitForFormatIngested(bookId: target.id, expectedFormat: newExt)
                if let updatedDetail {
                    selectedTargetBook = updatedDetail
                }

                // If replacing a DIFFERENT existing format, safely delete the old format AFTER new format is verified on the book
                if attachAction == .replaceFormat,
                   !formatToReplace.isEmpty,
                   formatToReplace.uppercased() != newExt,
                   updatedDetail?.formats.contains(where: { $0.format.uppercased() == newExt }) == true {
                    statusText = "正在清理被替换的旧格式 \(formatToReplace.uppercased())…"
                    try? await appState.api.deleteBookFormat(bookId: target.id, format: formatToReplace)
                    if let refreshed = try? await appState.api.fetchBookDetail(id: target.id, forceRefresh: true) {
                        selectedTargetBook = refreshed
                    }
                    completedAttachMessage = "已成功将《\(target.title)》的 \(formatToReplace.uppercased()) 替换为新的 \(newExt) 文件。"
                } else if attachAction == .replaceFormat {
                    completedAttachMessage = "已成功使用新文件替换《\(target.title)》的 \(newExt) 文件。"
                } else {
                    completedAttachMessage = "已成功为《\(target.title)》添加 \(newExt) 格式文件。"
                }

                uploadProgress = 1.0
                FolioHaptics.success()
                appState.notifyCatalogMutated()
                onCompleted?()
            }
        } catch {
            FolioHaptics.error()
            errorMessage = error.localizedDescription
        }
    }

    private func cleanupAndDismiss() {
        for f in stagedFiles {
            try? FileManager.default.removeItem(at: f.url.deletingLastPathComponent())
        }
        appState.clearStagedImportFiles()
        dismiss()
    }
}

private struct IdentifiableInt: Identifiable {
    let id: Int
}
