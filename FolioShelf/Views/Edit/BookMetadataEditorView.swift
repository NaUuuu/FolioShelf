import PhotosUI
import SwiftUI

struct BookMetadataEditorView: View {
    let bookId: Int
    var onSaved: (() -> Void)? = nil

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var isLoading: Bool = true
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    // Editable fields
    @State private var title: String = ""
    @State private var authorsList: [String] = []
    @State private var authorInput: String = ""
    @State private var authorSuggestions: [String] = []

    @State private var series: String = ""
    @State private var seriesSuggestions: [String] = []
    @State private var seriesIndexText: String = "1"

    @State private var rating: Double = 0

    @State private var tagsList: [String] = []
    @State private var tagInput: String = ""
    @State private var tagSuggestions: [String] = []

    @State private var publisher: String = ""
    @State private var publisherSuggestions: [String] = []

    @State private var languagesList: [String] = []
    @State private var languageInput: String = ""
    @State private var languageSuggestions: [String] = []

    @State private var hasPubDate: Bool = false
    @State private var pubDate: Date = Date()

    @State private var comments: String = ""
    @State private var identifiers: [EditableIdentifier] = []
    @State private var newIdentType: String = "isbn"
    @State private var newIdentVal: String = ""

    // Cover & Formats
    @State private var detail: BookDetail?
    @State private var previewCoverImage: UIImage?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showCoverURLInput: Bool = false
    @State private var coverURLInput: String = ""
    @State private var isUpdatingCover: Bool = false

    @State private var showFormatImportSheet: Bool = false
    @State private var formatPendingDelete: BookFormat?

