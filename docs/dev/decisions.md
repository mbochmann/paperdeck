# Engineering decisions

The [app architecture](app-architecture.md) covers state, networking, data and UI.
These decisions apply to the pinned Flutter 3.50.3 toolchain and the plugin versions
resolved by `app/pubspec.lock`. Recheck the floors when that lockfile changes.

## 1. Derive platform minimums from the actual plugins

Run `flutter pub get` in `app/` and use the plugin paths in
`.flutter-plugins-dependencies`. The Android Gradle files and the iOS or shared
Darwin podspecs yielded the following values. The Firebase Gradle scripts
delegate to `android/local-config.gradle`. The iOS Swift package manifests
also fit within iOS 15.

| Android minimum | Resolved plugins |
| --- | --- |
| 24 | cunning_document_scanner, firebase_core, firebase_messaging, flutter_local_notifications, flutter_plugin_android_lifecycle, flutter_secure_storage, local_auth_android, shared_preferences_android, url_launcher_android |
| 23 | mobile_scanner |
| 21 | android_file_picker, connectivity_plus, jni, jni_flutter, share_plus |
| 19 | package_info_plus, sqflite_android |
| 16 | unifiedpush_android |

| iOS minimum | Resolved plugins |
| --- | --- |
| 15.0 | firebase_core, firebase_messaging, pdfium_flutter |
| 14.0 | file_picker_darwin |
| 13.0 | cunning_document_scanner, flutter_local_notifications, flutter_secure_storage_darwin, local_auth_darwin, share_plus, shared_preferences_foundation, url_launcher_ios |
| 12.0 | connectivity_plus, mobile_scanner, package_info_plus, sqflite_darwin |

`path_provider_android` and `path_provider_foundation` declare no native build in
this plugin list. Flutter's own Android minimum is 24. API 24 and iOS 15.0
therefore cover the declared minimums. SDK 37 is a compile-time requirement
of `flutter_local_notifications`. Its Java 17 desugaring dependency is
`desugar_jdk_libs:2.1.4`. The Android target SDK follows Flutter.
Builds on the minimum devices remain a separate verification step.

## 2. Require release credentials only for release tasks

Gradle configures all build types even for a debug invocation. Attaching the
missing-key failure to `preReleaseBuild` lets IDE sync, debug and profile tasks
work without distribution credentials. The signing configuration prefers
environment variables per field, then the ignored `app/android/key.properties`.
An explicit local opt-in allows debug signing if credentials are incomplete.
CI disables that fallback. Invalid supplied key files or passwords fail during signing.

Android dependency metadata is excluded from both APK and bundle with
`dependenciesInfo`. This controls the Android packaging metadata only.
The container release still includes an SBOM.

## 3. Defer R8 optimization until device coverage exists

Release builds disable both code minification and resource shrinking.
This increases download size and leaves Java and Kotlin names readable.
Before enabling shrinking, compare size and test scanner, PDF rendering,
biometric prompts, background notifications and notification resources in a
signed release. Use plugin consumer rules and add narrow rules for reproduced
failures. Dart AOT compilation remains enabled.

## 4. Keep Apple signing scoped to Runner

The project deployment target and Podfile agree on iOS 15.0. Flutter's
pod helper integrates CocoaPods alongside Swift Package Manager. Only the
three Runner configurations reference the entitlements file. Development
uses the APNs sandbox. The release job changes the entitlement in its
ephemeral checkout and configures manual signing only for Runner Release.
The profile UUID and team go into a temporary export plist.

The export methods are `app-store-connect` (App Store) and `release-testing`
(ad hoc), the current Xcode spellings. An unsigned archive permits inspection
without an Apple distribution identity. An invalid complete signing setup
fails instead of silently publishing an unsigned replacement.

## 5. Promote the scanned image

Buildx pushes one multi-platform index by digest. Each platform gets a Trivy
scan of that index. The publication job adds version tags to the same digest
after both scans and the app jobs succeed. No second build can change the
layers between scanning and tagging. A failed run can leave an untagged
manifest in GHCR. See the [CI reference](ci.md) for retry constraints.

## 6. Encrypt what is stored on the device

Documents are private and phones get lost, so documents, thumbnails, offline copies, the upload queue and both
databases are encrypted by default. Only established libraries are used:

- Databases: SQLite3 Multiple Ciphers, selected as the `sqlite3` package's own build option, with the SQLCipher scheme
  and a random raw key. The operating system's SQLite cannot encrypt.
- Files: libsodium's `crypto_secretstream_xchacha20poly1305` in chunks of 64 KiB. Reordered, cut or changed chunks are
  detected; such a file counts as broken and is loaded again.
- One random 256-bit key per installation, held in `flutter_secure_storage` next to the API tokens, i.e. protected by a
  key in the Android Keystore.

Turning the setting on or off closes the storage, converts databases and kept files and opens it again. It is
refused while a sync or an upload runs, and taken back with a notice when it fails, for example without space for the
copy. A process started by a push opens its databases for every push anew. An interrupted conversion continues at the next start. The previous plain file is removed, not
overwritten: flash storage gives no guarantee for overwriting anyway. When the key is gone (the secure storage drops an
entry it cannot decrypt), or the cache database is damaged, the stored data is deleted and loaded again from the server.
Unsent uploads and the choice of documents kept offline are lost in that case. An error while reading the key only
delays the start; it counts as loss after five starts in a row.

What this protects against: reading the app's files from a backup, a copied data partition, a file manager with root
access on a switched-off phone, or a repair shop. What it does not protect against:

- Someone who has the unlocked phone. That is what the app lock is for, which only covers the screen.
- Malware with root rights or the app's own rights while the app runs: the key is then in memory.
- Copies that leave the app on request: a shared or saved document, "open with" and the ZIP export are plain by nature.
  Copies for sharing go to the app-private cache and are removed ten minutes later or at the next start.
- Files shared into the app, picked files and scanned pages lie unencrypted in the app-private cache until they are
  queued or sent. Leftovers are removed at the next start, files shared less than ten minutes ago at the one after.
- Settings and what the home-screen widget shows are stored in plain text inside the app's private directory. Titles
  are only handed over while a widget is placed, and can be turned off.
- Notifications already shown, and the server or the connection to it.

## 7. Show stored data first, but never against the server's will

A stored copy is shown before the server answers. Between a revoked permission and the next answer of the
server, the app therefore still shows what it knew; without a connection it does so until there is one. This is inherent
in offline use. After that:

- 401: nothing stored for the account is shown or handed out until the server accepts it again. The data stays on the
  device, because an expired token is usually renewed.
- 403 or 404 for one document: it disappears from the screen, and with its file from the device.
- 403 for a list: the list is not shown. Everything about documents is deleted if the server also refuses the list of all
  documents.
- A sync that no longer lists a document asks for it by id once more and then deletes it, with its file.

Data is only deleted on an answer that Paperless itself gave (a `detail` text or the `X-Api-Version` header). A reverse
proxy with a stopped server behind it also answers 404, a web application firewall 403, and Paperless-ngx 3 a plain 400
for a host name it does not know (`PAPERLESS_URL`, `PAPERLESS_ALLOWED_HOSTS`). Such a 400 or 404, server errors (5xx) and
timeouts count as unreachable: stored data stays on show and nothing is removed.

Versions are compared by `modified`, because Paperless-ngx offers no checksum in lists. Changing only metadata therefore also
reloads the file.
