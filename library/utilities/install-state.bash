#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE
# install-state — see header for purpose and shared state

# install-state.bash — install-time state and queue
function requirement_identity() {
	if [[ -n "$requirement_tag" ]]; then
		printf '%s' "$requirement_tag"
	elif [[ -n "$requirement_branch" ]]; then
		printf '%s' "branch:$requirement_branch"
	elif [[ -n "$requirement_version" ]]; then
		printf '%s' "$requirement_version"
	else
		printf '%s' "$requirement_download"
	fi
}

function record_decision() {
	local project="$1" identity="$2" requester="$3"
	decided_version["$project"]="$identity"
	decided_by["$project"]="$requester"
}

function check_conflict() {
	local project="$1" identity="$2" requester="$3"

	if [[ -z "${decided_version["$project"]-}" ]]; then
		record_decision "$project" "$identity" "$requester"
		return 0
	fi

	if [[ "${decided_version["$project"]}" == "$identity" ]]; then
		return 0
	fi

	__error "version conflict for %s: %s wants %s, %s wants %s" "$project" "${decided_by["$project"]}" "${decided_version["$project"]}" "$requester" "$identity"
	local_exit_failsafe
}

function enqueue_nested() {
	local package_path="$1" depth="$2"

	local nested=""
	if [[ -f "$package_path/$PINNED_FILE" ]] && ! $force_download_newer; then
		nested="$package_path/$PINNED_FILE"
	elif [[ -f "$package_path/$SOURCES_FILE" ]]; then
		nested="$package_path/$SOURCES_FILE"
	fi

	[[ -z "$nested" ]] && return 0

	# Normalize before enqueueing so later processed_files checks match
	nested="$(__normalize_path_slashes "$nested")"
	nested="${nested%/}"

	__verbose "enqueueing nested requirements from %s (depth %s)" "$package_path" "$depth"
	queue+=("$nested"$'\t'"$depth"$'\t'"$(basename -- "$package_path")")
}

function check_requirement() {
	local name="$1" program="$2" apt="$3"

	# Already checked earlier in this run — skip the expensive checks and logging
	if [[ -n "$program" && -n "${seen["program:$program"]-}" ]]; then
		return 0
	fi
	if [[ -n "$apt" && -n "${seen["apt:$apt"]-}" ]]; then
		return 0
	fi

	if [[ -n "$program" ]]; then
		if __test_program_exists "$program"; then
			__info "requirement satisfied by program %s" "$program"
			record_requirement_pin "$name" "$program" "$apt"
			seen["program:$program"]="checked"
			return 0
		fi
		__verbose "program %s not found, trying apt fallback" "$program"
	fi

	if [[ -n "$apt" ]]; then
		if __test_apt_package_exists "$apt"; then
			__info "requirement satisfied by apt package %s" "$apt"
			record_requirement_pin "$name" "$program" "$apt"
			seen["apt:$apt"]="checked"
			return 0
		fi
	fi

	__error "requirement not satisfied (program=%s, apt=%s)" "${program:-"(none)"}" "${apt:-"(none)"}"
	local_exit_failsafe
}


# path_is_present — true only when the recorded path exists and is a directory.
function path_is_present() {
	local path="$1"
	[[ -n "$path" && -d "$path" ]]
}

# handler_pending is durable: it survives process exit so the next run can retry.
declare -A handler_pending=()

function load_handler_pending() {
	local file="$1"
	handler_pending=()
	[[ ! -f "$file" ]] && return 0
	local line
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ -n "$line" ]] && handler_pending["$line"]=1
	done < "$file"
}

function save_handler_pending() {
	local file="$1"
	local tmp
	tmp="$(__create_temporary_file)"
	local project
	for project in "${!handler_pending[@]}"; do
		printf '%s\n' "$project" >> "$tmp"
	done
	mv -f -- "$tmp" "$file"
}

