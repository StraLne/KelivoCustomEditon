<div align="center">

<img src="assets/app_icon.png" alt="Kelivo" width="112" />

# Kelivo Custom Edition

A community fork of the open-source **Kelivo 1.3.10** LLM client, with additional Android device tools.

[Releases](https://github.com/StraLne/KelivoCustomEditon/releases) · [Upstream project](https://github.com/Chevey339/kelivo)

**English** · [简体中文](README_ZH_CN.md)

</div>

## About this fork

This repository starts from the source code of **Kelivo 1.3.10**, an open-source cross-platform LLM client built with Flutter. It keeps the upstream architecture and the full upstream feature set, and adds the changes listed below.

The fork is maintained independently. It is **not affiliated with or endorsed by** the upstream project. For the complete upstream documentation — providers, workspaces, MCP, memory, world books, search, voice, backups and more — see the [upstream README](https://github.com/Chevey339/kelivo#readme).

## Changes in this fork

### Calendar and alarm tools

Available per assistant under **Assistant → Local tools**. Android-only and hidden on other platforms.

- **Calendar modify** (`calendar_modify`)
  - Update or delete calendar events on this device.
  - Editing a single occurrence of a recurring event splits the series so only that occurrence changes; recurrence patterns that cannot be split safely are rejected with an explanation.
  - Every call asks for user confirmation and requires the calendar permission.
- **Set alarm** (`alarm_set`)
  - Set a one-time or weekly repeating alarm through the system Clock app.
  - Every call asks for user confirmation.
- **Calendar create** now prefers the phone's local calendar, so events it creates stay editable by `calendar_modify`.

### SMS, files and installed-apps tools

Three device-backed tools are available per assistant under **Assistant → Local tools**. They are Android-only and are hidden on other platforms.

- **SMS** (`sms`)
  - Read the inbox, optionally filtered by sender address or a body keyword, with a configurable result limit.
  - Send a text message to up to 10 recipients. Long bodies are split into multipart messages automatically.
  - Requires `READ_SMS` and `SEND_SMS`. Every call asks for user confirmation. Permission denial, including Android 13+ restricted settings, is surfaced with a shortcut to system settings.
- **Files** (`files`)
  - List, read, write, create directories, copy, move and delete files in shared storage.
  - Text reads and writes are capped at 1 MB and validated as UTF-8.
  - Path traversal is rejected; `Android/data` and `Android/obb` are blocked; deleting the shared-storage root or the `Android` directory is refused.
  - Requires All files access. Every call asks for user confirmation.
- **Installed apps** (`installed_apps`)
  - List installed applications with package name, label, version name, version code and system-app flag.
  - Supports keyword filtering, a result limit and an option to exclude system apps.
  - Read-only and does not require confirmation.

### Tool UI, permissions and rendering

- New rows, icons and localized titles for the tools in the assistant settings and the conversation tool sheet.
- Permission prompts when enabling a tool, with guidance to system settings when a permission is denied.
- Approval gating for calendar changes, alarms, SMS and file operations; installed-app listing is read-only.
- Chat tool-call cards show the new tools with their icons and titles.

### Localization

- Added strings and descriptions for English, Simplified Chinese, Traditional Chinese, Korean, Russian and Turkish.

### Other changes

- Removed the in-app sponsorship page and the desktop sponsorship dialog.
- Enabled the Gradle build cache and kept build outputs out of the source tree.
- Added unit tests for the local-tool registry, the alarm request model, the calendar recurrence editor, and the Android implementations of the SMS parser and file tool.

## Downloads

Android APKs are published on this repository's [Releases](https://github.com/StraLne/KelivoCustomEditon/releases) page, split by ABI (`arm64-v8a`, `armeabi-v7a`, `x86_64`). Release builds are signed with the project's release key; install a newer version over an older one without uninstalling.

## Building from source

Requirements match the upstream project: Flutter 3.47.6 or newer, the platform toolchain for your target, and the Android SDK for Android builds.

```bash
git clone https://github.com/StraLne/KelivoCustomEditon.git
cd KelivoCustomEditon
flutter pub get
flutter run
```

Release APKs:

```bash
flutter build apk --release --split-per-abi
```

The package version follows Dart's three-part semver. A four-part display version such as `1.3.10.1` is passed on the command line:

```bash
flutter build apk --release --split-per-abi --build-name=1.3.10.1 --build-number=95
```

## Upstream and license

Kelivo is created by [Chevey339](https://github.com/Chevey339) and its contributors. This fork preserves the upstream license: **GNU Affero General Public License v3.0** — see [LICENSE](LICENSE). Upstream source: <https://github.com/Chevey339/kelivo>.