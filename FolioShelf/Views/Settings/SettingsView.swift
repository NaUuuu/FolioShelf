import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @EnvironmentObject private var backupManager: BackupSyncManager
    @Environment(\.dismiss) private var dismiss

    @State private var lanURL: String = ""
    @State private var wanURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var preference: RoutePreference = .auto

    @State private var isSaving: Bool = false
    @State private var statusBanner: String?
    @State private var statusIsError: Bool = false
    @State private var tempCacheBytes: Int64 = 0
    @State private var cacheCleanedText: String? = nil

    private struct ExportedBackupFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    @State private var exportedFile: ExportedBackupFile? = nil
    @State private var pendingRestoreOffer: AvailableBackupOffer? = nil
    @State private var pendingJSONPayload: FolioShelfBackupPayload? = nil
    @State private var showRestoreConfirm: Bool = false
    @State private var isCheckingRestore: Bool = false
    @State private var backupNotice: String? = nil
    @State private var backupNoticeIsError: Bool = false
    @State private var isFlushingLANQueue: Bool = false

    @AppStorage("folioshelf.discover.count.v2") private var discoverCount: Int = 4
    @AppStorage("folioshelf.category.randomPickCount") private var categoryRandomPickCount: Int = 5

    private var appVersionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("当前连接状态") {
                    HStack {
                        Label("活动线路", systemImage: routeManager.activeRoute.systemImage)
                        Spacer()
                        Text(routeManager.activeRoute.badgeText)
                            .fontWeight(.semibold)
                            .foregroundStyle(routeManager.activeRoute.isLAN ? .green : (routeManager.activeRoute.isConnected ? .blue : .red))
                    }

                    if routeManager.activeRoute.isWAN {
                        Label("外网只读模式：浏览与下载不受影响，编辑已禁用；阅读状态变更已暂存，连入局域网后自动写回。自动备份仅同步至 123 盘。", systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !appState.pendingLANReadStatusSyncs.isEmpty {
                        HStack {
                            Label("待回写局域网的阅读状态", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            Text("\(appState.pendingLANReadStatusSyncs.count) 条")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        if routeManager.activeRoute.isLAN {
                            Button {
                                Task {
                                    isFlushingLANQueue = true
                                    _ = await appState.flushPendingLANWritesIfPossible()
                                    isFlushingLANQueue = false
                                }
                            } label: {
                                HStack {
                                    Label("立即同步至局域网书库", systemImage: "arrow.up.circle")
                                    Spacer()
                                    if isFlushingLANQueue {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                            }
                            .disabled(isFlushingLANQueue)
                        }
                    }

                    if let activeURL = routeManager.activeRoute.url {
                        HStack {
                            Text("当前地址")
                            Spacer()
                            Text(activeURL.absoluteString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                        .copyableText(activeURL.absoluteString, label: "服务器地址")
                    }

                    if let ms = routeManager.lastLatencyMs, routeManager.activeRoute.isConnected {
                        HStack {
                            Text("响应延迟")
                            Spacer()
                            Text("\(ms) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let diag = routeManager.lastDiagnosticMessage, !diag.isEmpty, !routeManager.activeRoute.isConnected {
                        Text(diag)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    Button {
                        FolioHaptics.light()
                        Task { await appState.switchNetworkRouteAndRefresh() }
                    } label: {
                        HStack {
                            Label("重新检测局域网 / 外网", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if routeManager.isProbing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                }

                // MARK: - Zero-Config Auto Dual Backup (Auto-Derived From Server Config!)
                Section {
                    Toggle("自动备份（无需单独配置）", isOn: $backupManager.isAutoBackupEnabled)
                        .tint(FolioTheme.accent)

                    HStack {
                        Label("云端 123 盘（局域网+外网）", systemImage: "icloud.fill")
                            .foregroundStyle(.blue)
                        Spacer()
                        if appState.config.normalizedWANURL == nil {
                            Text("需填外网地址")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            let sizePart = backupManager.formattedLastBackupSize.isEmpty ? "" : " · \(backupManager.formattedLastBackupSize)"
                            Text("\(backupManager.formattedRelativeTime(backupManager.lastCloudBackupAt))\(sizePart)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Label("本地电脑（仅局域网双写）", systemImage: "desktopcomputer")
                            .foregroundStyle(routeManager.activeRoute.isLAN ? .green : .secondary)
                        Spacer()
                        if appState.config.normalizedLANURL == nil {
                            Text("需填局域网地址")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if routeManager.activeRoute.isWAN {
                            Text("外网已自动跳过")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(backupManager.formattedRelativeTime(backupManager.lastLANBackupAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        FolioHaptics.light()
                        Task { await triggerManualBackup() }
                    } label: {
                        HStack {
                            Label(
                                routeManager.activeRoute.isLAN ? "立即备份（本地电脑 + 123盘）" : "立即备份（123盘）",
                                systemImage: "arrow.up.to.line.circle"
                            )
                            Spacer()
                            if backupManager.isBackingUp {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(backupManager.isBackingUp)

                    Button {
                        FolioHaptics.light()
                        Task { await checkServerRestore() }
                    } label: {
                        HStack {
                            Label("从云端 / 本地电脑一键恢复", systemImage: "arrow.down.circle")
                            Spacer()
                            if isCheckingRestore {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isCheckingRestore)

                    if let restoreProgress = backupManager.shelfRestoreProgressText {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(restoreProgress)
                                .font(.caption)
                                .foregroundStyle(FolioTheme.accent)
                                .lineLimit(2)
                        }
                    }

                    HStack(spacing: 16) {
                        Button {
                            FolioHaptics.light()
                            exportBackupNow()
                        } label: {
                            Label("导出 .json", systemImage: "square.and.arrow.up")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)

                        Spacer()

                        Button {
                            FolioHaptics.light()
                            NativeDocumentPickerPresenter.presentSingleJSONFile { picked in
                                Task { await inspectLocalJSONRestore(picked) }
                            }
                        } label: {
                            Label("导入 .json", systemImage: "doc.badge.arrow.up")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }

                    if let notice = backupNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(backupNoticeIsError ? .red : .green)
                    } else if let cErr = backupManager.lastCloudError {
                        Text("123 盘备份提示：\(cErr)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let lErr = backupManager.lastLANError, routeManager.activeRoute.isLAN {
                        Text("本地电脑备份提示：\(lErr)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("自动双路备份与换机恢复")
                } footer: {
                    Text("直接复用下方书库地址与账号密码，无需单独配置或记忆任何恢复码。局域网自动同时备份到本地电脑和 123 盘；外网仅备份到 123 盘。换新机登录书库后会自动检测并提示一键恢复。")
                }

                Section("服务器与账号配置") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("局域网地址（优先 · 主库可编辑）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("http://192.168.1.100:8083", text: $lanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("外网地址（自动回退 · 纯只读浏览下载）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://books.example.com", text: $wanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Picker("连接优先级", selection: $preference) {
                        ForEach(RoutePreference.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }

                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("密码", text: $password)

                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(statusIsError ? .red : .green)
                    }

                    Button {
                        FolioHaptics.medium()
                        Task { await saveSettings() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSaving {
                                ProgressView()
                            } else {
                                Text("保存并重新连接")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isSaving)
                }

                Section("随机浏览设置") {
                    Stepper(
                        "灵感漫游每次推荐 \(discoverCount) 本",
                        value: $discoverCount,
                        in: 1...60,
                        step: 1
                    )
                    Stepper(
                        "分类每次随机抽取 \(categoryRandomPickCount) 项",
                        value: $categoryRandomPickCount,
                        in: 1...50,
                        step: 1
                    )
                }

                Section {
                    Stepper(
                        "书架最多保存 \(downloadStore.maxHistoryCount) 本书",
                        value: $downloadStore.maxHistoryCount,
                        in: 1...500,
                        step: 5
                    )

                    HStack {
                        Text("当前书架本地文件")
                        Spacer()
                        Text("\(downloadStore.records.count) 本 · \(downloadStore.formattedTotalDiskUsage)")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("临时缓存（封面与解压）")
                        Spacer()
                        Text(StorageMaintenanceManager.formattedBytes(tempCacheBytes))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Task { await cleanAllTemporaryCaches() }
                    } label: {
                        Label(
                            cacheCleanedText ?? "立即清理全部临时缓存",
                            systemImage: "sparkles"
                        )
                    }
                } header: {
                    Text("书架与存储瘦身")
                } footer: {
                    Text("本地书架电子书已自动排除系统 iCloud 备份；过期封面、已删书籍与旧版 EPUB 解压缓存会在后台定期自动回收释放。")
                }

                Section("关于") {
                    HStack {
                        Text("应用名称")
                        Spacer()
                        Text("FolioShelf")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(appVersionText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .copyableText(appVersionText, label: "版本号")
                }

                if appState.isAuthenticated {
                    Section {
                        Button(role: .destructive) {
                            Task {
                                await appState.signOut()
                                dismiss()
                            }
                        } label: {
                            HStack {
                                Spacer()
                                Text("退出当前账号")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .sheet(item: $exportedFile) { item in
                ShareSheet(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .alert("确认覆盖恢复全部数据？", isPresented: $showRestoreConfirm) {
                Button("取消", role: .cancel) {
                    pendingRestoreOffer = nil
                    pendingJSONPayload = nil
                }
                Button("确认恢复") {
                    Task { await executePendingRestore() }
                }
            } message: {
                let payload = pendingRestoreOffer?.payload ?? pendingJSONPayload
                let src = pendingRestoreOffer?.sourceLabel ?? "本地 .json 文件"
                if let payload {
                    let df = DateFormatter()
                    let _ = { df.dateFormat = "yyyy-MM-dd HH:mm" }()
                    Text("来源：\(src) · 备份时间：\(df.string(from: payload.createdAt))\n包含：\(payload.readingStats.count) 本阅读档案 · \(payload.totalBookmarksCount) 书签 · \(payload.totalHighlightsCount) 划线 · \(payload.shelfRoster.count) 本书架书籍\n\n将恢复全部阅读数据、偏好设置并在后台补全缺失的书架书籍。")
                } else {
                    Text("确认恢复备份？")
                }
            }
            .onChange(of: discoverCount) { _, _ in
                backupManager.scheduleAutoBackup(appState: appState)
            }
            .onChange(of: categoryRandomPickCount) { _, _ in
                backupManager.scheduleAutoBackup(appState: appState)
            }
            .onAppear {
                lanURL = appState.config.lanURLString
                wanURL = appState.config.wanURLString
                username = appState.config.username
                password = ServerConfig.loadPassword()
                preference = appState.config.routePreference
                refreshTempCacheSize()
            }
        }
    }

    private func refreshTempCacheSize() {
        Task.detached(priority: .utility) {
            let bytes = StorageMaintenanceManager.calculateTemporaryCachesBytes()
            await MainActor.run {
                tempCacheBytes = bytes
            }
        }
    }

    private func cleanAllTemporaryCaches() async {
        appState.api.clearCoverCache()
        appState.api.clearResponseCache()
        let reclaimed = await appState.runAutomaticStorageMaintenance(force: true, wipeAllCaches: true)
        FolioHaptics.success()
        cacheCleanedText = reclaimed > 0
            ? "已释放 \(StorageMaintenanceManager.formattedBytes(reclaimed)) 临时缓存"
            : "临时缓存已清理干净"
        refreshTempCacheSize()
    }

    private func triggerManualBackup() async {
        backupNotice = nil
        do {
            let res = try await backupManager.performDualBackupNow(appState: appState)
            let sizeStr = StorageMaintenanceManager.formattedBytes(res.payloadBytes)
            FolioHaptics.success()
            backupNoticeIsError = false
            if res.cloudSucceeded && res.lanSucceeded {
                backupNotice = "已双路备份至「本地电脑」与「123 盘」（\(sizeStr)）"
            } else if res.cloudSucceeded && res.lanSkippedForWAN {
                backupNotice = "外网模式：已备份至「123 盘」（\(sizeStr)），本地电脑已自动跳过"
            } else if res.cloudSucceeded {
                let extra = res.lanError.map { "；本地电脑未连接（\($0)）" } ?? ""
                backupNotice = "已备份至「123 盘」（\(sizeStr)）\(extra)"
            } else if res.lanSucceeded {
                let extra = res.cloudError.map { "；123 盘失败（\($0)）" } ?? ""
                backupNotice = "已备份至「本地电脑」（\(sizeStr)）\(extra)"
            }
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = "备份失败：\(error.localizedDescription)"
        }
    }

    private func checkServerRestore() async {
        isCheckingRestore = true
        backupNotice = nil
        defer { isCheckingRestore = false }

        if let offer = await backupManager.discoverLatestServerBackup(
            config: appState.config,
            password: ServerConfig.loadPassword(),
            preferLAN: routeManager.activeRoute.isLAN
        ) {
            pendingRestoreOffer = offer
            pendingJSONPayload = nil
            showRestoreConfirm = true
        } else {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = "暂未在云端 123 盘或本地电脑发现历史备份"
        }
    }

    private func exportBackupNow() {
        do {
            let url = try backupManager.exportStandaloneBackupFile(appState: appState)
            exportedFile = ExportedBackupFile(url: url)
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = "导出失败：\(error.localizedDescription)"
        }
    }

    private func inspectLocalJSONRestore(_ pickedURL: URL) async {
        backupNotice = nil
        do {
            let payload = try await backupManager.inspectLocalJSONBackup(at: pickedURL)
            pendingRestoreOffer = nil
            pendingJSONPayload = payload
            showRestoreConfirm = true
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = error.localizedDescription
        }
    }

    private func executePendingRestore() async {
        let payload: FolioShelfBackupPayload
        let fontSrc: (URL, String, String)?
        if let offer = pendingRestoreOffer {
            payload = offer.payload
            fontSrc = (offer.endpointBaseURL, offer.username, offer.password)
        } else if let json = pendingJSONPayload {
            payload = json
            fontSrc = nil
        } else {
            return
        }
        pendingRestoreOffer = nil
        pendingJSONPayload = nil

        let summary = await backupManager.restore(
            payload: payload,
            remoteFontSource: fontSrc,
            appState: appState,
            autoDownloadShelfBooks: true
        )

        lanURL = appState.config.lanURLString
        wanURL = appState.config.wanURLString
        username = appState.config.username
        password = ServerConfig.loadPassword()
        preference = appState.config.routePreference

        FolioHaptics.success()
        backupNoticeIsError = false
        let shelfNote = summary.shelfBooksQueuedForDownload > 0 ? "，后台正在恢复 \(summary.shelfBooksQueuedForDownload) 本书架书籍" : ""
        backupNotice = "已恢复 \(summary.readingBooksRestored) 本阅读档案与全部设置\(shelfNote)"
    }

    private func saveSettings() async {
        isSaving = true
        statusBanner = nil
        defer { isSaving = false }

        if let err = await appState.saveAndConnect(
            lanURL: lanURL,
            wanURL: wanURL,
            username: username,
            password: password,
            preference: preference
        ) {
            FolioHaptics.error()
            statusIsError = true
            statusBanner = err
        } else {
            FolioHaptics.success()
            statusIsError = false
            statusBanner = "已连接（\(routeManager.activeRoute.badgeText)）"
        }
    }
}
