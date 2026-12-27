import SwiftUI
import Security
import UniformTypeIdentifiers

struct Site: Codable, Identifiable, Hashable {
    var id = UUID()
    var host = "", user = "", port = "21", key = ""
    var proto: String? = "ftps"
    var name: String?, folder: String?
    var title: String { (name ?? "").isEmpty ? "\(user)@\(host)" : name! }
}

struct Item: Identifiable {
    let name: String
    let isDir: Bool
    let size: Int64
    let info: String
    var id: String { name }
}

struct Failure: LocalizedError {
    let errorDescription: String?
}

// Пароли хранятся только в Связке ключей
enum Keychain {
    static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "SkyPort",
         kSecAttrAccount as String: id.uuidString]
    }
    static func save(_ password: String, _ id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
        guard !password.isEmpty else { return }
        var q = query(id)
        q[kSecValueData as String] = Data(password.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
    static func load(_ id: UUID) -> String {
        var q = query(id)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        SecItemCopyMatching(q as CFDictionary, &result)
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

// Обёртка над системным /usr/bin/sftp
enum SFTP {
    static func quote(_ s: String) -> String {
        var out = ""
        for c in s {
            if "\\\"*?[]".contains(c) { out.append("\\") }
            out.append(c)
        }
        return "\"\(out)\""
    }

    // Для rename и mkdir: они не разворачивают шаблоны
    static func exact(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func run(_ site: Site, _ password: String, _ commands: [String]) async throws -> String {
        // Перенос строки в имени стал бы отдельной командой, в том числе локальной (!)
        if commands.contains(where: { $0.unicodeScalars.contains { $0 == "\n" || $0 == "\r" } }) {
            throw Failure(errorDescription: "Имя содержит перенос строки: операция отменена")
        }
        if commands.contains(where: { c in !c.hasPrefix("rename ") && !c.hasPrefix("mkdir ") && ["\\*", "\\?", "\\[", "\\]"].contains { c.contains($0) } }) {
            throw Failure(errorDescription: "Имена с * ? [ ] не поддерживаются. Сначала переименуйте файл или папку.")
        }
        return try await Task.detached {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: dir) }
            let batch = dir.appendingPathComponent("batch")
            let out = dir.appendingPathComponent("out")
            let err = dir.appendingPathComponent("err")
            try (commands.joined(separator: "\n") + "\n").write(to: batch, atomically: true, encoding: .utf8)
            fm.createFile(atPath: out.path, contents: nil)
            fm.createFile(atPath: err.path, contents: nil)

            // Одна постоянная SSH-сессия на сервер; операции идут через неё
            try fm.createDirectory(atPath: NSHomeDirectory() + "/.ssh", withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            var env = ProcessInfo.processInfo.environment
            if !password.isEmpty {
                let ask = dir.appendingPathComponent("askpass")
                fm.createFile(atPath: dir.appendingPathComponent("secret").path, contents: Data(password.utf8),
                              attributes: [.posixPermissions: 0o600])
                try "#!/bin/sh\ncase \"$1\" in *assword*|*assphrase*) cat \"$(dirname \"$0\")/secret\";; esac\n".write(to: ask, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ask.path)
                env["SSH_ASKPASS"] = ask.path
                env["SSH_ASKPASS_REQUIRE"] = "force"
            }
            var common = ["-oStrictHostKeyChecking=yes", "-oNumberOfPasswordPrompts=1", "-oConnectTimeout=10",
                          "-oServerAliveInterval=30", "-oControlPath=\(NSHomeDirectory())/.ssh/sp-%C",
                          "-oUser=\(site.user)"]
            // С ключом пароль серверу не предлагается: фраза остаётся на Mac
            if !site.key.isEmpty {
                common += ["-oPasswordAuthentication=no", "-oKbdInteractiveAuthentication=no",
                           "-i", (site.key as NSString).expandingTildeInPath]
            }
            func start(_ path: String, _ args: [String]) throws -> Int32 {
                fm.createFile(atPath: out.path, contents: nil)
                fm.createFile(atPath: err.path, contents: nil)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.environment = env
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = try FileHandle(forWritingTo: out)
                p.standardError = try FileHandle(forWritingTo: err)
                try p.run()
                p.waitUntilExit()
                return p.terminationStatus
            }
            let target = ["--", site.host]
            var status: Int32 = 0
            if try tool("/usr/bin/ssh", ["-O", "check"] + common + ["-p", site.port] + target).code != 0 {
                status = try start("/usr/bin/ssh", common + ["-p", site.port, "-oControlMaster=yes",
                                   "-oControlPersist=3600", "-N", "-f"] + target)
            }
            if status == 0 {
                status = try start("/usr/bin/sftp", ["-oBatchMode=no"] + common + ["-P", site.port, "-b", batch.path] + target)
            }
            if status != 0 {
                let message = (try? String(contentsOf: err, encoding: .utf8)) ?? ""
                let hints = ["REMOTE HOST IDENTIFICATION": "Ключ сервера изменился. Возможна подмена, подключение остановлено.",
                    "Permission denied": "Доступ запрещён: проверьте пароль, ключ или права.",
                    "Connection refused": "Сервер отклонил соединение: проверьте порт и SFTP.",
                    "timed out": "Сервер не отвечает.", "Could not resolve": "Адрес сервера не найден."]
                let hint = hints.first { message.contains($0.key) }?.value ?? "Ошибка SFTP"
                throw Failure(errorDescription: "\(hint)\n\(message.suffix(400))")
            }
            return String(decoding: try Data(contentsOf: out), as: UTF8.self)
        }.value
    }

    static func parse(_ text: String) -> [Item] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
            guard f.count == 9, !line.hasPrefix("sftp>"), f[8] != ".", f[8] != "..", !f[8].contains("/") else { return nil }
            return Item(name: String(f[8]).components(separatedBy: f[0].hasPrefix("l") ? " -> " : "\n")[0], isDir: f[0].hasPrefix("d"),
                        size: Int64(f[4]) ?? 0, info: "\(f[5]) \(f[6]) \(f[7])")
        }
    }
}

func sorted(_ items: [Item]) -> [Item] {
    items.sorted {
        $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
}

func join(_ dir: String, _ name: String) -> String { (dir as NSString).appendingPathComponent(name) }

@MainActor final class Model: ObservableObject {
    @Published var sites: [Site] = (UserDefaults.standard.data(forKey: "sites"))
        .flatMap { try? JSONDecoder().decode([Site].self, from: $0) } ?? []
    @Published var localPath = NSHomeDirectory()
    @Published var remotePath = ""
    @Published var local: [Item] = []
    @Published var remote: [Item] = []
    @Published var connected: Site?
    @Published var busy: String?
    @Published var error: String?
    var password = ""
    @Published var showHidden = false
    @Published var progress: Double?
    @Published var plan: Plan?
    @Published var document: Document?
    var task: Task<Void, Never>?
    @Published var journal: [String] = []
    @Published var since: Date?
    @Published var pending: Edited?
    var edited: [Edited] = []
    @Published var hostKey: HostKey?

    func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(sites), forKey: "sites")
    }

    func work(_ title: String, _ body: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        busy = title
        task = Task {
            log(title)
            do { try await body(); log("Готово") }
            catch is CancellationError { log("Отменено") }
            catch { self.error = error.localizedDescription; log("Ошибка: " + error.localizedDescription) }
            busy = nil
        }
    }

    func loadLocal() {
        do {
            let fm = FileManager.default
            local = sorted(try fm.contentsOfDirectory(atPath: localPath)
                .map { name in
                    let a = try? fm.attributesOfItem(atPath: join(localPath, name))
                    var isDir: ObjCBool = false
                    _ = fm.fileExists(atPath: join(localPath, name), isDirectory: &isDir)
                    let date = (a?[.modificationDate] as? Date)?.formatted(date: .abbreviated, time: .shortened)
                    return Item(name: name, isDir: isDir.boolValue,
                                size: (a?[.size] as? Int64) ?? 0, info: date ?? "")
                })
        } catch {
            local = []
            self.error = error.localizedDescription
        }
    }

    func exec(_ commands: [String]) async throws -> String {
        guard let site = connected else { throw Failure(errorDescription: "Нет подключения") }
        return try await runRemote(site, password, commands)
    }

    func list(_ path: String) async throws -> [Item] {
        sorted(SFTP.parse(try await exec(["cd \(SFTP.quote(path))", "ls -la"])))
    }

    func open(_ path: String) {
        work("Открытие папки…") {
            self.remote = try await self.list(path)
            self.remotePath = path
        }
    }

    func connect(_ site: Site, _ password: String) {
        work("Подключение…") {
            self.connected = nil
            self.remote = []
            self.remotePath = ""
            if site.proto == "ftps" && site.port == "22" {
                throw Failure(errorDescription: "Порт 22 — это SSH. Выберите протокол SFTP, а для FTPS порт 21.")
            }
            if site.proto != "ftps", let key = try await SSHKeys.unknown(site, password) {
                self.hostKey = key
                return
            }
            let text = try await runRemote(site, password, ["pwd"])
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("Remote working directory: ") })
            else { throw Failure(errorDescription: "Сервер не сообщил текущую папку") }
            self.connected = site
            self.password = password
            var start = String(line.dropFirst("Remote working directory: ".count))
            if let folder = site.folder, !folder.isEmpty { start = folder }
            self.remote = try await self.list(start)
            self.remotePath = start
            self.since = Date()
        }
    }

    func disconnect() {
        if let site = connected, site.proto != "ftps" { SSHKeys.close(site) }
        connected = nil
        since = nil
        password = ""
        remote = []
        remotePath = ""
    }

    func transfer(_ names: Set<String>, upload: Bool) {
        let items = (upload ? local : remote).filter { names.contains($0.name) }
        let from = upload ? localPath : remotePath
        let to = upload ? remotePath : localPath
        work(upload ? "Загрузка на сервер…" : "Скачивание…") {
            let jobs = items.map {
                Job(name: $0.name, command: "\(upload ? "put" : "get") -p \($0.isDir ? "-r " : "")\(SFTP.quote(join(from, $0.name))) \(SFTP.quote(to + "/"))", trash: upload || $0.isDir ? nil : join(to, $0.name))
            }
            try await self.runQueue(upload ? "Загрузка" : "Скачивание", jobs)
            if upload { self.remote = try await self.list(self.remotePath) } else { self.loadLocal() }
        }
    }

    func removeRemote(_ item: Item, in dir: String) async throws {
        let path = join(dir, item.name)
        if item.isDir {
            for child in try await list(path) { try await removeRemote(child, in: path) }
            _ = try await exec(["rmdir \(SFTP.quote(path))"])
        } else {
            _ = try await exec(["rm \(SFTP.quote(path))"])
        }
    }
}

