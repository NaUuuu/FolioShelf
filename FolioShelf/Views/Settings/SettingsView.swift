import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.dismiss) private var dismiss

    @State private var lanURL: String = ""
    @State private var wanURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var preference: RoutePreference = .auto

    @State private var isSaving: Bool = false
    @State private var statusBanner: String?
    @State private var statusIsError: Bool = false
    @State private var showCacheCleared: Bool = false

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

                Section("服务器与账号配置") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("局域网地址（优先）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("http://192.168.1.100:8083", text: $lanURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("外网地址（自动回退）")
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

                Section("书架与缓存") {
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

                    Button {
                        appState.api.clearCoverCache()
                        appState.api.clearResponseCache()
                        FolioHaptics.success()
                        showCacheCleared = true
                    } label: {
                        Label(showCacheCleared ? "封面与页面缓存已清理" : "清理封面与页面缓存", systemImage: "photo.on.rectangle.angled")
                    }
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
            .onAppear {
                lanURL = appState.config.lanURLString
                wanURL = appState.config.wanURLString
                username = appState.config.username
                password = ServerConfig.loadPassword()
                preference = appState.config.routePreference
            }
        }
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
