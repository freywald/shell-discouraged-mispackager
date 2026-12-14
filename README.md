# shell-discouraged-mispackager

```
It's discouraged!
```

## Overview

**discouraged** is a Bash-based package and dependency manager but any usage is discouraged.

**discouraged** installs GitHub repositories or direct compressed archive files (ZIP etc.) based on a declarative `packages.sources` file.

See in `examples/` for a working wrapper and configuration but it's discouraged.

### Key Features

- **Declarative sources**: Uses `packages.sources` (and optional `packages.pinned.sources` for reproducibility) in the sourcetree format.
- **GitHub resolution**: Resolves to the latest release tag when possible, otherwise a specified or primary branch (default: `master`). Supports explicit tags, branches, commits, and direct ZIPs.
- **Nested dependencies**: Packages can declare their own `packages.sources`; these are processed recursively.
- **Pinning**: Generates and respects a pin file with exact download URLs, commits, and versions.
- **Requirements**: Checks for required programs or apt packages before proceeding.
- **Staging**: New installs and updates are extracted into `state/staging/` and moved into the live tree only at commit. A crash before commit leaves the live tree unchanged.
- **Recovery**: Incomplete extracts, unfinished commits, and unclean previous runs are detected via marker files and repaired on the next run.
- **Safe updates**: Backs up previous installations, supports forced reinstalls, and handles core/bootstrapped libraries (exit 12 means re-source and re-run).
- **Post-install handlers**: Sources handler scripts from `packages.control/<project>` and runs them in a subshell. This is a deliberate break from `library-archive/`, which ran handlers in the current shell. A handler that must affect the parent (set variables, `cd`, register further handlers) must write assignments to `$handler_result_file` or call `mark_sourced_for_parent`. Side effects that stay inside the subshell are discarded.
- **Dynamic paths**: Writes `package-paths.export` with `__<project>_package_path` variables that point at the live install location.
- **Conflict detection**: Detects version conflicts across the dependency tree.
- **Cleanup**: Archives downloaded ZIPs and previous installations; removes orphaned packages on an explicit full update.

It depends on **ex10dead-common-library** (logging, path helpers, prompts) and **sourcetree-datafile-format** (parsing sources files). `bootstrap_inject_package` installs these core components first.

Typical usage is via `examples/install`, which sets the installation root, bootstraps the core components, and invokes the installer.

## Usage

```bash
# Typical entry point (see examples/install)
./install [OPTIONS]
```

The example wrapper passes most options through and treats exit code 12 as “core libraries updated; restart”.

## Options

Recognized by `install_package`. Unknown options are an error.

| Option | Description |
|--------|-------------|
| `--debug` / `--verbose` / `--quiet` | Logging level. |
| `--print-sources`, `--print` | Parse and print the dependency tree, then exit. |
| `--installation-root PATH` | Installation root. Must contain `FLAG_IS_MISPACKAGED`. |
| `--force-install-all` | Reinstall existing packages too. |
| `--force-download-newer`, `--update` | Prefer newer releases or branch commits. |
| `--update-pinned` | Also update explicitly pinned packages. |
| `--update-to-any-depth` | Apply updates to nested dependencies too. |

Without an update flag the pin file is preferred.

Core/bootstrapped packages are updated specially and return exit 12.

An explicit update with no package selection removes orphans (backed up first). A selective update does not.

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

## Example `packages.sources`

```
# name=ex10dead_common_library
# _type=package
https://github.com/freywald/ex10dead-common-library

# _type=requirement
# apt=curl
```

Metadata lines (`# key=value`) can set `tag`, `branch`, `sha256`, `installation_path`, and others.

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
