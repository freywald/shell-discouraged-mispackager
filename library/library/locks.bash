#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE

function remove_stale_lock() {
	local lockfile="$1"
	[[ ! -f "$lockfile" ]] && return 0
	local age=$(( $(date +%s) - $(stat -c %Y "$lockfile" 2>/dev/null || echo 0) ))
	if (( age > 3600 )); then
		exec {tmpfd}>"$lockfile" || return 0
		if flock --exclusive --nonblock "$tmpfd"; then
			flock --unlock "$tmpfd"
			rm -f -- "$lockfile"
			__info "removed stale lock %s" "$lockfile"
		fi
		exec {tmpfd}>&-
	fi
}
# locks — see header for purpose and shared state

# locks.bash — concurrency locks for the installer

function acquire_install_locks() {
	remove_stale_lock "$installation_root/install.lock"
	remove_stale_lock "$installation_root/$PINNED_FILE.lock"
	remove_stale_lock "$installation_root/$DYNAMIC_FILE.lock"
	if ! command -v flock >/dev/null 2>&1; then
		__error "flock is required but not found (install util-linux or equivalent)"
		local_exit_failsafe
	fi

	mkdir --parents -- "$installation_root" "$installation_root/state" || local_exit_failsafe

	root_lock_file="$installation_root/install.lock"
	exec {root_lock_fd}>"$root_lock_file" || local_exit_failsafe
	if ! flock --exclusive --timeout 60 "$root_lock_fd"; then
		__error "failed to acquire installation root lock within 60 seconds"
		local_exit_failsafe
	fi

	pinned_file_lock="$installation_root/$PINNED_FILE.lock"
	exec {pin_lock_fd}>"$pinned_file_lock" || local_exit_failsafe
	if ! flock --exclusive --timeout 60 "$pin_lock_fd"; then
		__error "failed to acquire pin file lock within 60 seconds"
		local_exit_failsafe
	fi

	dynamic_file_lock="$installation_root/$DYNAMIC_FILE.lock"
	exec {dynamic_lock_fd}>"$dynamic_file_lock" || local_exit_failsafe
	if ! flock --exclusive --timeout 60 "$dynamic_lock_fd"; then
		__error "failed to acquire dynamic export lock within 60 seconds"
		local_exit_failsafe
	fi

	trap 'release_install_locks' EXIT
}

function release_install_locks() {
	flock --unlock "$root_lock_fd" 2>/dev/null || true
	flock --unlock "$pin_lock_fd" 2>/dev/null || true
	flock --unlock "$dynamic_lock_fd" 2>/dev/null || true
	exec {root_lock_fd}>&- {pin_lock_fd}>&- {dynamic_lock_fd}>&- 2>/dev/null || true
	rm -f -- "$root_lock_file" "$pinned_file_lock" "$dynamic_file_lock" 2>/dev/null || true
}
