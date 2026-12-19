# Linux Access Manager v2.2.1

## Fixes

- Fixes Escape-key parsing so a standalone Esc returns to the parent menu while arrow-key escape sequences are handled separately.
- Avoids Bash `set -e` termination when moving the highlighted selection back to index zero.
- Keeps menu navigation incremental: only the old and new selection rows are repainted; the screen is not cleared on Up/Down.
- Restores terminal cursor visibility when the menu is left and when LAM exits.

## Upgrade

```bash
curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/install.sh | sudo bash
sudo lam
```

After upgrading, the header should report `v2.2.1`.