# mark_handler_pending_on_disk — write a sidecar so the mark survives loss of the central file
function mark_handler_pending_on_disk() {
	local project="$1" path="$2"
	[[ -z "$path" || ! -d "$path" ]] && return 0
	printf 'pending
' >| "$path/handler-pending.tmp"
}

function clear_handler_pending_on_disk() {
	local path="$1"
	[[ -n "$path" ]] && rm -f -- "$path/handler-pending.tmp"
}

function handler_is_pending_on_disk() {
	local path="$1"
	[[ -n "$path" && -f "$path/handler-pending.tmp" ]]
}

function prepare_recovery() {
	# Recovery: packages moved but state files may not have been updated
	if declare -F cleanup_incomplete_commits >/dev/null; then
		cleanup_incomplete_commits "$installation_root"
	fi

	# Recovery: discard leftover staging from a crashed run
	if declare -F discard_staged_packages >/dev/null; then
		discard_staged_packages "$installation_root"
	fi

	# Recovery: previous run did not finish cleanly
	if [[ -f "$installation_root/state/installer-running.tmp" ]]; then
		__warn "previous installer run did not finish cleanly"
		if declare -F restore_last_known_good >/dev/null; then
			restore_last_known_good "$installation_root" || __info "no last-known-good to restore (first run or never succeeded)"
		fi
		rm -f -- "$installation_root/state/installer-running.tmp"
	fi

	# Recovery: snapshot important state files so a crash can revert them
	state_backup_dir="$(__create_temporary_directory)"
	for f in "$PINNED_FILE" "$DYNAMIC_FILE"; do
		[[ -f "$installation_root/$f" ]] && cp -a -- "$installation_root/$f" "$state_backup_dir/"
	done
	for f in "pin-dynamic.marker.tmp" "handler-pending.tmp"; do
		[[ -f "$installation_root/state/$f" ]] && cp -a -- "$installation_root/state/$f" "$state_backup_dir/"
	done
	printf 'running
' >| "$installation_root/state/installer-running.tmp"

	# Recovery: load durable handler-pending marks
	if declare -F load_handler_pending >/dev/null; then
		load_handler_pending "$installation_root/state/handler-pending.tmp"
	fi

	# After the load, so it cannot wipe marks set from leftover handler-running markers
	if [[ -d "$installation_root" ]]; then
		local hr proj
		while IFS= read -r -d '' hr; do
			proj="$(basename -- "$(dirname -- "$hr")")"
			handler_pending["$proj"]=1
			__warn "unfinished handler for %s; will retry" "$proj"
		done < <(find "$installation_root" -mindepth 3 -maxdepth 3 -name 'handler-running.tmp' -print0 2>/dev/null)
	fi

	# Recovery: if a previous run left a torn pin/dynamic pair, warn and continue
	# (the normal flow will rebuild from sources + on-disk tree)
	if declare -F verify_consistency_marker >/dev/null; then
		if [[ -f "$installation_root/$PINNED_FILE" && -f "$installation_root/$DYNAMIC_FILE" ]]; then
			if [[ ! -f "$installation_root/state/pin-dynamic.marker.tmp" ]]; then
				__info "no consistency marker yet; will create one after this run"
			elif ! verify_consistency_marker "$installation_root/$PINNED_FILE" "$installation_root/$DYNAMIC_FILE" "$installation_root/state/pin-dynamic.marker.tmp"; then
				__warn "pin/dynamic consistency marker mismatch"
				if declare -F restore_last_known_good >/dev/null && restore_last_known_good "$installation_root"; then
					__info "restored from last-known-good"
				elif declare -F rebuild_pin_and_dynamic_from_tree >/dev/null; then
					rebuild_pin_and_dynamic_from_tree "$installation_root" "$installation_root/$PINNED_FILE" "$installation_root/$DYNAMIC_FILE"
					write_consistency_marker "$installation_root/$PINNED_FILE" "$installation_root/$DYNAMIC_FILE" "$installation_root/state/pin-dynamic.marker.tmp"
				fi
			fi
		fi
	fi

}