    // Typeahead debounce tasks
    @State private var typeaheadTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ZStack {
                FolioTheme.canvasBackground(for: colorScheme)
                    .ignoresSafeArea()

                if isLoading {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text("正在加载元数据…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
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

                            if let statusBanner {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text(statusBanner)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .liquidGlassCard(cornerRadius: 16, padding: 14)
                            }

                            coverSection
                            coreInfoSection
                            tagsSection
                            publishingSection
                            synopsisSection
                            identifiersSection
                            formatsSection
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .padding(.bottom, 44)
                    }
                    .scrollIndicators(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .navigationTitle("编辑元数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        FolioHaptics.medium()
                        Task { await saveMetadata() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isLoading || isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task { await handleSelectedPhoto(newItem) }
            }
            .sheet(isPresented: $showFormatImportSheet) {
                if let detail {
                    ImportBookSheet(preselectedBook: detail) {
                        Task { await reloadDetailOnly() }
                        onSaved?()
                    }
                    .environmentObject(appState)
                }
            }
            .alert("删除书籍格式", isPresented: Binding(
                get: { formatPendingDelete != nil },
                set: { if !$0 { formatPendingDelete = nil } }
            )) {
                Button("取消", role: .cancel) { formatPendingDelete = nil }
                Button("删除格式", role: .destructive) {
                    if let fmt = formatPendingDelete {
                        Task { await deleteFormat(fmt) }
                    }
                    formatPendingDelete = nil
                }
            } message: {
                if let fmt = formatPendingDelete {
                    Text("确定删除 \(fmt.format.uppercased()) 文件吗？书籍元数据和其余格式将保留。")
                }
            }
            .task {
                await loadMetadata()
            }
        }
    }

    // MARK: - 1. Cover Section

    private var coverSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("封面", icon: "photo")

            HStack(spacing: 16) {
                BookCoverView(
                    coverPath: previewCoverImage != nil ? nil : detail?.coverUrl,
                    title: title.isEmpty ? "封面" : title,
                    author: authorsList.joined(separator: " / "),
                    cornerRadius: 10,
                    alignment: .center,
                    localFallbackImage: previewCoverImage
                )
                .frame(width: 82, height: 123)

                VStack(alignment: .leading, spacing: 10) {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        HStack(spacing: 6) {
                            Image(systemName: "photo.on.rectangle")
                                .font(.caption.weight(.semibold))
                            Text(isUpdatingCover ? "正在上传封面…" : "从相册更换封面")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .disabled(isUpdatingCover)

                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            showCoverURLInput.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "link")
                                .font(.caption.weight(.semibold))
                            Text("通过图片链接导入")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .disabled(isUpdatingCover)
                }
            }

            if showCoverURLInput {
                HStack(spacing: 8) {
                    TextField("输入封面图片 URL（https://…）", text: $coverURLInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                    Button("应用") {
                        Task { await applyCoverURL() }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(isSelected: true)
                    .disabled(isUpdatingCover || coverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 2. Core Info Section (Title, Authors, Series, Rating)

    private var coreInfoSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionTitle("基本信息", icon: "text.book.closed")

            // Title
            VStack(alignment: .leading, spacing: 6) {
                fieldLabel("书名")
                TextField("请输入书名", text: $title)
                    .font(.subheadline.weight(.medium))
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
            }

            // Authors chips + input + typeahead
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("作者")

                if !authorsList.isEmpty {
                    FlowLayout(spacing: 7) {
                        ForEach(authorsList, id: \.self) { author in
                            removableChip(author) {
                                authorsList.removeAll { $0 == author }
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("添加作者，回车确认…", text: $authorInput)
                        .font(.subheadline)
                        .submitLabel(.done)
                        .onSubmit { commitAuthorInput() }
                        .onChange(of: authorInput) { _, val in
                            triggerTypeahead(field: "authors", query: val) { authorSuggestions = $0 }
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                    if !authorInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("添加") { commitAuthorInput() }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(isSelected: true)
                            .buttonStyle(.plain)
                    }
                }

                suggestionStrip(authorSuggestions.filter { !authorsList.contains($0) }) { picked in
                    appendUnique(picked, to: &authorsList)
                    authorInput = ""
                    authorSuggestions = []
                }
            }

            // Series + Index
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("系列与卷号")
                HStack(spacing: 10) {
                    TextField("系列名称（可选）", text: $series)
                        .font(.subheadline)
                        .onChange(of: series) { _, val in
                            triggerTypeahead(field: "series", query: val) { seriesSuggestions = $0 }
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                    HStack(spacing: 4) {
                        Button {
                            adjustSeriesIndex(by: -1)
                        } label: {
                            Image(systemName: "minus")
                                .font(.caption.weight(.bold))
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)

                        TextField("1", text: $seriesIndexText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.center)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .frame(width: 38)

                        Button {
                            adjustSeriesIndex(by: 1)
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption.weight(.bold))
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
                }

                suggestionStrip(seriesSuggestions.filter { $0 != series }) { picked in
                    series = picked
                    seriesSuggestions = []
                }
            }

            // Star Rating
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    fieldLabel("评分")
                    Spacer()
                    if rating > 0 {
                        Text(String(format: "%.1f ★", rating))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.orange)
                        Button("清除") {
                            FolioHaptics.light()
                            rating = 0
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    } else {
                        Text("未评分")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    ForEach(1...5, id: \.self) { star in
                        let value = Double(star)
                        let icon: String = {
                            if rating >= value { return "star.fill" }
                            if rating >= value - 0.5 { return "star.leadinghalf.filled" }
                            return "star"
                        }()
                        Button {
                            FolioHaptics.selection()
                            if rating == value {
                                rating = value - 0.5
                            } else if rating == value - 0.5 {
                                rating = 0
                            } else {
                                rating = value
                            }
                        } label: {
                            Image(systemName: icon)
                                .font(.title2)
                                .foregroundStyle(rating >= value - 0.5 ? .orange : .secondary.opacity(0.4))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.secondary.opacity(0.08)))
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 3. Tags Section

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("标签分类", icon: "tag")

            if !tagsList.isEmpty {
                FlowLayout(spacing: 7) {
                    ForEach(tagsList, id: \.self) { tag in
                        removableChip("# \(tag)") {
                            tagsList.removeAll { $0 == tag }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("输入新标签（逗号可批量添加）…", text: $tagInput)
                    .font(.subheadline)
                    .submitLabel(.done)
                    .onSubmit { commitTagInput() }
                    .onChange(of: tagInput) { _, val in
                        triggerTypeahead(field: "tags", query: val) { tagSuggestions = $0 }
                    }
                    .padding(11)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                if !tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("添加") { commitTagInput() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(isSelected: true)
                        .buttonStyle(.plain)
                }
            }

            suggestionStrip(tagSuggestions.filter { !tagsList.contains($0) }) { picked in
                appendUnique(picked, to: &tagsList)
                tagInput = ""
                tagSuggestions = []
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 4. Publishing Section

    private var publishingSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("出版与语言", icon: "building.2")

            // Publisher
            VStack(alignment: .leading, spacing: 6) {
                fieldLabel("出版社")
                TextField("出版社名称（可选）", text: $publisher)
                    .font(.subheadline)
                    .onChange(of: publisher) { _, val in
                        triggerTypeahead(field: "publishers", query: val) { publisherSuggestions = $0 }
                    }
                    .padding(11)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                suggestionStrip(publisherSuggestions.filter { $0 != publisher }) { picked in
                    publisher = picked
                    publisherSuggestions = []
                }
            }

            // Languages
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("语言")
                if !languagesList.isEmpty {
                    FlowLayout(spacing: 7) {
                        ForEach(languagesList, id: \.self) { lang in
                            removableChip(lang) {
                                languagesList.removeAll { $0 == lang }
                            }
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("添加语言（如 中文、英语、日语）…", text: $languageInput)
                        .font(.subheadline)
                        .submitLabel(.done)
                        .onSubmit { commitLanguageInput() }
                        .onChange(of: languageInput) { _, val in
                            triggerTypeahead(field: "languages", query: val) { languageSuggestions = $0 }
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))

                    if !languageInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("添加") { commitLanguageInput() }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(isSelected: true)
                            .buttonStyle(.plain)
                    }
                }

                suggestionStrip(languageSuggestions.filter { !languagesList.contains($0) }) { picked in
                    appendUnique(picked, to: &languagesList)
                    languageInput = ""
                    languageSuggestions = []
                }
            }

            // Publication Date
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $hasPubDate.animation(.easeInOut(duration: 0.2))) {
                    fieldLabel("出版日期")
                }
                .tint(FolioTheme.accent)

                if hasPubDate {
                    DatePicker(
                        "选择日期",
                        selection: $pubDate,
                        displayedComponents: [.date]
                    )
                    .datePickerStyle(.compact)
                    .labelsHidden()
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 5. Synopsis Section

    private var synopsisSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("内容简介", icon: "text.alignleft")
                Spacer()
                if !comments.isEmpty {
                    Text("\(comments.count) 字")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button("清空") {
                        comments = ""
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                }
            }

            TextEditor(text: $comments)
                .font(.subheadline)
                .frame(minHeight: 130)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.secondary.opacity(0.10)))
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 6. Identifiers Section

    private var identifiersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("标识符（ISBN / ASIN 等）", icon: "barcode")

            if !identifiers.isEmpty {
                VStack(spacing: 8) {
                    ForEach($identifiers) { $ident in
                        HStack(spacing: 8) {
                            TextField("类型", text: $ident.type)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.weight(.semibold))
                                .frame(width: 78)
                                .padding(9)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.10)))

                            TextField("编号", text: $ident.val)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                                .padding(9)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.10)))

                            Button {
                                identifiers.removeAll { $0.id == ident.id }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("isbn", text: $newIdentType)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.weight(.semibold))
                    .frame(width: 78)
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.10)))

                TextField("输入编号后点击添加", text: $newIdentVal)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.monospaced())
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.10)))

                Button("添加") {
                    let t = newIdentType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let v = newIdentVal.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, !v.isEmpty else { return }
                    if let idx = identifiers.firstIndex(where: { $0.type.lowercased() == t }) {
                        identifiers[idx].val = v
                    } else {
                        identifiers.append(EditableIdentifier(type: t, val: v))
                    }
                    newIdentVal = ""
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .liquidGlassCapsule(isSelected: true)
                .buttonStyle(.plain)
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - 7. Formats Management Section

    private var formatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("电子书文件", icon: "doc.richtext")
                Spacer()
                Button {
                    FolioHaptics.light()
                    showFormatImportSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.bold))
                        Text("添加 / 替换文件")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }

            if let formats = detail?.formats, !formats.isEmpty {
                VStack(spacing: 8) {
                    ForEach(formats) { fmt in
                        HStack {
                            FormatBadgePill(text: fmt.format.uppercased())
                            if !fmt.formattedSize.isEmpty {
                                Text(fmt.formattedSize)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if formats.count > 1 {
                                Button {
                                    formatPendingDelete = fmt
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(.red.opacity(0.85))
                                        .padding(6)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.08)))
                    }
                }
            } else {
                Text("暂无文件格式")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - Reusable Subviews

    private func sectionTitle(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.system(.headline, design: .serif, weight: .bold))
            .foregroundStyle(.primary)
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func removableChip(_ label: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button {
                FolioHaptics.light()
                onRemove()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .liquidGlassCapsule()
    }

    @ViewBuilder
    private func suggestionStrip(_ suggestions: [String], onSelect: @escaping (String) -> Void) -> some View {
        if !suggestions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(suggestions.prefix(12), id: \.self) { item in
                        Button {
                            FolioHaptics.light()
                            onSelect(item)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.system(size: 9, weight: .bold))
                                Text(item)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(FolioTheme.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(FolioTheme.accent.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Input Helpers

    private func appendUnique(_ raw: String, to list: inout [String]) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            list.append(trimmed)
        }
    }

    private func commitAuthorInput() {
        for part in authorInput.components(separatedBy: CharacterSet(charactersIn: "&,，")) {
            appendUnique(part, to: &authorsList)
        }
        authorInput = ""
        authorSuggestions = []
    }

    private func commitTagInput() {
        for part in tagInput.components(separatedBy: CharacterSet(charactersIn: ",，")) {
            appendUnique(part, to: &tagsList)
        }
        tagInput = ""
        tagSuggestions = []
    }

    private func commitLanguageInput() {
        for part in languageInput.components(separatedBy: CharacterSet(charactersIn: ",，")) {
            appendUnique(part, to: &languagesList)
        }
        languageInput = ""
        languageSuggestions = []
    }

    private func adjustSeriesIndex(by delta: Double) {
        let current = Double(seriesIndexText.trimmingCharacters(in: .whitespaces)) ?? 1.0
        let next = max(0, current + delta)
        if next.truncatingRemainder(dividingBy: 1) == 0 {
            seriesIndexText = String(Int(next))
        } else {
            seriesIndexText = String(format: "%.1f", next)
        }
    }

    private func triggerTypeahead(field: String, query: String, apply: @escaping ([String]) -> Void) {
        typeaheadTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            apply([])
            return
        }
        typeaheadTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let results = await appState.api.fetchMetadataTypeahead(field: field, query: trimmed)
            apply(results)
        }
    }

    // MARK: - Networking

    private func loadMetadata() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            async let metaTask = appState.api.fetchEditableMetadata(bookId: bookId)
            async let detailTask = try? appState.api.fetchBookDetail(id: bookId, forceRefresh: true)
            let (meta, fetchedDetail) = try await (metaTask, detailTask)

            detail = fetchedDetail
            title = meta.title
            authorsList = meta.authors
                .components(separatedBy: "&")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            series = meta.series
            if let idx = meta.seriesIndex {
                seriesIndexText = idx.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(idx)) : String(format: "%.1f", idx)
            } else {
                seriesIndexText = "1"
            }
            tagsList = meta.tags
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            publisher = meta.publishers
            languagesList = meta.languages
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            comments = HTMLTextCleaner.plainText(from: meta.comments)
            rating = meta.rating
            identifiers = meta.identifiers

            if !meta.pubdate.isEmpty, let parsed = Self.isoDateFormatter.date(from: String(meta.pubdate.prefix(10))) {
                hasPubDate = true
                pubDate = parsed
            } else {
                hasPubDate = false
            }
        } catch {
            errorMessage = "无法加载元数据：\(error.localizedDescription)"
        }
    }

    private func reloadDetailOnly() async {
        if let fetched = try? await appState.api.fetchBookDetail(id: bookId, forceRefresh: true) {
            detail = fetched
        }
    }

    private func saveMetadata() async {
        // Commit any unconfirmed text in chip input boxes
        if !authorInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { commitAuthorInput() }
        if !tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { commitTagInput() }
        if !languageInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { commitLanguageInput() }

        isSaving = true
        errorMessage = nil
        statusBanner = nil
        defer { isSaving = false }

        let pubDateStr = hasPubDate ? Self.isoDateFormatter.string(from: pubDate) : ""
        let trimmedSeries = series.trimmingCharacters(in: .whitespacesAndNewlines)
        let idxString = trimmedSeries.isEmpty ? "1" : (seriesIndexText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1" : seriesIndexText.trimmingCharacters(in: .whitespacesAndNewlines))

        let payload = MetadataUpdatePayload(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            authors: authorsList.joined(separator: " & "),
            series: trimmedSeries,
            seriesIndex: idxString,
            tags: tagsList.joined(separator: ", "),
            publishers: publisher.trimmingCharacters(in: .whitespacesAndNewlines),
            languages: languagesList.joined(separator: ", "),
            comments: comments.trimmingCharacters(in: .whitespacesAndNewlines),
            rating: rating,
            pubdate: pubDateStr,
            identifiers: identifiers.filter { !$0.type.trimmingCharacters(in: .whitespaces).isEmpty && !$0.val.trimmingCharacters(in: .whitespaces).isEmpty }
        )

        do {
            let result = try await appState.api.updateBookMetadata(bookId: bookId, payload: payload)
            if let errs = result.errors, !errs.isEmpty {
                errorMessage = errs.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                FolioHaptics.error()
                return
            }
            FolioHaptics.success()
            appState.notifyCatalogMutated()
            onSaved?()
            dismiss()
        } catch {
            FolioHaptics.error()
            errorMessage = error.localizedDescription
        }
    }

    private func handleSelectedPhoto(_ item: PhotosPickerItem) async {
        isUpdatingCover = true
        errorMessage = nil
        statusBanner = nil
        defer {
            isUpdatingCover = false
            selectedPhotoItem = nil
        }

        do {
            guard let rawData = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: rawData),
                  let jpeg = image.jpegData(compressionQuality: 0.90) else {
                errorMessage = "无法读取所选图片"
                return
            }
            _ = try await appState.api.uploadBookCover(bookId: bookId, imageData: jpeg, fileName: "cover.jpg")
            previewCoverImage = image
            await reloadDetailOnly()
            appState.notifyCatalogMutated()
            onSaved?()
            FolioHaptics.success()
            statusBanner = "封面已更新"
        } catch {
            FolioHaptics.error()
            errorMessage = "更换封面失败：\(error.localizedDescription)"
        }
    }

    private func applyCoverURL() async {
        let trimmed = coverURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isUpdatingCover = true
        errorMessage = nil
        statusBanner = nil
        defer { isUpdatingCover = false }

        do {
            let resp = try await appState.api.updateBookCoverFromURL(bookId: bookId, imageURL: trimmed)
            await reloadDetailOnly()
            if let newPath = resp.coverUrl {
                let (img, _) = await appState.api.loadCoverImage(relativePath: newPath)
                previewCoverImage = img
            }
            appState.notifyCatalogMutated()
            onSaved?()
            showCoverURLInput = false
            coverURLInput = ""
            FolioHaptics.success()
            statusBanner = "已从链接更新封面"
        } catch {
            FolioHaptics.error()
            errorMessage = "导入封面失败：\(error.localizedDescription)"
        }
    }

    private func deleteFormat(_ fmt: BookFormat) async {
        do {
            try await appState.api.deleteBookFormat(bookId: bookId, format: fmt.format)
            await reloadDetailOnly()
            appState.notifyCatalogMutated()
            onSaved?()
            FolioHaptics.success()
            statusBanner = "已删除 \(fmt.format.uppercased()) 格式"
        } catch {
            FolioHaptics.error()
            errorMessage = "删除格式失败：\(error.localizedDescription)"
        }
    }

    private static let isoDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
