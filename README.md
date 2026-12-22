# gmail-notifier-mac

![Gmail Notifier Mac logo](Resources/logo.png)

Lightweight, zero-dependency native Swift macOS menu bar notifier for Gmail and Google Workspace, packaged with Nix Flakes.

## Features

- Checks Gmail history every 30 seconds for new unread inbox mail. New sign-ins request metadata only. Older grants retain IMAP IDLE until you sign in again.
- Authenticates via **Sign in with Google** (Desktop OAuth 2.0 + PKCE) directly from the menu bar.
- Stores **no** email bodies, attachments, or local mail caches on disk; only the Gmail history ID or legacy IMAP sync positions per account are saved in `~/Library/Application Support/com.osbyrne.gmail-notifier/state.json`.
- Stores OAuth client credentials and per-account tokens in a single **macOS Keychain** item (`com.osbyrne.gmail-notifier`) with in-memory caching, so approving **Always Allow** once after a rebuild covers all accounts.
- Sends native macOS Notification Center alerts (`GmailNotifier.app`); clicking a notification opens the exact message in Google Chrome (`https://mail.google.com/mail/?authuser=<email>#search/rfc822msgid:<id>`).
- Runs silently as a menu bar utility (`LSUIElement = true`, no Dock icon) with Add Account, Remove Account, Pause/Resume, Test Notification, Notification Settings shortcut, and sleep/wake recovery.

## Quick Start

### 1. Build, test, and open the app

```sh
nix flake check
nix build
open ./result/Applications/GmailNotifier.app
```

Startup is off by default. To launch at login, copy GmailNotifier.app to ~/Applications and add that copy in System Settings → General → Login Items & Extensions → Open at Login. If you previously used `install-agent`, run `./result/bin/gmail-notifier uninstall-agent` first. Only one menu bar instance runs per user.

### 2. Sign in with Google from the menu bar

1. In Google Cloud Console, create or select a project, enable the **Gmail API**, configure the **OAuth consent screen** (scopes `https://www.googleapis.com/auth/gmail.metadata` and `https://www.googleapis.com/auth/userinfo.email`), and create an **OAuth client ID** of type **Desktop app**. Download the `client_secret_*.json` file.
2. Click the **megaphone icon** in the macOS menu bar and choose **Add Account (Sign in with Google)...**.
3. On first run, import your `client_secret_*.json` file (or paste Client ID and Client Secret).
4. Chrome opens Google's **"Sign in with Google"** consent screen; choose your Google account and approve.
5. Repeat **Add Account (Sign in with Google)...** for any additional account.
6. To remove an account later, click **Remove Account** in the menu bar.

### 3. Allow macOS notifications

Click the menu bar megaphone icon and choose **Open Notification Settings...** (or **Send Test Notification**) to enable banners for **Gmail Notifier** in **System Settings > Notifications**.

## CLI Service Commands

- `./result/bin/gmail-notifier --daemon`: launch the menu bar app directly.
- `./result/bin/gmail-notifier list`: show config and OAuth Keychain status.
- `./result/bin/gmail-notifier install-agent`: install and load the LaunchAgent in `~/Library/LaunchAgents`.
- `./result/bin/gmail-notifier uninstall-agent`: unload and remove the LaunchAgent.

## Home Manager Module

You can also manage the package, account list, and LaunchAgent declaratively via `homeManagerModules.default`:

```nix
{
  inputs.gmail-notifier-mac.url = "github:osbyrne/gmail-notifier-mac";

  imports = [ inputs.gmail-notifier-mac.homeManagerModules.default ];

  services.gmail-notifier-mac = {
    enable = true;
    launchAtLogin = false; # Set true to use a LaunchAgent instead of a manual login item.
    accounts = [
      { email = "you@gmail.com"; }
      { email = "you@company.example"; }
    ];
    browserBundleId = "com.google.Chrome";
    soundEnabled = true;
  };
}
```


## Google review and sync behavior

The [homepage](https://gmailnotifierformac.osbyrne.workers.dev/) and [privacy policy](https://gmailnotifierformac.osbyrne.workers.dev/privacy) are static assets. Every branch and tag push queues a production deployment of the pushed revision through [GitHub Actions](https://github.com/osbyrne/gmail-notifier-mac/actions/workflows/website.yml). The workflow type-checks the Alchemy stack, adopts the existing Worker and compares the live assets with `site/public`. Use Run workflow to redeploy a revision.

For a manual deployment with a configured Alchemy profile, run these commands from `site/`.

```sh
bun install --frozen-lockfile
bun run check
bun run deploy --profile osbyrne
bun run verify
```

Local deployments use Cloudflare state. GitHub runners use temporary state and adopt the Worker by name. The separate `site/stacks/github.ts` stack manages the account ID variable and deployment secret. Its Workers Scripts Write token can edit all Workers in the account. Limit push access accordingly. To review credential changes from `site/`, run `GITHUB_TOKEN="$(gh auth token)" bun alchemy plan stacks/github.ts --stage prod --profile osbyrne`.

Google classifies Gmail metadata as restricted. Testing grants expire after seven days. Production status alone does not establish verification or guarantee Advanced Protection access. To replace a legacy grant, revoke it in Google Account connections and sign in again.

The first successful metadata check establishes a baseline. Each poll considers the five latest inbox arrivals and alerts only for messages still unread in the inbox. If Gmail expires the history cursor, monitoring resumes from the current mailbox position without replaying older messages.

## macOS releases

[Download the latest stable disk image](https://github.com/osbyrne/gmail-notifier-mac/releases/latest/download/GmailNotifier.dmg) for macOS 14 or later. Open the image and drag GmailNotifier into Applications. The universal app runs on Apple silicon and Intel. It is ad hoc signed and has not been notarized by Apple. macOS may block it on first launch. Follow the Google OAuth setup above to connect an account.

Pushing a tag runs the Swift tests, compiles both architectures, verifies the signature and disk image, and attaches `GmailNotifier.dmg` to a GitHub release. Tags with a hyphen create prereleases. Publishing a release through GitHub also runs the workflow. To build locally with Xcode command line tools, run `scripts/build-dmg.sh v0.1.0`.
