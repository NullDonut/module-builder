#!/usr/bin/env bash
# Download source: gplaydl (Google Play, linked account)
#
# Uses https://github.com/rehmatworks/gplaydl 4.x. Configure it once on a
# residential machine with `gplaydl link` (or add an account in the gplaydl
# Authenticator app). The app table only needs a package name:
#
#   pkg-name = "com.google.android.youtube"
#
# In CI, set GPLAYDL_API_KEY from the `api_key` value in
# ~/.config/gplaydl/config.json. The source is skipped when gplaydl is not
# installed or no key/account is configured.
#
# Optional keys: gplaydl-dispenser and gplaydl-email. The matching
# GPLAYDL_DISPENSER and GPLAYDL_EMAIL environment variables override them.
# Use `version-code` in the app table to pin an older Play release. Either give
# the code alone (always used) or a "<version>:<code>" pair (used only when that
# version is requested), e.g. version-code = "21.35.448:1561295329". gplaydl can
# fetch that code, while its `info` only reports the current release.
#
# Copyright (C) 2026 Shivansh Bansal
# SPDX-License-Identifier: GPL-3.0-or-later

SOURCE_NAME=gplaydl
SOURCE_PRIORITY=4
SOURCE_IMPLICIT=1
SOURCE_ALIAS_LIST="goopdl"

__SOURCE_GPLAYDL_LOCATOR=""
__GPLAYDL_EXTRA=()
declare -gA __SOURCE_GPLAYDL_VERSION_CODES=()

__gplaydl_bin() {
	if [ -n "${GPLAYDL_BIN-}" ] && [ -x "$GPLAYDL_BIN" ]; then
		printf '%s' "$GPLAYDL_BIN"
		return 0
	fi
	command -v gplaydl 2>/dev/null
}

__gplaydl_setting() {
	local table=$1 key=$2 env_name=$3 default=${4-} val
	val=${!env_name-}
	if [ -n "$val" ]; then
		printf '%s' "$val"
		return 0
	fi
	config_get_effective "$table" "$key" "$default"
}

__gplaydl_key() {
	__gplaydl_setting "${SOURCE_CONTEXT_TABLE-}" gplaydl-api-key GPLAYDL_API_KEY ""
}

# gplaydl stores the linked key in ~/.config/gplaydl/config.json. The source is
# only offered when the CLI exists and either that link or an env/config key is
# present, so machines without gplaydl simply fall through to URL sources.
__gplaydl_ready() {
	local cfg
	__gplaydl_bin >/dev/null || return 1
	[ -n "$(__gplaydl_key)" ] && return 0
	cfg="${HOME}/.config/gplaydl/config.json"
	[ -f "$cfg" ] && jq -e '.api_key // empty' "$cfg" >/dev/null 2>&1
}

source_gplaydl_locator() {
	__gplaydl_ready || return 1
	config_get_effective "$1" pkg-name ""
}

source_gplaydl_resp() {
	local pkg=${1// /}
	[ -n "$pkg" ] || {
		epr "gplaydl needs pkg-name in the app table"
		return 1
	}
	__gplaydl_bin >/dev/null || {
		epr "gplaydl is not installed; install it with 'pip install gplaydl'"
		return 1
	}
	__SOURCE_GPLAYDL_LOCATOR=$pkg
	return 0
}

source_gplaydl_pkg_name() {
	printf '%s\n' "$__SOURCE_GPLAYDL_LOCATOR"
}

__gplaydl_arch() {
	case "${1// /}" in
	arm64-v8a) printf 'arm64' ;;
	arm-v7a | armeabi-v7a) printf 'armv7' ;;
	x86) printf 'x86' ;;
	x86_64) printf 'x86_64' ;;
	*) printf 'arm64' ;;
	esac
}

__gplaydl_download_arch() {
	case "${1// /}" in
	all | both) printf 'arm64,armv7' ;;
	arm64-v8a) printf 'arm64' ;;
	arm-v7a | armeabi-v7a) printf 'armv7' ;;
	x86) printf 'x86' ;;
	x86_64) printf 'x86_64' ;;
	*) printf 'arm64' ;;
	esac
}

__gplaydl_flags() {
	local table=$1 with_email=${2-0} key val
	__GPLAYDL_EXTRA=()
	for key in dispenser; do
		val=$(__gplaydl_setting "$table" "gplaydl-${key}" "GPLAYDL_${key^^}" "")
		[ -n "$val" ] && __GPLAYDL_EXTRA+=("--${key}" "$val")
	done
	if [ "$with_email" = 1 ]; then
		val=$(__gplaydl_setting "$table" gplaydl-email GPLAYDL_EMAIL "")
		[ -n "$val" ] && __GPLAYDL_EXTRA+=("--email" "$val")
	fi
}

# gplaydl only reads GPLAYDL_API_KEY from the environment, so a config key is
# forwarded for this one command instead of being exported globally.
__gplaydl_run() {
	local key
	key=$(__gplaydl_key)
	NO_COLOR=1 TERM=dumb GPLAYDL_API_KEY="$key" "$@"
}