struct Pane: View {
    @ObservedObject var model: Model
    let isRemote: Bool
    @State private var selection = Set<String>()
    @State private var newName = ""
    @State private var renaming: String?
    @State private var creating = false
    @State private var deleting = false
    @State private var overwriting = false

    @State private var back: [String] = []
    @State private var forward: [String] = []
    @State private var step = 0
    @State private var typed = ""

    var path: String { isRemote ? model.remotePath : model.localPath }
    var items: [Item] {
        (isRemote ? model.remote : model.local).filter { model.showHidden || !$0.name.hasPrefix(".") }
    }
    @State private var dropped: String?
    @State private var chmodName: String?
    @State private var mode = "644"

    // Принимает файлы из Finder и объекты из соседней панели
    func receive(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if files.isEmpty {
            _ = providers.first?.loadObject(ofClass: String.self) { text, _ in
                if let text { DispatchQueue.main.async { _ = drop(text) } }
            }
            return !providers.isEmpty
        }
        guard isRemote, model.connected != nil else { return false }
        Task {
            var urls: [URL] = []
            for file in files {
                let url: URL? = await withCheckedContinuation { done in
                    _ = file.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            model.offerUpload(urls)
        }
        return true
    }

    func drop(_ payload: String) -> Bool {
        guard payload.first == (isRemote ? "L" : "R"), model.connected != nil else { return false }
        let name = String(payload.dropFirst())
        if (isRemote ? model.remote : model.local).contains(where: { $0.name == name }) { dropped = name }
        else { model.transfer([name], upload: isRemote) }
        return true
    }

    func go(_ p: String) {
        selection = []
        step = 0
        if isRemote { model.open(p) } else { model.localPath = p; model.loadLocal() }
    }

    func history(_ direction: Int) {
        guard let target = direction < 0 ? back.last : forward.last else { return }
        go(target)
        step = direction
    }

    func openTyped() {
        var p = isRemote ? typed : (typed as NSString).expandingTildeInPath
        if !p.hasPrefix("/") { p = join(path, p) }
        var isDir: ObjCBool = false
        if !isRemote && !(FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue) {
            model.error = "Такой папки нет"
        } else { go(p) }
    }

    func moved(_ old: String, _ new: String) {
        typed = new
        selection = []
        guard !old.isEmpty, !new.isEmpty, old != new else { return }
        if step < 0 { _ = back.popLast(); forward.append(old) }
        else if step > 0 { _ = forward.popLast(); back.append(old) }
        else { back.append(old); forward = [] }
        step = 0
    }

    func icon(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }.help(help)
    }

    func send() {
        let target = isRemote ? model.local : model.remote
        if target.contains(where: { selection.contains($0.name) }) { overwriting = true }
        else { model.transfer(selection, upload: !isRemote) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                icon("chevron.left", "Назад") { history(-1) }.disabled(back.isEmpty)
                icon("chevron.right", "Вперёд") { history(1) }.disabled(forward.isEmpty)
                icon("arrow.up", "На уровень выше") { go((path as NSString).deletingLastPathComponent) }
                icon("house", "Домашняя папка") {
                    go(isRemote ? (model.connected?.folder).flatMap { $0.isEmpty ? nil : $0 } ?? "." : NSHomeDirectory())
                }
                TextField("Путь к папке, затем Enter", text: $typed)
                    .textFieldStyle(.roundedBorder).onSubmit(openTyped)
                icon("arrow.clockwise", "Обновить") { go(path) }
            }
            .padding([.horizontal, .top], 8)
            HStack {
                Label(isRemote ? "Сервер" : "Этот Mac", systemImage: isRemote ? "server.rack" : "laptopcomputer").font(.headline)
                Spacer()
                icon("folder.badge.plus", "Новая папка") { newName = ""; creating = true }
                icon("trash", "Удалить") { deleting = true }.disabled(selection.isEmpty)
                Button(isRemote ? "Скачать" : "Загрузить") { send() }
                    .disabled(selection.isEmpty || model.connected == nil)
            }
            .padding(8)
            Table(of: Item.self, selection: $selection) {
                TableColumn("Имя") { f in
                    Label(f.name, systemImage: f.isDir ? "folder.fill" : "doc")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                TableColumn("Размер") { f in
                    Text(f.isDir ? "—" : ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file))
                        .foregroundStyle(.secondary)
                }.width(80)
                TableColumn("Изменён") { f in Text(f.info).foregroundStyle(.secondary) }.width(130)
            } rows: {
                ForEach(items) { f in
                    TableRow(f).itemProvider { NSItemProvider(object: ((isRemote ? "R" : "L") + f.name) as NSString) }
                }
            }
            .onDrop(of: [.fileURL, .plainText], isTargeted: nil, perform: receive)
            .contextMenu(forSelectionType: String.self) { ids in
                if !ids.isEmpty {
                    Button(isRemote ? "Скачать" : "Загрузить") { selection = ids; send() }
                        .disabled(model.connected == nil)
                    if ids.count == 1 {
                        Button("Переименовать…") { renaming = ids.first; newName = ids.first ?? "" }
                    }
                    if ids.count == 1, let file = items.first(where: { ids.contains($0.name) && !$0.isDir }) {
                        Button("Открыть") { model.openFile(join(path, file.name), isRemote: isRemote) }
                        Button("Открыть в программе…") {
                            if let app = chooseApp() { model.openFile(join(path, file.name), isRemote: isRemote, app: app) }
                        }
                    }
                    if isRemote && ids.count == 1, let item = items.first(where: { ids.contains($0.name) }) {
                        if !item.isDir {
                            Button("Редактировать") { model.edit(join(path, item.name), size: item.size) }
                        }
                        Button("Права доступа…") { mode = item.isDir ? "755" : "644"; chmodName = item.name }
                    }
                    Button(isRemote ? "Удалить…" : "Переместить в Корзину…", role: .destructive) {
                        selection = ids; deleting = true
                    }
                }
            } primaryAction: { ids in
                if let item = items.first(where: { ids.contains($0.name) }) {
                    if item.isDir { go(join(path, item.name)) }
                    else if UserDefaults.standard.string(forKey: "doubleClick") == "copy" { selection = ids; send() }
                    else { model.openFile(join(path, item.name), isRemote: isRemote) }
                }
            }
        }
        .disabled(isRemote && model.connected == nil)
        .onChange(of: path, initial: true) { old, new in moved(old, new) }
        .onChange(of: model.connected?.id) { if isRemote { back = []; forward = []; selection = [] } }
        .confirmationDialog("Заменить «\(dropped ?? "")»?", isPresented: Binding(get: { dropped != nil }, set: { if !$0 { dropped = nil } })) {
            Button("Заменить", role: .destructive) { if let name = dropped { model.transfer([name], upload: isRemote) } }
        }
        .alert("Права доступа", isPresented: Binding(get: { chmodName != nil }, set: { if !$0 { chmodName = nil } })) {
            TextField("Например, 644", text: $mode)
            Button("Применить") {
                guard let name = chmodName else { return }
                guard (3...4).contains(mode.count), mode.allSatisfy({ "01234567".contains($0) })
                else { model.error = "Права задаются 3–4 цифрами от 0 до 7"; return }
                let target = join(path, name), value = mode
                model.work("Изменение прав…") {
                    _ = try await model.exec(["chmod \(value) \(SFTP.quote(target))"])
                    model.remote = try await model.list(model.remotePath)
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Новая папка", isPresented: $creating) {
            TextField("Имя", text: $newName)
            Button("Создать") { create() }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Переименовать", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Новое имя", text: $newName)
            Button("Переименовать") { if let old = renaming { rename(old) } }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Удалить выбранное (\(selection.count))?", isPresented: $deleting) {
            Button("Удалить", role: .destructive) { remove() }
        } message: {
            Text("\(selection.sorted().prefix(10).joined(separator: ", "))\n" + (isRemote ? "На сервере удаление безвозвратное, папки удаляются со всем содержимым." : "Объекты попадут в Корзину."))
        }
        .confirmationDialog("Заменить существующие объекты?", isPresented: $overwriting) {
            Button("Заменить", role: .destructive) { model.transfer(selection, upload: !isRemote) }
        }
    }

    func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\n") && !items.contains { $0.name == name }
    }

