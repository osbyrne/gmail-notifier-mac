# Gmail Notifier review materials

## Scope justification

Gmail Notifier is a native macOS menu bar utility. It uses userinfo.email to identify the signed-in inbox, associate each notification with the right account and open Gmail in the correct browser account.

The app needs gmail.metadata to alert the user when unread messages arrive. It obtains a starting history ID from users.getProfile, checks users.history.list for inbox additions every 30 seconds, then calls users.messages.get with format=metadata for up to five recent arrivals. It checks INBOX and UNREAD labels and requests From, Subject and Message-ID. The first two populate the macOS notification. The last lets the user open that message in Gmail. Identity scopes alone cannot detect arrivals or provide headers. The app does not need body, attachment, modification, deletion or sending permissions.

Google API calls go directly from the Mac to Google. The website hosts static information only. Tokens stay in Keychain, and sync positions stay on the Mac. Clicking an alert opens Gmail through the configured browser. Existing IMAP grants from earlier builds are supported until users reconnect. New sign-ins do not request the full mail scope.

## Evidence to collect before submission

1. Confirm domain ownership with the project owner in Search Console. Verify that the [homepage](https://gmailnotifierformac.osbyrne.workers.dev/) links to the [privacy policy](https://gmailnotifierformac.osbyrne.workers.dev/privacy).
2. Record an English-language sign-in with a dedicated test inbox. Show the app name, OAuth client ID, consent screen and permissions. Keep credentials, authorization codes and personal mail out of the recording.
3. After the baseline check, demonstrate a new unread test message, its sender and subject in the notification, and the click through to Gmail. Show pause and account removal.
4. Provide the review team with an accessible demo video link. Describe actual distribution and user count accurately. Never claim approval before a decision.

[Google restricted scope review requirements](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification)
