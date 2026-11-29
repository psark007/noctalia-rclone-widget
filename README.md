# Rclone Manager for Noctalia

Manage Rclone mounts and transfer tasks from Noctalia. Choose Copy, Sync, or
Bisync as the type for each task. New installs start empty; nothing mounts or
transfers automatically. The plugin is
standalone and does not require GNOME Shell. Its default data directory is
`~/.config/noctalia-rclone`; change it in Noctalia plugin settings to share
definitions with another frontend.

## Use

- Add mounts and tasks in the Noctalia panel. Copy/Sync endpoints can be local
  paths or explicit `remote:path` values; supported directions include local to
  remote, remote to local, remote to remote, and local to local. Bisync always
  pairs exactly two folders.
- Edit a single-destination Copy/Sync task to turn it into Bisync, or convert a
  Bisync task back to Copy/Sync. The paths, schedule, and run history carry over.
  A multi-destination task must first be split into single-destination tasks
  before converting one to Bisync, so no destinations are silently dropped.
  Mountpoints must already exist and be empty. Active mounts cannot be edited or
  removed.
- Use the panel's **Settings** tab to enable or disable logging and open log files. The data
  directory itself is set in Noctalia plugin settings; it controls definitions,
  state, logs, and cache.
- Tasks run on demand or on a daily/weekly local-time schedule. Each task can
  have only one run at a time; separate tasks may run concurrently. Multiple
  destinations run sequentially; a failed destination stops the task.
  Single-destination tasks can run in reverse.
- Bisync tasks run on demand or on a daily/weekly schedule. Use **Resync** to
  establish the baseline before the first normal run, including before the next
  scheduled run after converting a scheduled task. Normal Bisync propagates
  changes and deletions both ways; Resync remains manual. It is not a real-time watcher.
- Create a pipeline to run existing Copy, Sync, and Bisync tasks in sequence.
  It stops at the first failed step and can be scheduled daily or weekly. Turn
  off individual schedules for tasks included in a scheduled pipeline. Resync
  each Bisync pair once before adding it to a pipeline.
- Reorder mounts and tasks, including Bisync tasks, with the up/down buttons in their rows.
- Run, Reverse, Resync, Stop, and Remove require confirmation.
- **Sync can delete destination-only files**, including local files when
  downloading or reversing an upload. Check paths before confirming.

The bar shows counts such as `2M 1T` for two mounts and one active job; mount
counts are blue, transfer counts are green, and zero values are omitted. Hover
the cloud for transfer totals, speed, ETA, and
up to three active filenames per transfer. The status popup separates mount
status from transfer progress; running jobs show aggregate and per-file progress
and speed. The settings button opens the panel's management view, with distinct
Mounts and Tasks sections for adding, editing, reordering, and removing
definitions. Bisync is one of the task types. Routine mount and transfer actions
remain in the status view.
Status refreshes every two seconds. Work runs
in transient `systemd --user` services, so closing or reloading Noctalia does
not stop it: stop transfers and unmount explicitly.
Schedules use the user systemd manager. With lingering disabled, a missed timer
activation is picked up when the user session starts again.

Stopping or interrupting a Copy/Sync task does not resume a partially uploaded
file from its exact byte offset. A later run skips files that already match and
retries incomplete files. Bisync interruption is more sensitive: stop it with
the widget's **Stop** button when possible, and inspect its log if the next run
reports that a resync is needed. Do not choose **Resync** without reviewing
which side should win conflicts.

## Mount caching

New mounts default to **Reads and writes** (`--vfs-cache-mode full`), **5G**
maximum size, **24h** maximum age since last access, and **10G** minimum free
space target. These are editable safeguards, not a claim that disk space is
currently low. Full mode caches only data accessed, uses local disk rather than
RAM, and cache files for crypt remotes contain decrypted data locally.

New mounts have their own cache root under
`.cache/mounts/<mount-id>/` in the selected data directory. Existing mounts are not moved;
an absent `cacheDir` keeps Rclone's original default cache root. Cache files are
never deleted when definitions are removed. Changes to caching take effect on
the next mount, not an active mount. Check disk space, permissions, and backups.

Mounts, tasks, and Bisync runs use 8 transfers and 16 checkers. Caching does not
affect transfers.

## Logs and safety

The panel's **Settings** tab provides log access and a logging toggle. Opt-in
logging is off by default. Logs are kept under
the selected data directory's `.state/logs/` directory, with private directory and file
permissions and bounded retention. New log filenames begin with the local
timestamp `yyyy-mm-dd_hh-mm-ss`. Logs may contain filenames, paths, and
provider errors. **Review logs before sharing**; they are not automatically safe
to publish.

Unmount checks Rclone's VFS queue twice before detaching and does not force or
lazily detach a busy FUSE mount. An empty VFS queue is not proof that open files
are durable. Stop applications writing to the mount, close their files, and
verify important remote files independently. The loopback-only Rclone RC
interface is powerful user-level access; do not expose its ports to untrusted
processes or networks.

## Data and privacy

By default, definitions, task history, diagnostics settings, logs, and caches
stay outside this repository in the selected data directory. If you choose a
directory inside the repository, do not commit its private data. Configure
Rclone remotes separately; the plugin does not discover or store their
credentials. Do not commit `rclone.conf`, saved definitions, logs, or history.

## Transfer definitions between devices

There is no built-in import/export button. Mount, task, Bisync, and pipeline
definitions are stored in the selected data directory as `mounts.json`,
`tasks.json`, `bisyncs.json`, and `pipelines.json`. Copy `task-order.json` too
to preserve the shared Copy/Sync/Bisync order. Stop active mounts and tasks,
including Bisync tasks and pipelines, then copy these files
to the same directory on the other device. Do not copy `.state` unless run
history and logs should be transferred too.

Before using the copied definitions, update device-specific absolute local paths
for mountpoints, task sources and destinations, Bisync folders, and mount
`cacheDir` values.
Mountpoints must already exist and be empty. Configure the same Rclone remote
names separately on the destination device; remote credentials are stored in
Rclone's separate `rclone.conf` and must be transferred or configured securely.
Review copied definitions before starting any mount or task.

## Install and develop

Requirements:

- Noctalia with plugin API 24
- `python3` and `rclone`
- `systemd --user`
- FUSE (`fusermount3`)

Link this directory into Noctalia's plugin directory:

```sh
mkdir -p ~/.local/share/noctalia/plugins
ln -sfn ~/Projects/noctalia-rclone-widget ~/.local/share/noctalia/plugins/rclone-status
```

Noctalia watches plugin files and hot-reloads changes. Validate the plugin with:

```sh
noctalia plugins lint ~/Projects/noctalia-rclone-widget
```

## License

MIT; see [LICENSE](LICENSE).