    func create() {
        guard valid(newName) else { model.error = "Имя недопустимо или уже занято"; return }
        let target = join(path, newName)
        if isRemote {
            model.work("Создание…") {
                _ = try await model.exec(["mkdir \(SFTP.exact(target))"])
                model.remote = try await model.list(model.remotePath)
            }
        } else {
            do { try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false) }
            catch { model.error = error.localizedDescription }
            model.loadLocal()
        }
    }

    func rename(_ old: String) {
        guard valid(newName) else { model.error = "Имя недопустимо или уже занято"; return }
        let a = join(path, old), b = join(path, newName)
        selection = []
        if isRemote {
            model.work("Переименование…") {
                _ = try await model.exec(["rename \(SFTP.exact(a)) \(SFTP.exact(b))"])
                model.remote = try await model.list(model.remotePath)
            }
        } else {
            do { try FileManager.default.moveItem(atPath: a, toPath: b) }
            catch { model.error = error.localizedDescription }
            model.loadLocal()
        }
    }

    func remove() {
        let chosen = items.filter { selection.contains($0.name) }
        let dir = path
        selection = []
        if isRemote {
            model.work("Удаление…") {
                for item in chosen { try await model.removeRemote(item, in: dir) }
                model.remote = try await model.list(dir)
            }
        } else {
            do {
                for item in chosen {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: join(dir, item.name)), resultingItemURL: nil)
                }
            } catch { model.error = error.localizedDescription }
            model.loadLocal()
        }
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var draft = Site()
    @State private var password = ""
    @State private var editing = false
    @AppStorage("showStatus") private var showStatus = true
    @State private var doomed: Site?

    func edit(_ site: Site) {
        draft = site
        password = Keychain.load(site.id)
        editing = true
    }

    var body: some View {
        NavigationSplitView {
            List {
                Section("Серверы") {
                    ForEach(model.sites) { site in
                        Button { model.connect(site, Keychain.load(site.id)) } label: {
                            Label(site.title,
                                  systemImage: model.connected?.id == site.id ? "bolt.horizontal.circle.fill" : "server.rack")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Подключиться") { model.connect(site, Keychain.load(site.id)) }
                            Button("Изменить…") { edit(site) }
                            Button("Дублировать") {
                                var copy = site
                                copy.id = UUID()
                                copy.name = site.title + " (копия)"
                                Keychain.save(Keychain.load(site.id), copy.id)
                                model.sites.append(copy)
                                model.persist()
                            }
                            Button("Удалить…", role: .destructive) { doomed = site }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack {
                    if model.connected != nil {
                        Button("Отключиться") { model.disconnect() }.disabled(model.busy != nil)
                    }
                    Button { edit(Site()) } label: {
                        Label("Добавить сервер", systemImage: "plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                }
                .padding(10)
            }
            .confirmationDialog("Удалить сервер «\(doomed?.title ?? "")» и его пароль?",
                isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } })) {
                Button("Удалить", role: .destructive) {
                    guard let site = doomed else { return }
                    Keychain.save("", site.id)
                    model.sites.removeAll { $0.id == site.id }
                    model.persist()
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            VStack(spacing: 0) {
                HSplitView {
                    Pane(model: model, isRemote: false).frame(minWidth: 380)
                    Pane(model: model, isRemote: true).frame(minWidth: 380)
                }
                .disabled(model.busy != nil)
                if let busy = model.busy {
                    HStack {
                        if let value = model.progress { ProgressView(value: value).frame(width: 160) }
                        else { ProgressView().controlSize(.small) }
                        Text(busy).lineLimit(1)
                        Spacer()
                        Button("Отменить") { model.task?.cancel() }
                    }.padding(8)
                }
                if showStatus { Divider(); StatusPanel(model: model) }
            }
            .toolbar {
                Toggle(isOn: $showStatus) { Label("Панель состояния", systemImage: "rectangle.bottomthird.inset.filled") }
                SettingsLink { Label("Настройки", systemImage: "gearshape") }
                Toggle(isOn: $model.showHidden) { Label("Скрытые файлы", systemImage: "eye") }
                Menu {
                    Button("С Mac на сервер") { model.compare(upload: true) }
                    Button("С сервера на Mac") { model.compare(upload: false) }
                } label: { Label("Синхронизировать", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(model.connected == nil || model.busy != nil)
                Button { model.openTerminal() } label: { Label("Терминал", systemImage: "terminal") }
                    .disabled(model.connected == nil || model.connected?.proto == "ftps")
            }
            .navigationTitle("SkyPort")
        }
        .onAppear { model.loadLocal() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.disconnect()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                model.checkEdited()
            }
        }
        .confirmationDialog("Загрузить изменения «\(model.pending?.local.lastPathComponent ?? "")» на сервер?",
            isPresented: Binding(get: { model.pending != nil }, set: { if !$0 { model.pending = nil } })) {
            Button("Загрузить и заменить") { if let file = model.pending { model.sendBack(file) } }
        }
        .alert("Не получилось", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
        .sheet(item: $model.document) { Editor(model: model, document: $0) }
        .confirmationDialog("Передать объектов: \(model.plan?.jobs.count ?? 0)?",
            isPresented: Binding(get: { model.plan != nil }, set: { if !$0 { model.plan = nil } })) {
            Button("Синхронизировать") { if let plan = model.plan { model.synchronize(plan) } }
        } message: {
            Text("Существующие файлы с теми же именами будут заменены: \(model.plan?.jobs.prefix(8).map(\.name).joined(separator: ", ") ?? "")")
        }
        .confirmationDialog("Новый сервер. Сверьте отпечаток ключа.",
            isPresented: Binding(get: { model.hostKey != nil }, set: { if !$0 { model.hostKey = nil } })) {
            Button("Доверять и подключиться") {
                guard let key = model.hostKey else { return }
                do { try SSHKeys.trust(key); model.connect(key.site, key.password) }
                catch { model.error = error.localizedDescription }
            }
        } message: { Text(model.hostKey?.prints ?? "") }
        .sheet(isPresented: $editing) {
            Form {
                TextField("Название", text: Binding(get: { draft.name ?? "" }, set: { draft.name = $0 }))
                Picker("Протокол", selection: Binding(get: { draft.proto ?? "sftp" },
                    set: { draft.proto = $0; draft.port = $0 == "ftps" ? "21" : "22" })) {
                    Text("FTPS (шифрованный FTP)").tag("ftps")
                    Text("SFTP (через SSH)").tag("sftp")
                }
                TextField("Адрес сервера", text: $draft.host)
                TextField("Пользователь", text: $draft.user)
                TextField("Порт", text: $draft.port)
                TextField("Папка на сервере при входе", text: Binding(get: { draft.folder ?? "" }, set: { draft.folder = $0 }))
                SecureField("Пароль или фраза ключа", text: $password)
                if draft.proto != "ftps" {
                    TextField("Файл ключа (необязательно)", text: $draft.key, prompt: Text("~/.ssh/id_ed25519"))
                }
            }
            .formStyle(.grouped)
            .frame(width: 580)
            .frame(minHeight: 440)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { editing = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        if let i = model.sites.firstIndex(where: { $0.id == draft.id }) { model.sites[i] = draft }
                        else { model.sites.append(draft) }
                        Keychain.save(password, draft.id)
                        model.persist()
                        editing = false
                        model.connect(draft, password)
                    }
                    .disabled(draft.host.isEmpty || draft.user.isEmpty || Int(draft.port) == nil)
                }
            }
        }
    }
}

@main struct SkyPortApp: App {
    var body: some Scene {
        WindowGroup { ContentView().frame(minWidth: 1000, minHeight: 560) }
        Settings { Preferences() }
    }
}
