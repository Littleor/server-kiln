import ServerKilnCore
import SwiftUI
import ServerKilnUI

/// Lists hosts from `~/.ssh/config` and lets the user pick which to import.
struct ImportView: View {
    @Environment(AppSettings.self) private var settings
    var onDone: () -> Void

    @State private var hosts: [SSHHostEntry] = []
    @State private var selected: Set<String> = []

    var body: some View {
        let existing = Set(settings.servers.map(\.target))
        let importable = hosts.filter { !existing.contains($0.alias) }
        let toImport = importable.filter { selected.contains($0.alias) }
        let allSelected = !importable.isEmpty && toImport.count == importable.count

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("从 SSH 配置导入").font(.headline)
                Spacer()
                Button(allSelected ? "全不选" : "全选") {
                    selected = allSelected ? [] : Set(importable.map(\.alias))
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(importable.isEmpty)
            }
            .padding(14)
            Divider()
            if importable.isEmpty {
                (hosts.isEmpty ? Text("在 ~/.ssh/config 中没有找到服务器") : Text("SSH 配置中的服务器均已添加"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(importable) { host in row(host) }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Text("将使用系统 ssh 与你现有的密钥连接").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("取消", action: onDone)
                    .buttonStyle(PillButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("导入 \(toImport.count) 台") {
                    settings.addServers(toImport.map {
                        ServerConfig(name: $0.alias, target: $0.alias)
                    })
                    Monitor.shared.sync()
                    onDone()
                }
                .buttonStyle(PillButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .disabled(toImport.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 380)
        .onAppear {
            hosts = SSHConfigParser.loadDefault()
            selected = []
        }
    }

    private func row(_ host: SSHHostEntry) -> some View {
        let isOn = Binding(
            get: { selected.contains(host.alias) },
            set: { on in if on { selected.insert(host.alias) } else { selected.remove(host.alias) } }
        )
        return Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 1) {
                Text(host.alias).font(.system(size: 12, weight: .medium))
                Text(host.summary).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}
