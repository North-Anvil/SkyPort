import SwiftUI
import UniformTypeIdentifiers

struct Edited { let local: URL; let remote: String; let site: UUID; var stamp: Date? }

func modified(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

func chooseApp() -> URL? {
    let panel = NSOpenPanel()
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.allowedContentTypes = [.application]
    return panel.runModal() == .OK ? panel.url : nil
}

extension Model {
    func log(_ text: String) {
        journal.append(Date().formatted(date: .omitted, time: .standard) + "  " + text)
        if journal.count > 200 { journal.removeFirst() }
    }

    func launch(_ url: URL, app: URL?, fromServer: Bool) {
        let saved = UserDefaults.standard.string(forKey: "editorApp") ?? ""
        var target = app ?? (saved.isEmpty ? nil : URL(fileURLWithPath: saved))
        // Файл с сервера не должен запуститься как программа
        let type = UTType(filenameExtension: url.pathExtension)
        let safe = [UTType.image, .pdf, .audiovisualContent].contains { type?.conforms(to: $0) == true }
            || ["doc", "docx", "xls", "xlsx", "ppt", "pptx"].contains(url.pathExtension.lowercased())
        if target == nil && fromServer && !safe { target = URL(fileURLWithPath: "/System/Applications/TextEdit.app") }
        if let target { NSWorkspace.shared.open([url], withApplicationAt: target, configuration: NSWorkspace.OpenConfiguration()) }
        else { NSWorkspace.shared.open(url) }
    }

    func openFile(_ path: String, isRemote: Bool, app: URL? = nil) {
        if !isRemote { launch(URL(fileURLWithPath: path), app: app, fromServer: false); return }
        guard let site = connected else { return }
        work("Открытие файла…") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let local = dir.appendingPathComponent((path as NSString).lastPathComponent)
            _ = try await self.exec(["get \(SFTP.quote(path)) \(SFTP.quote(local.path))"])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: local.path)
            self.edited.append(Edited(local: local, remote: path, site: site.id, stamp: modified(local)))
            self.launch(local, app: app, fromServer: true)
        }
    }

    // Замечает сохранение в сторонней программе
    func checkEdited() {
        guard busy == nil, pending == nil else { return }
        for i in edited.indices {
            let now = modified(edited[i].local)
            if now != nil && now != edited[i].stamp {
                edited[i].stamp = now
                pending = edited[i]
                return
            }
        }
    }

    func sendBack(_ file: Edited) {
        guard connected?.id == file.site else {
            error = "Подключитесь к серверу этого файла и сохраните его ещё раз"
            return
        }
        work("Загрузка изменений…") {
            let backups = URL.applicationSupportDirectory.appendingPathComponent("SkyPort/Backups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            let copy = backups.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(file.local.lastPathComponent)")
            _ = try await self.exec(["get \(SFTP.quote(file.remote)) \(SFTP.quote(copy.path))"])
            _ = try await self.exec(["put \(SFTP.quote(file.local.path)) \(SFTP.quote(file.remote))"])
            self.remote = try await self.list(self.remotePath)
        }
    }
}

struct StatusPanel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(model.connected == nil ? Color.secondary : .green).frame(width: 8, height: 8)
                if let site = model.connected {
                    Text("\((site.proto ?? "sftp").uppercased()): \(site.user)@\(site.host):\(site.port)")
                    if let since = model.since { Text(since, style: .timer).monospacedDigit() }
                } else {
                    Text("Не подключено")
                }
                Spacer()
                Button("Очистить журнал") { model.journal = [] }.controlSize(.small)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.journal.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                }
                .frame(height: 100)
                .onChange(of: model.journal, initial: true) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .padding(8)
        .background(.bar)
    }
}

struct Preferences: View {
    @AppStorage("editorApp") private var app = ""
    @AppStorage("doubleClick") private var action = "open"
    @AppStorage("showStatus") private var showStatus = true

    var body: some View {
        Form {
            Toggle("Показывать панель состояния", isOn: $showStatus)
            Picker("Двойной клик по файлу", selection: $action) {
                Text("Открыть").tag("open")
                Text("Передать в другую панель").tag("copy")
            }
            LabeledContent("Открывать файлы в") {
                Text(app.isEmpty ? "По умолчанию" : URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent)
                Button("Выбрать…") { if let url = chooseApp() { app = url.path } }
                Button("Сбросить") { app = "" }.disabled(app.isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 340)
    }
}
