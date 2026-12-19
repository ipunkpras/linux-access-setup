# Linux Access Manager v2.2.0

## Highlights

- Replaces full-screen redraw during interactive menu navigation with incremental ANSI rendering.
- Keeps the menu frame, header, and static footer in place while repainting only the previous and current selection rows.
- Supports Up/Down arrows and j/k navigation.
- Restores terminal cursor visibility when leaving the menu and when the application exits.
- Keeps the application as a standalone Bash TUI with no additional runtime dependencies.

## Installation

```bash
curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/install.sh | sudo bash
sudo lam
```

The installer verifies the existing release archive and the separately versioned menu renderer using SHA-256 before installation.
