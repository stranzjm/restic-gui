# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] – 2026-05-26

### Added
- Browser-based GUI for restic backups stored on SMB/CIFS network shares
- **Create Backup** page with live progress ring, file/byte statistics and dry-run support (restic ≥ 0.14.0)
- **Restore** page with snapshot-ID or `latest` selection, target directory browser, optional path filter, optional pre-restore directory clear, and post-restore comparison via `rsync`
- **Maintenance** page: integrity check, prune, repository statistics and snapshot list with per-snapshot delete
- **Configuration** page: SMB share, mount point, SMB version (auto-detect or manual), credentials file (auto-created), repository path, include/exclude directory lists with interactive directory browser
- **Initialize** page: create a new encrypted repository with password confirmation
- Directory browser dialog: navigable tree, normal directories first then hidden directories (greyed out)
- Repository password synced automatically across all pages after first entry
- Sudo password dialog: prompts once when the sudo session has expired; no stored credentials
- Automatic browser launch on server start (`xdg-open` with fallbacks)
- `restic-gui-start.sh` / `restic-gui-stop.sh` helper scripts for daemon-mode operation
- Configurable port via `-p` flag (default 8181)
- All configuration stored locally in the script directory (no system-wide installation required)
- sudoers rule created automatically on first run (NOPASSWD for mount, umount, restic, rsync)
- Post-restore ownership fix: intermediate directories created by root are returned to the current user automatically

### Requirements
- Ubuntu 22.04 or any Linux distribution with bash, socat, restic, cifs-utils, rsync
- restic ≥ 0.14.0 required for dry-run; earlier versions supported for all other features
