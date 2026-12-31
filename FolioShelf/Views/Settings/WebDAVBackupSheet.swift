import SwiftUI
import UIKit

enum WebDAVSheetMode: String, Identifiable {
    case bind
    case restore
    var id: String { rawValue }
}

/// Reusable sheet for configuring WebDAV automatic cloud backup OR restoring from WebDAV (supports one-line recovery code).
struct WebDAVBackupSheet: View {
    let mode: WebDAVSheetMode
    let onRestoredPayload: ((FolioShelfBackupPayload, WebDAVBackupConfig, String) -> Void)?
    let onBoundSuccess: ((String) -> Void)?

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var backupManager: BackupSyncManager
    @Environment(\.dismiss) private var dismiss

    @State private var endpointURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var subfolder: String = "FolioShelf"
    @State private var recoveryCodeInput: String = ""

    @State private var isWorking: Bool = false
    @State private var errorMessage: String? = nil
    @State private var infoMessage: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField("粘贴 folioshelf-webdav://… 配置码", text: $recoveryCodeInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())

                        Button("粘贴") {
                            if let pasted = UIPasteboard.general.string {
                                recoveryCodeInput = pasted
                                applyRecoveryCode(pasted)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if !recoveryCodeInput.isEmpty {
                        Button("解析配置码自动填入下方") {
                            applyRecoveryCode(recoveryCodeInput)
                        }
                        .font(.caption.weight(.semibold))
                    }
                } header: {
                    Text("一键配置码（可选）")
                } footer: {
                    Text("在旧手机「设置 → 复制一键换机配置码」后，粘贴到此处即可自动填完所有 WebDAV 信息。")
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("WebDAV 地址（支持 OpenList / 坚果云 / NAS）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("http://example.com:5244/dav/Backup", text: $endpointURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    TextField("WebDAV 用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("WebDAV 密码 / 应用密码", text: $password)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("备份子目录（默认 FolioShelf，可留空）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("FolioShelf", text: $subfolder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("WebDAV 服务器配置")
                } footer: {
                    Text("使用标准 HTTP/HTTPS WebDAV 协议直连，完全不受 iOS 侧载限制，且不会定期过期。")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if let infoMessage {
                    Section {
                        Label(infoMessage, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                Section {
                    Button {
                        FolioHaptics.medium()
                        Task { await submit() }
                    } label: {
                        HStack {
                            Spacer()
                            if isWorking {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text(mode == .bind ? "正在验证并上传首次备份…" : "正在连接并读取云端备份…")
                                    .fontWeight(.semibold)
                            } else {
                                Text(mode == .bind ? "验证并开启 WebDAV 自动备份" : "连接并读取云端备份")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isWorking || endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if mode == .bind && backupManager.isWebDAVConfigured {
                    Section {
                        Button(role: .destructive) {
                            backupManager.disconnectWebDAV()
                            FolioHaptics.light()
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("解绑当前 WebDAV 备份")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(mode == .bind ? "WebDAV 自动云备份" : "从 WebDAV 恢复数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if backupManager.isWebDAVConfigured {
                    endpointURL = backupManager.webdavConfig.endpointURLString
                    username = backupManager.webdavConfig.username
                    password = WebDAVBackupConfig.loadPassword()
                    subfolder = backupManager.webdavConfig.subfolder
                }
            }
        }
    }

    private func applyRecoveryCode(_ raw: String) {
        if let parsed = WebDAVBackupConfig.parseRecoveryCode(raw) {
            endpointURL = parsed.config.endpointURLString
            username = parsed.config.username
            password = parsed.password
            subfolder = parsed.config.subfolder
            errorMessage = nil
            infoMessage = "配置码解析成功，点击下方按钮即可立即连接"
            FolioHaptics.success()
        } else {
            infoMessage = nil
            errorMessage = "配置码格式无效，请确认已完整复制 folioshelf-webdav:// 开头的字符串"
            FolioHaptics.error()
        }
    }

    private func submit() async {
        isWorking = true
        errorMessage = nil
        infoMessage = nil
        defer { isWorking = false }

        if mode == .bind {
            do {
                try await backupManager.saveAndTestWebDAV(
                    endpointURL: endpointURL,
                    username: username,
                    password: password,
                    subfolder: subfolder,
                    appState: appState
                )
                FolioHaptics.success()
                let msg = "已绑定 WebDAV（\(backupManager.webdavConfig.displayHostLabel)）并完成首次备份（\(backupManager.formattedLastBackupSize)）"
                onBoundSuccess?(msg)
                dismiss()
            } catch {
                FolioHaptics.error()
                errorMessage = error.localizedDescription
            }
        } else {
            let cfg = WebDAVBackupConfig(
                endpointURLString: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                subfolder: subfolder.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            do {
                let payload = try await backupManager.inspectWebDAVBackup(config: cfg, password: password)
                FolioHaptics.success()
                dismiss()
                onRestoredPayload?(payload, cfg, password)
            } catch {
                FolioHaptics.error()
                errorMessage = error.localizedDescription
            }
        }
    }
}
