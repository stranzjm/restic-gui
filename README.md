# Restic GUI

A browser-based graphical interface for [restic](https://restic.net/) backups stored on an SMB/CIFS network share.

## Requirements

Install the following packages before use:

```
sudo apt install restic socat cifs-utils rsync
```

> **Note:** The **dry run** option requires restic **0.14.0 or newer**.  
> Check your version with `restic version`.  
> Ubuntu 22.04 ships restic 0.12.1, which does not support dry run.  
> A newer version can be downloaded from [restic.net](https://restic.net) or
> updated with `sudo restic self-update`.

## Starting

```
./restic-gui-start.sh
```
or

```
./restic-gui-start.sh -p <port>
```

The server starts on port **8181** by default.  
The default browser opens automatically.  
Use `-p` to choose a different port, e.g. `./restic-gui-server.sh -p 9090`.

## Stopping

```
./restic-gui-stop.sh
```

## First-time setup

### 1 – Configuration

Open the **Configuration** page and fill in:

| Field | Example |
| --- | --- |
| SMB Share | `//nas/backup` |
| SMB Version | leave empty (auto-detected), or set e.g. `1.0`, `2.1`, `3.0` |
| SMB Username | `myuser` |
| SMB Password | `mypassword` |
| Credentials File | `~/.smbcredentials` (default, auto-created) |
| Mount Point | `/mnt/backup` |
| Repository Path (relative to mount point) | `restic-repo` |
| Directories to Include | One path per line, e.g. `/home/user` |
| Directories to Exclude | One path per line, e.g. `/home/user/.cache` |

The credentials file is created automatically when **Save** is clicked.  
The default location is `~/.smbcredentials`.  
Permissions are set to `600` so only root can read it (required by `sudo mount.cifs`).  
To store the credentials in a system directory (e.g. `/etc/restic/smb-credentials`), the system password (sudo) is requested automatically if needed.

Click **Save**.

### 2 – Initialize repository

Open the **Initialize** page, enter a new repository password (twice) and click **Create Repository**.  
This is only needed once.

## Creating a backup

1.  Open the **Create Backup** page.
2.  Enter the repository password.
3.  Optional – **Dry run**: tick the checkbox to simulate the backup without writing any data.  
    Requires restic >= 0.14.0.
4.  Click **▶ Start Backup**.
5.  Progress and statistics are shown while the backup runs.

## Restoring files

1.  Open the **Restore** page.
2.  Enter the repository password.
3.  Enter a **Snapshot ID** (e.g. `a1b2c3d4`) or leave `latest` to use the most recent snapshot.
4.  Set the **Target Directory** (e.g. `/tmp/restore`).  
    Use 📁 to browse.
5.  Optional – **Restore only this path**: limits the restore to a specific path within the snapshot (e.g. `/home/user/Documents`).
6.  Optional – **Clear target directory before restore**: deletes all existing contents of the target directory before restoring.
7.  Optional – **Compare with original files**: after a successful restore, compares the restored files with the originals using `rsync`.  
    Available only when a specific path is set and the target is not `/`.  
    The comparison covers file content (checksum), permissions, owner and group.
8.  Click **▶ Restore**.

> **Note:** Files in the target directory are owned by `root` after the restore (restic runs as root).  
> The target directory itself is returned to your user afterwards.

## Repository maintenance

Open the **Maintenance** page and enter the repository password, then use:

| Button | Action |
| --- | --- |
| 🔍 Check Integrity | Verifies that all data in the repository is consistent. |
| 🧹 Prune | Removes data that is no longer referenced by any snapshot. |
| 📊 Statistics | Shows repository and backup size statistics. |
| 📋 Show Snapshots | Lists all snapshots; individual snapshots can be deleted. |

## Include and Exclude rules

### Directories to Include

Each line in the **Directories to Include** field is a path that restic backs up.  
Restic traverses each listed path recursively and backs up all files and subdirectories within it.

Example:

```
/home/user
/etc
```

### Directories to Exclude

Each line in the **Directories to Exclude** field is a pattern passed to restic as `--exclude`.  
Restic checks every file and directory it encounters against all exclude patterns.  
If a path matches, it is skipped — including all files inside it.

**Wildcard rules:**

| Pattern | Meaning |
| --- | --- |
| `*` | Any sequence of characters, **not** crossing a `/` separator |
| `**` | Any sequence of characters, **including** `/` separators (crosses directory boundaries) |
| `?` | Exactly one character, not `/` |
| `[abc]` | One character from the set |
| `[^abc]` | One character **not** in the set |

A trailing `/` restricts the pattern to directories only.

**Examples:**

| Pattern | Matches | Does not match |
| --- | --- | --- |
| `/home/user/.cache` | `/home/user/.cache` and everything inside | `/home/user/.cache2` |
| `/home/user/*/tmp` | `/home/user/foo/tmp` | `/home/user/foo/bar/tmp` |
| `/home/user/**/.cache` | `.cache` at any depth under `/home/user/` |   |
| `*.log` | Any file ending in `.log` anywhere in the tree |   |
| `/home/user/.*` | Hidden files/dirs directly in `/home/user/` |   |

### Conflict: exclude matches a parent of an included path

If an exclude pattern matches a **parent directory** of an included path, restic may skip that  
parent entirely and never reach the included path.

Example of a conflict:

```
Include:  /home/user/Tools/restic/restic-gui
Exclude:  /home/user/Tools/*/
```

The pattern `/home/user/Tools/*/` matches `/home/user/Tools/restic/`, which is the  
parent of the included path.  
Depending on the restic version, `restic-gui` may or may not be backed up.

**Rule:** Never use a wildcard exclude pattern that matches a directory on the path to an  
included directory.

**Safe alternatives:**

- List the excluded directories explicitly instead of using wildcards:
  ```
  /home/user/Tools/other-tool/
  /home/user/Tools/yet-another/
  ```

- Use `**` to exclude only the contents, not the directory itself:
  ```
  /home/user/Tools/other-tool/**
  ```

- Test with dry-run before the first real backup (requires restic >= 0.14.0):
  Enable the **Dry run** checkbox on the **Create Backup** page; no data is written, the progress display shows which files would be backed up.

## Password handling

*   The repository password entered on any page is automatically synced to all other pages.
*   Privileged operations (mounting, restic, rsync) require `sudo`.  
    If the sudo session has expired, a dialog will prompt for the system password.

## Files

| File | Purpose |
| --- | --- |
| `restic-gui-server.sh` | HTTP server and backend logic |
| `restic-gui.html` | Frontend (single-page app) |
| `restic-gui-server.conf` | SMB/repository configuration (auto-generated) |
| `restic-gui-includes.txt` | Directories to include in backups (auto-generated) |
| `restic-gui-excludes.txt` | Directories to exclude from backups (auto-generated) |
| `restic-gui.log` | Server log |