#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE
# install-actions — see header for purpose and shared state

# install-actions.bash — concrete install steps
function same_install() {
	[[ ! -d "$target_package_path" ]] && return 1
	# Incomplete extract is not a valid install
	[[ -f "$target_package_path/extract-in-progress.tmp" ]] && return 1
	# Missing settings → not installed. A readable settings file is enough
	# (monolithic installer packages lack "package valid: true").
	local settings="$target_package_path/discouraged-installation-settings.markdown"
	[[ ! -f "$settings" || ! -r "$settings" ]] && return 1
	# Recovery: a pending handler means we must not skip
	[[ -n "${handler_pending["$requirement_project"]-}" ]] && return 1
	if declare -F handler_is_pending_on_disk >/dev/null && handler_is_pending_on_disk "$target_package_path"; then
		return 1
	fi

	local installed_commit="${pinned_commits["$requirement_project"]-}"

	if [[ -z "$requirement_commit" && -f "$target_package_path/discouraged-installation-settings.markdown" ]]; then
		local installed_tag installed_version
		installed_tag="$(settings_value "$target_package_path/discouraged-installation-settings.markdown" "tag")"
		installed_version="$(settings_value "$target_package_path/discouraged-installation-settings.markdown" "version")"
		if [[ -n "$requirement_tag" && "$installed_tag" == "$requirement_tag" ]]; then
			__verbose "same install: tag %s matches for %s" "$requirement_tag" "$requirement_project"
			return 0
		fi
		if [[ -n "$requirement_version" && "$installed_version" == "$requirement_version" ]]; then
			__verbose "same install: version %s matches for %s" "$requirement_version" "$requirement_project"
			return 0
		fi
	fi

	if [[ -n "$requirement_commit" ]]; then
		if [[ -n "$installed_commit" && "$installed_commit" == "$requirement_commit" ]]; then
			__verbose "same install: commit %s matches for %s" "$requirement_commit" "$requirement_project"
			return 0
		fi
		return 1
	fi

	local installed_url="${pinned_urls["$requirement_project"]-}"
	if [[ "$installed_url" == "$requirement_download" ]]; then
		__verbose "same install: download URL matches for %s" "$requirement_project"
		return 0
	fi
	return 1
}

function backup_installation_directory() {
	local path="$1" name="$2"
	mkdir --parents -- "$installation_archive_directory"

	backup_destination="$(unique_destination "$installation_archive_directory/$name-$(date_stamp_from_path "$path")")"
	mv -- "$path" "$backup_destination"

	__info "moved previous install %s -> %s" "$path" "$backup_destination"
}

function extract_zip() {
	local zip="$1" destination="$2"
	local temporary_directory top
	temporary_directory="$(__create_temporary_directory)"
	local status=0
	unzip -q -d "$temporary_directory" -- "$zip" || status="$(__abort_on_interrupt "$?")"
	if (( status != 0 )); then
		# Marker in the destination so the next run rejects a partial extract
		mkdir -p -- "$destination"
		printf 'in-progress\n' >| "$destination/extract-in-progress.tmp"
		[[ -d "$temporary_directory" ]] && rm -rf -- "$temporary_directory"
		return "$status"
	fi

	top="$(find "$temporary_directory" -mindepth 1 -maxdepth 1 -type d -print -quit)"

	if [[ -n "$top" && -z "$(find "$temporary_directory" -mindepth 1 -maxdepth 1 ! -name "$(basename -- "$top")" -print -quit)" ]]; then
		mv -- "$top" "$destination"
	else
		mkdir --parents -- "$destination"
		find "$temporary_directory" -mindepth 1 -maxdepth 1 -exec mv -- {} "$destination/" \;
	fi

	rm -f -- "$destination/extract-in-progress.tmp"
	[[ -d "$temporary_directory" ]] && rm -rf -- "$temporary_directory"
}


function archive_zip() {
	local zip="$1" stem="$2"
	mkdir --parents -- "$zip_archive_directory"

	local destination
	destination="$(unique_destination "$zip_archive_directory/$stem-$(date_stamp_from_path "$zip").zip")"
	mv -- "$zip" "$destination"
	archived_zip="$destination"

	__info "archived zip %s" "$destination"
}

