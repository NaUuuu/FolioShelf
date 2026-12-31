import SwiftUI
import UniformTypeIdentifiers

struct ServerSetupView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var backupManager: BackupSyncManager
    @Environment(\.colorScheme) private var colorScheme

    var canEnterOfflineDownloads: Bool = false
    var onEnterOffline: (() -> Void)? = nil

    @State private var lanURL: String = ""
    @State private var wanURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var preference: RoutePreference = .auto
    @State private var isConnecting: Bool = false
    @State private var errorMessage: String?

    // First-launch / New-Device WebDAV or JSON Restore flow
    @State private var showWebDAVRestoreSheet: Bool = false
    @State private var isRestoringBackup: Bool = false
    @State private var pendingRestorePayload: FolioShelfBackupPayload? = nil
    @State private var pendingRestoreWebDAV: (config: WebDAVBackupConfig, password: String)? = nil
    @State private var showRestoreConfirm: Bool = false
    @State private var restoreStatusMessage: String? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(FolioTheme.accent)
                        .symbolRenderingMode(.hierarchical)

                    Text("FolioShelf")
                        .font(.system(size: 32, weight: .bold, design: .serif))

                    Text("连接你的 Calibre-Web-NextGen 书库\n自动识别局域网与外网（外网自动切换为安全只读模式）")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 28)

                // Prominent One-Tap WebDAV / JSON Restore Card for New Phone / Fresh Install
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.fill.badge.icloud")
                            .font(.title2)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("换机或重装？一键恢复全部数据")
                                .font(.subheadline.weight(.bold))
                            Text("通过 WebDAV（支持一键配置码）或 .json 文件，完整继承账号密码、阅读进度、书签划线、字体设置与书架清单")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let restoreStatusMessage {
                        Text(restoreStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 10) {
                        Button {
                            FolioHaptics.light()
                            restoreStatusMessage = nil
                            showWebDAVRestoreSheet = true
                        } label: {
                            HStack(spacing: 5) {
                                if isRestoringBackup {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.down.circle.fill")
                                }
                                Text(isRestoringBackup ? "恢复中…" : "从 WebDAV 恢复")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.blue))
                        }
                        .buttonStyle(.plain)
                        .disabled(isRestoringBackup || isConnecting)

                        Button {
                            FolioHaptics.light()
                            restoreStatusMessage = nil
                            NativeDocumentPickerPresenter.presentSingleJSONFile { picked in
                                Task { await inspectLocalJSONBackup(picked) }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "doc.text")
                                Text("选 .json 文件")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.blue)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.blue.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .disabled(isRestoringBackup || isConnecting)
                    }
                }
                .liquidGlassCard(cornerRadius: 24, padding: 16)
                .padding(.horizontal, 20)

                // Manual Server Configuration Card
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("局域网地址（优先 · 主库可编辑）", systemImage: "wifi")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("http://192.168.1.100:8083", text: $lanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Label("外网地址（自动回退 · 纯只读浏览下载）", systemImage: "globe")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("https://books.example.com", text: $wanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Label("连接策略", systemImage: "arrow.triangle.branch")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Picker("连接策略", selection: $preference) {
                            ForEach(RoutePreference.allCases) { item in
                                Text(item.shortTitle).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Divider().padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Label("用户名（匿名书库可留空）", systemImage: "person")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("输入用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Label("密码", systemImage: "lock")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        SecureField("输入密码", text: $password)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10)))
                    }

                    if let errorMessage = errorMessage ?? appState.authErrorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    Button {
                        FolioHaptics.medium()
                        Task { await connect() }
                    } label: {
                        HStack(spacing: 8) {
                            if isConnecting {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "arrow.right.circle.fill")
                            }
                            Text(isConnecting ? "正在检测并登录…" : "连接书库")
                                .font(.headline)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting || isRestoringBackup)
                    .padding(.top, 6)
                }
                .liquidGlassCard(cornerRadius: 26, padding: 20)
                .padding(.horizontal, 20)

                if canEnterOfflineDownloads, let onEnterOffline {
                    Button {
                        FolioHaptics.light()
                        onEnterOffline()
                    } label: {
                        Label("离线进入本地书架", systemImage: "books.vertical.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 40)
        }
        .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .sheet(isPresented: $showWebDAVRestoreSheet) {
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
        }
        .alert("确认从云备份恢复？", isPresented: $showRestoreConfirm, presenting: pendingRestorePayload) { payload in
            Button("取消", role: .cancel) {
                pendingRestorePayload = nil
                pendingRestoreWebDAV = nil
            }
            Button("立即恢复并登录") {
                Task { await executeRestore(payload: payload, webdavSource: pendingRestoreWebDAV) }
            }
        } message: { payload in
            let df = DateFormatter()
            let _ = { df.dateFormat = "yyyy-MM-dd HH:mm" }()
            let timeStr = df.string(from: payload.createdAt)
            Text("备份时间：\(timeStr)\n包含：\(payload.readingStats.count) 本阅读档案 · \(payload.totalBookmarksCount) 书签 · \(payload.totalHighlightsCount) 划线 · \(payload.shelfRoster.count) 本书架书籍\n\n恢复后将自动填入服务器地址与账号密码并登录，同时在后台自动重下书架书籍。")
        }
        .onAppear {
            lanURL = appState.config.lanURLString
            wanURL = appState.config.wanURLString
            username = appState.config.username
            password = ServerConfig.loadPassword()
            preference = appState.config.routePreference
        }
    }

    private func inspectLocalJSONBackup(_ url: URL) async {
        isRestoringBackup = true
        restoreStatusMessage = nil
        defer { isRestoringBackup = false }

        do {
            let payload = try await backupManager.inspectLocalJSONBackup(at: url)
            pendingRestorePayload = payload
            pendingRestoreWebDAV = nil
            showRestoreConfirm = true
        } catch {
            FolioHaptics.error()
            restoreStatusMessage = error.localizedDescription
        }
    }

    private func executeRestore(
        payload: FolioShelfBackupPayload,
        webdavSource: (config: WebDAVBackupConfig, password: String)?
    ) async {
        isRestoringBackup = true
        restoreStatusMessage = nil
        defer {
            isRestoringBackup = false
            pendingRestorePayload = nil
            pendingRestoreWebDAV = nil
        }

        let summary = await backupManager.restore(
            payload: payload,
            webdavSource: webdavSource,
            appState: appState,
            autoDownloadShelfBooks: true
        )

        lanURL = appState.config.lanURLString
        wanURL = appState.config.wanURLString
        username = appState.config.username
        password = ServerConfig.loadPassword()
        preference = appState.config.routePreference

        if summary.connectedToServer {
            FolioHaptics.success()
            let extra = summary.shelfBooksQueuedForDownload > 0 ? "，后台恢复 \(summary.shelfBooksQueuedForDownload) 本书架书籍" : ""
            CopyFeedbackCenter.shared.showNotice("已恢复 \(summary.readingBooksRestored) 本阅读档案与全部设置\(extra)")
        } else {
            FolioHaptics.light()
            restoreStatusMessage = "阅读数据与设置已恢复（\(summary.readingBooksRestored) 本档案），服务器连接失败：\(summary.connectionError ?? "请检查网络后点击下方连接")"
        }
    }

    private func connect() async {
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }

        if let err = await appState.saveAndConnect(
            lanURL: lanURL,
            wanURL: wanURL,
            username: username,
            password: password,
            preference: preference
        ) {
            FolioHaptics.error()
            errorMessage = err
        } else {
            FolioHaptics.success()
        }
    }
}
