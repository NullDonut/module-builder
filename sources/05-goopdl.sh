#!/usr/bin/env bash
# Download source: goopdl (Google Play, automatic)
#
# Uses https://github.com/Villoh/goopdl. The app table only needs a package
# name; versions and split APKs are discovered and downloaded automatically,
# then merged into one APK:
#
#   pkg-name = "com.google.android.youtube"
#
# Optional keys: goopdl-country, goopdl-dispenser, goopdl-proxy,
# goopdl-profile and goopdl-stable. The matching GOOPDL_* environment
# variables override them, which keeps CI secrets out of config.toml.
#
# GitHub-hosted runners often get HTTP 403 from Aurora's anonymous dispenser.
# Set GOOPDL_PROXY to a residential proxy, or GOOPDL_ACCOUNT_EMAIL and
# GOOPDL_AAS_TOKEN for Google account mode.
#
# Copyright (C) 2026 Shivansh Bansal
# SPDX-License-Identifier: GPL-3.0-or-later

SOURCE_NAME=goopdl
SOURCE_PRIORITY=5
SOURCE_IMPLICIT=1

__SOURCE_GOOPDL_LOCATOR=""
__GOOPDL_EXTRA=()
__GOOPDL_WARNED=0

__goopdl_bin() {
	if [ -n "${GOOPDL_BIN-}" ] && [ -x "$GOOPDL_BIN" ]; then
		printf '%s' "$GOOPDL_BIN"
		return 0
	fi
	command -v goopdl 2>/dev/null
}

# Deployments should keep proxy credentials out of config.toml. Environment
# values win over the matching goopdl-* app key.
__goopdl_setting() {
	local table=$1 key=$2 env_name=$3 default=${4-} val
	val=${!env_name-}
	if [ -n "$val" ]; then
		printf '%s' "$val"
		return 0
	fi
	config_get_effective "$table" "$key" "$default"
}

__goopdl_auth_hint() {
	[ "${__GOOPDL_WARNED:-0}" = "1" ] && return 0
	__GOOPDL_WARNED=1
	wpr "goopdl could not reach Google Play; datacenter IPs such as GitHub Actions often get HTTP 403 from the token dispenser"
	wpr "Set GOOPDL_PROXY to a residential proxy, or GOOPDL_ACCOUNT_EMAIL and GOOPDL_AAS_TOKEN for Google account mode"
}

source_goopdl_locator() {
	config_get_effective "$1" pkg-name ""
}

source_goopdl_resp() {
	local pkg=${1// /} bin
	[ -n "$pkg" ] || {
		epr "goopdl needs pkg-name in the app table"
		return 1
	}
	bin=$(__goopdl_bin) || {
		epr "goopdl is not installed; install it with 'pip install goopdl'"
		return 1
	}
	__SOURCE_GOOPDL_LOCATOR=$pkg
	return 0
}

source_goopdl_pkg_name() {
	printf '%s\n' "$__SOURCE_GOOPDL_LOCATOR"
}

__goopdl_arch() {
	case "${1// /}" in
	arm64-v8a) printf 'arm64' ;;
	arm-v7a | armeabi-v7a) printf 'armv7' ;;
	x86) printf 'x86' ;;
	x86_64) printf 'x86_64' ;;
	*) printf 'arm64' ;;
	esac
}

# Downloads can cover several phone ABIs in one merged APK.
__goopdl_download_arch() {
	case "${1// /}" in
	all | both) printf 'arm64,armv7' ;;
	arm64-v8a) printf 'arm64' ;;
	arm-v7a | armeabi-v7a) printf 'armv7' ;;
	x86) printf 'x86' ;;
	x86_64) printf 'x86_64' ;;
	*) printf 'arm64' ;;
	esac
}

__goopdl_flags() {
	local table=$1 stable=${2-0} key val env_name
	__GOOPDL_EXTRA=()
	for key in country dispenser proxy profile; do
		env_name="GOOPDL_${key^^}"
		val=$(__goopdl_setting "$table" "goopdl-${key}" "$env_name" "")
		[ -n "$val" ] && __GOOPDL_EXTRA+=("--${key}" "$val")
	done
	if [ "$stable" = 1 ]; then
		val=$(__goopdl_setting "$table" goopdl-stable GOOPDL_STABLE "3")
		__GOOPDL_EXTRA+=("--stable" "$val")
	fi
}

source_goopdl_versions() {
	local bin=$(__goopdl_bin) out version table=${SOURCE_CONTEXT_TABLE-}
	[ -n "$bin" ] || return 1
	[ -n "$__SOURCE_GOOPDL_LOCATOR" ] || return 1
	__goopdl_flags "$table" 1
	if ! out=$(NO_COLOR=1 TERM=dumb "$bin" latest "$__SOURCE_GOOPDL_LOCATOR" \
		--arch "$(__goopdl_arch "$(config_get_effective "$table" arch all)")" \
		"${__GOOPDL_EXTRA[@]}" 2>&1); then
		case "$out" in
		*403* | *[Dd]ispenser* | *Authentication*) __goopdl_auth_hint ;;
		esac
		return 1
	fi
	out=$(sed $'s/\033\\[[0-9;]*m//g' <<<"$out")
	version=$(sed -n 's/.*Latest:[[:space:]]*\([^[:space:]]*\).*/\1/p' <<<"$out" | tail -1)
	[ -n "$version" ] || return 1
	printf '%s\n' "$version"
}

source_goopdl_download() {
	local locator=$1 version=$2 output=$3 arch=$4 _dpi=${5-}
	local bin=$(__goopdl_bin) table=${SOURCE_CONTEXT_TABLE-}
	local dir="${output}.goopdl"
	[ -n "$bin" ] || return 1
	[ -n "$locator" ] || return 1

	version=${version// /}
	version=${version#v}
	rm -rf "$dir"
	mkdir -p "$dir" || return 1
	__goopdl_flags "$table"

	if ! NO_COLOR=1 TERM=dumb "$bin" download "$locator" \
		--arch "$(__goopdl_download_arch "$arch")" --version "$version" \
		--output "$dir" --splits --no-extras \
		"${__GOOPDL_EXTRA[@]}"; then
		if ! find "$dir" -maxdepth 1 -type f -name '*.apk' | grep -q .; then
			rm -rf "$dir"
			return 1
		fi
		wpr "goopdl reported an error; using the APKs it did download"
	fi

	local apk_count file
	apk_count=$(find "$dir" -maxdepth 1 -type f -name '*.apk' | wc -l)
	if [ "$apk_count" -eq 1 ]; then
		file=$(find "$dir" -maxdepth 1 -type f -name '*.apk' | sed -n '1p')
		mv -f "$file" "$output" || {
			rm -rf "$dir"
			return 1
		}
		rm -rf "$dir"
		return 0
	fi

	# Keep the split bundle alongside the merged APK so module packages can
	# still include the original splits.
	rm -f "${output}.apkm"
	if ! zip -j -q "${output}.apkm" "$dir"/*.apk; then
		rm -rf "$dir"
		rm -f "${output}.apkm"
		return 1
	fi
	rm -rf "$dir"

	if ! merge_splits "${output}.apkm" "$output" "$locator"; then
		rm -f "${output}.apkm"
		return 1
	fi
}