function write_installation_settings() {
	local destination="$1" recorded="${2:-$1}"
	cat > "$destination/discouraged-installation-settings.markdown" <<EOF
# installation settings

- source url: ${requirement_url}
- project: ${requirement_project}
- kind: ${requirement_kind}
- host: ${requirement_host}
- owner: ${requirement_owner}
- repository: ${requirement_repository}
- repository page: ${requirement_page}
- branch: ${requirement_branch}
- tag: ${requirement_tag}
- version: ${requirement_version}
- commit: ${requirement_commit}
- sha256: ${requirement_sha256:-}
- download url: ${requirement_download}
- zip archive: ${archived_zip}
- install directory: ${recorded}
- installed at: $(date +%d-%m-%Y-%H-%M-%S)
EOF
}

function abandon_partial() {
	local status="${1:-"$EXIT_INTERRUPTED"}"
	[[ -n "${installation_zip-}" && -f "$installation_zip" ]] && rm -f -- "$installation_zip"
	if ! $installation_complete && [[ -n "${installation_target-}" && -d "$installation_target" ]]; then
		backup_installation_directory "$installation_target" "${requirement_project:-"partial"}"
	fi

	[[ -n "${dynamic_partial-}" && -f "$dynamic_partial" ]] && rm -f -- "$dynamic_partial"
	[[ -n "${pinned_partial-}" && -f "$pinned_partial"  ]] && rm -f -- "$pinned_partial"

	# Drop any staged packages so the live tree stays unchanged
	if declare -F discard_staged_packages >/dev/null && [[ -n "${installation_root:-}" ]]; then
		discard_staged_packages "$installation_root"
	fi

	# Restore state files before releasing locks so another run cannot start on a torn tree
	if declare -F restore_state_backup >/dev/null && [[ -n "${state_backup_dir:-}" ]]; then
		restore_state_backup "$installation_root" "$state_backup_dir"
	fi

	# Release locks before exiting
	if declare -F release_install_locks >/dev/null; then
		release_install_locks
	fi
	if declare -F save_handler_pending >/dev/null && [[ -n "${installation_root:-}" ]]; then
		save_handler_pending "$installation_root/state/handler-pending.tmp" || true
	fi
	exit "$status"
}


function restore_state_backup() {
	local root="$1" backup="$2"
	[[ -z "$backup" || ! -d "$backup" ]] && return 0
	mkdir -p -- "$root/state"
	for f in "$PINNED_FILE" "$DYNAMIC_FILE"; do
		[[ -f "$backup/$f" ]] && cp -a -- "$backup/$f" "$root/"
	done
	for f in "pin-dynamic.marker.tmp" "handler-pending.tmp"; do
		[[ -f "$backup/$f" ]] && cp -a -- "$backup/$f" "$root/state/"
	done
	rm -f -- "$root/state/installer-running.tmp"
	__info "restored state files from pre-run backup"
}

# mark_package_valid — append a validity line to the settings file
function mark_package_valid() {
	local settings="$1"
	[[ ! -f "$settings" ]] && return 0
	if ! grep -q '^package valid: true$' "$settings" 2>/dev/null; then
		printf 'package valid: true\n' >> "$settings"
	fi
}

# stage_package_path — return the staging path for a package.
# Live tree is never written until commit_staged_packages.
function stage_package_path() {
	local root="$1" project="$2" relpath="${3:-user}"
	printf '%s\n' "$root/state/staging/packages/$relpath/$project"
}

