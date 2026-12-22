import SwiftUI
import UniformTypeIdentifiers

struct PasswordSettings: View {
    @ObservedObject private var vault = Vault.shared
    @State private var open = false
    @State private var shown: Set<UUID> = []
    @State private var search = ""
    @State private var message = ""
    @State private var isProblem = false
    @State private var busy = false
    @State private var removing: Login?

    private var list: [Login] {
        let q = search.lowercased()
        return vault.logins.filter { q.isEmpty || $0.host.lowercased().contains(q) || $0.user.lowercased().contains(q) }
            .sorted { ($0.host, $0.user) < ($1.host, $1.user) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if open { contents } else { locked }
            Divider()
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(isProblem ? Color.red : .secondary).frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 16) }
            HStack {
                Menu("Import") { Button("From Arc", action: importArc); Button("From a File…", action: importFile) }.fixedSize().disabled(busy)
                if open { Button("Export…", action: export).disabled(vault.logins.isEmpty) }
                Spacer()
                if open { Button("Lock", action: lock) }
            }.padding(16)
        }
        .onDisappear(perform: lock)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { if ($0.object as? NSWindow)?.title == "Settings" { lock() } }
        .onChange(of: vault.isOpen) { _, now in if !now { lock() } }
        .alert("Delete this password?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { l in
            Button("Delete", role: .destructive) { vault.remove(l) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.host)  \($0.user)\nThis can’t be undone.") }
    }

    private var locked: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill").font(.system(size: 34)).foregroundStyle(.secondary)
            Text(vault.logins.isEmpty ? "No Saved Passwords" : "Passwords Are Locked").font(.title3.weight(.semibold))
            Text(vault.damage ?? (vault.logins.isEmpty ? "Passwords you save or import appear here." : "Use Touch ID or your Mac’s password to see \(vault.logins.count) passwords.")).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !vault.logins.isEmpty { Button("Unlock", action: unlock).controlSize(.large).keyboardShortcut(.defaultAction) }
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var contents: some View {
        VStack(spacing: 0) {
            TextField("Search \(vault.logins.count) passwords", text: $search).textFieldStyle(.roundedBorder).padding([.horizontal, .top], 16).padding(.bottom, 8)
            List {
                ForEach(list) { row($0) }
                if !vault.never.isEmpty && search.isEmpty {
                    Section("Never Saved") {
                        ForEach(vault.never, id: \.self) { s in HStack { Text(s); Spacer(); Button("Remove") { vault.setNever(s, false) } } }
                    }
                }
            }
        }
    }

    private func row(_ l: Login) -> some View {
        HStack(spacing: 10) {
            if let i = URL(string: l.site).flatMap(Favicons.cached) { Image(nsImage: i).resizable().frame(width: 18, height: 18) } else { Image(systemName: "globe").foregroundStyle(.secondary).frame(width: 18) }
            VStack(alignment: .leading, spacing: 2) {
                Text(l.host).lineLimit(1)
                Text(l.user.isEmpty ? "No user name" : l.user).font(.callout).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
            }
            Spacer()
            if shown.contains(l.id) { Text(vault.password(of: l) ?? "Can’t be read").font(.body.monospaced()).textSelection(.enabled).lineLimit(1) } else { Text("••••••••").foregroundStyle(.secondary) }
            Group {
                Button { if shown.remove(l.id) == nil { shown.insert(l.id) } } label: { Image(systemName: shown.contains(l.id) ? "eye.slash" : "eye") }.help(shown.contains(l.id) ? "Hide Password" : "Show Password")
                Button { copy(l) } label: { Image(systemName: "doc.on.doc") }.help("Copy Password")
                Button { removing = l } label: { Image(systemName: "trash") }.help("Delete Password")
            }.buttonStyle(.borderless)
        }.padding(.vertical, 3)
    }

    // MARK: Actions

    private func say(_ s: String, problem: Bool = false) { message = s; isProblem = problem }
    private func lock() { if open { open = false; vault.close() }; shown = []; search = "" }
    /// Always asks, even if a page was just filled in.
    private func unlock() { vault.open(to: "show your saved passwords", fresh: true) { ok, problem in open = ok; say(problem ?? "", problem: true) } }

    /// Hidden from clipboard managers that respect it, and gone after a minute.
    private func copy(_ l: Login) {
        guard let p = vault.password(of: l) else { return }
        let b = NSPasteboard.general
        b.clearContents(); b.setString(p, forType: .string); b.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        let n = b.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { if b.changeCount == n { b.clearContents() } }
        say("Copied. The clipboard is cleared in a minute.")
    }

    private func importArc() {
        busy = true; say("When macOS asks, enter your Mac’s password and choose Allow, so Parabola can read Arc’s passwords.")
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try PasswordFiles.fromArc() }
            DispatchQueue.main.async { busy = false; finish(r.map { ($0.entries, $0.unreadable) }) }
        }
    }
    private func importFile() {
        let o = NSOpenPanel(); o.allowedContentTypes = [.commaSeparatedText]; o.message = "Choose a CSV file exported from Safari, Chrome, Firefox or a password manager."
        guard o.runModal() == .OK, let u = o.url else { return }
        finish(Result { (try PasswordFiles.fromCSV(String(contentsOf: u, encoding: .utf8)), 0) })
    }
    private func finish(_ r: Result<([Vault.Entry], Int), Error>) {
        do {
            let (entries, unreadable) = try r.get(), n = try vault.add(entries, replacing: false), same = entries.count - n
            say("Imported \(n) passwords." + (same > 0 ? " Skipped \(same) that were already saved." : "") + (unreadable > 0 ? " \(unreadable) couldn’t be read." : ""), problem: unreadable > 0)
        } catch { say(error.localizedDescription, problem: true) }
    }
    private func export() {
        let p = NSSavePanel(); p.allowedContentTypes = [.commaSeparatedText]; p.nameFieldStringValue = "Parabola Passwords.csv"
        p.message = "Anyone who opens this file can read your passwords. Delete it when you’re done."
        guard p.runModal() == .OK, let u = p.url else { return }
        let rows = vault.logins.compactMap { l in vault.password(of: l).map { (l, $0) } }
        do {
            guard rows.count == vault.logins.count else { throw PasswordFiles.Problem(errorDescription: "Nothing was exported, because some passwords couldn’t be read.") }
            try PasswordFiles.csv(rows).write(to: u, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
            say("Exported \(rows.count) passwords.")
        } catch { say(error.localizedDescription, problem: true) }
    }
}