function perform_core_updates() {
	local rebooted=false
	local -a core_failures=()
	local pin_snapshot=""
	if [[ -f "$pinned_file" ]]; then
		pin_snapshot="$(__create_temporary_file)"
		cp -a -- "$pinned_file" "$pin_snapshot"
	fi
	declare -A core_pin_updates=()
	if $force_download_newer; then
		local project path
		for project in "${!installed_paths[@]}"; do
			path="${installed_paths["$project"]}"
			[[ ! -d "$path" ]] && continue

			local settings="$path/discouraged-installation-settings.markdown"
			[[ ! -f "$settings" ]] && continue

			# Only packages installed by the bootstrapper
			[[ "$(settings_value "$settings" "bootstrapped")" != "true" ]] && continue

			# Pin is the preference; settings is only human-readable
			local installed_commit="${pinned_commits["$project"]-}"
			[[ -z "$installed_commit" ]] && installed_commit="$(settings_value "$settings" "commit")"

			local page commit
			page="$(settings_value "$settings" "source url")"
			[[ -z "$page" ]] && continue

			local status=0
			commit="$(git ls-remote "$page.git" "refs/heads/master" 2>"/dev/null" | awk '{print $1; exit}')" || status="$(__abort_on_interrupt "$?")"
			if (( status != 0 )) || [[ -z "$commit" || "$commit" == "$installed_commit" ]]; then
				continue
			fi

			# Settings already has this commit: only bring the pin forward
			local settings_commit
			settings_commit="$(settings_value "$settings" "commit")"
			if [[ "$settings_commit" == "$commit" ]]; then
				__info "pin for %s is behind settings, updating pin to %s" "$project" "$commit"
				update_pin_commit "$project" "$commit"
				pinned_commits["$project"]="$commit"
				core_pin_updates["$project"]="$commit"
				continue
			fi

			__info "commit changed for %s, re-downloading" "$project"

			# Before backup_installation_directory
			local old_settings_content=""
			if [[ -f "$path/discouraged-installation-settings.markdown" ]]; then
				old_settings_content="$(cat -- "$path/discouraged-installation-settings.markdown")"
			fi
			backup_installation_directory "$path" "$project"

			local download_url="${page}/archive/refs/heads/master.zip"
			local zip_temporary
			zip_temporary="$(__create_temporary_file).zip"

			status=0
			curl -fL --retry 3 --retry-delay 2 -o "$zip_temporary" -- "$download_url" || status="$(__abort_on_interrupt "$?")"
			if (( status != 0 )); then
				[[ -f "$zip_temporary" ]] && rm -f -- "$zip_temporary"
				mv -- "$backup_destination" "$path"
				__warn "core update failed for %s (download): %s" "$project" "$download_url"
				core_failures+=("$project")
				continue
			fi

			if ! extract_zip "$zip_temporary" "$path"; then
				[[ -f "$zip_temporary" ]] && rm -f -- "$zip_temporary"
				[[ -e "$path" ]] && rm -rf -- "$path"
				mv -- "$backup_destination" "$path"
				__warn "core update failed for %s (extract)" "$project"
				core_failures+=("$project")
				continue
			fi
			rm -f -- "$zip_temporary"

			# merge: keep every previous key, overwrite only the ones that changed
			declare -A keep=()
			if [[ -n "$old_settings_content" ]]; then
				local line key val
				while IFS= read -r line || [[ -n "$line" ]]; do
					if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*([^:]+):[[:space:]]*(.*)$ ]]; then
						key="$(__trim_whitespaces "${BASH_REMATCH[1]}")"
						val="${BASH_REMATCH[2]}"
						keep["$key"]="$val"
					fi
				done <<< "$old_settings_content"
			fi

			keep["source url"]="$page"
			keep["download url"]="$download_url"
			keep["commit"]="$commit"
			keep["branch"]="$branch_primary"
			keep["install directory"]="$path"
			keep["installed at"]="$(date +%d-%m-%Y-%H-%M-%S)"
			keep["bootstrapped"]="true"
			{
				printf '%s\n' "# installation settings" ""
				local k
				# Stable order for readable diffs
				for k in $(printf '%s\n' "${!keep[@]}" | sort); do
					printf -- '- %s: %s\n' "$k" "${keep[$k]}"
				done
			} >| "$path/discouraged-installation-settings.markdown"

			update_pin_commit "$project" "$commit"
			pinned_commits["$project"]="$commit"
			core_pin_updates["$project"]="$commit"

			rebooted=true
		done

		if (( ${#core_failures[@]} > 0 )); then
			__error "core package updates failed for: %s" "${core_failures[*]}"
			# Recovery: mark them so the next run does not trust a possibly stale pin
			for project in "${core_failures[@]}"; do
				handler_pending["$project"]=1
				unset "pinned_commits[$project]"
			done
			# Write a fresh marker reflecting the current (partially updated) state
			if declare -F write_consistency_marker >/dev/null; then
				write_consistency_marker "$pinned_file" "$dynamic_file" "$installation_root/state/pin-dynamic.marker.tmp" || true
			fi
			if declare -F save_handler_pending >/dev/null; then
				save_handler_pending "$installation_root/state/handler-pending.tmp"
			fi
			local_exit_failsafe
		fi
	fi

	if $rebooted; then
		__info "bootstrapped packages updated, reboot required"
		force_download_newer=false
		release_install_locks
		return "$EXIT_REBOOT"
	fi
	return 0
}


function parse_sources_into_tree() {
	# Uses file, depth, requester. Returns 1 if already processed (caller should return).
	file="$(__normalize_path_slashes "$file")"
	file="${file%/}"

	# Prefer a canonical path when the file exists
	if [[ -f "$file" ]]; then
		local canonical
		canonical="$(readlink -f -- "$file" 2>/dev/null || true)"
		[[ -n "$canonical" ]] && file="$canonical"
	fi

	if [[ ! -f "$file" ]]; then
		__error "requirements file not found: %s" "$file"
		local_exit_failsafe
	fi

	# Skip a sources file that has already been processed this run
	if [[ -n "${processed_files["$file"]-}" ]]; then
		return 1
	fi
	processed_files["$file"]=1

	__heading "Parsing sources"
	__info "Parsing file %s…" "$file"
	parse_sources_file "$file" --new-line-format || __failure "Parsing failed!"
	if ! validate_tree; then
		__failure "Validating sources failed!"
		 if ! $print_sources; then
			__error "Tree validation failed!"
			local_exit_failsafe
		fi
	fi

	__success "Parsing completed."

	if $print_sources; then
		print_tree true true
		__info "[%s] done." "__$__current_script_name"
		exit 0
	fi

	$__debug && print_tree true true

	__info "Reading input. Generating tree…"
	generate_tree
	__info "Generating tree… done."

	return 0
}

function process_tree_entries() {
	local key
	for key in "${tree_order[@]}"; do
		local name type value
		name="$(get_metadata "name" "$key")" || name=""
		type="$(get_metadata "_type" "$key")" || type=""
		commit="$(get_metadata "commit" "$key")" || commit=""
		value="$(get_metadata "_" "$key")" || value=""

		entry_installation_root="$(get_metadata "installation_root" "$key")" || entry_installation_root=""
		entry_installation_path="$(get_metadata "installation_path" "$key")" || entry_installation_path=""

		entry_installation_root="$(__trim_whitespaces "$entry_installation_root")"
		entry_installation_path="$(__trim_whitespaces "$entry_installation_path")"

		[[ -z "$entry_installation_root" ]] && entry_installation_root="$installation_root"
		[[ -z "$entry_installation_path" ]] && entry_installation_path="user"

		entry_installation_root="${entry_installation_root%"/"}"
		entry_installation_path="${entry_installation_path%"/"}"
		entry_installation_path="${entry_installation_path#"/"}"

		[[ -z "$value" && "$type" != "requirement" ]] && continue

		name="$(__trim_whitespaces "$name")"
		type="$(__trim_whitespaces "$type")"
		value="$(__trim_whitespaces "$value")"

		if [[ -z "$type" && "$value" == "http"* ]]; then
			type="package"
		fi

		case "$type" in
			"requirement")
				local req_program req_apt req_name
				req_program="$(get_metadata "program" "$key")" || req_program=""
				req_apt="$(get_metadata "apt" "$key")" || req_apt=""
				req_program="$(__trim_whitespaces "$req_program")"
				req_apt="$(__trim_whitespaces "$req_apt")"
				req_name="${name:-"${req_program:-"$req_apt"}"}"

				check_requirement "$req_name" "$req_program" "$req_apt"
				continue
				;;
			"package"|"")
				;;
			*)
				__error "unknown _type %s in %s" "$type" "$file"
				local_exit_failsafe
				;;
		esac

		project="$name"
		if [[ -z "$project" || "$project" == *[!A-Za-z0-9_]* ]]; then
			__error "project name missing or not sanitized in %s: %s" "$file" "$value"
			local_exit_failsafe
		fi

		# Selection: only install the named packages and what they (transitively) declare.
		# A file enqueued by a wanted package expands wanted to include everything it lists.
		# Top-level files do not expand wanted; only the command-line names are seeded.
		# Non-wanted packages are skipped and do not enqueue nested sources.
		if (( ${#selected_packages[@]} > 0 )); then
			if [[ -n "${wanted["$requester"]-}" && -z "${wanted["$project"]-}" ]]; then
				wanted["$project"]=1
				__verbose "wanted: %s (declared by %s)" "$project" "$requester"
			fi
			if [[ -z "${wanted["$project"]-}" ]]; then
				__verbose "skipping %s, not in selection" "$project"
				continue
			fi
		fi

		[[ -n "$name" && -n "$commit" ]] && pinned_commits["$name"]="$commit"
		[[ -n "$name" ]] && pinned_urls["$name"]="$value"

		# --- step: identify ---
		entry_identify

		requirement_url=""
		requirement_kind=""
		requirement_host=""
		requirement_owner=""
		requirement_repository=""
		requirement_page=""
		requirement_branch=""
		requirement_tag=""
		requirement_version=""
		requirement_download=""
		requirement_commit=""
		requirement_explicit=false
		requirement_sha256=""
		latest_tag=""
		archived_zip=""
		requirement_project="$project"

		# --- step: resolve download ---
		entry_resolve "$key" "$project" "$value" "$file" "$depth" "$requester"

		local handlers_directory handler
		handlers_directory="$(dirname -- "$file")/$CONTROL_DIRECTORY"
		handler="$handlers_directory/$project"

		if [[ ! -f "$handler" && -n "${installed_paths["$project"]-}" ]]; then
			handler="${installed_paths["$project"]}/$CONTROL_DIRECTORY/$project"
		fi

		# Handler is sourced later, after we know the package tree exists

		local is_bootstrapped=false
		if [[ -n "${installed_paths["$project"]-}" ]]; then
			[[ "$(settings_value "${installed_paths["$project"]}/discouraged-installation-settings.markdown" "bootstrapped")" == "true" ]] && is_bootstrapped=true
		fi

		if [[ -n "${installed_paths["$project"]-}" ]] && { ! $force_download_newer || $is_bootstrapped; }; then
			target_package_path="${installed_paths["$project"]}"
			target_package_path="$(__normalize_path_slashes "$target_package_path/")"

			if [[ -d "$target_package_path/" ]] && should_skip_install "$project" "$target_package_path"; then
				if $is_bootstrapped && $force_download_newer; then
					__info "bootstrapped package %s is managed by core update, skipping" "$project"
				else
					__info "already installed at %s, skipping %s" "$target_package_path" "$project"
				fi

				record_pin
				record_library
				seen["$project"]="installed"

				local depth_next
				depth_next="$((depth + 1))" || __expression_may_fail
				enqueue_nested "$target_package_path" "$depth_next"

				continue
			fi
		fi

		if [[ -n "${seen["$project"]-}" ]]; then
			continue
		fi

				entry_skip_or_stage
		entry_extract

		# --- step: record live path and enqueue ---
		record_library
		seen["$project"]="installed"

		if [[ -z "${installed_paths["$project"]-}" ]]; then
			installed_paths["$project"]="$target_package_path"
		fi

		local depth_next
		depth_next="$((depth + 1))" || __expression_may_fail
		enqueue_nested "$target_package_path" "$depth_next"
	done
}





function process_requirement() {
	# Steps per entry: identify → resolve → skip-or-stage → extract → record → enqueue
	file="$1" depth="$2" requester="${3:-"top-level"}"
	parse_sources_into_tree || return 0
	process_tree_entries
}

function decide_source_file() {
	source_file="$input_file"
	if $explicit_update; then
		__info "updating from %s" "$input_file"
	elif [[ -f "$pinned_file" && -s "$pinned_file" ]]; then
		source_file="$pinned_file"
		__info "requirements are pinned; using %s" "$pinned_file"
	else
		__info "no pin file; using %s" "$input_file"
	fi

	mkdir --parents -- "$zip_archive_directory" "$installation_archive_directory" "$(dirname -- "$dynamic_file")"

	dynamic_partial="$(__create_temporary_file)"
	pinned_partial="$(__create_temporary_file)"
	installation_target=""
	installation_zip=""
	installation_complete=false

	trap 'abandon_partial $EXIT_INTERRUPTED' "INT"
	trap 'abandon_partial $EXIT_TERMINATED' "TERM"

	__info "[%s] building bibliography" "__$__current_script_name"

	# Seed the queue with the top-level sources
	source_file="$(__normalize_path_slashes "$source_file")"
	source_file="${source_file%/}"
	queue+=("$source_file"$'\t'"0")
}


function process_queue() {
	while ((${#queue[@]} > 0)); do
		entry="${queue[0]}"
		queue=("${queue[@]:1}")

		file="${entry%%$'\t'*}"
		rest="${entry#*$'\t'}"
		depth="${rest%%$'\t'*}"
		requester="${rest#*$'\t'}"
		[[ "$requester" == "$depth" ]] && requester="top-level"

		process_requirement "$file" "$depth" "$requester"
	done
}


function parse_install_args() {
	while (($# > 0)); do
		if [[ "$1" == "--debug" ]]; then
			__debug=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--verbose" ]]; then
			__verbose=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--quiet" ]]; then
			__quiet=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--print" || "$1" == "--print-sources" ]]; then
			print_sources=true
			shift || __expression_may_fail
		elif [[ "$1" == "--installation-root" ]]; then
			if [[ -z "${2-}" ]]; then
				__error "--installation-root requires a path"
				local_exit_failsafe
			fi
			installation_root="$2"
			shift 2 ||__expression_may_fail
		elif [[ "$1" == "--installation-root="* ]]; then
			if [[ -z "${1#--installation-root=}" ]]; then
				__error "--installation-root requires a path"
				local_exit_failsafe
			fi
			installation_root="${1#--installation-root=}"
			shift ||__expression_may_fail
		elif [[ "$1" == "--force-install-all" ]]; then
			force_installation_all=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--force-download-newer" || "$1" == "--update" ]]; then
			force_download_newer=true
			explicit_update=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--update-pinned" ]]; then
			force_download_newer=true
			update_pinned=true
			explicit_update=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--update-to-any-depth" ]]; then
			force_download_newer=true
			update_to_any_depth=true
			explicit_update=true
			shift ||__expression_may_fail
		elif [[ "$1" == "--" ]]; then
			shift ||__expression_may_fail
		elif [[ "$1" == "--"* ]]; then
			__error "unknown program argument %s" "$1"
			local_exit_failsafe
		else
			selected_packages+=("$1")
			shift ||__expression_may_fail
		fi
	done
}

