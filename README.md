<p align="center"><img src="icon.png" width="128" alt="SkyPort icon"></p>
<h1 align="center">SkyPort</h1>
<p align="center">A native SFTP / FTPS client for macOS, inspired by WinSCP. Built with SwiftUI.</p>
<p align="center"><b>English</b> · <a href="README.ru.md">Русский</a></p>

> **Version 1.0.** SFTP is the main tested mode. FTPS is experimental. The interface is currently in Russian only.

![Main window](docs/screenshots/main.png)
![Connection](docs/screenshots/connect.png)
![Settings](docs/screenshots/settings.png)

## Features
- Two panels (Mac and server), back / forward / up, editable path
- SFTP with password or SSH key; FTPS with certificate verification
- Drag and drop between panels and from Finder
- Open and edit server files in any app, with upload on save
- One-way folder sync (compares name and size only)
- Permissions, rename, new folder, delete with confirmation
- Passwords stored in Keychain; host key fingerprint shown on first SFTP connection
- Status panel with a transfer log

## Build
Requires a Mac with Apple silicon, macOS 14+ and Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/North-Anvil/SkyPort.git
cd SkyPort
bash build.sh
```

## Limitations
No plain FTP, SCP, WebDAV or S3; no pause or per-file percentage. Names containing `* ? [ ]` can only be renamed over SFTP.
FTPS does not read Windows (IIS) style listings.

## Contributing
Bug reports and pull requests are welcome. Never post passwords, keys or server addresses in issues.

SkyPort is an independent project, not affiliated with WinSCP. License: [MIT](LICENSE).
