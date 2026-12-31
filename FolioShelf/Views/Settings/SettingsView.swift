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

    private enum ActiveSheet: Identifiable {
        case webdavBind(WebDAVBackupSlot)
        case webdavRestore
        case exportFile(URL)

        var id: String {
            switch self {
            case .webdavBind(let slot): return "webdavBind:\(slot.rawValue)"
            case .webdavRestore: return "webdavRestore"
            case .exportFile(let url): return "export:\(url.lastPathComponent)"
            }
        }
    }

    @State private var activeSheet: ActiveSheet? = nil
    @State private var pendingRestorePayload: FolioShelfBackupPayload? = nil
    @State private var pendingRestoreSource: BackupSyncManager.WebDAVRestoreSource? = nil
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
                        Label("外网只读模式：浏览与下载不受影响，编辑已禁用；阅读状态变更已暂存，连入局域网后自动写回。自动备份仅同步至云端 123 盘。", systemImage: "lock.shield")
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

                // MARK: - Dual WebDAV Automatic Backup (Cloud 123pan + LAN Local PC)
                Section {
                    // Slot 1: Cloud 123pan (LAN + WAN always active)
                    Button {
                        FolioHaptics.light()
                        activeSheet = .webdavBind(.cloud)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: backupManager.cloudWebDAVConfig.isConfigured ? "icloud.fill" : "icloud.and.arrow.up")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("云端备份（123盘 · 局域网+外网）")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if backupManager.cloudWebDAVConfig.isConfigured {
                                    Text("\(backupManager.cloudWebDAVConfig.displayHostLabel) · \(backupManager.formattedRelativeTime(backupManager.lastCloudBackupAt))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("点击配置 123 盘 WebDAV（局域网与外网均自动备份）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }

                    // Slot 2: Local PC (LAN-only dual write; skipped on WAN)
                    Button {
                        FolioHaptics.light()
                        activeSheet = .webdavBind(.lanPC)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: backupManager.lanWebDAVConfig.isConfigured ? "desktopcomputer" : "macbook.and.iphone")
                                .foregroundStyle(routeManager.activeRoute.isLAN ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本地电脑备份（仅局域网双写）")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if backupManager.lanWebDAVConfig.isConfigured {
                                    let statusSuffix = routeManager.activeRoute.isWAN
                                        ? "外网自动跳过"
                                        : backupManager.formattedRelativeTime(backupManager.lastLANBackupAt)
                                    Text("\(backupManager.lanWebDAVConfig.displayHostLabel) · \(statusSuffix)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("点击绑定电脑端 FolioShelfSync 本机备份服务（保留 10 份历史快照）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }

                    if backupManager.hasAnyWebDAVConfigured {
                        Toggle("开启自动双路同步备份", isOn: $backupManager.isAutoBackupEnabled)
                            .tint(FolioTheme.accent)

                        Button {
                            FolioHaptics.light()
                            Task { await triggerManualBackup() }
                        } label: {
                            HStack {
                                Label(
                                    routeManager.activeRoute.isLAN ? "立即双路备份（本地电脑 + 123盘）" : "立即备份至云端（123盘）",
                                    systemImage: "arrow.up.to.line.circle"
                                )
                                Spacer()
                                if backupManager.isBackingUp {
                                    ProgressView().controlSize(.small)
                                } else if !backupManager.formattedLastBackupSize.isEmpty {
                                    Text(backupManager.formattedLastBackupSize)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(backupManager.isBackingUp)

                        Button {
                            copyRecoveryCode()
                        } label: {
                            Label("复制一键换机配置码（含双路配置）", systemImage: "key.horizontal")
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
                        Label("从 WebDAV 备份恢复（云端 / 本地电脑）", systemImage: "arrow.down.circle")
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

                    if let notice = backupNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(backupNoticeIsError ? .red : .green)
                    } else if let cErr = backupManager.lastCloudError {
                        Text("云端备份异常：\(cErr)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let lErr = backupManager.lastLANError, routeManager.activeRoute.isLAN {
                        Text("本地电脑备份异常：\(lErr)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("双路自动备份与换机恢复")
                } footer: {
                    Text("局域网模式自动同时备份至「本地电脑」与「123盘」两处；外网模式仅备份至「123盘」并自动跳过本地电脑。同时手机本机「文件 → 我的 iPhone → FolioShelf → FolioShelf-Backup」也会保留一份实时镜像。")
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
                case .webdavBind(let slot):
                    WebDAVBackupSheet(
                        mode: .bind(slot),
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
                        onRestoredPayload: { payload, src in
                            pendingRestorePayload = payload
                            pendingRestoreSource = src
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
                    pendingRestoreSource = nil
                }
                Button("确认恢复") {
                    Task { await executeRestore(payload: payload, source: pendingRestoreSource) }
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
        backupNotice = "已复制一键换机配置码（包含已配置的云端与本地电脑 WebDAV 信息，请妥善保存）"
    }

    private func triggerManualBackup() async {
        backupNotice = nil
        do {
            let res = try await backupManager.performDualBackupNow(appState: appState)
            let sizeStr = StorageMaintenanceManager.formattedBytes(res.payloadBytes)
            FolioHaptics.success()
            backupNoticeIsError = false
            if res.cloudSucceeded && res.lanSucceeded {
                backupNotice = "已双路同步至「本地电脑」与「123盘」（\(sizeStr)）"
            } else if res.cloudSucceeded && res.lanSkippedForWAN {
                backupNotice = "外网模式：已备份至「123盘」（\(sizeStr)），本地电脑已自动跳过"
            } else if res.cloudSucceeded {
                let extra = res.lanError.map { "；本地电脑失败：\($0)" } ?? ""
                backupNotice = "已备份至「123盘」（\(sizeStr)）\(extra)"
            } else if res.lanSucceeded {
                let extra = res.cloudError.map { "；123盘失败：\($0)" } ?? ""
                backupNotice = "已备份至「本地电脑」（\(sizeStr)）\(extra)"
            }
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
            pendingRestoreSource = nil
            showRestoreConfirm = true
        } catch {
            FolioHaptics.error()
            backupNoticeIsError = true
            backupNotice = error.localizedDescription
        }
    }

    private func executeRestore(
        payload: FolioShelfBackupPayload,
        source: BackupSyncManager.WebDAVRestoreSource?
    ) async {
        let summary = await backupManager.restore(
            payload: payload,
            webdavSource: source,
            appState: appState,
            autoDownloadShelfBooks: true
        )
        pendingRestorePayload = nil
        pendingRestoreSource = nil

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
