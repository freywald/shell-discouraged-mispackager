#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE
# pin-dynamic — see header for purpose and shared state

# pin-dynamic.bash — pin file and dynamic export management
function update_pin_commit() {
	local name="$1" new_commit="$2"
	[[ ! -f "$pinned_file" || ! -s "$pinned_file" ]] && return 0

	__debug "update_pin_commit: looking for %s, new commit %s" "$name" "$new_commit"

	local temporary
	temporary="$(__create_temporary_file)"
	local current="" seen_commit=false found_name=false line
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^#\ name=([A-Za-z0-9_]+)$ ]]; then
			if [[ -n "$current" && "$current" == "$name" && "$seen_commit" == false ]]; then
				printf '# commit=%s\n' "$new_commit" >> "$temporary"
			fi
			current="${BASH_REMATCH[1]}"
			seen_commit=false
			[[ "$current" == "$name" ]] && found_name=true
			printf '%s\n' "$line" >> "$temporary"
		elif [[ "$current" == "$name" && "$line" =~ ^#\ commit= ]]; then
			__debug "update_pin_commit: matched commit line for %s, replacing" "$name"
			printf '# commit=%s\n' "$new_commit" >> "$temporary"
			seen_commit=true
		else
			printf '%s\n' "$line" >> "$temporary"
		fi
	done < "$pinned_file"

	if [[ "$current" == "$name" && "$seen_commit" == false ]]; then
		__debug "update_pin_commit: no commit line for %s, appending" "$name"
		printf '# commit=%s\n' "$new_commit" >> "$temporary"
	fi

	if ! $found_name; then
		__warn "update_pin_commit: name %s not found in pin file" "$name"
	fi

	mv -f -- "$temporary" "$pinned_file"
}
function record_library() {
	if grep -q -- "^__${requirement_project}_package_path=" "$dynamic_partial"; then
		return 0
	fi

	[[ -n "$requirement_commit" ]] && printf '# commit=%s\n' "$requirement_commit" >> "$dynamic_partial"

	if [[ -n "$requirement_version" ]]; then
		printf '# version="%s"\n' "$requirement_version" >> "$dynamic_partial"
	elif [[ -n "$requirement_tag" ]]; then
		printf '# version="%s"\n' "$requirement_tag" >> "$dynamic_partial"
	elif [[ -n "$requirement_branch" ]]; then
		printf '# version="%s"\n' "$requirement_branch" >> "$dynamic_partial"
	fi

	# Prefer the recorded live path; fall back to target_package_path
	local source_path="${installed_paths["$requirement_project"]:-$target_package_path}"
	local rel="${source_path#"$installation_root"/}"
	rel="${rel#"$installation_root"}"
	rel="${rel#/}"
	printf '__%s_package_path="$installation_root/%s"\n' "$requirement_project" "$(__normalize_path_slashes "$rel/")" >> "$dynamic_partial"
	__verbose "recorded library path for %s" "$requirement_project"
}

function record_pin() {
	if grep -q -- "^# name=$requirement_project$" "$pinned_partial"; then
		return 0
	fi

	printf '# name=%s\n# _type=package\n' "$requirement_project" >> "$pinned_partial"
	[[ "$entry_installation_root" != "$installation_root" ]] && printf '# installation_root=%s\n' "$entry_installation_root" >> "$pinned_partial"
	[[ "$entry_installation_path" != "user" ]] && printf '# installation_path=%s\n' "$entry_installation_path" >> "$pinned_partial"
	[[ -n "$requirement_commit" ]] && printf '# commit=%s\n' "$requirement_commit" >> "$pinned_partial"
	[[ -n "${requirement_sha256:-}" ]] && printf '# sha256=%s\n' "$requirement_sha256" >> "$pinned_partial"
	printf '%s\n\n' "$requirement_download" >> "$pinned_partial"
	__verbose "recorded pin for %s" "$requirement_project"
}

function record_requirement_pin() {
	local name="$1" program="$2" apt="$3"
	printf '# name=%s\n# _type=requirement\n' "$name" >> "$pinned_partial"
	[[ -n "$program" ]] && printf '# program=%s\n' "$program" >> "$pinned_partial"
	[[ -n "$apt" ]] && printf '# apt=%s\n' "$apt" >> "$pinned_partial"
	printf '\n' >> "$pinned_partial"
	__verbose "recorded requirement pin for %s" "$name"
}

function commit_pin_and_dynamic() {
	# placeholder — real implementation remains in main for this revision
	return 0
}

# write_consistency_marker — records a simple hash of project names so the next
# run can detect a torn pin/dynamic pair.
function write_consistency_marker() {
	local pin="$1" dynamic="$2" marker="$3"
	local content
	# Hash names, commits, and path lines so content changes are detected
	content="$(grep -h -E '^# name=|^# commit=|^__.*_package_path=' "$pin" "$dynamic" 2>/dev/null | sort | sha256sum | awk '{print $1}')"
	printf 'pin_dynamic_hash=%s\n' "$content" >| "$marker"
}

# verify_consistency_marker — returns 0 if the marker matches, 1 otherwise.
function verify_consistency_marker() {
	local pin="$1" dynamic="$2" marker="$3"
	[[ ! -f "$marker" ]] && return 1
	local expected actual
	expected="$(sed -n 's/^pin_dynamic_hash=//p' "$marker")"
	actual="$(grep -h -E '^# name=|^# commit=|^__.*_package_path=' "$pin" "$dynamic" 2>/dev/null | sort | sha256sum | awk '{print $1}')"
	[[ "$expected" == "$actual" ]]
}

# rebuild_pin_and_dynamic_from_tree — reconstruct pin and dynamic files
# from the packages currently present on disk. Used when the consistency
# marker does not match.
function rebuild_pin_and_dynamic_from_tree() {
	local root="$1" pin_out="$2" dynamic_out="$3"
	local tmp_pin tmp_dynamic
	tmp_pin="$(__create_temporary_file)"
	tmp_dynamic="$(__create_temporary_file)"

	# Preserve any requirement pins from the existing pin file
	if [[ -f "$pin_out" ]]; then
		local in_req=false block=""
		while IFS= read -r line || [[ -n "$line" ]]; do
			if [[ "$line" =~ ^#[[:space:]]*_type=requirement ]]; then
				in_req=true
				block="$line"$'
'
			elif $in_req; then
				block+="$line"$'
'
				if [[ -z "$line" ]]; then
					printf '%s' "$block" >> "$tmp_pin"
					in_req=false
					block=""
				fi
			fi
		done < "$pin_out"
	fi

	local dir name settings page commit download
	while IFS= read -r -d '' dir; do
		settings="$dir/discouraged-installation-settings.markdown"
		# Only accept packages with a readable settings file that contains the validity marker
		[[ ! -f "$settings" || ! -r "$settings" ]] && continue
		# Readable settings are enough (monolithic packages lack the validity line)
		[[ ! -r "$settings" ]] && continue
		name="$(settings_value "$settings" "project")"
		[[ -z "$name" ]] && name="$(basename -- "$dir")"

		page="$(settings_value "$settings" "source url")"
		download="$(settings_value "$settings" "download url")"
		commit="$(settings_value "$settings" "commit")"
		[[ -z "$download" && -n "$page" ]] && download="${page}/archive/refs/heads/master.zip"
		[[ -z "$download" ]] && continue

		printf '# name=%s
# _type=package
' "$name" >> "$tmp_pin"
		[[ -n "$commit" ]] && printf '# commit=%s
' "$commit" >> "$tmp_pin"
		printf '%s

' "$download" >> "$tmp_pin"

		local rel="${dir#"$root"/}"
		printf '__%s_package_path="$installation_root/%s"

' "$name" "$rel/" >> "$tmp_dynamic"
	done < <(find "$root" -mindepth 2 -maxdepth 2 -type d -print0)

	mv -f -- "$tmp_pin" "$pin_out"
	mv -f -- "$tmp_dynamic" "$dynamic_out"
	restore_requirements_from_backup "$root" "$pin_out"
	__info "rebuilt pin and dynamic from on-disk tree (requirements preserved)"
}

# save_last_known_good — copy pin, dynamic, and marker after a successful run
function save_last_known_good() {
	local root="$1"
	local lkg="$root/state/last-known-good"
	mkdir -p -- "$lkg"
	[[ -f "$root/$PINNED_FILE" ]] && cp -a -- "$root/$PINNED_FILE" "$lkg/"
	[[ -f "$root/$DYNAMIC_FILE" ]] && cp -a -- "$root/$DYNAMIC_FILE" "$lkg/"
	[[ -f "$root/state/pin-dynamic.marker.tmp" ]] && cp -a -- "$root/state/pin-dynamic.marker.tmp" "$lkg/"
	[[ -f "$root/state/handler-pending.tmp" ]] && cp -a -- "$root/state/handler-pending.tmp" "$lkg/"
}

# restore_last_known_good — used when rebuild cannot produce a valid result
function restore_last_known_good() {
	local root="$1"
	local lkg="$root/state/last-known-good"
	[[ ! -d "$lkg" ]] && return 1
	[[ -f "$lkg/$PINNED_FILE" ]] && cp -a -- "$lkg/$PINNED_FILE" "$root/"
	[[ -f "$lkg/$DYNAMIC_FILE" ]] && cp -a -- "$lkg/$DYNAMIC_FILE" "$root/"
	mkdir -p -- "$root/state"
	[[ -f "$lkg/pin-dynamic.marker.tmp" ]] && cp -a -- "$lkg/pin-dynamic.marker.tmp" "$root/state/"
	[[ -f "$lkg/handler-pending.tmp" ]] && cp -a -- "$lkg/handler-pending.tmp" "$root/state/"
	__info "restored pin and dynamic from last-known-good"
	return 0
}

# save_last_run_backup — keep a durable copy of the pin so requirement entries
# can be recovered even if both the live pin and last-known-good are lost.
function save_last_run_backup() {
	local root="$1"
	local dest="$root/state/last-run-backup"
	mkdir -p -- "$dest"
	[[ -f "$root/$PINNED_FILE" ]] && cp -a -- "$root/$PINNED_FILE" "$dest/"
	[[ -f "$root/$DYNAMIC_FILE" ]] && cp -a -- "$root/$DYNAMIC_FILE" "$dest/"
}

# restore_requirements_from_backup — if the current pin has no requirement
# section, copy requirement blocks from the last-run backup.
function restore_requirements_from_backup() {
	local root="$1" pin="$2"
	local backup="$root/state/last-run-backup/$PINNED_FILE"
	# If the backup is also missing, requirements cannot be reconstructed.
	[[ ! -f "$backup" ]] && return 0
	if grep -q '^# _type=requirement' "$pin" 2>/dev/null; then
		return 0
	fi
	local in_req=false
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^#[[:space:]]*_type=requirement ]]; then
			in_req=true
			printf '%s\n' "$line" >> "$pin"
		elif $in_req; then
			printf '%s\n' "$line" >> "$pin"
			[[ -z "$line" ]] && in_req=false
		fi
	done < "$backup"
	__info "restored requirement pins from last-run backup"
}

# stage_and_commit_state — write pin and dynamic into a staging dir, then
# move them into place. If the process dies before the move, the live files
# are unchanged.
function stage_and_commit_state() {
	local root="$1" pin_src="$2" dynamic_src="$3"
	local staging="$root/state/staging-state"
	rm -rf -- "$staging"
	mkdir -p -- "$staging"
	cp -a -- "$pin_src" "$staging/$PINNED_FILE"
	cp -a -- "$dynamic_src" "$staging/$DYNAMIC_FILE"
	# Commit
	mv -f -- "$staging/$PINNED_FILE" "$root/$PINNED_FILE"
	mv -f -- "$staging/$DYNAMIC_FILE" "$root/$DYNAMIC_FILE"
	rm -rf -- "$staging"
}

# reparse_requirements_from_sources — if requirement pins are missing and
# the original sources file is still present, extract requirement blocks from it.
function reparse_requirements_from_sources() {
	local root="$1" pin="$2" sources="$3"
	[[ ! -f "$sources" ]] && return 0
	if grep -q '^# _type=requirement' "$pin" 2>/dev/null; then
		return 0
	fi
	local in_req=false
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^#[[:space:]]*_type=requirement ]]; then
			in_req=true
			printf '%s\n' "$line" >> "$pin"
		elif $in_req; then
			printf '%s\n' "$line" >> "$pin"
			[[ -z "$line" ]] && in_req=false
		fi
	done < "$sources"
	__info "re-parsed requirement pins from original sources"
}

function source_remaining_handlers() {
	# Source handlers for every remaining installed project, not only those seen in sources
	local project path handler
	for project in "${!installed_paths[@]}"; do
		[[ -n "${handler_sourced["$project"]-}" ]] && continue
		path="${installed_paths["$project"]}"
		[[ ! -d "$path" ]] && continue

		handler="$path/$CONTROL_DIRECTORY/$project"
		source_handler_once "$project" "$handler"
	done

}

function merge_bootstrapped_paths() {
	# Merge bootstrapped-paths.export.tmp into the normal dynamic file, then remove it.
	# Enrich each entry with commit and version comments so the export file
	# matches the format produced by record_library for normal packages.
	if [[ -f "$runtime_file" ]]; then
		local line project path settings commit version
		while IFS= read -r line || [[ -n "$line" ]]; do
			# Extract project name from __PROJECT_package_path=…
			if [[ "$line" =~ ^__([A-Za-z0-9_]+)_package_path= ]]; then
				project="${BASH_REMATCH[1]}"
				# Only append if this project is not already recorded
				if ! grep -q -- "^__${project}_package_path=" "$dynamic_partial"; then
					path="${installed_paths["$project"]-}"
					settings=""
					[[ -n "$path" && -d "$path" ]] && settings="$path/discouraged-installation-settings.markdown"

					commit=""
					version=""
					if [[ -n "$settings" && -f "$settings" ]]; then
						commit="$(settings_value "$settings" "commit")"
						version="$(settings_value "$settings" "version")"
						[[ -z "$version" ]] && version="$(settings_value "$settings" "branch")"
						[[ -z "$version" ]] && version="master"
					fi

					[[ -n "$commit" ]] && printf '# commit=%s\n' "$commit" >> "$dynamic_partial"
					[[ -n "$version" ]] && printf '# version="%s"\n' "$version" >> "$dynamic_partial"
					printf '%s\n' "$line" >> "$dynamic_partial"
				fi
			fi
		done < "$runtime_file"
		rm -f -- "$runtime_file"
	fi

}

function ensure_bootstrapped_pins() {
	# Ensure every bootstrapped package has a pin entry, even if it was never
	# listed in a sources file (e.g. the meta-package).
	local project path settings page commit download
	for project in "${!installed_paths[@]}"; do
		path="${installed_paths["$project"]}"
		[[ ! -d "$path" ]] && continue
		settings="$path/discouraged-installation-settings.markdown"
		[[ ! -f "$settings" ]] && continue
		[[ "$(settings_value "$settings" "bootstrapped")" != "true" ]] && continue

		# Skip if already recorded by the normal pin path
		if grep -q -- "^# name=$project$" "$pinned_partial" 2>/dev/null; then
			continue
		fi

		page="$(settings_value "$settings" "source url")"
		download="$(settings_value "$settings" "download url")"
		commit="$(settings_value "$settings" "commit")"
		[[ -z "$download" && -n "$page" ]] && download="${page}/archive/refs/heads/master.zip"
		[[ -z "$download" ]] && continue

		printf '# name=%s\n# _type=package\n' "$project" >> "$pinned_partial"
		[[ -n "$commit" ]] && printf '# commit=%s\n' "$commit" >> "$pinned_partial"
		printf '%s\n\n' "$download" >> "$pinned_partial"
		__verbose "recorded pin for bootstrapped package %s" "$project"
	done

}

function merge_partials_into_live() {
	# Canonical intermediate representation for selective merges.
	# Parse both the newly written partial and the existing file into associative
	# arrays keyed by project name, then emit a stable, sorted result.
	# This guarantees readable, deterministic, and easily diffable files.

	merge_dynamic_files() {
		local partial="$1" existing="$2" output="$3"
		declare -A entries=()
		declare -A comments=()

		parse_dynamic() {
			local file="$1"
			[[ ! -f "$file" || ! -s "$file" ]] && return 0
			local line proj="" block=""
			while IFS= read -r line || [[ -n "$line" ]]; do
				if [[ "$line" =~ ^__([A-Za-z0-9_]+)_package_path= ]]; then
					proj="${BASH_REMATCH[1]}"
					entries["$proj"]="$line"
					comments["$proj"]="$block"
					block=""
				elif [[ "$line" =~ ^# ]]; then
					block+="$line"$'
'
				else
					block=""
				fi
			done < "$file"
		}

		parse_dynamic "$partial"
		if [[ -f "$existing" && -s "$existing" ]]; then
			declare -A existing_entries=()
			declare -A existing_comments=()
			local line proj="" block=""
			while IFS= read -r line || [[ -n "$line" ]]; do
				if [[ "$line" =~ ^__([A-Za-z0-9_]+)_package_path= ]]; then
					proj="${BASH_REMATCH[1]}"
					existing_entries["$proj"]="$line"
					existing_comments["$proj"]="$block"
					block=""
				elif [[ "$line" =~ ^# ]]; then
					block+="$line"$'
'
				else
					block=""
				fi
			done < "$existing"
			for proj in "${!existing_entries[@]}"; do
				if [[ -z "${entries["$proj"]-}" ]]; then
					entries["$proj"]="${existing_entries["$proj"]}"
					comments["$proj"]="${existing_comments["$proj"]}"
				fi
			done
		fi

		{
			local proj
			for proj in $(printf '%s\n' "${!entries[@]}" | sort); do
				[[ -n "${comments["$proj"]-}" ]] && printf '%s' "${comments["$proj"]}"
				printf '%s\n' "${entries["$proj"]}"
				printf '\n'
			done
		} >| "$output"
	}

	merge_pin_files() {
		local partial="$1" existing="$2" output="$3"
		declare -A entries=()

		parse_pin() {
			local file="$1" target_array_name="$2"
			[[ ! -f "$file" || ! -s "$file" ]] && return 0
			local -n target="$target_array_name"
			local line name="" block=""
			while IFS= read -r line || [[ -n "$line" ]]; do
				if [[ "$line" =~ ^#[[:space:]]*name=([A-Za-z0-9_]+)$ ]]; then
					if [[ -n "$name" && -n "$block" ]]; then
						target["$name"]="$block"
					fi
					name="${BASH_REMATCH[1]}"
					block="$line"$'
'
				else
					block+="$line"$'
'
				fi
			done < "$file"
			if [[ -n "$name" && -n "$block" ]]; then
					target["$name"]="$block"
				fi
		}

		declare -A partial_entries=()
		parse_pin "$partial" partial_entries
		for name in "${!partial_entries[@]}"; do
			entries["$name"]="${partial_entries["$name"]}"
		done

		if [[ -f "$existing" && -s "$existing" ]]; then
			declare -A existing_entries=()
			parse_pin "$existing" existing_entries
			for name in "${!existing_entries[@]}"; do
				if [[ -z "${entries["$name"]-}" ]]; then
					entries["$name"]="${existing_entries["$name"]}"
				fi
			done
		fi

		{
			local name
			for name in $(printf '%s\n' "${!entries[@]}" | sort); do
				printf '%s' "${entries["$name"]}"
				[[ "${entries["$name"]}" != *$'
' ]] && printf '\n'
				printf '\n'
			done
		} >| "$output"
	}

	if (( ${#selected_packages[@]} > 0 )); then
		local merged_dynamic merged_pin
		merged_dynamic="$(__create_temporary_file)"
		merged_pin="$(__create_temporary_file)"

		merge_dynamic_files "$dynamic_partial" "$dynamic_file" "$merged_dynamic"
		merge_pin_files "$pinned_partial" "$pinned_file" "$merged_pin"

		mv -f -- "$merged_dynamic" "$dynamic_partial"
		if [[ -s "$merged_pin" ]]; then
			mv -f -- "$merged_pin" "$pinned_partial"
		else
			rm -f -- "$merged_pin"
		fi
	fi


	commit_run


}

function finalize_pin_and_dynamic() {
	# On an explicit update with no selection, archive packages that are installed but no longer in any sources file.
	# Bootstrapped packages stay: they were never listed in sources.
	# A selective update does not prune.
	if $explicit_update && (( ${#selected_packages[@]} == 0 )); then
		cleanup_orphans
	fi

	source_remaining_handlers
	merge_bootstrapped_paths
	ensure_bootstrapped_pins
	merge_partials_into_live
	__info "re-applying %s pin updates" "${#core_pin_updates[@]}"

	local pin_project
	for pin_project in "${!core_pin_updates[@]}"; do
		update_pin_commit "$pin_project" "${core_pin_updates["$pin_project"]}"
	done

	if [[ -f "$dynamic_file" ]]; then
		source -- "$dynamic_file"
	fi

	trap - "INT" "TERM"

}




function commit_run() {
	if declare -F commit_staged_packages >/dev/null; then
		commit_staged_packages "$installation_root"
	fi
	if declare -F stage_and_commit_state >/dev/null; then
		stage_and_commit_state "$installation_root" "$pinned_partial" "$dynamic_partial"
		rm -f -- "$pinned_partial" "$dynamic_partial"
	else
		mv -f -- "$dynamic_partial" "$dynamic_file"
		if [[ -s "$pinned_partial" ]]; then
			mv -f -- "$pinned_partial" "$pinned_file"
		else
			rm -f -- "$pinned_partial"
		fi
	fi
	if declare -F reparse_requirements_from_sources >/dev/null; then
		local sources_candidate="$installation_root/packages.sources"
		[[ -f "$sources_candidate" ]] && reparse_requirements_from_sources "$installation_root" "$pinned_file" "$sources_candidate"
	fi
	if declare -F write_consistency_marker >/dev/null; then
		write_consistency_marker "$pinned_file" "$dynamic_file" "$installation_root/state/pin-dynamic.marker.tmp"
	fi
	if declare -F clear_commit_markers >/dev/null; then
		clear_commit_markers "$installation_root"
		rm -f -- "$installation_root/state/commit-pending.tmp"
	fi
	if declare -F save_last_known_good >/dev/null; then
		save_last_known_good "$installation_root"
	fi
	if declare -F save_last_run_backup >/dev/null; then
		save_last_run_backup "$installation_root"
	fi
}

