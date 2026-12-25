import SwiftUI

struct ServerSetupView: View {
    @EnvironmentObject private var appState: AppState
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

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(FolioTheme.accent)
                        .symbolRenderingMode(.hierarchical)

                    Text("FolioShelf")
                        .font(.system(size: 32, weight: .bold, design: .serif))

                    Text("连接你的 Calibre-Web-NextGen 书库\n自动识别局域网与外网，优先直连局域网")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 36)

                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("局域网地址（优先）", systemImage: "wifi")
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
                        Label("外网地址（自动回退）", systemImage: "globe")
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
                    .disabled(isConnecting)
                    .padding(.top, 6)
                }
                .liquidGlassCard(cornerRadius: 26, padding: 20)
                .padding(.horizontal, 20)

                if canEnterOfflineDownloads, let onEnterOffline {
                    Button {
                        FolioHaptics.light()
                        onEnterOffline()
                    } label: {
                        Label("离线查看已下载的书籍", systemImage: "arrow.down.circle")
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
        .onAppear {
            lanURL = appState.config.lanURLString
            wanURL = appState.config.wanURLString
            username = appState.config.username
            password = ServerConfig.loadPassword()
            preference = appState.config.routePreference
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
