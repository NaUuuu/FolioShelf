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

    // Single unified modal sheet enum for WebDAV setup/restore or JSON share export
    private enum ActiveSheet: Identifiable {
        case webdavBind
        case webdavRestore
        case exportFile(URL)

        var id: String {
            switch self {
            case .webdavBind: return "webdavBind"
            case .webdavRestore: return "webdavRestore"
            case .exportFile(let url): return "export:\(url.lastPathComponent)"
            }
        }
    }

    @State private var activeSheet: ActiveSheet? = nil
    @State private var pendingRestorePayload: FolioShelfBackupPayload? = nil
    @State private var pendingRestoreWebDAV: (config: WebDAVBackupConfig, password: String)? = nil
    @State private var showRestoreConfirm: Bool = false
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
                        Label("外网只读模式：浏览与下载不受影响，编辑功能已禁用；阅读状态变更已暂存本地，连入局域网后自动写回书库。", systemImage: "lock.shield")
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

                // MARK: - WebDAV Automatic Cloud Backup & New-Device Restore
                Section {
                    if backupManager.isWebDAVConfigured {
                        HStack {
                            Label("WebDAV 云备份", systemImage: "externaldrive.fill.badge.icloud")
                                .foregroundStyle(.blue)
                            Spacer()
                            Text(backupManager.webdavConfig.displayHostLabel)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        HStack {
                            Text("最近自动备份")
                            Spacer()
                            if backupManager.isBackingUp {
                                ProgressView().controlSize(.small)
                            } else {
                                let sizeSuffix = backupManager.formattedLastBackupSize.isEmpty ? "" : " · \(backupManager.formattedLastBackupSize)"
                                Text("\(backupManager.formattedLastBackupTime)\(sizeSuffix)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Toggle("自动同步备份至 WebDAV", isOn: $backupManager.isAutoBackupEnabled)
                            .tint(FolioTheme.accent)

                        Button {
                            FolioHaptics.light()
                            Task { await triggerManualBackup() }
                        } label: {
                            Label("立即备份到 WebDAV", systemImage: "arrow.up.to.line.circle")
                        }
                        .disabled(backupManager.isBackingUp)

                        Button {
                            copyRecoveryCode()
                        } label: {
                            Label("复制一键换机配置码", systemImage: "key.horizontal")
                        }

                        Button {
                            FolioHaptics.light()
                            activeSheet = .webdavBind
                        } label: {
                            Label("修改 WebDAV 配置", systemImage: "slider.horizontal.3")
                        }
                    } else {
                        Button {
                            FolioHaptics.light()
                            activeSheet = .webdavBind
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "externaldrive.badge.icloud")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("配置 WebDAV 开启全自动云备份")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("支持 OpenList / 坚果云 / NAS 等标准 WebDAV，100% 兼容侧载，自动备份账号、进度、书签、划线、字体与书架清单")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    if let restoreProgress = backupManager.shelfRestoreProgressText {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(restoreProgress)
                                .font(.caption)
                                .foregroundStyle(FolioTheme.accent)
                                .lineLimit(2)
                        }
                    }

                    Button {
                        FolioHaptics.light()
                        activeSheet = .webdavRestore
                    } label: {
                        Label("从 WebDAV 云备份恢复", systemImage: "arrow.down.circle")
                    }

                    Button {
                        FolioHaptics.light()
                        exportBackupNow()
                    } label: {
                        Label("导出独立备份文件 (.json)", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        FolioHaptics.light()
                        NativeDocumentPickerPresenter.presentSingleJSONFile { picked in
                            Task { await inspectLocalJSONRestore(picked) }
                        }
                    } label: {
                        Label("从本地 / 云盘 .json 文件恢复", systemImage: "doc.badge.arrow.up")
                    }

                    if let notice = backupNotice ?? backupManager.lastErrorMessage {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(backupNoticeIsError ? .red : .green)
                    }
                } header: {
                    Text("WebDAV 自动云备份与换机恢复")
                } footer: {
                    Text("仅同步轻量核心数据与配置（不含大体积电子书原件，约数 KB~数 MB），同时本机「文件 → 我的 iPhone → FolioShelf」自动保存一份镜像。换新机或重装侧载 App 时在欢迎页粘贴配置码即可开箱即用。")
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
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .webdavBind:
                    WebDAVBackupSheet(
                        mode: .bind,
                        onRestoredPayload: nil,
                        onBoundSuccess: { msg in
                            backupNoticeIsError = false
                            backupNotice = msg
                        }
                    )
                    .environmentObject(appState)
                    .environmentObject(backupManager)
                case .webdavRestore:
                    WebDAVBackupSheet(
                        mode: .restore,
                        onRestoredPayload: { payload, cfg, pwd in
                            pendingRestorePayload = payload
                            pendingRestoreWebDAV = (cfg, pwd)
                            showRestoreConfirm = true
                        },
                        onBoundSuccess: nil
                    )
                    .environmentObject(appState)
                    .environmentObject(backupManager)
                case .exportFile(let url):
                    ShareSheet(activityItems: [url])
                        .presentationDetents([.medium, .large])
                }
            }
            .alert("确认覆盖恢复全部数据？", isPresented: $showRestoreConfirm, presenting: pendingRestorePayload) { payload in
                Button("取消", role: .cancel) {
                    pendingRestorePayload = nil
                    pendingRestoreWebDAV = nil
                }
                Button("确认恢复") {
                    Task { await executeRestore(payload: payload, webdavSource: pendingRestoreWebDAV) }
                }
            } message: { payload in
                let df = DateFormatter()
                let _ = { df.dateFormat = "yyyy-MM-dd HH:mm" }()
                Text("备份时间：\(df.string(from: payload.createdAt))\n包含：\(payload.readingStats.count) 本阅读档案 · \(payload.totalBookmarksCount) 书签 · \(payload.totalHighlightsCount) 划线 · \(payload.shelfRoster.count) 本书架书籍\n\n将恢复服务器账号配置、全部阅读数据、偏好设置并在后台补全缺失的书架书籍。")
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

    private func copyRecoveryCode() {
        guard let code = backupManager.generateCurrentRecoveryCode() else { return }
        UIPasteboard.general.string = code
        FolioHaptics.success()
        backupNoticeIsError = false
        backupNotice = "已复制一键换机配置码（包含 WebDAV 地址与密码，请妥善保存到备忘录或密码管理器）"
    }

    private func triggerManualBackup() async {
        backupNotice = nil
        do {
            try await backupManager.performBackupNow(appState: appState)
            FolioHaptics.success()
            backupNoticeIsError = false
            backupNotice = "已同步最新备份到 WebDAV（\(backupManager.formattedLastBackupSize)）"
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = "备份失败：\(error.localizedDescription)"
        }
    }

    private func exportBackupNow() {
        do {
            let url = try backupManager.exportStandaloneBackupFile(appState: appState)
            activeSheet = .exportFile(url)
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
            pendingRestorePayload = payload
            pendingRestoreWebDAV = nil
            showRestoreConfirm = true
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = error.localizedDescription
        }
    }

    private func executeRestore(
        payload: FolioShelfBackupPayload,
        webdavSource: (config: WebDAVBackupConfig, password: String)?
    ) async {
        let summary = await backupManager.restore(
            payload: payload,
            webdavSource: webdavSource,
            appState: appState,
            autoDownloadShelfBooks: true
        )
        pendingRestorePayload = nil
        pendingRestoreWebDAV = nil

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
