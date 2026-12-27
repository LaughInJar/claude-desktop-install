# claude-desktop-install

Installs and updates [Claude Desktop](https://claude.com/download) on Linux
distributions Anthropic has no package for, such as Gentoo. It takes the
official Debian package and installs it for the current user, without root,
`dpkg` or `apt`.

This is an unofficial script, not affiliated with or supported by Anthropic.
Claude Desktop for Linux is in beta, and Anthropic only supports it on Debian
and Ubuntu.

## Usage

```shell
git clone https://github.com/LaughInJar/claude-desktop-install.git
cd claude-desktop-install
./install-claude-desktop.sh
```

| Command | |
| --- | --- |
| `./install-claude-desktop.sh` | Install, or update to the newest version |
| `./install-claude-desktop.sh check` | Show the installed and the newest version |
| `./install-claude-desktop.sh --force` | Reinstall even if the version is current |
| `./install-claude-desktop.sh uninstall` | Remove everything except your data in `~/.config/Claude` |

Claude Desktop doesn't update itself on Linux, so run the script again from time
to time. Quit the app first, including its tray icon: the script won't replace a
running version. Its messages are in German.

## Requirements

- x86_64 or arm64 (arm64 is untested) with glibc 2.34 or newer
- `curl`, `gpg`, `gpgv`, `ar` (binutils), `tar` and `xz`
- User namespaces (`CONFIG_USER_NS`) for the app's sandbox
- The libraries the app needs, among them GTK 3, NSS, libnotify and libsecret.
  The script names missing ones after installing, but doesn't install them.
- KWallet or GNOME Keyring, so that the app can remember your sign-in

Tested on Gentoo with KDE Plasma on Wayland.

## What it does

1. Downloads the index of Anthropic's apt repository and checks its signature
   against the [published key](https://code.claude.com/docs/en/desktop-linux)
   (`31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE`).
2. Downloads the newest package and checks it against the checksum in that index.
3. Unpacks it and swaps it in. If the swap fails, the previous version is put back.
4. Sets up the menu entry, icons, file types and the handler for `claude://` links.

The package's own maintainer scripts are never run.

| Path | |
| --- | --- |
| `~/Applications/Claude-Desktop` | The app |
| `~/.local/bin/claude-desktop` | Symlink to the app |
| `~/.local/share/applications`, `icons`, `mime` | Desktop integration |

## Cowork

Chat and Claude Code work without further setup. Cowork runs its tasks in a
virtual machine and needs more, which the script doesn't set up because it takes
root. On Gentoo that should be the following (untested):

- `app-emulation/qemu`, `app-emulation/virtiofsd` and `sys-firmware/edk2`
- A kernel with KVM and `CONFIG_VHOST_VSOCK`
- Your user in the `kvm` group
- The UEFI firmware where the app looks for it:
  `ln -s edk2/OvmfX64 /usr/share/OVMF`

See Anthropic's [Cowork requirements](https://code.claude.com/docs/en/desktop-linux#cowork-requirements).

## License

The script is available under the [MIT License](LICENSE). Claude Desktop itself
is not part of this repository and is subject to Anthropic's terms.
