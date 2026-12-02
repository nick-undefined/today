import Foundation

/// Slack via a user token (xoxp-…). Pulls in whichever feeds are switched on in Settings:
/// unread DMs, channels with unread messages, unread threads, unread @-mentions, and messages with reminders.
///
/// Slack's public API has no "unread counts" call, so each feed works from what it does offer:
/// - DMs: conversations.info → last_read, then the history after it.
/// - Channels: a search for recent activity picks which member channels to check, then the same last_read check.
/// - Threads: your recent messages and @-mentions identify threads; conversations.replies reports each thread's last_read.
/// - Reminders: reminders.list, plus saved-for-later messages that carry a due date.
actor SlackSource {
    private var selfID: String?
    private var teamID: String?
    private var userNames: [String: String] = [:]
    private var memberChannels: [String: String] = [:]   // id → name
    private var memberChannelsAt = Date.distantPast
    private var unreadChannels: Set<String> = []          // re-checked each refresh until read
    private var unreadThreads: Set<String> = []           // "channel|thread_ts", re-checked until read
    private(set) var warnings: [String] = []
    /// Permissions Slack said were missing during this fetch (per-channel errors are otherwise skipped quietly).
    private var missingScopes: Set<String> = []

    private let channelCap = 40
    private let threadCap = 25

    func fetch() async throws -> [InboxItem] {
        warnings = []
        missingScopes = []
        if selfID == nil {
            let auth = try await call("auth.test")
            selfID = auth.str("user_id")
            teamID = auth.str("team_id")
        }

        let feeds = SlackFeed.allCases.filter { AppSettings.isEnabled($0) }
        var items: [InboxItem] = []
        for feed in feeds {
            do {
                switch feed {
                case .dms: items += try await unreadDMs()
                case .channels: items += try await unreadChannelItems()
                case .threads: items += try await unreadThreadItems()
                case .mentions: items += try await mentionItems()
                case .reminders: items += try await reminderItems()
                }
            } catch {
                warnings.append("\(feed.label): \(error.localizedDescription)")
            }
        }
        if !missingScopes.isEmpty {
            warnings = warnings.filter { !$0.contains("missing_scope") }
            warnings.insert("Your Slack token needs these permissions: \(missingScopes.sorted().joined(separator: ", ")). Add them in your Slack app's OAuth & Permissions, then reinstall it and paste the new token.", at: 0)
        }
        if items.isEmpty, !feeds.isEmpty, warnings.count == feeds.count, missingScopes.isEmpty {
            throw AppError(warnings.joined(separator: "; "))
        }
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    // MARK: - Unread DMs

    private func unreadDMs() async throws -> [InboxItem] {
        let convs = try await call("users.conversations", [
            "types": "im,mpim", "exclude_archived": "true", "limit": "200",
        ]).arr("channels").filter { $0.bool("is_user_deleted") != true }

        return await mapConcurrent(Array(convs.prefix(60)), limit: 4) { conv -> InboxItem? in
            guard let ch = conv.str("id"),
                  let unread = await self.unreadMessages(in: ch), let newest = unread.messages.first,
                  let ts = newest.str("ts")
            else { return nil }

            let isGroup = conv.bool("is_mpim") == true
            let name = isGroup
                ? Self.mpimName(conv.str("name") ?? "group")
                : await self.userName(conv.str("user") ?? newest.str("user") ?? "")
            return InboxItem(
                id: "slack:dm:\(ch)",
                source: .slack,
                kind: isGroup ? "group_dm" : "dm",
                title: isGroup ? "Group DM: \(name)" : "DM from \(name)",
                subtitle: unread.countLabel,
                detail: await self.preview(unread.messages),
                date: Self.date(ts),
                url: await self.deepLink(ch),
                isUnread: true,
                version: ts,
                meta: ["unread_count": unread.countLabel]
            )
        }
    }

    // MARK: - Channels with unread messages

    private func unreadChannelItems() async throws -> [InboxItem] {
        try await refreshMemberChannels()
        guard let me = selfID else { return [] }

        // Recent activity tells us which channels are worth checking; previously-unread ones are always re-checked.
        var candidates = unreadChannels.filter { memberChannels[$0] != nil }
        if let recent = try? await search("after:\(Self.day(daysAgo: 2))", count: 100) {
            for m in recent {
                guard let ch = m.obj("channel"), let id = ch.str("id"), memberChannels[id] != nil else { continue }
                candidates.insert(id)
            }
        } else {
            candidates.formUnion(memberChannels.keys.sorted().prefix(channelCap))
        }

        let checked: [(String, InboxItem?)] = await mapConcurrent(Array(candidates.prefix(channelCap)), limit: 4) { ch in
            guard let unread = await self.unreadMessages(in: ch) else { return (ch, nil) }
            guard let newest = unread.messages.first, let ts = newest.str("ts") else { return (ch, nil) }
            let name = await self.channelName(ch)
            let texts = unread.messages.compactMap { $0.str("text") }
            let mentionsMe = texts.contains { $0.contains("<@\(me)>") }
            let broadcast = texts.contains { $0.contains("<!channel>") || $0.contains("<!here>") }

            var subtitle = unread.countLabel
            if mentionsMe { subtitle += " · mentions you" } else if broadcast { subtitle += " · @channel" }
            var meta = ["unread_count": unread.countLabel]
            if mentionsMe { meta["mentions_me"] = "true" }
            if broadcast { meta["channel_wide_ping"] = "true" }

            return (ch, InboxItem(
                id: "slack:ch:\(ch)",
                source: .slack,
                kind: "channel",
                title: "#\(name)",
                subtitle: subtitle,
                detail: await self.preview(unread.messages),
                date: Self.date(ts),
                url: await self.deepLink(ch),
                isUnread: true,
                version: ts,
                meta: meta
            ))
        }

        unreadChannels = Set(checked.filter { $0.1 != nil }.map(\.0))
        return checked.compactMap(\.1)
    }

    // MARK: - Unread threads

    private func unreadThreadItems() async throws -> [InboxItem] {
        guard let me = selfID else { return [] }
        let since = Self.day(daysAgo: 7)

        // Threads you've posted in (started or replied to). Threads where you were only @-mentioned belong to
        // the Mentions feed, so each can be switched off on its own.
        var roots: [String: (channel: String, ts: String, permalink: String?, channelName: String)] = [:]
        func add(_ m: JSON, allowTopLevel: Bool) {
            guard let ch = m.obj("channel"), let chID = ch.str("id"), let ts = m.str("ts") else { return }
            let permalink = m.str("permalink")
            let rootTS = permalink.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "thread_ts" }?.value }
            guard let root = rootTS ?? (allowTopLevel ? ts : nil) else { return }
            let name = ch.bool("is_im") == true || ch.bool("is_mpim") == true ? "a DM" : "#\(ch.str("name") ?? "channel")"
            roots["\(chID)|\(root)"] = (chID, root, permalink, name)
        }
        let mine = try await search("from:<@\(me)> after:\(since)", count: 40)
        mine.forEach { add($0, allowTopLevel: true) }
        for key in unreadThreads where roots[key] == nil {
            let parts = key.split(separator: "|").map(String.init)
            if parts.count == 2 { roots[key] = (parts[0], parts[1], nil, "#\(await channelName(parts[0]))") }
        }

        // Threads already known to be unread first, then the most recent.
        let ordered = roots.keys.sorted { a, b in
            let ua = unreadThreads.contains(a), ub = unreadThreads.contains(b)
            if ua != ub { return ua }
            return (roots[a]?.ts ?? "") > (roots[b]?.ts ?? "")
        }
        let checked: [(String, InboxItem?)] = await mapConcurrent(Array(ordered.prefix(threadCap)), limit: 4) { key in
            guard let r = roots[key],
                  let res = try? await self.call("conversations.replies", ["channel": r.channel, "ts": r.ts, "limit": "200"])
            else { return (key, nil) }
            let msgs = res.arr("messages")
            guard let parent = msgs.first, let lastRead = parent.str("last_read").flatMap(Double.init) else { return (key, nil) }
            let unread = msgs.dropFirst().filter {
                (Double($0.str("ts") ?? "") ?? 0) > lastRead && $0.str("user") != me && $0.str("subtype") == nil
            }
            guard let newest = unread.last, let ts = newest.str("ts") else { return (key, nil) }

            let parentText = await self.clean(parent.str("text") ?? "")
            let topic = parentText.isEmpty ? "thread" : "“\(parentText.prefix(50))\(parentText.count > 50 ? "…" : "")”"
            let n = unread.count
            let fallbackURL = await self.deepLink(r.channel)
            return (key, InboxItem(
                id: "slack:thread:\(key)",
                source: .slack,
                kind: "thread",
                title: "Thread in \(r.channelName): \(topic)",
                subtitle: "\(n) new \(n == 1 ? "reply" : "replies")",
                detail: await self.preview(Array(unread.reversed())),
                date: Self.date(ts),
                url: r.permalink.flatMap(URL.init(string:)) ?? fallbackURL,
                isUnread: true,
                version: ts,
                meta: ["new_replies": "\(n)", "started_by_me": parent.str("user") == me ? "true" : "false"]
            ))
        }

        unreadThreads = Set(checked.filter { $0.1 != nil }.map(\.0))
        return checked.compactMap(\.1)
    }

    // MARK: - Unread mentions (channels and threads)

    private func mentionItems() async throws -> [InboxItem] {
        guard let me = selfID else { return [] }
        let matches = try await search("<@\(me)> after:\(Self.day(daysAgo: 7))", count: 40)

        var channelRead: [String: Double] = [:]   // channel → last_read
        var threadRead: [String: Double?] = [:]   // "channel|thread_ts" → last_read (nil if not following)
        var items: [InboxItem] = []

        for m in matches.prefix(30) {
            guard let ch = m.obj("channel"), let chID = ch.str("id"),
                  ch.bool("is_im") != true, ch.bool("is_mpim") != true,       // DMs are covered by their own feed
                  let ts = m.str("ts"), let tsVal = Double(ts), m.str("user") != me
            else { continue }
            let permalink = m.str("permalink")
            let threadTS = permalink.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "thread_ts" }?.value }

            // Unread = newer than your last-read marker for the thread (if it's a reply) or the channel.
            let read: Double
            if let threadTS, threadTS != ts {
                let key = "\(chID)|\(threadTS)"
                if threadRead[key] == nil {
                    let res = try? await call("conversations.replies", ["channel": chID, "ts": threadTS, "limit": "1"])
                    threadRead[key] = .some(res?.arr("messages").first?.str("last_read").flatMap(Double.init))
                }
                // Not following the thread means Slack has no read marker; treat the mention as unread.
                read = (threadRead[key] ?? nil) ?? 0
            } else {
                if channelRead[chID] == nil {
                    let info = try? await call("conversations.info", ["channel": chID]).obj("channel")
                    channelRead[chID] = Double(info?.str("last_read") ?? "0") ?? 0
                }
                read = channelRead[chID] ?? 0
            }
            guard tsVal > read else { continue }

            let author = await userName(m.str("user") ?? "")
            let inThread = threadTS != nil && threadTS != ts
            let channelName = "#\(ch.str("name") ?? "channel")"
            items.append(InboxItem(
                id: "slack:mention:\(chID):\(ts)",
                source: .slack,
                kind: "mention",
                title: "\(author) mentioned you in \(channelName)",
                subtitle: inThread ? "in a thread" : "in the channel",
                detail: await clean(m.str("text") ?? ""),
                date: Self.date(ts),
                url: permalink.flatMap(URL.init(string:)) ?? deepLink(chID),
                isUnread: true,
                version: ts,
                meta: inThread ? ["in_thread": "true"] : [:]
            ))
        }
        return items
    }

    // MARK: - Messages with reminders

    private func reminderItems() async throws -> [InboxItem] {
        var items: [InboxItem] = []
        var firstError: Error?

        do {
            let res = try await call("reminders.list")
            for r in res.arr("reminders") {
                guard let id = r.str("id"), (r.int("complete_ts") ?? 0) == 0 else { continue }
                let raw = r.str("text") ?? ""
                let link = Self.firstSlackLink(in: raw)
                let text = await clean(raw)
                let due = r.int("time").map { Date(timeIntervalSince1970: TimeInterval($0)) }
                items.append(reminderItem(
                    id: "slack:reminder:\(id)",
                    title: link != nil && text.count < 8 ? "Reminder about a message" : text,
                    due: due, url: link, recurring: r.bool("recurring") == true))
            }
        } catch { firstError = error }

        // "Remind me about this" on a message can also save it for later with a due date.
        if let saved = try? await call("stars.list", ["limit": "100"]) {
            for s in saved.arr("items") {
                guard s.str("type") == "message", let msg = s.obj("message"), let ts = msg.str("ts") else { continue }
                let dueRaw = s.int("date_due") ?? msg.obj("saved")?.int("date_due") ?? 0
                guard dueRaw > 0, msg.obj("saved")?.str("state") != "completed" else { continue }
                let author = await userName(msg.str("user") ?? "")
                let text = await clean(msg.str("text") ?? "")
                items.append(reminderItem(
                    id: "slack:reminder:msg:\(s.str("channel") ?? ""):\(ts)",
                    title: "\(author): \(text.prefix(80))",
                    due: Date(timeIntervalSince1970: TimeInterval(dueRaw)),
                    url: msg.str("permalink").flatMap(URL.init(string:)), recurring: false))
            }
        }

        if items.isEmpty, let firstError { throw firstError }
        return items
    }

    private func reminderItem(id: String, title: String, due: Date?, url: URL?, recurring: Bool) -> InboxItem {
        var subtitle = "Reminder"
        var meta: [String: String] = [:]
        if let due {
            let overdue = due < Date()
            subtitle += overdue ? " · overdue" : " · \(due.formatted(.dateTime.weekday().hour().minute()))"
            meta["due"] = Dates.iso.string(from: due)
            if overdue { meta["overdue"] = "true" }
        }
        if recurring { meta["recurring"] = "true" }
        return InboxItem(
            id: id, source: .slack, kind: "reminder",
            title: title.isEmpty ? "Slack reminder" : title,
            subtitle: subtitle, detail: "", date: due,
            url: url ?? teamID.flatMap { URL(string: "slack://open?team=\($0)") },
            isUnread: meta["overdue"] == "true",
            version: meta["due"] ?? "", meta: meta)
    }

    // MARK: - Shared helpers

    private struct Unread {
        let messages: [JSON]   // newest first
        let hasMore: Bool
        var countLabel: String { "\(messages.count)\(hasMore ? "+" : "") unread" }
    }

    /// Messages after the conversation's last_read marker that weren't sent by you.
    private func unreadMessages(in channel: String) async -> Unread? {
        guard let info = try? await call("conversations.info", ["channel": channel]).obj("channel") else { return nil }
        if let name = info.str("name") { memberChannels[channel] = memberChannels[channel] ?? name }
        if let n = info.int("unread_count_display"), n == 0 { return nil }
        let lastRead = info.str("last_read") ?? "0"
        guard let hist = try? await call("conversations.history", ["channel": channel, "oldest": lastRead, "limit": "15"]) else { return nil }
        let countable: Set<String?> = [nil, "bot_message", "thread_broadcast", "file_share", "me_message"]
        let msgs = hist.arr("messages").filter { $0.str("user") != selfID && countable.contains($0.str("subtype")) }
        guard !msgs.isEmpty else { return nil }
        return Unread(messages: msgs, hasMore: hist.bool("has_more") == true)
    }

    private func refreshMemberChannels() async throws {
        guard Date().timeIntervalSince(memberChannelsAt) > 30 * 60 || memberChannels.isEmpty else { return }
        var found: [String: String] = [:]
        var cursor = ""
        repeat {
            var params = ["types": "public_channel,private_channel", "exclude_archived": "true", "limit": "200"]
            if !cursor.isEmpty { params["cursor"] = cursor }
            let res = try await call("users.conversations", params)
            for c in res.arr("channels") { if let id = c.str("id") { found[id] = c.str("name") ?? id } }
            cursor = res.obj("response_metadata")?.str("next_cursor") ?? ""
        } while !cursor.isEmpty && found.count < 1000
        memberChannels = found
        memberChannelsAt = Date()
    }

    private func channelName(_ id: String) async -> String {
        if let n = memberChannels[id] { return n }
        let name = (try? await call("conversations.info", ["channel": id]).obj("channel")?.str("name")) ?? "channel"
        memberChannels[id] = name
        return name
    }

    private func search(_ query: String, count: Int) async throws -> [JSON] {
        try await call("search.messages", ["query": query, "sort": "timestamp", "sort_dir": "desc", "count": "\(count)"])
            .obj("messages")?.arr("matches") ?? []
    }

    private func preview(_ newestFirst: [JSON]) async -> String {
        var lines: [String] = []
        for m in newestFirst.prefix(5).reversed() {
            let who = await userName(m.str("user") ?? "")
            lines.append("\(who): \(await clean(m.str("text") ?? ""))")
        }
        return lines.joined(separator: "\n")
    }

    private func call(_ method: String, _ params: [String: String] = [:]) async throws -> JSON {
        guard let token = Keychain.get(SecretKey.slack), !token.isEmpty else {
            throw AppError("Slack token not set — open Settings")
        }
        var req = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTP.formBody(params)
        let obj = try await HTTP.object(req)
        guard obj.bool("ok") == true else {
            var msg = obj.str("error") ?? "unknown error"
            if let needed = obj.str("needed") {
                msg += " (needs \(needed))"
                if obj.str("error") == "missing_scope" {
                    missingScopes.formUnion(needed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                }
            }
            throw AppError(msg)
        }
        return obj
    }

    private func userName(_ id: String) async -> String {
        guard !id.isEmpty else { return "someone" }
        if let n = userNames[id] { return n }
        let user = try? await call("users.info", ["user": id]).obj("user")
        let profile = user?.obj("profile")
        let name = [profile?.str("display_name"), profile?.str("real_name"), user?.str("name")]
            .compactMap { $0 }.first { !$0.isEmpty } ?? id
        userNames[id] = name
        return name
    }

    /// Replaces <@U123>, <#C123|name> and <url|label> markup with readable text.
    private func clean(_ text: String) async -> String {
        var out = text
        let mention = try! NSRegularExpression(pattern: "<@([A-Z0-9]+)>")
        for m in mention.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let r = Range(m.range, in: out), let idR = Range(m.range(at: 1), in: text) else { continue }
            out.replaceSubrange(r, with: "@" + (await userName(String(text[idR]))))
        }
        let channel = try! NSRegularExpression(pattern: "<#[A-Z0-9]+\\|([^>]*)>")
        out = channel.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "#$1")
        let special = try! NSRegularExpression(pattern: "<!(channel|here|everyone)[^>]*>")
        out = special.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "@$1")
        let link = try! NSRegularExpression(pattern: "<([^|>]+)\\|([^>]+)>")
        out = link.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$2")
        let bare = try! NSRegularExpression(pattern: "<(https?://[^>]+)>")
        out = bare.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        return String(out.htmlDecoded.prefix(500))
    }

    private func deepLink(_ channel: String) -> URL? {
        guard let teamID else { return nil }
        return URL(string: "slack://channel?team=\(teamID)&id=\(channel)")
    }

    private static func firstSlackLink(in text: String) -> URL? {
        guard let r = text.range(of: #"https://[A-Za-z0-9.-]*slack\.com/archives/[^\s|>]+"#, options: .regularExpression) else { return nil }
        return URL(string: String(text[r]))
    }

    private static func day(daysAgo: Int) -> String {
        Dates.day.string(from: Date().addingTimeInterval(-Double(daysAgo) * 86400))
    }

    private static func date(_ ts: String) -> Date? {
        Double(ts).map { Date(timeIntervalSince1970: $0) }
    }

    private static func mpimName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "mpdm-", with: "")
            .replacingOccurrences(of: #"-\d+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "--", with: ", ")
    }
}
