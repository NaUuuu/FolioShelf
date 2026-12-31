import SwiftUI
import UIKit

enum WebDAVSheetMode: Equatable {
    case bind(WebDAVBackupSlot)
    case restore
}

/// Reusable sheet for configuring Cloud (123pan) or Local PC (LAN-only) WebDAV backup, OR restoring from either.
struct WebDAVBackupSheet: View {
    let mode: WebDAVSheetMode
    let onRestoredPayload: ((FolioShelfBackupPayload, BackupSyncManager.WebDAVRestoreSource) -> Void)?
    let onBoundSuccess: ((String) -> Void)?

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var backupManager: BackupSyncManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRestoreSlot: WebDAVBackupSlot = .cloud
    @State private var endpointURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var subfolder: String = "FolioShelf"
    @State private var recoveryCodeInput: String = ""
    @State private var parsedPairedLAN: (WebDAVBackupConfig, String)? = nil

    @State private var isWorking: Bool = false
    @State private var errorMessage: String? = nil
    @State private var infoMessage: String? = nil

    private var activeSlot: WebDAVBackupSlot {
        switch mode {
        case .bind(let slot): return slot
        case .restore: return selectedRestoreSlot
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if mode == .restore {
                    Section {
                        Picker("恢复来源", selection: $selectedRestoreSlot) {
                            Text("云端（123盘）").tag(WebDAVBackupSlot.cloud)
                            Text("本地电脑（局域网）").tag(WebDAVBackupSlot.lanPC)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: selectedRestoreSlot) { _, newSlot in
                            loadExisting(for: newSlot)
                        }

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
                        Text("一键配置码或恢复来源")
                    } footer: {
                        Text("配置码可同时携带「123盘云端 + 本地电脑」两处备份配置，恢复后自动重新绑定双路备份。")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(activeSlot == .cloud ? "云端 WebDAV 地址（123盘 / OpenList 等）" : "本地电脑 WebDAV 地址（如 http://192.168.x.x:22021/dav）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            activeSlot == .cloud ? "http://example.com:5244/dav/123pan/Share" : "http://192.168.1.100:22021/dav",
                            text: $endpointURL
                        )
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    TextField("WebDAV 用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("WebDAV 密码", text: $password)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("备份子目录（默认 FolioShelf，可留空）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("FolioShelf", text: $subfolder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text(activeSlot == .cloud ? "云端主备份配置（局域网 + 外网始终同步）" : "本地电脑备份配置（仅局域网双写）")
                } footer: {
                    if activeSlot == .lanPC {
                        Text("在电脑端打开 FolioShelfSync.exe →「手机数据本机备份（局域网）」即可一键复制局域网 WebDAV 地址；外网模式下 App 会自动跳过此项，仅备份到云端。")
                    } else {
                        Text("使用标准 WebDAV 协议直连，100% 兼容侧载，且无论局域网或外网均可自动备份。")
                    }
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
                                Text(isBindMode ? "正在验证并写入首次备份…" : "正在连接并读取备份…")
                                    .fontWeight(.semibold)
                            } else {
                                Text(isBindMode ? "验证并开启\(activeSlot.shortTitle)备份" : "连接并读取备份")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isWorking || endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if case .bind(let slot) = mode, backupManager.config(for: slot).isConfigured {
                    Section {
                        Button(role: .destructive) {
                            backupManager.disconnectWebDAV(slot: slot)
                            FolioHaptics.light()
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("解绑\(slot.shortTitle)备份")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                loadExisting(for: activeSlot)
            }
        }
    }

    private var isBindMode: Bool {
        if case .bind = mode { return true }
        return false
    }

    private var navigationTitle: String {
        switch mode {
        case .bind(.cloud): return "配置云端备份（123盘）"
        case .bind(.lanPC): return "配置本地电脑备份"
        case .restore: return "从 WebDAV 恢复数据"
        }
    }

    private func loadExisting(for slot: WebDAVBackupSlot) {
        let cfg = backupManager.config(for: slot)
        if cfg.isConfigured {
            endpointURL = cfg.endpointURLString
            username = cfg.username
            password = WebDAVBackupConfig.loadPassword(slot: slot)
            subfolder = cfg.subfolder
        } else {
            endpointURL = ""
            username = slot == .lanPC ? "admin" : ""
            password = ""
            subfolder = "FolioShelf"
        }
    }

    private func applyRecoveryCode(_ raw: String) {
        if let parsed = WebDAVBackupConfig.parseRecoveryCode(raw) {
            selectedRestoreSlot = .cloud
            endpointURL = parsed.cloudConfig.endpointURLString
            username = parsed.cloudConfig.username
            password = parsed.cloudPassword
            subfolder = parsed.cloudConfig.subfolder
            if let lanCfg = parsed.lanConfig {
                parsedPairedLAN = (lanCfg, parsed.lanPassword ?? "")
            } else {
                parsedPairedLAN = nil
            }
            errorMessage = nil
            let extra = parsed.lanConfig != nil ? "（含本地电脑双路备份配置）" : ""
            infoMessage = "配置码解析成功\(extra)，点击下方按钮即可立即连接"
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

        switch mode {
        case .bind(let slot):
            do {
                try await backupManager.saveAndTestWebDAV(
                    slot: slot,
                    endpointURL: endpointURL,
                    username: username,
                    password: password,
                    subfolder: subfolder,
                    appState: appState
                )
                FolioHaptics.success()
                let label = backupManager.config(for: slot).displayHostLabel
                let msg = "已绑定\(slot.shortTitle)（\(label)）并完成首次备份（\(backupManager.formattedLastBackupSize)）"
                onBoundSuccess?(msg)
                dismiss()
            } catch {
                FolioHaptics.error()
                errorMessage = error.localizedDescription
            }

        case .restore:
            let cfg = WebDAVBackupConfig(
                endpointURLString: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                subfolder: subfolder.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            do {
                let payload = try await backupManager.inspectWebDAVBackup(config: cfg, password: password)
                FolioHaptics.success()
                let src = BackupSyncManager.WebDAVRestoreSource(
                    primarySlot: selectedRestoreSlot,
                    primaryConfig: cfg,
                    primaryPassword: password,
                    pairedLANConfig: selectedRestoreSlot == .cloud ? parsedPairedLAN?.0 : nil,
                    pairedLANPassword: selectedRestoreSlot == .cloud ? parsedPairedLAN?.1 : nil
                )
                dismiss()
                onRestoredPayload?(payload, src)
            } catch {
                FolioHaptics.error()
                errorMessage = error.localizedDescription
            }
        }
    }
}
