# IdeaVault

![IdeaVault preview](preview.png)

A native [Omarchy](https://omarchy.org/) shell bar plugin for capturing quick
Markdown ideas — with 1-click copyable fenced code blocks — alongside a
PIN-encrypted password and secrets vault stored in a folder you choose.

## Features

- **Quick Markdown Ideas:** Create, search, read, edit, and delete ideas from
  the top bar (or a Hyprland keybinding).
- **Safe Markdown Rendering & 1-Click Code Copy:** Headings, lists, quotes, and
  fenced ```` ``` ```` code blocks render cleanly using `Text.PlainText` (zero
  HTML/RichText injection risk), with a **Copy** button on every code block for
  configs, SMTP snippets, or commands.
- **Portable Storage for Backups:** Pick any folder or existing `.md` file
  using Omarchy's native file chooser (Folio / XDG Desktop Portal) — ideal for
  cloud-synced folders. An empty folder starts fresh automatically; an existing
  folder immediately loads its `.md` files and `vault.enc`.
- **PIN-Protected Secure Vault (`vault.enc`):**
  - Hybrid entries: title, optional username/email, optional URL/host, masked
    password (with reveal toggle + CSPRNG password generator), and encrypted
    Markdown notes with sensitive 1-click copyable code blocks.
  - Real authenticated encryption: **AES-256-GCM** with **scrypt** key
    derivation (`N=32768, r=8, p=1`), random 16-byte salt, random 12-byte nonce
    per write, AAD header binding, atomic `0600` file writes.
  - PINs and secrets are passed strictly over `stdin`, never via command-line
    arguments (`argv`) or environment variables.
  - **Sensitive Clipboard Copy:** Copies vault passwords and vault code blocks
    with `wl-copy --sensitive` (excluded from clipboard history) and clears the
    clipboard automatically after 25 seconds (only if the clipboard still holds
    that exact secret).
  - **Auto-Lock:** Configurable inactivity timeout (`1m`, `3m`, `5m`, `10m`, or
    immediately on panel close) plus a manual Lock button and right-click lock
    on the bar icon.
- **Multilingual & Theme-Aware:** Ships with English (`en`) and Brazilian
  Portuguese (`pt-BR`) translations and follows your active Omarchy theme live.
- **Offline & Zero Extra Dependencies:** Makes zero network requests. Uses only
  Python 3 standard library, OpenSSL `libcrypto`, and `wl-copy`/`wl-paste`
  (all included with Omarchy).

## Installation

```bash
omarchy plugin add https://github.com/ferllon/omarchy-ideavault.git --enable
```

Optional Hyprland shortcut in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + SHIFT + I", "IdeaVault", { panel = "ferllon.ideavault" })
```

## Settings

Configure inside the plugin (**Storage & Security** gear icon) or via
`omarchy bar set`:

```bash
omarchy bar set ferllon.ideavault storageDir "~/Documents/IdeaVault"
omarchy bar set ferllon.ideavault ideasFile "ideas.md"
omarchy bar set ferllon.ideavault autoLockMinutes 3
omarchy bar set ferllon.ideavault clipboardClearSeconds 25
```

| Key | Default | Description |
|---|---|---|
| `storageDir` | `""` (`~/Documents/IdeaVault`) | Folder containing your `.md` files and `vault.enc` |
| `ideasFile` | `""` (`ideas.md`) | Active Markdown filename in `storageDir` |
| `autoLockMinutes` | `3` | Minutes of inactivity before the vault locks (`0` = lock on close) |
| `clipboardClearSeconds` | `25` | Seconds before copied vault secrets auto-clear (`0` = disabled) |

## Dependencies

All dependencies are part of a standard Omarchy desktop:

- Omarchy Quickshell (`omarchy-shell`)
- `python3` + OpenSSL `libcrypto` (for AES-256-GCM + scrypt)
- `wl-copy` / `wl-paste` (from `wl-clipboard`)

## Validation & Tests

```bash
omarchy plugin validate ~/.config/omarchy/plugins/ferllon.ideavault
/usr/lib/qt6/bin/qmllint -I /usr/share/omarchy/shell ~/.config/omarchy/plugins/ferllon.ideavault/*.qml
node ~/.config/omarchy/plugins/ferllon.ideavault/tests/test_model.js
python3 ~/.config/omarchy/plugins/ferllon.ideavault/tests/test_backend.py
```

## Removal

```bash
omarchy plugin remove ferllon.ideavault
```

Removing the plugin does not delete your `ideas.md` or `vault.enc` files in
your storage folder.

## License

MIT. See [LICENSE](LICENSE).
