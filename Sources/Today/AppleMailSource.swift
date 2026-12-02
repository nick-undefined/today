import CryptoKit
import Foundation

/// Recent inbox messages from the macOS Mail app (every account it has), read via JavaScript for Automation.
/// Mail has no public API, so this asks Mail over Apple Events; macOS prompts once for Automation permission.
actor AppleMailSource {
    private var previews: [String: String] = [:]   // messageId → body preview

    /// Bulk-fetches headers for inbox messages from the last N days, then body previews for the newest ones
    /// not already cached. Prints a JSON array.
    private static let script = #"""
    function run(argv) {
      const days = parseInt(argv[0]), max = parseInt(argv[1]);
      const known = new Set((argv[2] || '').split('\n').filter(Boolean));
      const Mail = Application('Mail');
      const cutoff = new Date(Date.now() - days * 86400000);
      const ms = Mail.inbox.messages.whose({ dateReceived: { _greaterThan: cutoff } });
      const ids = ms.messageId();
      if (ids.length === 0) return '[]';
      const subj = ms.subject(), from = ms.sender(), dates = ms.dateReceived(),
            read = ms.readStatus(), flagged = ms.flaggedStatus(), junk = ms.junkMailStatus();
      const order = ids.map((_, i) => i).sort((a, b) => dates[b] - dates[a]).slice(0, max * 3);
      let previewsLeft = max;
      return JSON.stringify(order.filter(i => !junk[i]).map(i => {
        let preview = null;
        if (!known.has(ids[i]) && previewsLeft > 0) {
          previewsLeft--;
          try { preview = (ms[i].content() || '').replace(/\s+/g, ' ').trim().slice(0, 400); } catch (e) { preview = ''; }
        }
        return { id: ids[i], subject: subj[i] || '', from: from[i] || '', date: dates[i].toISOString(),
                 read: read[i], flagged: flagged[i], preview: preview };
      }));
    }
    """#

    func fetch() async throws -> [InboxItem] {
        let max = AppSettings.mailMax
        let data = try await Self.osascript(Self.script, args: ["14", "\(max)", previews.keys.joined(separator: "\n")])
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [JSON] else {
            throw AppError("Couldn't read Mail's response")
        }

        // Group replies/forwards into conversations by normalised subject, newest message first.
        var groups: [String: [JSON]] = [:]
        var order: [String] = []
        for r in rows {
            guard let id = r.str("id") else { continue }
            if let p = r.str("preview") { previews[id] = p }
            let key = Self.normalise(r.str("subject") ?? "")
            let groupKey = key.isEmpty ? id : key
            if groups[groupKey] == nil { order.append(groupKey) }
            groups[groupKey, default: []].append(r)
        }

        let items: [InboxItem] = order.prefix(max).compactMap { key in
            guard let msgs = groups[key], let newest = msgs.first, let msgID = newest.str("id") else { return nil }
            let from = newest.str("from") ?? ""
            let unread = msgs.contains { $0.bool("read") == false }
            var meta: [String: String] = ["from": from, "messages_in_conversation": "\(msgs.count)"]
            if msgs.contains(where: { $0.bool("flagged") == true }) { meta["flagged"] = "true" }
            if msgs.count > 1 { meta["unread_in_conversation"] = "\(msgs.filter { $0.bool("read") == false }.count)" }

            return InboxItem(
                id: "mail:" + Self.hash(key),
                source: .mail,
                kind: "email",
                title: (newest.str("subject")).flatMap { $0.isEmpty ? nil : $0 } ?? "(no subject)",
                subtitle: Self.displayName(from) + (msgs.count > 1 ? " · \(msgs.count) messages" : ""),
                detail: previews[msgID] ?? "",
                date: Dates.parse(newest.str("date")),
                url: Self.messageURL(msgID),
                isUnread: unread,
                version: msgID + (unread ? "" : "#read"),
                meta: meta
            )
        }

        let live = Set(rows.compactMap { $0.str("id") })
        previews = previews.filter { live.contains($0.key) }
        return items
    }

    // MARK: Helpers

    private static func osascript(_ script: String, args: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-l", "JavaScript", "-e", script] + args
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do { try p.run() } catch { cont.resume(throwing: error); return }

                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                killer.cancel()

                guard p.terminationStatus == 0 else {
                    if errText.contains("-1743") || errText.localizedCaseInsensitiveContains("not authori") {
                        cont.resume(throwing: AppError("Allow Today to control Mail in System Settings → Privacy & Security → Automation"))
                    } else if p.terminationReason == .uncaughtSignal {
                        cont.resume(throwing: AppError("Mail took too long to respond"))
                    } else {
                        cont.resume(throwing: AppError("Mail: \(errText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))"))
                    }
                    return
                }
                cont.resume(returning: data)
            }
        }
    }

    private static func normalise(_ subject: String) -> String {
        var s = subject.lowercased().trimmingCharacters(in: .whitespaces)
        while let r = s.range(of: #"^(re|fwd?|fw|aw|sv|wg)(\[\d+\])?\s*:\s*"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s
    }

    private static func displayName(_ from: String) -> String {
        let name = from.components(separatedBy: "<").first?
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
        return name.isEmpty ? from.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) : name
    }

    /// message:// URLs open the exact message in Mail.
    private static func messageURL(_ messageID: String) -> URL? {
        let bare = messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        let encoded = "<\(bare)>".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bare
        return URL(string: "message://\(encoded)")
    }

    private static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}
