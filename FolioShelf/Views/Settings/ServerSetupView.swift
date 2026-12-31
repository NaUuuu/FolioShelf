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

    // Optional offline .json file fallback restore
    @State private var isRestoringJSON: Bool = false
    @State private var pendingJSONPayload: FolioShelfBackupPayload? = nil
    @State private var showJSONRestoreConfirm: Bool = false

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

                    Text("只需填写一次书库地址与账号密码\n登录时将自动检测 123 盘 / 本地电脑备份并提示一键换机恢复")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 28)

                // Single Unified Server Configuration Card (Zero extra WebDAV / Recovery Code needed!)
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
                        Label("用户名", systemImage: "person")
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
                            Text(isConnecting ? "正在连接并检查云端备份…" : "连接书库")
                                .font(.headline)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting || isRestoringJSON)
                    .padding(.top, 6)
                }
                .liquidGlassCard(cornerRadius: 26, padding: 20)
                .padding(.horizontal, 20)

                HStack(spacing: 14) {
                    if canEnterOfflineDownloads, let onEnterOffline {
                        Button {
                            FolioHaptics.light()
                            onEnterOffline()
                        } label: {
                            Label("离线进入书架", systemImage: "books.vertical.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FolioTheme.accent)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .liquidGlassCapsule()
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        FolioHaptics.light()
                        NativeDocumentPickerPresenter.presentSingleJSONFile { picked in
                            Task { await inspectLocalJSONBackup(picked) }
                        }
                    } label: {
                        Label("从 .json 文件恢复", systemImage: "doc.text")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting || isRestoringJSON)
                }
            }
            .padding(.bottom, 40)
        }
        .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .alert("确认从本地文件恢复？", isPresented: $showJSONRestoreConfirm, presenting: pendingJSONPayload) { payload in
            Button("取消", role: .cancel) {
                pendingJSONPayload = nil
            }
            Button("立即恢复并登录") {
                Task { await executeJSONRestore(payload: payload) }
            }
        } message: { payload in
            let df = DateFormatter()
            let _ = { df.dateFormat = "yyyy-MM-dd HH:mm" }()
            Text("备份时间：\(df.string(from: payload.createdAt))\n包含：\(payload.readingStats.count) 本阅读档案 · \(payload.totalBookmarksCount) 书签 · \(payload.totalHighlightsCount) 划线 · \(payload.shelfRoster.count) 本书架书籍")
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
        isRestoringJSON = true
        errorMessage = nil
        defer { isRestoringJSON = false }
        do {
            let payload = try await backupManager.inspectLocalJSONBackup(at: url)
            pendingJSONPayload = payload
            showJSONRestoreConfirm = true
        } catch {
            FolioHaptics.error()
            errorMessage = error.localizedDescription
        }
    }

    private func executeJSONRestore(payload: FolioShelfBackupPayload) async {
        isRestoringJSON = true
        errorMessage = nil
        defer {
            isRestoringJSON = false
            pendingJSONPayload = nil
        }

        let summary = await backupManager.restore(
            payload: payload,
            remoteFontSource: nil,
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
            errorMessage = "数据已恢复，但连接服务器失败：\(summary.connectionError ?? "请检查网络")"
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
