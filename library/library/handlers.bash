#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE
# handlers — see header for purpose and shared state

# handlers.bash — post-installation handler management
function source_handler_once() {
	local project="$1" handler="$2"
	[[ ! -f "$handler" ]] && return 0

	local previous="${handler_paths["$project"]-}"
	if [[ -n "$previous" && "$previous" != "$handler" ]]; then
		__warn "multiple handlers for %s: already used %s, ignoring %s" "$project" "$previous" "$handler"
		return 0
	fi

	if [[ -z "$previous" ]]; then
		__info "sourcing post-installation handler %s" "$handler"
		source -- "$handler"
		handler_sourced["$project"]=1
		handler_paths["$project"]="$handler"
	fi
}

function register_handler() {
	local id="$1" function_name="$2"

	if [[ -n "${registered_handlers["$id"]-}" ]]; then
		return 0
	fi

	registered_handlers["$id"]="$function_name"
}

function run_handlers() {
	local id function_name status failed=0
	local marker result_file path

	for id in "${!registered_handlers[@]}"; do
		cd -- "$__script_path/"
		function_name="${registered_handlers["$id"]}"
		path="${installed_paths["$id"]-}"
		marker="${path:-$installation_root/state}/handler-running.tmp"
		result_file="${path:-$installation_root/state}/handler-result.tmp"

		__info "running handler %s (%s) in subshell" "$id" "$function_name"

		# Marker: present means the handler did not finish
		printf 'running\n' >| "$marker"
		rm -f -- "$result_file"

		status=0
		# Subshell: handler may cd and set variables; only the result file comes back
		(
			export handler_result_file="$result_file"
			"$function_name"
		) || status="$(__abort_on_interrupt "$?")"

		if (( status != 0 )); then
			__warn "handler %s failed with status %s; marker left in place" "$id" "$status"
			handler_pending["$id"]=1
			if [[ -n "$path" ]] && declare -F mark_handler_pending_on_disk >/dev/null; then
				mark_handler_pending_on_disk "$id" "$path"
			fi
			failed=1
			continue
		fi

		# Success: remove marker, apply any result file
		rm -f -- "$marker"
		if [[ -f "$result_file" ]]; then
			# shellcheck disable=SC1090
			source -- "$result_file"
			rm -f -- "$result_file"
		fi
		unset "handler_pending[$id]"
		if [[ -n "$path" ]]; then
			rm -f -- "$path/handler-pending.tmp"
		fi
	done

	return "$failed"
}

# A handler that needs to affect the parent (e.g. set sourced_files)
# should write Bash assignments to the result file. Example:
#
#   function ex10dead_common_library_setup() {
#       local real
#       real="$(realpath -- "$__ex10dead_common_library_package_path/library/common")" || return 1
#       # cd is fine; it stays inside the subshell
#       cd "$__ex10dead_common_library_package_path/" || return 1
#       # Pass the mark back to the parent
#       printf 'sourced_files["%s"]=1\n' "$real" >> "${handler_result_file:-/dev/null}"
#       return 0
#   }
#
# The parent sources handler-result.tmp after a successful run.

# mark_sourced_for_parent — call from a handler to record a sourced file
# in the parent after the subshell exits.
function mark_sourced_for_parent() {
	local real="$1"
	[[ -z "${handler_result_file:-}" ]] && return 0
	printf 'sourced_files["%s"]=1\n' "$real" >> "$handler_result_file"
}

function check_and_run_handlers() {
	__heading "Checking handlers"

	missing=false
	for project in "${!installed_paths[@]}"; do
		# On a selective run, check the named packages and every dependency they pulled in
		if (( ${#selected_packages[@]} > 0 )); then
			[[ -z "${wanted["$project"]-}" ]] && continue
		fi
		if [[ -z "${handler_sourced["$project"]-}" ]]; then
			__warn "handler file missing for %s" "$project"
			missing=true
		fi
	done

	if $missing; then
		__error "Installation failed"
		release_install_locks
		local_exit_failsafe
	fi
	if ! run_handlers; then
		__error "one or more handlers failed"
		release_install_locks
		local_exit_failsafe
	fi
}

