# shell-discouraged-mispackager

## Files (relative to the installation root)

| Path | Purpose |
|------|---------|
| `packages.sources` | Declarative package and requirement list. |
| `packages.pinned.sources` | Generated pin file (exact URLs and commits). |
| `package-paths.export` | Generated `__<project>_package_path` variables. |
| `FLAG_IS_MISPACKAGED` | Required marker. The installer refuses to run without it. |
| `archive/downloads/`, `archive/installations/` | Archived ZIPs and previous installs. |
| `user/<project>/` | Default location for ordinary packages. |
| `core/` | Bootstrapped core packages. |
| `<package>/packages.control/<name>` | Optional post-install handler. |
| `<package>/discouraged-installation-settings.markdown` | Per-package metadata. `package valid: true` marks a complete install. |
| `state/` | Recovery files (see below). |
| `<package>/extract-in-progress.tmp` | Present if an extract failed. The package will be re-installed. |
| `<package>/commit-in-progress.tmp` | Present if a package was moved before state files were updated. |
| `<package>/handler-running.tmp` | Present if a handler did not finish. |
| `<package>/handler-pending.tmp` | Present if a handler should be retried. |

### `state/`

| Path | Purpose |
|------|---------|
| `installer-running.tmp` | Present while a run is in progress. If found at start, the previous run did not finish cleanly. |
| `handler-pending.tmp` | Central list of handlers to retry. |
| `pin-dynamic.marker.tmp` | Hash of pin and dynamic contents. A mismatch triggers restore or rebuild. |
| `commit-pending.tmp` | Packages moved in the current commit, cleared after success. |
| `last-known-good/` | Copy of pin, dynamic, and markers from the last successful run. |
| `last-run-backup/` | Another copy, used to restore requirement pins. |
| `staging/packages/` | In-progress installs. Discarded on interrupt; moved into the live tree at commit. |

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success. |
| 1 | Failure (missing requirement, download error, conflict, …). |
| 11 | Bootstrap script was replaced; restart so the new on-disk copy is sourced once. |
| 12 | Core packages updated; re-source and re-run. |
| 130 / 143 | Interrupted. Staging is discarded; state files are restored. |

## Layout of the installer

`bin/discouraged` sources `library/install-discouraged-packages`, which sources `library/utilities/`. `library-archive/` is the previous working monolith; it is the behavior baseline and is not part of the live layout.

| File | Owns |
|------|------|
| `library/install-discouraged-packages` | Entry point `install_package`, path helpers, and the run outline. |
| `library/bootstrap-inject-package` | Installs core packages before the main library exists. |
| `library/utilities/requirement-resolution.bash` | URL, tag, branch, version resolution, `entry_resolve`. |
| `library/utilities/install-state.bash` | `process_requirement`, queue, conflict checks, pending marks, recovery preamble, `perform_core_updates`. |
| `library/utilities/install-actions.bash` | Extract, backup, settings, staging, commit, `entry_extract`, `should_skip_install`. |
| `library/utilities/pin-dynamic.bash` | Pin file, dynamic export, markers, rebuild, `commit_run`, `finalize_pin_and_dynamic`. |
| `library/utilities/handlers.bash` | Handler discovery, subshell execution, `check_and_run_handlers`. |
| `library/utilities/locks.bash` | flock acquire/release and stale-lock cleanup. |

Shared state between the installer and the bootstrapper (`installation_root`, `installed_paths`, and the `__…_package_path` variables) stays global so the two can cooperate.
