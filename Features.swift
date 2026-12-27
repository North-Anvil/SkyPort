import SwiftUI

struct Job { let name: String; let command: String; var trash: String? = nil }
struct Plan { let upload: Bool; let jobs: [Job] }
struct Document: Identifiable { let id = UUID(); let path: String; let text: String }

extension Model {
    // Очередь: по одному объекту, отмена срабатывает после текущего
    func runQueue(_ title: String, _ jobs: [Job]) async throws {
        defer { progress = nil }
        for (i, job) in jobs.enumerated() {
            try Task.checkCancellation()
            busy = "\(title): \(i + 1) из \(jobs.count), \(job.name)"
            progress = Double(i) / Double(jobs.count)
            log(busy ?? job.name)
            // Прежний локальный файл сначала уходит в Корзину
            if let old = job.trash, FileManager.default.fileExists(atPath: old) {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: old), resultingItemURL: nil)
            }
            _ = try await exec([job.command])
        }
    }

    // Синхронизация в одну сторону: новые файлы и файлы другого размера
    func compare(upload: Bool) {
        let from = upload ? localPath : remotePath
        let to = upload ? remotePath : localPath
        work("Сравнение папок…") {
            let jobs = try await self.diff(from, to, upload: upload)
            if jobs.isEmpty { self.error = "Новых или изменённых по размеру файлов нет" }
            else { self.plan = Plan(upload: upload, jobs: jobs) }
        }
    }

    private func contents(_ path: String, isRemote: Bool) async throws -> [Item] {
        if isRemote { return try await list(path) }
        let fm = FileManager.default
        return try fm.contentsOfDirectory(atPath: path).compactMap { name in
            let a = try fm.attributesOfItem(atPath: join(path, name))
            let type = a[.type] as? FileAttributeType
            if type == .typeSymbolicLink { return nil }
            return Item(name: name, isDir: type == .typeDirectory, size: (a[.size] as? Int64) ?? 0, info: "")
        }
    }

    private func diff(_ from: String, _ to: String, upload: Bool) async throws -> [Job] {
        try Task.checkCancellation()
        let source = try await contents(from, isRemote: !upload)
        let target = try await contents(to, isRemote: upload)
        var jobs: [Job] = []
        for item in source where showHidden || !item.name.hasPrefix(".") {
            let a = join(from, item.name), b = join(to, item.name)
            let old = target.first { $0.name == item.name }
            if let old, old.isDir != item.isDir { continue }
            if item.isDir && old != nil {
                jobs += try await diff(a, b, upload: upload)
            } else if old == nil || old?.size != item.size {
                let flags = item.isDir ? "-p -r" : "-p"
                let dest = item.isDir ? to + "/" : b
                jobs.append(Job(name: item.name,
                    command: "\(upload ? "put" : "get") \(flags) \(SFTP.quote(a)) \(SFTP.quote(dest))", trash: upload || item.isDir ? nil : b))
            }
        }
        return jobs
    }

    func synchronize(_ plan: Plan) {
        work("Синхронизация…") {
            try await self.runQueue("Синхронизация", plan.jobs)
            self.remote = try await self.list(self.remotePath)
            self.loadLocal()
        }
    }

    func edit(_ path: String, size: Int64) {
        guard size <= 1_000_000 else { error = "Редактор открывает файлы до 1 МБ"; return }
        work("Открытие файла…") {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            _ = try await self.exec(["get \(SFTP.quote(path)) \(SFTP.quote(temp.path))"])
            guard let text = String(data: try Data(contentsOf: temp), encoding: .utf8)
            else { throw Failure(errorDescription: "Это не текстовый файл в UTF-8") }
            self.document = Document(path: path, text: text)
        }
    }

    func offerUpload(_ urls: [URL]) {
        guard busy == nil, !urls.isEmpty else { return }
        let jobs = urls.map { url in
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            return Job(name: url.lastPathComponent,
                command: "put -p \(isDir.boolValue ? "-r " : "")\(SFTP.quote(url.path)) \(SFTP.quote(remotePath + "/"))")
        }
        plan = Plan(upload: true, jobs: jobs)
    }

    func openTerminal() {
        guard let site = connected else { return }
        var url = URLComponents()
        url.scheme = "ssh"
        url.user = site.user
        url.host = site.host
        url.port = Int(site.port)
        if let link = url.url { NSWorkspace.shared.open(link) }
    }
}

struct Editor: View {
    let model: Model
    let document: Document
    @State private var text = ""
    @State private var status = ""
    @State private var saving = false
    @State private var confirmSave = false
    @State private var confirmClose = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text(document.path).font(.headline)
            TextEditor(text: $text).font(.body.monospaced()).autocorrectionDisabled()
            HStack {
                Text(status).foregroundStyle(.red).lineLimit(3)
                Spacer()
                Button("Закрыть", role: .cancel) { if text == document.text { dismiss() } else { confirmClose = true } }
                Button("Сохранить на сервер") { confirmSave = true }.keyboardShortcut("s").disabled(saving)
            }
        }
        .padding()
        .frame(width: 700, height: 500)
        .onAppear { text = document.text }
        .interactiveDismissDisabled()
        .confirmationDialog(text.isEmpty ? "Файл на сервере станет ПУСТЫМ. Сохранить?" : "Заменить файл на сервере?", isPresented: $confirmSave) {
            Button("Заменить", role: .destructive) { save() }
        }
        .confirmationDialog("Закрыть и потерять изменения?", isPresented: $confirmClose) {
            Button("Закрыть без сохранения", role: .destructive) { dismiss() }
        }
    }

    func save() {
        saving = true
        Task {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp); saving = false }
            do {
                // Копия прежней версии; если её не записать, сервер не трогаем
                let backups = URL.applicationSupportDirectory.appendingPathComponent("SkyPort/Backups")
                try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
                let copy = "\(Int(Date().timeIntervalSince1970))-\((document.path as NSString).lastPathComponent)"
                try document.text.write(to: backups.appendingPathComponent(copy), atomically: true, encoding: .utf8)
                try text.write(to: temp, atomically: true, encoding: .utf8)
                _ = try await model.exec(["put \(SFTP.quote(temp.path)) \(SFTP.quote(document.path))"])
                dismiss()
            } catch { status = error.localizedDescription }
        }
    }
}
