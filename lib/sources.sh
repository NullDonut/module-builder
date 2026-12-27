#!/usr/bin/env bash
# module-builder - download source registry and query module
#
# A source is a small shell file in sources/ (or plugins/sources/) that sets
#   SOURCE_NAME=<name>
#   SOURCE_PRIORITY=<number>            # optional, lower runs first
#   SOURCE_ALIAS_LIST="alias ..."        # optional
#   SOURCE_IMPLICIT=1                    # optional, needs no <name>-dlurl
# and implements:
#   source_<name>_resp <locator>      # fetch metadata into __SOURCE_* globals
#   source_<name>_pkg_name            # print package name
#   source_<name>_versions            # print one version per line
#   source_<name>_download <locator> <version> <output> <arch> <dpi>
#
# Callers should use the source_query_* functions. They own candidate ordering,
# response caching and fallback so no caller has to drive the plugin globals.
#
# Copyright (C) 2024-2026 Peter Noël Muller
# Copyright (C) 2026 Shivansh Bansal
# SPDX-License-Identifier: GPL-3.0-or-later

# shellcheck shell=bash

DEFAULT_SOURCE_LIST=()
declare -gA SOURCE_QUERY_STATE=()
declare -gA SOURCE_QUERY_VERSIONS=()
declare -gA SOURCE_ACTIVE_KEY=()
SOURCE_CONTEXT_TABLE=""

