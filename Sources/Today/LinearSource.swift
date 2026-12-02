import Foundation

/// Linear via a personal API key. Two feeds, each switchable in Settings:
/// - Issues: open issues assigned to you in a currently active cycle.
/// - Inbox: unread, unsnoozed notifications from your Linear inbox.
enum LinearSource {
    /// Problems with one feed while the other worked (shown in the panel footer).
    nonisolated(unsafe) static var warnings: [String] = []

    private static let query = """
    query Today {
      viewer {
        assignedIssues(
          first: 100
          filter: {
            state: { type: { nin: ["completed", "canceled"] } }
            cycle: { isActive: { eq: true } }
          }
          orderBy: updatedAt
        ) {
          nodes {
            id identifier title url priority priorityLabel dueDate updatedAt
            description
            state { name type }
            team { key }
            project { name }
            cycle { number name endsAt }
          }
        }
      }
    }
    """

    static func fetch() async throws -> [InboxItem] {
        warnings = []
        let feeds = LinearFeed.allCases.filter { AppSettings.isEnabled($0) }
        var items: [InboxItem] = []
        var failures: [String] = []
        for feed in feeds {
            do {
                switch feed {
                case .issues: items += try await assignedIssues()
                case .inbox: items += try await inboxNotifications()
                }
            } catch {
                failures.append("\(feed.label): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty && failures.count == feeds.count { throw AppError(failures.joined(separator: "; ")) }
        warnings = failures
        return items
    }

    private static func graphQL(_ query: String) async throws -> JSON {
        guard let key = Keychain.get(SecretKey.linear), !key.isEmpty else {
            throw AppError("Linear API key not set — open Settings")
        }
        var req = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key.hasPrefix("lin_oauth") ? "Bearer \(key)" : key, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])
        let obj = try await HTTP.object(req)
        if let err = obj.arr("errors").first?.str("message") { throw AppError("Linear: \(err)") }
        return obj
    }

    // MARK: Issues assigned to you (current cycle)

    private static func assignedIssues() async throws -> [InboxItem] {
        let obj = try await graphQL(query)
        let nodes = obj.obj("data")?.obj("viewer")?.obj("assignedIssues")?.arr("nodes") ?? []

        return nodes.compactMap { n in
            guard let id = n.str("id") else { return nil }
            let state = n.obj("state")
            var subtitle = [n.str("identifier"), state?.str("name"), n.str("priorityLabel")]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if let due = n.str("dueDate") { subtitle += " · due \(due)" }

            var meta: [String: String] = [
                "identifier": n.str("identifier") ?? "",
                "priority": n.str("priorityLabel") ?? "",
                "state": state?.str("name") ?? "",
                "state_type": state?.str("type") ?? "",
            ]
            if let due = n.str("dueDate") { meta["due_date"] = due }
            if let p = n.obj("project")?.str("name") { meta["project"] = p }
            if let c = n.obj("cycle")?.str("endsAt") { meta["cycle_ends"] = c }
            if let cycle = n.obj("cycle") {
                meta["cycle"] = cycle.str("name").flatMap { $0.isEmpty ? nil : $0 } ?? cycle.int("number").map { "Cycle \($0)" } ?? "current cycle"
            }

            return InboxItem(
                id: "linear:\(id)",
                source: .linear,
                kind: "issue",
                title: n.str("title") ?? "(untitled)",
                subtitle: subtitle,
                detail: String((n.str("description") ?? "").prefix(400)),
                date: Dates.parse(n.str("updatedAt")),
                url: n.str("url").flatMap(URL.init(string:)),
                isUnread: false,
                version: n.str("updatedAt") ?? "",
                meta: meta
            )
        }
    }

    // MARK: Unread inbox notifications

    /// Linear's API can't filter on read state, so fetch the newest notifications and keep the unread ones.
    private static let inboxQuery = """
    query TodayInbox {
      notifications(first: 50) {
        nodes {
          id type readAt snoozedUntilAt createdAt
          actor { name displayName }
          ... on IssueNotification {
            issue { identifier title url priorityLabel state { name } }
            comment { body url }
          }
          ... on ProjectNotification { project { name url } }
        }
      }
    }
    """

    private static func inboxNotifications() async throws -> [InboxItem] {
        let obj = try await graphQL(inboxQuery)
        let nodes = obj.obj("data")?.obj("notifications")?.arr("nodes") ?? []
        let now = Date()

        return nodes.compactMap { n in
            guard let id = n.str("id"), n.str("readAt") == nil else { return nil }
            if let snoozed = Dates.parse(n.str("snoozedUntilAt")), snoozed > now { return nil }

            let type = n.str("type") ?? "notification"
            let actor = n.obj("actor").flatMap { $0.str("displayName") ?? $0.str("name") } ?? "Linear"
            let issue = n.obj("issue")
            let project = n.obj("project")
            let subject = issue.map { "\($0.str("identifier") ?? ""): \($0.str("title") ?? "")" }
                ?? project?.str("name") ?? "Linear"

            var meta: [String: String] = ["notification_type": type, "actor": actor]
            if let p = issue?.str("priorityLabel") { meta["priority"] = p }
            if let st = issue?.obj("state")?.str("name") { meta["state"] = st }
            if let ident = issue?.str("identifier") { meta["identifier"] = ident }

            let url = n.obj("comment")?.str("url") ?? issue?.str("url") ?? project?.str("url")
            return InboxItem(
                id: "linear:notification:\(id)",
                source: .linear,
                kind: "notification",
                title: subject,
                subtitle: "\(describe(type)) · \(actor)",
                detail: String((n.obj("comment")?.str("body") ?? "").prefix(400)),
                date: Dates.parse(n.str("createdAt")),
                url: url.flatMap(URL.init(string:)),
                isUnread: true,
                version: id,
                meta: meta
            )
        }
    }

    /// Turns Linear's notification type (e.g. "issueCommentMention") into a short label.
    private static func describe(_ type: String) -> String {
        let known: [String: String] = [
            "issueAssignedToYou": "Assigned to you",
            "issueMention": "Mentioned you",
            "issueCommentMention": "Mentioned you in a comment",
            "issueNewComment": "New comment",
            "issueCommentReaction": "Reacted to your comment",
            "issueStatusChanged": "Status changed",
            "issuePriorityUrgent": "Marked urgent",
            "issueDue": "Due soon",
            "issueBlocking": "Blocking",
            "issueUnblocked": "Unblocked",
            "issueSubscribed": "Subscribed",
            "issueCreated": "New issue",
            "issueAddedToView": "Added to a view",
            "issueAddedToTriage": "Added to triage",
            "issueReminder": "Reminder",
        ]
        if let label = known[type] { return label }
        // Fallback: "projectUpdateCreated" → "Project update created"
        let spaced = type.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }
}
