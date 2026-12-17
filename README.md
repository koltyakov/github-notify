# GitHub Notify

See unread GitHub notifications in your macOS menu bar. Open a thread, filter by repository, or mark the visible items as read. You can also get silent alerts for activity on repositories you own.

**Windows or Linux?** See the [Go tray app guide](legacy/README.md).

## Get started on macOS

Requires macOS 13 or later, Swift 6, and Apple's Command Line Tools. Run `xcode-select --install` if you need the tools.

From the repository root:

```sh
make install
open "/Applications/GitHub Notify.app"
```

To try the app without installing it, run `make run`. For a per-user install, run `make install INSTALL_DIR="$HOME/Applications"` and open the app from that folder.

1. Right-click the menu bar icon and choose **Settings**.
2. Click **Create token on GitHub**. Create a classic personal access token with `notifications` and `repo` selected. The `repo` scope grants broad repository access, including private repositories.
3. Paste the token into Settings and click **Save**. The app stores it in your login Keychain.
4. Allow macOS notifications if you want banners. You can also enable **Launch at login** in Settings.

Run `make install` again to update. It keeps your settings and Keychain data and restarts the installed app if it was running.

## Use the menu bar

| Action | Result |
| --- | --- |
| Hover over the icon | See unread counts by repository or the latest polling error. |
| Left-click | Browse unread items grouped by repository. |
| Click an item | Open it on GitHub and mark it read. |
| Right-click or Control-click | Open Settings, change filters, check now, or mark visible items as read. |

The count includes GitHub threads and local activity alerts. The same issue can appear in both. Opening a thread marks it read on GitHub. Opening an activity alert or its banner dismisses it locally.

**Mark as read** applies only to visible repositories and local alerts. Notifications newer than the last check stay unread. If a write fails, the app resumes checking after a delay without repeating the write.

### Filters and favorites

Choose **Filter mode** to show **All notifications**, **Favorite repos**, or **My repositories**. The last option shows repositories owned by your personal account.

Enter favorites in Settings, one per line or separated by commas.

| Example | Matches |
| --- | --- |
| `org/api.v1` | One exact name, ignoring case. The dot is literal. |
| `owner/*` | Every repository under `owner`. |
| `org/project-*` | Repositories under `org` whose names start with `project-`. |
| `regex:^org/api[0-9]+$` | Names such as `org/api2` and `org/api42`. |

Existing regular expressions such as `^owner/` and `owner/repo.*` still work. Use `regex:` when an expression looks like an exact name or wildcard.

### Alerts and polling

Activity alerts cover your personal repositories, regardless of the menu filter. The first check records the starting state silently. Turn individual alerts on or off in Settings.

| Source | Default interval |
| --- | ---: |
| GitHub notifications | 30 seconds |
| Issues, pull requests, comments, and forks | 1 minute |
| Failed GitHub Actions runs | 5 minutes |
| Stars and unstars | 10 minutes |

Settings has separate intervals for notifications, CI failures, and stars. A slower notification interval also slows the other checks. **Check now** refreshes all enabled sources. The app reuses unchanged responses, defers large checks when quota runs low, and respects GitHub's rate limits.

- **Comments** include inline pull request reviews. Your own comments and edits to old comments are excluded.
- **Stars** show who joined or left the stargazer list. Incomplete lists are ignored. **Forks** report net increases.
- **CI** alerts cover failed runs. A failed retry can alert again, but only the latest attempt appears in the dropdown.

## Troubleshooting

| Problem | What to do |
| --- | --- |
| No banners | Run the `.app` bundle. In Settings, click **Open notification settings** and check macOS Focus. Local alerts work without banner permission. |
| Missing saved activity | Check your token and connection. The app verifies your account before showing saved activity. Switching accounts clears the previous account's local entries. |
| Repeated Keychain prompts after rebuilding | Run `make setup-signing` once, then `make install`. Open the installed copy and save the token again. |
| Launch at login needs approval | Open **System Settings > General > Login Items** and allow GitHub Notify. |

Upgrading from the old Go app? Disable its login item and quit it first. The native app imports your frequency, favorites, and filter mode. Enter your token again in Settings.

Preferences and unread activity live in `~/Library/Application Support/github-notify/` as `settings.json` and `activity.json`. To test banner delivery without contacting GitHub, run:

```sh
"/Applications/GitHub Notify.app/Contents/MacOS/github-notify" --test-notification
```

## Development

The macOS app uses Swift, AppKit, and Swift Package Manager with no third-party dependencies. Builds target the current Mac by default.

```sh
make build                  # Release executable
make app                    # App bundle in dist/
make arch=universal app     # Apple Silicon and Intel
make test                   # Requires full Xcode selected with xcode-select
make test-icons             # Check 1x and 2x icon rendering
make version=1.2.3 dmg      # DMG and SHA-256 checksum in dist/
```

<details>
<summary>Signing and distribution</summary>

Local builds use ad-hoc signing unless you configure a signing identity. `make setup-signing` creates a self-signed certificate in a separate Keychain. Keep `~/Library/Application Support/github-notify/signing/` private.

Certificate-signed builds use a credential helper so UI rebuilds can reuse Keychain access. If the helper or its compiler changes, you may need to save the token again. Run `make test-signing` to check the signing identity and `make test-credentials` to test the helper with a disposable Keychain item.

The [release workflow](.github/workflows/release.yml) signs the Apple Silicon credential helper, app and DMG with Developer ID. The Mac submits the DMG and exits. Ubuntu checks Apple's status every 30 seconds for up to one hour, verifying the submitted SHA-256 and tickets for both executables. For a release push, a fresh Mac staples and validates the image, checks the app and helper online, then computes the final checksum. The release also includes the legacy Windows and Linux archives. On timeout, re-run failed jobs to resume the same submission.

Restrict `macos-signing` to `v*` tags. Configure `APPLE_CERTIFICATE_P12_BASE64`, `APPLE_CERTIFICATE_PASSWORD` and `APPLE_API_KEY_P8_BASE64` as secrets, and `APPLE_SIGNING_IDENTITY` (full common name), `APPLE_TEAM_ID`, `APPLE_API_KEY_ID` and `APPLE_API_ISSUER_ID` as environment variables.

To rehearse, create a tag such as `v1.2.3-rehearsal` on a reviewed commit containing this workflow once it is on `master`. This suffix excludes the tag from publishing pushes. Run `gh workflow run release.yml --ref v1.2.3-rehearsal` to sign temporary copies and authenticate with `notarytool history` without submitting software. Add `-f notarize=true` to send the DMG to Apple and check its tickets. Neither manual mode uploads artifacts, staples, publishes or deploys. Run `bash scripts/test-macos-signing.sh` for offline tests with simulated Apple tools.

For a locally signed DMG without automatic notarization:

```sh
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" make version=1.2.3 dmg
```

</details>

[MIT license](LICENSE)