__gplaydl_info() {
	local pkg=$1 table=${SOURCE_CONTEXT_TABLE-} bin out
	bin=$(__gplaydl_bin) || return 1
	__gplaydl_flags "$table" 0
	if ! out=$(__gplaydl_run "$bin" info "$pkg" \
		--arch "$(__gplaydl_arch "$(config_get_effective "$table" arch all)")" \
		"${__GPLAYDL_EXTRA[@]}" 2>&1); then
		[ -n "$out" ] && printf '%s\n' "$out" >&2
		return 1
	fi
	sed $'s/\033\\[[0-9;]*m//g' <<<"$out"
}

source_gplaydl_versions() {
	local pkg=$__SOURCE_GPLAYDL_LOCATOR out version code
	[ -n "$pkg" ] || return 1
	out=$(__gplaydl_info "$pkg") || return 1
	read -r version code < <(
		sed -n 's/.*Version[^0-9]*\([0-9][^[:space:]]*\)[[:space:]]*(\([0-9][0-9]*\)).*/\1 \2/p' <<<"$out" | tail -1
	) || return 1
	[ -n "$version" ] && [ -n "$code" ] || return 1
	__SOURCE_GPLAYDL_VERSION_CODES["${pkg}|${version}"]=$code
	printf '%s\n' "$version"
}

__gplaydl_version_code() {
	local pkg=$1 version=$2 key="${1}|${2}" out found code
	if [ -n "${__SOURCE_GPLAYDL_VERSION_CODES[$key]+x}" ]; then
		printf '%s' "${__SOURCE_GPLAYDL_VERSION_CODES[$key]}"
		return 0
	fi
	out=$(__gplaydl_info "$pkg") || out=""
	if [ -n "$out" ]; then
		read -r found code < <(
			sed -n 's/.*Version[^0-9]*\([0-9][^[:space:]]*\)[[:space:]]*(\([0-9][0-9]*\)).*/\1 \2/p' <<<"$out" | tail -1
		) || true
		if [ "$found" = "$version" ] && [ -n "$code" ]; then
			__SOURCE_GPLAYDL_VERSION_CODES["$key"]=$code
			printf '%s' "$code"
			return 0
		fi
		if [ -n "$found" ]; then
			wpr "gplaydl serves ${found}, not ${version}. Set version-code = \"${version}:<Play version code>\" in the app table, or keep a URL fallback."
		fi
	fi
	# An all-digit version may already be a Play version code.
	case "$version" in
	'' | *[!0-9]*) return 1 ;;
	*) printf '%s' "$version" ;;
	esac
}

__gplaydl_pinned_code() {
	local table=$1 version=$2 spec pair code
	spec=$(config_get_effective "$table" version-code "")
	case "$spec" in
	'') return 1 ;;
	*[!0-9]*)
		for pair in $spec; do
			case "$pair" in
			"${version}":*)
				code=${pair#*:}
				case "$code" in '' | *[!0-9]*) continue ;; esac
				printf '%s' "$code"
				return 0
				;;
			esac
		done
		return 1
		;;
	*) printf '%s' "$spec" ;;
	esac
}

source_gplaydl_download() {
	local locator=$1 version=$2 output=$3 arch=$4 _dpi=${5-}
	local pkg=$locator bin code dir base count pkg_re
	bin=$(__gplaydl_bin) || return 1
	[ -n "$pkg" ] || return 1
	version=${version// /}
	version=${version#v}
	code=$(__gplaydl_pinned_code "${SOURCE_CONTEXT_TABLE-}" "$version") ||
		code=$(__gplaydl_version_code "$pkg" "$version") || return 1

	dir="${output}.gplaydl"
	rm -rf "$dir"
	mkdir -p "$dir" || return 1
	__gplaydl_flags "${SOURCE_CONTEXT_TABLE-}" 1

	if ! __gplaydl_run "$bin" download "$pkg" \
		--arch "$(__gplaydl_download_arch "$arch")" --version "$code" \
		--output "$dir" --no-extras "${__GPLAYDL_EXTRA[@]}"; then
		if ! find "$dir" -maxdepth 1 -type f -name '*.apk' | grep -q .; then
			rm -rf "$dir"
			return 1
		fi
		wpr "gplaydl reported an error; using the APKs it did download"
	fi

	base="${dir}/${pkg}-${code}.apk"
	if [ ! -f "$base" ]; then
		pkg_re=${pkg//./\\.}
		base=$(find "$dir" -maxdepth 1 -type f -name '*.apk' |
			grep -E "/${pkg_re}-[0-9]+\\.apk$" | sed -n '1p')
	fi
	if [ ! -f "$base" ]; then
		rm -rf "$dir"
		return 1
	fi

	count=$(find "$dir" -maxdepth 1 -type f -name '*.apk' | wc -l)
	if [ "$count" -eq 1 ]; then
		mv -f "$base" "$output" || {
			rm -rf "$dir"
			return 1
		}
		rm -rf "$dir"
		return 0
	fi

	rm -f "${output}.apkm"
	if ! zip -j -q "${output}.apkm" "$dir"/*.apk; then
		rm -rf "$dir"
		rm -f "${output}.apkm"
		return 1
	fi
	rm -rf "$dir"

	if ! merge_splits "${output}.apkm" "$output" "$pkg"; then
		rm -f "${output}.apkm"
		return 1
	fi
}
