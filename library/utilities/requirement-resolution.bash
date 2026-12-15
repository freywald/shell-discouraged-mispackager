#!/bin/bash

# Shared state (read or written):
#   installation_root, installed_paths, requirement_*, handler_pending,
#   force_download_newer, pinned_commits, seen, PINNED_FILE, DYNAMIC_FILE
# requirement-resolution — see header for purpose and shared state

# requirement-resolution.bash — pure URL/version resolution
function version_from_text() {
	local text="$1"
	local version=""

	# Prefer an explicit tag-like token (optional leading v, semver-ish, optional pre-release)
	# Stops at the first non-version character that is not part of a pre-release suffix.
	if [[ "$text" =~ (^|[^A-Za-z0-9])(v?[0-9]+([.][0-9]+){1,3}([-.][A-Za-z0-9]+)*)([^A-Za-z0-9]|$) ]]; then
		version="${BASH_REMATCH[2]}"
		# Strip a trailing non-version character that the regex may have included
		version="${version%%[^A-Za-z0-9.-]*}"
		# Reject pure numbers that are too short to be versions (e.g. just "1")
		if [[ ! "$version" =~ [.] ]]; then
			version=""
		fi
	fi

	printf '%s\n' "$version"
}

function parse_requirement() {
	local url="$1"
	url="${url%%"#"*}"
	url="${url%%\?*}"
	url="${url%"/"}"

	requirement_url="$url"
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

	if [[ "$url" =~ ^https://github.com/([^/]+)/([^/]+)(.*)$ ]]; then
		requirement_kind="github"
		requirement_host="github.com"
		requirement_owner="${BASH_REMATCH[1]}"
		requirement_repository="${BASH_REMATCH[2]}"
		requirement_repository="${requirement_repository%".git"}"
		requirement_page="https://github.com/$requirement_owner/$requirement_repository"
		local rest="${BASH_REMATCH[3]}"
		rest="${rest%"/"}"
		if [[ "$rest" =~ ^/tree/(.+)$ ]]; then
			local ref="${BASH_REMATCH[1]}"
			# 7–40 hex chars = commit SHA (full or abbreviated)
			if [[ "$ref" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
				requirement_commit="$ref"
				requirement_explicit=true
			else
				requirement_branch="$ref"
				requirement_explicit=true
			fi
		elif [[ "$rest" =~ ^/archive/refs/heads/(.+)[.]zip$ ]]; then
			requirement_branch="${BASH_REMATCH[1]}"
			requirement_explicit=true
		elif [[ "$rest" =~ ^/archive/refs/tags/(.+)[.]zip$ ]]; then
			requirement_tag="${BASH_REMATCH[1]}"
			requirement_explicit=true
		elif [[ "$rest" =~ ^/archive/(.+)[.]zip$ ]]; then
			requirement_branch="${BASH_REMATCH[1]}"
			requirement_explicit=true
		elif [[ -n "$rest" && "$rest" != ".git" ]]; then
			return 1
		fi

		return 0
	fi

	if [[ "$url" =~ [.]zip$ ]]; then
		requirement_kind="zip"
		requirement_download="$url"
		requirement_version="$(version_from_text "${url##*/}")"
		requirement_explicit=true

		return 0
	fi

	return 1
}

function latest_release_tag() {
	local owner="$1" repository="$2" tag
	local status=0
	tag="$(curl -fsSL --proto '=https' --tlsv1.2 -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' "https://api.github.com/repos/$owner/$repository/releases/latest" 2>"/dev/null" | python3 -c 'import json,sys
try:
	print(json.load(sys.stdin).get("tag_name") or "")
except Exception:
	print("")
')" || status="$(__abort_on_interrupt "$?")"
	if (( status != 0 && status != 22 )); then
		return "$status"
	fi

	printf '%s\n' "$tag"
}

function branch_commit() {
	local page="$1" branch="$2" commit_hash status=0
	commit_hash="$(git ls-remote "$page.git" "refs/heads/$branch" 2>"/dev/null" | awk '{print $1; exit}')" || status="$(__abort_on_interrupt "$?")"
	if (( status != 0 )) || [[ -z "$commit_hash" ]]; then
		return 1
	fi
	printf '%s\n' "$commit_hash"
}

function resolve_download() {
	local saved_commit="$requirement_commit"
	requirement_commit=""
	latest_tag=""

	if [[ "$requirement_kind" == "zip" ]]; then
		__verbose "using direct zip for %s: %s" "$requirement_project" "$requirement_download"
		return 0
	fi

	if [[ -n "$saved_commit" ]]; then
		requirement_commit="$saved_commit"
		requirement_download="$requirement_page/archive/$requirement_commit.zip"
		local full status=0
		full="$(git ls-remote "$requirement_page.git" "$requirement_commit" 2>"/dev/null" | awk '{print $1; exit}')" || status="$(__abort_on_interrupt "$?")"
		if (( status != 0 )); then
			__error "failed to resolve commit %s for %s" "$requirement_commit" "$requirement_project"
			local_exit_failsafe
		fi
		[[ -n "$full" ]] && requirement_commit="$full"
		__verbose "using pinned commit for %s: %s" "$requirement_project" "$requirement_commit"
		return 0
	fi

	if $force_download_newer || [[ -z "$requirement_tag" && -z "$requirement_branch" ]]; then
		latest_tag="$(latest_release_tag "$requirement_owner" "$requirement_repository")"
		__verbose "queried latest release for %s: %s" "$requirement_project" "${latest_tag:-"(none)"}"
	fi

	if [[ -n "$requirement_tag" ]]; then
		requirement_download="$requirement_page/archive/refs/tags/$requirement_tag.zip"
		requirement_version="$(version_from_text "$requirement_tag")"
		__verbose "using explicit tag for %s: %s" "$requirement_project" "$requirement_tag"

		return 0
	fi

	if [[ -n "$requirement_branch" ]]; then
		requirement_download="$requirement_page/archive/refs/heads/$requirement_branch.zip"
		if ! requirement_commit="$(branch_commit "$requirement_page" "$requirement_branch")"; then
			__error "failed to resolve branch %s for %s" "$requirement_branch" "$requirement_project"
			local_exit_failsafe
		fi
		__verbose "using branch for %s: %s (%s)" "$requirement_project" "$requirement_branch" "$requirement_commit"

		return 0
	fi

	if [[ -n "$latest_tag" ]]; then
		requirement_tag="$latest_tag"
		requirement_download="$requirement_page/archive/refs/tags/$requirement_tag.zip"
		requirement_version="$(version_from_text "$requirement_tag")"
		__info "selected latest release %s for %s" "$latest_tag" "$requirement_project"

		return 0
	fi

	requirement_branch="$branch_primary"
	requirement_download="$requirement_page/archive/refs/heads/$requirement_branch.zip"
	if ! requirement_commit="$(branch_commit "$requirement_page" "$requirement_branch")"; then
		__error "failed to resolve primary branch %s for %s" "$branch_primary" "$requirement_project"
		local_exit_failsafe
	fi
	__info "falling back to primary branch %s for %s" "$branch_primary" "$requirement_project"
}

function notify_newer() {
	[[ "$requirement_kind" != "github" || -z "$latest_tag" ]] && return 0

	if $requirement_explicit; then
		if [[ -n "$requirement_tag" && "$latest_tag" != "$requirement_tag" ]]; then
			__info "pinned to %s for %s; newer release %s is available" "$requirement_tag" "$requirement_project" "$latest_tag"
		elif [[ -n "$requirement_branch" ]]; then
			__info "pinned to branch %s for %s; newer release %s is available" "$requirement_branch" "$requirement_project" "$latest_tag"
		else
			__info "pinned to %s for %s" "${requirement_tag:-"$requirement_branch"}" "$requirement_project"
		fi

		return 0
	fi

	if [[ -n "$requirement_tag" && "$latest_tag" != "$requirement_tag" ]]; then
		__info "newer release %s is available for %s; staying on %s" "$latest_tag" "$requirement_project" "$requirement_tag"
	fi
}

function apply_force_download_newer() {
	! $force_download_newer && return 0

	[[ "$requirement_kind" != "github" || -z "$latest_tag" ]] && return 0

	if [[ -n "$requirement_tag" && "$latest_tag" == "$requirement_tag" ]]; then
		return 0
	fi

	# Without --update-pinned, leave explicit tags alone
	if [[ -n "$requirement_tag" && ! $update_pinned ]]; then
		return 0
	fi

	if [[ -z "$requirement_tag" && -z "$requirement_branch" ]]; then
		return 0
	fi

	__info "update %s from %s to release %s" "$requirement_project" "${requirement_tag:-"$requirement_branch"}" "$latest_tag"

	requirement_branch=""
	requirement_commit=""
	requirement_tag="$latest_tag"
	requirement_download="$requirement_page/archive/refs/tags/$requirement_tag.zip"
	requirement_version="$(version_from_text "$requirement_tag")"
	requirement_explicit=true
}


function entry_resolve() {
	# Args: key project value file depth requester
	local key_name="$1" project="$2" value="$3" file="$4" depth="$5" requester="$6"
	if ! parse_requirement "$value"; then
		__error "cannot parse requirement %s in %s" "$value" "$file"
		local_exit_failsafe
	fi

	local entry_tag entry_branch entry_sha256
	entry_tag="$(get_metadata "tag" "$key_name")" || entry_tag=""
	entry_branch="$(get_metadata "branch" "$key_name")" || entry_branch=""
	entry_sha256="$(get_metadata "sha256" "$key_name")" || entry_sha256=""
	entry_tag="$(__trim_whitespaces "$entry_tag")"
	entry_branch="$(__trim_whitespaces "$entry_branch")"
	entry_sha256="$(__trim_whitespaces "$entry_sha256")"
	if [[ -n "$entry_tag" ]]; then
		requirement_tag="$entry_tag"
		requirement_branch=""
		requirement_explicit=true
	elif [[ -n "$entry_branch" ]]; then
		requirement_branch="$entry_branch"
		requirement_tag=""
		requirement_explicit=true
	fi
	requirement_sha256="$entry_sha256"
	if ! resolve_download; then
		exit 1
	fi
	if (( depth == 0 )) || $update_to_any_depth; then
		apply_force_download_newer
	fi

	notify_newer
	local identity
	identity="$(requirement_identity)"
	check_conflict "$project" "$identity" "$requester"
}