# commit_staged_packages — move every staged package into the live tree
# at the standard depth-2 location ($root/<installation_path>/<project>).
# A crash before this leaves the live tree unchanged.
function commit_staged_packages() {
	local root="$1"
	local staging="$root/state/staging/packages"
	[[ ! -d "$staging" ]] && return 0
	local relpath project src dest relpath_dir
	for relpath_dir in "$staging"/*; do
		[[ -d "$relpath_dir" ]] || continue
		relpath="$(basename -- "$relpath_dir")"
		for src in "$relpath_dir"/*; do
			[[ -d "$src" ]] || continue
			project="$(basename -- "$src")"
			dest="$root/$relpath/$project"
			printf '%s\n' "$relpath/$project" >> "$root/state/commit-pending.tmp"
			mkdir -p -- "$(dirname -- "$dest")"
			# Archive the previous live install before replacing it
			if [[ -d "$dest" ]]; then
				backup_installation_directory "$dest" "$project"
			fi
			mv -- "$src" "$dest"
			printf 'commit-in-progress\n' >| "$dest/commit-in-progress.tmp"
			__info "committed staged package %s to %s" "$project" "$dest"
		done
	done
	rm -rf -- "$staging"
}

function clear_commit_markers() {
	local root="$1"
	local dir
	while IFS= read -r -d '' dir; do
		rm -f -- "$dir/commit-in-progress.tmp"
	done < <(find "$root" -mindepth 2 -maxdepth 2 -type d -print0)
}

# cleanup_incomplete_commits — on startup, any package still carrying the marker
# was moved but the state files may not match. Back it up so the next install replaces it.
function cleanup_incomplete_commits() {
	local root="$1"
	local dir
	while IFS= read -r -d '' dir; do
		if [[ -f "$dir/commit-in-progress.tmp" ]]; then
			__warn "incomplete commit detected for %s; will be re-installed" "$(basename -- "$dir")"
			backup_installation_directory "$dir" "$(basename -- "$dir")"
		fi
	done < <(find "$root" -mindepth 2 -maxdepth 2 -type d -print0)
}

# discard_staged_packages — drop the staging tree (crash or abort path).
function discard_staged_packages() {
	local root="$1"
	rm -rf -- "$root/state/staging/packages"
}

# cleanup_orphans — remove packages present on disk but not seen this run.
# Selective runs must not call this.
function cleanup_orphans() {
	local orphan path id
	for orphan in "${!installed_paths[@]}"; do
		[[ -n "${seen["$orphan"]-}" ]] && continue
		path="${installed_paths["$orphan"]}"
		[[ -z "$path" || ! -d "$path" ]] && continue
		__info "removing %s, no longer in sources" "$orphan"
		backup_installation_directory "$path" "$orphan"
		unset "installed_paths[$orphan]"
		unset "handler_sourced[$orphan]"
		unset "handler_paths[$orphan]"
		for id in "${!registered_handlers[@]}"; do
			[[ "$id" == "$orphan" ]] && unset "registered_handlers[$id]"
		done
	done
}

function entry_extract() {
		# --- step: extract into staging ---
		__info "installing %s from %s" "$project" "$requirement_download"

		installation_target="$target_package_path"
		mkdir --parents -- "$(dirname -- "$installation_target")"

		local zip_temporary
		zip_temporary="$(__create_temporary_file).zip"
		installation_zip="$zip_temporary"

		local status=0
		__info "downloading %s" "$project"
		curl -fL --retry 3 --retry-delay 2 -o "$zip_temporary" -- "$requirement_download" || status="$(__abort_on_interrupt "$?")"
		if (( status != 0 )); then
			[[ -f "$zip_temporary" ]] && rm -f -- "$zip_temporary"
			installation_zip=""
			installation_target=""
			seen["$project"]="failed"

			__error "download failed: %s" "$requirement_download"
			local_exit_failsafe
		fi

		local actual
		actual="$(sha256sum -- "$zip_temporary" | awk '{print $1}')"
		__info "sha256 of %s: %s" "$requirement_project" "$actual"

		if [[ -n "${requirement_sha256:-}" ]]; then
			if [[ "$actual" != "$requirement_sha256" ]]; then
				rm -f -- "$zip_temporary"
				installation_zip=""
				installation_target=""
				seen["$project"]="failed"
				if ! $explicit_update; then
					__info "the pinned hash may be outdated; run with --update, or republish the package with the current hash"
				else
					__warn "hash mismatch on --update; the package or its configuration needs to be republished"
				fi
				__error "sha256 mismatch for %s: expected %s, got %s" "$requirement_project" "$requirement_sha256" "$actual"
				local_exit_failsafe
			fi

			__info "sha256 verified for %s" "$requirement_project"
		fi

		__info "extracting %s to %s" "$project" "$target_package_path"
		if ! extract_zip "$zip_temporary" "$target_package_path"; then
			archive_zip "$zip_temporary" "${project}-failed"
			installation_zip=""
			[[ -e "$target_package_path" ]] && backup_installation_directory "$target_package_path" "$project"
			installation_target=""
			seen["$project"]="failed"

			__error "extract failed: %s" "$value"
			local_exit_failsafe
		fi

		installation_zip=""
		local stem="$project"
		if [[ -n "$requirement_tag" ]]; then
			stem="${project}-${requirement_tag}"
		elif [[ -n "$requirement_branch" ]]; then
			stem="${project}-${requirement_branch}"
		fi

		archive_zip "$zip_temporary" "$stem"

		write_installation_settings "$target_package_path" "$live_path"
		mark_package_valid "$target_package_path/discouraged-installation-settings.markdown"

		handler="$handlers_directory/$project"

		if [[ ! -f "$handler" && -n "${installed_paths["$project"]-}" ]]; then
			handler="${installed_paths["$project"]}/$CONTROL_DIRECTORY/$project"
		fi
		if [[ ! -f "$handler" && -n "$target_package_path" ]]; then
			handler="$target_package_path/$CONTROL_DIRECTORY/$project"
		fi
		source_handler_once "$project" "$handler"
		installation_complete=true
		installation_target=""

		__info "installed %s to %s" "$project" "$target_package_path"
}


function entry_skip_or_stage() {
		# --- step: record and choose paths ---
		record_pin
		# paths via entry_prepare_paths / decide_paths

		# Paths: live is where it will end up; staging is where we write now
		local live_path staging_path path_line
		path_line="$(decide_paths "$installation_root" "$project" "${entry_installation_path:-user}" "${installed_paths["$project"]-}")"
		live_path="${path_line%%$'\t'*}"
		staging_path="${path_line#*$'\t'}"
		target_package_path="$staging_path"
		mkdir -p -- "$(dirname -- "$target_package_path")"
		installed_paths["$project"]="$live_path"
		target_package_path="$(__normalize_path_slashes "$target_package_path")"
		installation_target=""
		installation_zip=""
		installation_complete=false

		# Checks and nested discovery for an existing package use the live path.
		# target_package_path remains the staging path for the extract.
		if [[ -L "$live_path" ]]; then
			__info "already locally linked, skipping external install of %s" "$project"
			record_library
			seen["$project"]="installed"

			local depth_next
			depth_next="$((depth + 1))" || __expression_may_fail
			enqueue_nested "$live_path" "$depth_next"

			continue
		fi

		if [[ -e "$live_path" && ! -d "$live_path" ]]; then
			__error "install path exists and is not a directory: %s" "$live_path"
			local_exit_failsafe
		fi

		# same_install looks at target_package_path; point it at live for the check
		staging_path="$target_package_path"
		target_package_path="$live_path"
		if ! $force_installation_all && should_skip_install "$project" "$live_path"; then
			__info "already installed, skipping %s" "$project"
			record_library
			seen["$project"]="installed"

			local depth_next
			depth_next="$((depth + 1))" || __expression_may_fail
			enqueue_nested "$live_path" "$depth_next"

			continue
		fi
		target_package_path="$staging_path"

		if [[ -d "$target_package_path" ]]; then
			__info "backing up previous install of %s" "$project"
			backup_installation_directory "$target_package_path" "$project"
		fi

}


function should_skip_install() {
	local project="$1" path="$2"
	[[ ! -d "$path" ]] && return 1
	[[ -n "${handler_pending["$project"]-}" ]] && return 1
	[[ -f "$path/handler-running.tmp" ]] && return 1
	if declare -F handler_is_pending_on_disk >/dev/null && handler_is_pending_on_disk "$path"; then
		return 1
	fi
	# same_install uses target_package_path and requirement_*
	local saved="$target_package_path"
	target_package_path="$path"
	local rc=1
	same_install && rc=0
	target_package_path="$saved"
	return "$rc"
}