load_sources() {
	local file base name order alias
	local -a resolved=()

	DL_SRCS=()
	unset SOURCE_FILE_MAP SOURCE_PRIORITY_MAP SOURCE_ALIAS_MAP SOURCE_IMPLICIT_MAP
	declare -gA SOURCE_FILE_MAP=()
	declare -gA SOURCE_PRIORITY_MAP=()
	declare -gA SOURCE_ALIAS_MAP=()
	declare -gA SOURCE_IMPLICIT_MAP=()
	SOURCE_QUERY_STATE=()
	SOURCE_QUERY_VERSIONS=()
	SOURCE_ACTIVE_KEY=()
	SOURCE_CONTEXT_TABLE=""

	for file in "$SOURCES_DIR"/*.sh "$PLUGIN_DIR"/sources/*.sh; do
		[ -f "$file" ] || continue
		unset SOURCE_NAME SOURCE_PRIORITY SOURCE_ALIAS_LIST SOURCE_IMPLICIT
		# shellcheck disable=SC1090
		. "$file" || abort "Could not load source plugin '$file'"
		name=${SOURCE_NAME:-$(basename "$file" .sh)}
		name=${name#*-}
		order=${SOURCE_PRIORITY:-100}
		if ! declare -F "source_${name}_resp" >/dev/null ||
			! declare -F "source_${name}_pkg_name" >/dev/null ||
			! declare -F "source_${name}_versions" >/dev/null ||
			! declare -F "source_${name}_download" >/dev/null; then
			abort "Source plugin '${file}' is missing one of: resp, pkg_name, versions, download"
		fi
		SOURCE_FILE_MAP["$name"]=$file
		SOURCE_PRIORITY_MAP["$name"]=$order
		SOURCE_IMPLICIT_MAP["$name"]=${SOURCE_IMPLICIT:-0}
		for alias in ${SOURCE_ALIAS_LIST-}; do
			SOURCE_ALIAS_MAP["$alias"]=$name
		done
	done

	mapfile -t resolved < <(
		for name in "${!SOURCE_FILE_MAP[@]}"; do
			printf '%s %s\n' "${SOURCE_PRIORITY_MAP[$name]}" "$name"
		done | sort -n -k1,1 -k2,2 | awk '{print $2}'
	)
	DEFAULT_SOURCE_LIST=("${resolved[@]}")
	if [ "${#DEFAULT_SOURCE_LIST[@]}" -eq 0 ]; then
		abort "No download source plugins found in '${SOURCES_DIR}'"
	fi
}

source_canonical() {
	local name=$1
	if [ -n "${SOURCE_FILE_MAP[$name]+x}" ]; then
		printf '%s' "$name"
	elif [ -n "${SOURCE_ALIAS_MAP[$name]+x}" ]; then
		printf '%s' "${SOURCE_ALIAS_MAP[$name]}"
	else
		return 1
	fi
}

source_implicit() {
	[ "${SOURCE_IMPLICIT_MAP[$1]:-0}" = "1" ]
}

normalize_dlurl() {
	local url=$1
	url=${url%/}
	printf '%s' "$url"
}

# Return the source-specific locator. Most sources use <name>-dlurl; implicit
# sources resolve their locator from the app table instead.
source_locator() {
	local table=$1 src=$2 locator fn
	locator=$(config_get_effective "$table" "${src}-dlurl" "")
	if [ -n "$locator" ]; then
		normalize_dlurl "$locator"
		return 0
	fi
	if source_implicit "$src"; then
		fn="source_${src}_locator"
		if declare -F "$fn" >/dev/null; then
			"$fn" "$table"
		fi
	fi
}

# Backwards-compatible name used by inspection output and older plugins.
source_url() {
	source_locator "$@"
}

# Print the source names to try for an app, in priority order. Only sources
# with a configured locator are returned unless a source is explicitly named
# in download-sources.
source_names_for() {
	local table=$1 configured raw src locator
	if configured=$(config_get_effective "$table" download-sources "" 2>/dev/null); then
		if [ -n "$configured" ]; then
			while IFS= read -r raw; do
				[ -n "$raw" ] || continue
				if ! src=$(source_canonical "$raw"); then
					abort "Unknown download source '${raw}' for '${table}'"
				fi
				printf '%s\n' "$src"
			done < <(split_list "$configured")
			return 0
		fi
	fi

	for src in "${DEFAULT_SOURCE_LIST[@]}"; do
		locator=$(source_locator "$table" "$src")
		[ -n "$locator" ] && printf '%s\n' "$src"
	done
}

# Ordered candidates for one app. A preferred source (dl-from) goes first,
# then the configured order; duplicates and unavailable sources are dropped.
source_plan() {
	local table=$1 preferred=${2-} src locator
	local -a seen=()

	if [ -n "$preferred" ]; then
		if src=$(source_canonical "$preferred"); then
			locator=$(source_locator "$table" "$src")
			if [ -n "$locator" ]; then
				printf '%s\n' "$src"
				seen+=("$src")
			fi
		fi
	fi
	while IFS= read -r src; do
		[ -n "$src" ] || continue
		isoneof "$src" "${seen[@]}" && continue
		locator=$(source_locator "$table" "$src")
		[ -n "$locator" ] || continue
		printf '%s\n' "$src"
		seen+=("$src")
	done < <(source_names_for "$table")
}

source_call() {
	local src=$1 action=$2
	shift 2
	local fn="source_${src}_${action}"
	if ! declare -F "$fn" >/dev/null; then
		epr "Source '${src}' does not implement '${action}'"
		return 1
	fi
	"$fn" "$@"
}

# Fetch metadata for one table/source. The plugin globals are only valid for
# the active key, so switching table or source refreshes them.
source_query_prepare() {
	local table=$1 src=$2 key="${1}|${2}" locator
	if [ "${SOURCE_QUERY_STATE[$key]:-}" = "failed" ]; then
		return 1
	fi
	if [ "${SOURCE_ACTIVE_KEY[$src]:-}" = "$key" ]; then
		return 0
	fi
	locator=$(source_locator "$table" "$src") || return 1
	if [ -z "$locator" ]; then
		SOURCE_QUERY_STATE[$key]=failed
		return 1
	fi
	SOURCE_CONTEXT_TABLE=$table
	if source_call "$src" resp "$locator"; then
		SOURCE_QUERY_STATE[$key]=ok
		SOURCE_ACTIVE_KEY[$src]=$key
		return 0
	fi
	SOURCE_QUERY_STATE[$key]=failed
	SOURCE_ACTIVE_KEY[$src]=$key
	return 1
}

source_query_pkg() {
	local table=$1 src=$2
	source_query_prepare "$table" "$src" || return 1
	source_call "$src" pkg_name
}

source_query_versions() {
	local table=$1 src=$2 key="${1}|${2}" versions
	if [ -n "${SOURCE_QUERY_VERSIONS[$key]+x}" ]; then
		printf '%s\n' "${SOURCE_QUERY_VERSIONS[$key]}"
		return 0
	fi
	source_query_prepare "$table" "$src" || return 1
	versions=$(source_call "$src" versions) || return 1
	[ -n "$versions" ] || return 1
	SOURCE_QUERY_VERSIONS[$key]=$versions
	printf '%s\n' "$versions"
}

source_query_latest_for_source() {
	local table=$1 src=$2 versions
	versions=$(source_query_versions "$table" "$src") || return 1
	get_highest_ver <<<"$versions" || sed -n '1p' <<<"$versions"
}

# Print the first usable <source>\t<version> pair.
source_query_latest() {
	local table=$1 preferred=${2-} src version
	while IFS= read -r src; do
		[ -n "$src" ] || continue
		if version=$(source_query_latest_for_source "$table" "$src"); then
			[ -n "$version" ] || continue
			printf '%s\t%s\n' "$src" "$version"
			return 0
		fi
	done < <(source_plan "$table" "$preferred")
	return 1
}

# Given newline-separated candidate versions (highest first), print the first
# <source>\t<version> pair that exists in any configured source.
source_query_pick_version() {
	local table=$1 preferred=${2-} candidates=$3
	local src versions ver vline v_norm
	local -a srcs=()
	local -A avail=()

	while IFS= read -r src; do
		[ -n "$src" ] || continue
		versions=$(source_query_versions "$table" "$src" 2>/dev/null) || continue
		[ -n "$versions" ] || continue
		srcs+=("$src")
		while IFS= read -r vline; do
			vline=${vline// /}
			vline=${vline#v}
			[ -n "$vline" ] || continue
			[ -n "${avail[$vline]+x}" ] || avail[$vline]=$src
		done <<<"$versions"
	done < <(source_plan "$table" "$preferred")

	[ "${#srcs[@]}" -gt 0 ] || return 1

	while IFS= read -r ver; do
		v_norm=${ver// /}
		v_norm=${v_norm#v}
		[ -n "$v_norm" ] || continue
		if [ -n "${avail[$v_norm]+x}" ]; then
			printf '%s\t%s\n' "${avail[$v_norm]}" "$ver"
			return 0
		fi
	done <<<"$candidates"
	return 1
}

source_query_resolve_pkg() {
	local table=$1 src pkg
	while IFS= read -r src; do
		[ -n "$src" ] || continue
		if pkg=$(source_query_pkg "$table" "$src"); then
			if [ -n "$pkg" ]; then
				printf '%s' "$pkg"
				return 0
			fi
		fi
	done < <(source_plan "$table")
	return 1
}

source_query_download() {
	local table=$1 version=$2 arch=$3 output=$4 preferred=${5-}
	local src locator dpi
	dpi=$(config_get_effective "$table" dpi "")

	while IFS= read -r src; do
		[ -n "$src" ] || continue
		locator=$(source_locator "$table" "$src") || continue
		[ -n "$locator" ] || continue
		pr "Downloading '${table}' from '${src}'"
		if ! source_query_prepare "$table" "$src"; then
			epr "Could not get '${table}' metadata from '${src}'"
			continue
		fi
		if source_call "$src" download "$locator" "$version" "$output" "$arch" "$dpi"; then
			if [ -f "$output" ] || [ -f "${output}.apkm" ]; then
				return 0
			fi
		fi
		rm -f "$output" "${output}.apkm" "${output}.sig-verified"
		epr "Could not download '${table}' from '${src}' (version ${version// /}, arch ${arch})"
	done < <(source_plan "$table" "$preferred")
	return 1
}

source_query_has_candidate() {
	local table=$1 src
	while IFS= read -r src; do
		[ -n "$src" ] && return 0
	done < <(source_plan "$table")
	return 1
}

# Low-level wrappers kept for source plugins and compatibility.
source_resp() {
	local src=$1
	shift
	source_call "$src" resp "$@"
}
source_pkg_name() {
	local src=$1
	shift
	source_call "$src" pkg_name "$@"
}
source_versions() {
	local src=$1
	shift
	source_call "$src" versions "$@"
}
source_download() {
	local src=$1
	shift
	source_call "$src" download "$@"
}
