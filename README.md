# Today

A menu bar app for macOS 26 or later (built and tested on macOS 27). It collects your Apple Mail inbox, upcoming Apple Calendar events, open Linear issues assigned to you, and unread Slack DMs, mentions and saved items into one list, ranked from most to least urgent by AI: Apple Intelligence on your Mac by default, or Claude if you add an API key.

## Build & install

```bash
./scripts/build-app.sh --install
```

This needs only the Xcode Command Line Tools. The app is ad-hoc signed, so after each rebuild macOS may ask again for Keychain access (click **Always Allow**) and for Calendar and Mail permissions.

## Connect accounts (flag icon → ⚙︎ Settings)

| Service | What to enter |
|---|---|
| Ranking | Nothing needed for the default, Apple Intelligence (it must be turned on in System Settings). To use Claude instead, choose it under Ranking and add an Anthropic API key from platform.claude.com. The model defaults to `claude-opus-5-5`. |
| Mail and Calendar | Nothing to enter. Today reads the Mail and Calendar apps on this Mac, so every account in System Settings → Internet Accounts is included. On first run, allow Calendar access and allow Today to control Mail. Both can be turned off in Settings. |
| Linear | A personal API key from Linear → Settings → Security & access. |
| Slack | A user token (`xoxp-…`) from a Slack app you create with these user scopes: `search:read im:read im:history mpim:read mpim:history channels:read groups:read users:read stars:read`. |

## How it works

- Email is only read while Mail is open (Today never launches it); when Mail is closed, the last emails seen stay in the list. Messages from the last 14 days are grouped into conversations by subject, and junk is skipped.
- Every source is polled every 2 minutes. You can change this in Settings.
- New or changed items appear right away with an estimated score, shown with a dashed badge, then the AI gives each a 0–100 score and a short reason.
- Apple Intelligence runs on-device, free and offline. Its context window is small, so it scores items in batches of 8 against a fixed rubric, and only new or changed items are scored between full passes.
- Claude scores the whole list in one request, relative to itself, so it's more consistent and better at subtle cases. Item text is sent to Anthropic and billed to your Console account.
- Either engine re-ranks everything at least every 20 minutes so calendar urgency stays current, and runs at most once every 45 seconds. Items the AI can't score keep their estimate.
- Click an item to open it. Hover and click the snooze button (or right-click) to snooze it for 1 hour, 4 hours or the rest of today; it comes back when the snooze ends or the item changes.
- Secrets are stored in the login Keychain. With Claude selected, item titles and previews are sent to the Anthropic API, using server-side refusal fallbacks (`fallbacks: "default"`).
