# gmail-notifier-mac

![Gmail Notifier Mac logo](Resources/logo.png)

Lightweight, zero-dependency native Swift macOS menu bar notifier for Gmail and Google Workspace, packaged with Nix Flakes.

## Features

- Uses persistent TLS IMAP `IDLE` connections (`imap.gmail.com:993`) for instant new-mail alerts across multiple accounts.
- Authenticates via **Sign in with Google** (Desktop OAuth 2.0 + PKCE + IMAP `XOAUTH2`) directly from the menu bar.
- Stores **no** email bodies, attachments, or local mail caches on disk; only the last seen `UID` and `UIDVALIDITY` per account are saved in `~/Library/Application Support/com.osbyrne.gmail-notifier/state.json`.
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

1. In Google Cloud Console, create or select a project, enable the **Gmail API**, configure the **OAuth consent screen** (scopes `https://mail.google.com/` and `https://www.googleapis.com/auth/userinfo.email`), and create an **OAuth client ID** of type **Desktop app**. Download the `client_secret_*.json` file.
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
