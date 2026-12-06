#!/usr/bin/env bash
# module-builder - offline test suite
#
# Exercises config loading/inheritance, the source registry, module packaging,
# output-name formatting and `--config-update` without touching the network.
#
# Usage: bash tests/test_builder.sh
#
# Copyright (C) 2026 Shivansh Bansal
# SPDX-License-Identifier: GPL-3.0-or-later

set -uo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT_ROOT=$(cd "${TEST_DIR}/.." && pwd)
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/mb-tests.XXXXXX")

PASS=0
FAIL=0
SKIP=0
CURRENT=""

cleanup() { rm -rf "$SANDBOX"; }
trap cleanup EXIT

testcase() { CURRENT=$1; }

pass() {
	PASS=$((PASS + 1))
	printf 'ok   - %s\n' "$CURRENT"
}

fail() {
	FAIL=$((FAIL + 1))
	printf 'FAIL - %s: %s\n' "$CURRENT" "${1:-}"
}

skip() {
	SKIP=$((SKIP + 1))
	printf 'skip - %s: %s\n' "$CURRENT" "${1:-}"
}

assert_eq() {
	local expected=$1 actual=$2
	if [ "$expected" = "$actual" ]; then
		pass
	else
		fail "expected '${expected}', got '${actual}'"
	fi
}

assert_ne() {
	local unexpected=$1 actual=$2
	if [ "$unexpected" != "$actual" ]; then
		pass
	else
		fail "did not expect '${actual}'"
	fi
}

assert_contains() {
	local needle=$1 haystack=$2
	case "$haystack" in
	*"$needle"*) pass ;;
	*) fail "expected '${haystack}' to contain '${needle}'" ;;
	esac
}

assert_not_contains() {
	local needle=$1 haystack=$2
	case "$haystack" in
	*"$needle"*) fail "did not expect '${haystack}' to contain '${needle}'" ;;
	*) pass ;;
	esac
}

assert_file_contains() {
	local file=$1 needle=$2
	if [ ! -f "$file" ]; then
		fail "file not found: ${file}"
	elif grep -qF -- "$needle" "$file"; then
		pass
	else
		fail "expected ${file} to contain '${needle}'"
	fi
}

assert_file_not_contains() {
	local file=$1 needle=$2
	if [ ! -f "$file" ]; then
		fail "file not found: ${file}"
	elif grep -qF -- "$needle" "$file"; then
		fail "did not expect ${file} to contain '${needle}'"
	else
		pass
	fi
}

assert_zip_contains() {
	local zip_file=$1 entry=$2
	if unzip -l "$zip_file" 2>/dev/null | awk '{print $4}' | grep -qxF "$entry"; then
		pass
	else
		fail "expected ${zip_file} to contain ${entry}"
	fi
}

assert_zip_missing() {
	local zip_file=$1 entry=$2
	if unzip -l "$zip_file" 2>/dev/null | awk '{print $4}' | grep -qxF "$entry"; then
		fail "did not expect ${zip_file} to contain ${entry}"
	else
		pass
	fi
}

zip_read() {
	local zip_file=$1 entry=$2
	unzip -p "$zip_file" "$entry" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Sandbox and library loading
# ---------------------------------------------------------------------------

mkdir -p "$SANDBOX"/{temp,build,sources,plugins/sources,plugins/hooks,module-template,extras}
mkdir -p "$SANDBOX"/hooks/{pre-build.d,post-patch.d,post-module.d}

cat >"$SANDBOX/module-template/customize.sh" <<'EOF'
#!/system/bin/sh
# test template
EOF
cat >"$SANDBOX/module-template/service.sh" <<'EOF'
#!/system/bin/sh
# test service
EOF
printf 'extra file\n' >"$SANDBOX/extras/extra.txt"

# Minimal source plugins with deterministic priorities.
write_source_plugin() {
	local file=$1 name=$2 priority=$3 alias=${4-}
	cat >"$file" <<EOF
SOURCE_NAME=${name}
SOURCE_PRIORITY=${priority}
SOURCE_ALIAS_LIST="${alias}"
source_${name}_resp() { return 0; }
source_${name}_pkg_name() { printf 'com.example.${name}'; }
source_${name}_versions() { printf '1.0.0\n1.1.0\n'; }
source_${name}_download() { return 0; }
EOF
}

write_source_plugin "$SANDBOX/plugins/sources/10-alpha.sh" alpha 30 ""
write_source_plugin "$SANDBOX/plugins/sources/20-beta.sh" beta 10 "b"
write_source_plugin "$SANDBOX/plugins/sources/30-gamma.sh" gamma 20 ""
write_source_plugin "$SANDBOX/plugins/sources/40-zeta.sh" zeta 40 ""

export MB_ROOT="$SANDBOX"
export CWD="$SANDBOX"
export TEMP_DIR="temp"
export BUILD_DIR="build"
export BUILD_LOG="build.md"
export BIN_DIR="${PROJECT_ROOT}/bin"
export SOURCES_DIR="sources"
export PLUGIN_DIR="plugins"
export HOOKS_DIR="hooks"
export MODULE_TEMPLATE_DIR="module-template"
export MB_VERBOSE=false
export NEXT_VER_CODE=42
export GITHUB_REPOSITORY="NullDonut/module-builder"
export ENABLE_MODULE_UPDATE=true
export HOOKS_ENABLED=true
export DEF_PATCHES_SRC="Owner/patches"
export DEF_PATCHES_VER="latest"
export DEF_CLI_SRC="Owner/cli"
export DEF_CLI_VER="latest"
export DEF_RV_BRAND="Morphe"

cd "$SANDBOX" || exit 1

# shellcheck source=lib/core.sh
source "${PROJECT_ROOT}/lib/core.sh"
# shellcheck source=lib/config.sh
source "${PROJECT_ROOT}/lib/config.sh"
# shellcheck source=lib/net.sh
source "${PROJECT_ROOT}/lib/net.sh"
# shellcheck source=lib/sources.sh
source "${PROJECT_ROOT}/lib/sources.sh"
# shellcheck source=lib/hooks.sh
source "${PROJECT_ROOT}/lib/hooks.sh"
# shellcheck source=lib/module.sh
source "${PROJECT_ROOT}/lib/module.sh"
# shellcheck source=lib/apk.sh
source "${PROJECT_ROOT}/lib/apk.sh"
# shellcheck source=lib/update.sh
source "${PROJECT_ROOT}/lib/update.sh"

detect_tools

testcase "detect_tools resolves the x86_64 bundled TOML parser"
x64_toml=$( (MACHINE_ARCH=x86_64; BIN_DIR="${PROJECT_ROOT}/bin"; detect_tools >/dev/null; printf '%s' "${TOML_BIN-}") )
assert_eq "${PROJECT_ROOT}/bin/toml/tq-x86_64" "$x64_toml"

testcase "detect_tools resolves the arm64 bundled TOML parser"
arm64_toml=$( (MACHINE_ARCH=aarch64; BIN_DIR="${PROJECT_ROOT}/bin"; detect_tools >/dev/null; printf '%s' "${TOML_BIN-}") )
assert_eq "${PROJECT_ROOT}/bin/toml/tq-arm64" "$arm64_toml"

# ---------------------------------------------------------------------------
# Config loading and inheritance
# ---------------------------------------------------------------------------

cat >"$SANDBOX/config-inherit.json" <<'EOF'
{
  "compression-level": 7,
  "module-author": "global-author",
  "Base": {
    "app-name": "Base App",
    "arch": "arm64-v8a",
    "module-description": "base description"
  },
  "Brand": {
    "preset": true,
    "rv-brand": "Morphe",
    "patcher-args": "-e 'Custom branding'"
  },
  "Derived": {
    "inherits": "Base Brand",
    "app-name": "Derived App",
    "module-author": "derived-author"
  },
  "Other": {
    "extends": "Base",
    "app-name": "Other App"
  }
}
EOF

testcase "config loads JSON"
if config_load "$SANDBOX/config-inherit.json"; then pass; else fail "config_load failed"; fi

testcase "config discovers all object tables"
assert_eq "Base Brand Derived Other" "$(printf '%s\n' "${CFG_TABLES[@]}" | sort | paste -sd ' ' -)"

testcase "main keys are separated from app tables"
assert_eq "global-author" "$(config_get "" module-author)"

testcase "preset is detected"
if config_is_preset Brand; then pass; else fail "Brand should be a preset"; fi
testcase "regular table is not a preset"
if config_is_preset Base; then fail "Base should not be a preset"; else pass; fi

testcase "table value overrides global default"
assert_eq "derived-author" "$(config_get_effective Derived module-author)"

testcase "single parent inheritance"
assert_eq "arm64-v8a" "$(config_get_effective Derived arch)"

testcase "multiple parent inheritance"
assert_eq "Morphe" "$(config_get_effective Derived rv-brand)"

testcase "child overrides inherited value"
assert_eq "Derived App" "$(config_get_effective Derived app-name)"

testcase "extends is an alias for inherits"
assert_eq "arm64-v8a" "$(config_get_effective Other arch)"

testcase "inherited nested value survives"
assert_eq "base description" "$(config_get_effective Derived module-description)"

testcase "missing value falls back to caller default"
assert_eq "fallback" "$(config_get_effective Other missing-key fallback)"

testcase "global compression-level is read"
assert_eq "7" "$(config_get_effective "" compression-level)"

testcase "config snapshot is prepared at load time"
if [ -n "${CFG_RESOLVED[Derived]+x}" ] && [ -n "${CFG_ANCESTORS[Derived]+x}" ]; then
	pass
else
	fail "expected resolved table and ancestor caches"
fi

testcase "ancestors include the table and both parents"
assert_eq "Base Brand Derived" "$(config_ancestors Derived | sort | paste -sd ' ' -)"

testcase "config_to_json keeps requested tables and main keys"
kept=$(config_to_json Derived)
assert_eq "1" "$(jq -r 'has("Derived") | if . then 1 else 0 end' <<<"$kept")"
assert_eq "0" "$(jq -r 'has("Other") | if . then 1 else 0 end' <<<"$kept")"
assert_eq "7" "$(jq -r '."compression-level"' <<<"$kept")"

cat >"$SANDBOX/config-cycle.json" <<'EOF'
{"A": {"inherits": "B"}, "B": {"inherits": "A"}}
EOF
testcase "inheritance cycles are rejected"
cycle_out=$( (config_load "$SANDBOX/config-cycle.json" && config_resolve_table A) 2>&1)
cycle_rc=$?
assert_eq "1" "$cycle_rc"
assert_contains "cycle" "$cycle_out"

cat >"$SANDBOX/config-invalid.json" <<'EOF'
{"Bad": {"build-mode": "nope"}}
EOF
testcase "invalid build-mode is rejected"
invalid_out=$( (config_load "$SANDBOX/config-invalid.json" && config_validate_table Bad) 2>&1)
invalid_rc=$?
assert_eq "1" "$invalid_rc"
assert_contains "build-mode" "$invalid_out"

testcase "TOML config loads and inherits"
cat >"$SANDBOX/config-mini.toml" <<'EOF'
compression-level = 5

[Preset]
preset = true
arch = "arm64-v8a"

[App]
inherits = "Preset"
app-name = "Toml App"
EOF
if [ -n "${TOML_BIN-}" ] && [ -x "$TOML_BIN" ]; then
	if config_load "$SANDBOX/config-mini.toml"; then
		assert_eq "Toml App" "$(config_get_effective App app-name)"
	else
		fail "config_load failed for TOML"
	fi
else
	skip "no TOML parser available"
fi

# ---------------------------------------------------------------------------
# Source registry
# ---------------------------------------------------------------------------

cat >"$SANDBOX/config-sources.json" <<'EOF'
{
  "AlphaApp": {
    "enabled": true,
    "alpha-dlurl": "https://example.test/alpha",
    "beta-dlurl": "https://example.test/beta"
  },
  "ExplicitApp": {
    "enabled": true,
    "download-sources": "b zeta",
    "zeta-dlurl": "https://example.test/zeta"
  },
  "BadSource": {
    "enabled": true,
    "download-sources": "nope"
  },
  "EmptyApp": {"enabled": true}
}
EOF

config_load "$SANDBOX/config-sources.json"
load_sources

testcase "sources are ordered by priority"
assert_eq "beta gamma alpha zeta" "${DEFAULT_SOURCE_LIST[*]}"

testcase "source_names_for only returns configured sources"
assert_eq "beta alpha" "$(source_names_for AlphaApp | paste -sd ' ' -)"

testcase "explicit download-sources controls order"
assert_eq "beta zeta" "$(source_names_for ExplicitApp | paste -sd ' ' -)"

testcase "source aliases resolve to canonical names"
assert_eq "beta" "$(source_canonical b)"

testcase "source_names_for skips apps with no URLs"
assert_eq "" "$(source_names_for EmptyApp)"

testcase "unknown source names are rejected"
unknown_out=$( (source_names_for BadSource) 2>&1)
unknown_rc=$?
assert_ne "0" "$unknown_rc"
assert_contains "Unknown download source" "$unknown_out"

testcase "source URL trailing slash is normalised"
assert_eq "https://example.test/beta" "$(source_url AlphaApp beta)"

testcase "source query resolves a package through ordered candidates"
assert_eq "com.example.beta" "$(source_query_resolve_pkg AlphaApp)"

testcase "source query returns the latest version from the first usable source"
assert_eq "beta"$'\t'"1.1.0" "$(source_query_latest AlphaApp)"

testcase "source query latest falls back when a source has no versions"
fallback_latest=$(
	config_load "$SANDBOX/config-sources.json"
	load_sources
	source_beta_versions() { return 1; }
	source_query_latest AlphaApp
)
assert_eq "alpha"$'\t'"1.1.0" "$fallback_latest"

testcase "source query falls back when a source cannot download"
fallback_out=$(
	config_load "$SANDBOX/config-sources.json"
	load_sources
	source_beta_download() { return 1; }
	source_alpha_download() { printf 'APK' >"$3"; }
	out="$SANDBOX/temp/fallback.apk"
	rm -f "$out"
	if source_query_download AlphaApp "1.0" "arm64-v8a" "$out" >/dev/null 2>&1; then
		cat "$out"
	fi
)
assert_eq "APK" "$fallback_out"

testcase "gplaydl source reads the latest Google Play version"
cat >"$SANDBOX/config-gplaydl.json" <<'EOF'
{"GplayApp": {"pkg-name": "com.example.gplay", "arch": "arm64-v8a", "gplaydl-api-key": "cfg-key"}}
EOF
cat >"$SANDBOX/gplaydl" <<'EOF'
#!/usr/bin/env bash
set -e
original_args=$*
if [ -n "${GPLAYDL_ARGS_LOG-}" ]; then
	printf '%s\n' "${original_args}" >>"$GPLAYDL_ARGS_LOG"
fi
if [ -n "${GPLAYDL_KEY_LOG-}" ]; then
	printf '%s\n' "${GPLAYDL_API_KEY-}" >>"$GPLAYDL_KEY_LOG"
fi
cmd=$1
shift
case "$cmd" in
info)
	printf '┏━━━━━┓\n┃ App ┃\n┡━━━━━┩\n│ Package │ %s │\n│ Version │ 9.9.9 (999) │\n└─────┘\n' "$1"
	;;
download)
	out="." pkg="" version=""
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--output | -o) out=$2; shift 2 ;;
		--version | -v) version=$2; shift 2 ;;
		--arch | -a | --dispenser | -d | --email | -e) shift 2 ;;
		--no-extras) shift ;;
		*) pkg=$1; shift ;;
		esac
	done
	mkdir -p "$out"
	printf 'APK' >"$out/${pkg}-${version}.apk"
	printf 'SPLIT' >"$out/${pkg}-${version}-config.arm64_v8a.apk"
	;;
*) exit 1 ;;
esac
EOF
chmod +x "$SANDBOX/gplaydl"
config_load "$SANDBOX/config-gplaydl.json"
gplaydl_latest=$( (
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	SOURCE_CONTEXT_TABLE=GplayApp
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_versions
) )
assert_eq "9.9.9" "$gplaydl_latest"

testcase "gplaydl forwards the linked API key to the CLI"
gplaydl_key="$SANDBOX/temp/gplaydl-key.log"
: >"$gplaydl_key"
config_load "$SANDBOX/config-gplaydl.json"
(
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	export GPLAYDL_KEY_LOG="$gplaydl_key"
	unset GPLAYDL_API_KEY
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	SOURCE_CONTEXT_TABLE=GplayApp
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_versions >/dev/null
)
assert_file_contains "$gplaydl_key" "cfg-key"

testcase "gplaydl forwards dispenser settings from the environment"
gplaydl_args="$SANDBOX/temp/gplaydl-dispenser-args.log"
: >"$gplaydl_args"
config_load "$SANDBOX/config-gplaydl.json"
(
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	export GPLAYDL_ARGS_LOG="$gplaydl_args"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	GPLAYDL_DISPENSER="https://dispenser.test"
	SOURCE_CONTEXT_TABLE=GplayApp
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_versions >/dev/null
)
assert_file_contains "$gplaydl_args" "--dispenser https://dispenser.test"

testcase "gplaydl environment settings override config values"
cat >"$SANDBOX/config-gplaydl-override.json" <<'EOF'
{"GplayApp": {"pkg-name": "com.example.gplay", "gplaydl-dispenser": "https://config.test", "gplaydl-email": "config@example.com"}}
EOF
gplaydl_args="$SANDBOX/temp/gplaydl-override-args.log"
: >"$gplaydl_args"
config_load "$SANDBOX/config-gplaydl-override.json"
(
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	export GPLAYDL_ARGS_LOG="$gplaydl_args"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	GPLAYDL_DISPENSER="https://env.test"
	GPLAYDL_EMAIL="env@example.com"
	SOURCE_CONTEXT_TABLE=GplayApp
	merge_splits() { :; }
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_versions >/dev/null
	source_gplaydl_download "com.example.gplay" "9.9.9" "$SANDBOX/temp/override.apk" "arm64-v8a" ""
)
assert_file_contains "$gplaydl_args" "--dispenser https://env.test"
assert_file_contains "$gplaydl_args" "--email env@example.com"
assert_file_not_contains "$gplaydl_args" "https://config.test"
assert_file_not_contains "$gplaydl_args" "config@example.com"

testcase "gplaydl is skipped without a linked key"
cat >"$SANDBOX/config-gplaydl-nokey.json" <<'EOF'
{"GplayApp": {"pkg-name": "com.example.gplay", "arch": "arm64-v8a"}}
EOF
mkdir -p "$SANDBOX/empty-home"
gplaydl_ready=$(
	config_load "$SANDBOX/config-gplaydl-nokey.json"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	unset GPLAYDL_API_KEY
	export HOME="$SANDBOX/empty-home"
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	source_gplaydl_locator GplayApp >/dev/null 2>&1 && printf yes || printf no
)
assert_eq "no" "$gplaydl_ready"

testcase "old goopdl source names map to gplaydl"
goopdl_alias=$(
	SOURCES_DIR="$PROJECT_ROOT/sources"
	PLUGIN_DIR="$SANDBOX/empty-plugins"
	load_sources
	source_canonical goopdl
)
assert_eq "gplaydl" "$goopdl_alias"

testcase "gplaydl source downloads into the requested APK path"
gplaydl_out="$SANDBOX/temp/gplaydl-output.apk"
rm -f "$gplaydl_out"
if (
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	GPLAYDL_API_KEY="cfg-key"
	SOURCE_CONTEXT_TABLE=GplayApp
	merge_splits() { unzip -p "$1" '*-999.apk' >"$2"; }
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_download "com.example.gplay" "9.9.9" "$gplaydl_out" "arm64-v8a" ""
); then
	assert_file_contains "$gplaydl_out" "APK"
else
	fail "gplaydl download failed"
fi

testcase "gplaydl keeps a split bundle for module stock"
assert_zip_contains "$gplaydl_out.apkm" "com.example.gplay-999.apk"
assert_zip_contains "$gplaydl_out.apkm" "com.example.gplay-999-config.arm64_v8a.apk"

testcase "gplaydl uses a pinned Play version code"
cat >"$SANDBOX/config-gplaydl-pinned.json" <<'EOF'
{"GplayApp": {"pkg-name": "com.example.gplay", "arch": "arm64-v8a", "gplaydl-api-key": "cfg-key", "version-code": 123456}}
EOF
gplaydl_args="$SANDBOX/temp/gplaydl-pinned-args.log"
: >"$gplaydl_args"
config_load "$SANDBOX/config-gplaydl-pinned.json"
pinned_ok=$(
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	export GPLAYDL_ARGS_LOG="$gplaydl_args"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	SOURCE_CONTEXT_TABLE=GplayApp
	merge_splits() { :; }
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_download "com.example.gplay" "1.2.3" "$SANDBOX/temp/pinned.apk" "arm64-v8a" "" && printf yes
)
assert_eq "yes" "$pinned_ok"
assert_file_contains "$gplaydl_args" "--version 123456"

testcase "gplaydl applies a version:code pin only to that version"
cat >"$SANDBOX/config-gplaydl-pair.json" <<'EOF'
{"GplayApp": {"pkg-name": "com.example.gplay", "arch": "arm64-v8a", "gplaydl-api-key": "cfg-key", "version-code": "9.9.9:555"}}
EOF
gplaydl_args="$SANDBOX/temp/gplaydl-pair-args.log"
: >"$gplaydl_args"
config_load "$SANDBOX/config-gplaydl-pair.json"
pair_ok=$(
	. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
	export GPLAYDL_ARGS_LOG="$gplaydl_args"
	GPLAYDL_BIN="$SANDBOX/gplaydl"
	SOURCE_CONTEXT_TABLE=GplayApp
	merge_splits() { :; }
	source_gplaydl_resp "com.example.gplay"
	source_gplaydl_download "com.example.gplay" "9.9.9" "$SANDBOX/temp/pair.apk" "arm64-v8a" "" && printf yes
)
assert_eq "yes" "$pair_ok"
assert_file_contains "$gplaydl_args" "--version 555"

testcase "gplaydl suggests version-code when Play serves another release"
config_load "$SANDBOX/config-gplaydl-nokey.json"
gplaydl_hint=$(
	(
		. "${PROJECT_ROOT}/sources/04-gplaydl.sh"
		GPLAYDL_BIN="$SANDBOX/gplaydl"
		GPLAYDL_API_KEY="cfg-key"
		SOURCE_CONTEXT_TABLE=GplayApp
		source_gplaydl_resp "com.example.gplay"
		source_gplaydl_download "com.example.gplay" "1.2.3" "$SANDBOX/temp/hint.apk" "arm64-v8a" ""
	) 2>&1 >/dev/null
)
assert_contains "version-code" "$gplaydl_hint"

testcase "merge_splits verifies the base APK before merging"
merge_result=$(
	cd "$SANDBOX" || exit 1
	mkdir -p "$TEMP_DIR" merge-bundle
	printf 'BASE' >merge-bundle/base.apk
	printf 'CONFIG' >merge-bundle/base-config.arm64_v8a.apk
	printf 'deadbeef com.example.base\n' >sig.txt
	: >"$TEMP_DIR/apkeditor.jar"
	seen=""
	check_sig() {
		seen=$2
		return 0
	}
	java_cmd() {
		local out="" bundle=""
		while [ "$#" -gt 0 ]; do
			case "$1" in
			-i) bundle=$2; shift 2 ;;
			-o) out=$2; shift 2 ;;
			*) shift ;;
			esac
		done
		cp "$bundle/base.apk" "$out"
	}
	apksigner_cmd() {
		local out="" input=""
		while [ "$#" -gt 0 ]; do
			case "$1" in
			--out) out=$2; shift 2 ;;
			*-unsigned) input=$1; shift ;;
			*) shift ;;
			esac
		done
		cp "$input" "$out"
	}
	merge_splits merge-bundle merge-output.apk com.example.base >/dev/null 2>&1
	printf '%s|%s|%s' "$seen" "$(cat merge-output.apk)" "$(cat merge-output.apk.sig-verified)"
	rm -f sig.txt
)
assert_eq "com.example.base|BASE|com.example.base" "$merge_result"

testcase "implicit sources resolve a locator from the app table"
mkdir -p "$SANDBOX/implicit-sources" "$SANDBOX/implicit-plugins/sources"
cat >"$SANDBOX/implicit-plugins/sources/10-delta.sh" <<'EOF'
SOURCE_NAME=delta
SOURCE_IMPLICIT=1
source_delta_locator() { config_get_effective "$1" pkg-name ""; }
source_delta_resp() { return 0; }
source_delta_pkg_name() { config_get_effective "$SOURCE_CONTEXT_TABLE" pkg-name ""; }
source_delta_versions() { printf '9.9.9\n'; }
source_delta_download() { return 0; }
EOF
implicit_pkg=$(
	config_load "$SANDBOX/config-gplaydl.json"
	SOURCES_DIR="$SANDBOX/implicit-sources"
	PLUGIN_DIR="$SANDBOX/implicit-plugins"
	load_sources
	source_query_resolve_pkg GplayApp
)
assert_eq "com.example.gplay" "$implicit_pkg"

testcase "direct source parses <package>-<version>-<arch>.apk"
direct_ok=$( ( . "${PROJECT_ROOT}/sources/10-direct.sh"
	source_direct_resp "https://example.test/com.example.app-1.2.3-all.apk" &&
		printf '%s|%s|%s' "$__SOURCE_DIRECT_PKG" "$__SOURCE_DIRECT_VERSION" "$__SOURCE_DIRECT_ARCH") )
assert_eq "com.example.app|1.2.3|all" "$direct_ok"

testcase "direct source accepts an arm64-v8a filename"
direct_arm=$( ( . "${PROJECT_ROOT}/sources/10-direct.sh"
	source_direct_resp "https://example.test/com.example.app-1.2.3-arm64-v8a.apk" &&
		printf '%s|%s' "$__SOURCE_DIRECT_PKG" "$__SOURCE_DIRECT_ARCH") )
assert_eq "com.example.app|arm64-v8a" "$direct_arm"

testcase "direct source rejects APKMirror-style filenames"
if ( . "${PROJECT_ROOT}/sources/10-direct.sh"
	source_direct_resp "https://example.test/com.google.android.youtube_21.23.492-1561177001_minAPI28.arm64-v8a.armeabi-v7a.x86.x86_64.nodpi._apkmirror.com.apk" ) 2>/dev/null; then
	fail "expected the APKMirror-style filename to be rejected"
else
	pass
fi

# ---------------------------------------------------------------------------
# Patches changelog links
# ---------------------------------------------------------------------------

testcase "patches changelog points at the release tag"
assert_eq "https://github.com/Owner/patches/releases/tag/v1.2.3" \
	"$(patches_changelog_url Owner/patches temp/patches-1.2.3.jar)"

testcase "patches changelog keeps pre-release suffixes"
assert_eq "https://github.com/Owner/patches/releases/tag/v1.3.0-dev.1" \
	"$(patches_changelog_url Owner/patches temp/morphe-rv/patches-1.3.0-dev.1.mpp)"

testcase "patches changelog rejects files without a patches version"
if patches_changelog_url Owner/patches temp/not-patches.jar >/dev/null 2>&1; then
	fail "expected a failure for a malformed patches filename"
else
	pass
fi

# ---------------------------------------------------------------------------
# Output names
# ---------------------------------------------------------------------------

testcase "output name placeholders are expanded"
MB_PKG_NAME="com.example.test"
assert_eq "my-app-my-app-morphe-v1.2.3-arm64-v8a-module-com.example.test" \
	"$(format_output_name '{table}-{app}-{brand}-v{version}-{arch}-{kind}-{pkg}' \
		'My App' 'My App' 'Morphe' '1.2.3' 'arm64-v8a' 'module')"

testcase "version placeholder strips a leading v"
assert_eq "app-v1.2.3" "$(format_output_name '{app}-v{version}' 'App' 'App' 'Morphe' 'v1.2.3' 'arm64-v8a' 'apk')"

testcase "app_name is an alias for app"
assert_eq "my-app" "$(format_output_name '{app_name}' 'My App' 'My App' 'Morphe' '1.0' 'arm64-v8a' 'apk')"

# ---------------------------------------------------------------------------
# Module packaging
# ---------------------------------------------------------------------------

cat >"$SANDBOX/config-module.json" <<'EOF'
{
  "enable-module-update": true,
  "hooks-enabled": true,
  "Base": {"preset": true, "arch": "arm64-v8a"},
  "TestApp": {
    "inherits": "Base",
    "app-name": "Test App",
    "build-mode": "both",
    "module-name": "Test Module",
    "module-id": "com.example.test",
    "module-description": "A test module",
    "extra-module-files": "extras"
  },
  "DefaultApp": {
    "app-name": "Default App"
  }
}
EOF

config_load "$SANDBOX/config-module.json"
load_sources

printf 'PK' >"$SANDBOX/temp/stock.apk"
printf 'PA' >"$SANDBOX/temp/patched.apk"
printf 'JAR' >"$SANDBOX/temp/patches-1.2.3.jar"
printf 'CLI' >"$SANDBOX/temp/cli.jar"

cat >"$SANDBOX/hooks/post-module.d/10-record.sh" <<EOF
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s\n' "\$MB_TABLE" "\$MB_MODULE_ID" "\$MB_ARCH" "\$MB_VERSION" "\$MB_MODULE_ZIP" >"${SANDBOX}/hook.log"
EOF

testcase "hooks default to enabled when HOOKS_ENABLED is unset"
hooks_out=$( (unset HOOKS_ENABLED; run_hooks post-patch TestApp "Test App" com.example.test \
	1.0.0 arm64-v8a apk "" "" "" "" "" "" "" "") 2>&1)
hooks_rc=$?
assert_eq "0" "$hooks_rc"

testcase "default module id uses the author suffix"
assert_eq "defaultapp-shivanshbansal" "$(module_id_base DefaultApp)"
testcase "module id gets an arch suffix"
assert_eq "defaultapp-shivanshbansal-arm64" "$(module_id_for DefaultApp arm64-v8a)"

testcase "module packaging succeeds"
package_out=$(package_module TestApp "Test App" com.example.test 1.0.0 arm64-v8a \
	temp/stock.apk temp/patched.apk Morphe temp/patches-1.2.3.jar \
	temp/cli.jar "" merged '{app}-{brand}-module-v{version}-{arch}.zip')
package_rc=$?
module_zip=$(printf '%s\n' "$package_out" | tail -1)
assert_eq "0" "$package_rc"
if [ -f "$module_zip" ]; then pass; else fail "module zip not found: ${module_zip}"; fi

testcase "module zip contains the expected files"
assert_zip_contains "$module_zip" "base.apk"
assert_zip_contains "$module_zip" "stock/base.apk"
assert_zip_contains "$module_zip" "extra.txt"
assert_zip_contains "$module_zip" "customize.sh"
assert_zip_contains "$module_zip" "service.sh"

testcase "module.prop has the expected metadata"
module_prop=$(zip_read "$module_zip" module.prop)
assert_contains "id=com.example.test-arm64" "$module_prop"
assert_contains "name=Test Module" "$module_prop"
assert_contains "version=1.0.0 (patches 1.2.3)" "$module_prop"
assert_contains "versionCode=42" "$module_prop"
assert_contains "author=shivanshbansal" "$module_prop"
assert_contains "description=A test module" "$module_prop"
assert_contains "updateJson=https://raw.githubusercontent.com/NullDonut/module-builder/update/testapp-arm64-update.json" "$module_prop"

testcase "module config has the expected values"
module_config=$(zip_read "$module_zip" config)
assert_contains "PKG_NAME='com.example.test'" "$module_config"
assert_contains "MODULE_ARCH='arm64'" "$module_config"
assert_contains "MODULE_ID='com.example.test-arm64'" "$module_config"

testcase "module patches version strips .mpp assets"
assert_eq "1.49.0-dev.5" "$(module_patches_version temp/patches-1.49.0-dev.5.mpp)"

testcase "module patches version strips .apk assets"
assert_eq "2.0.0" "$(module_patches_version temp/patches-2.0.0.apk)"

testcase "post-module hook receives module metadata"
assert_file_contains "$SANDBOX/hook.log" "TestApp|com.example.test-arm64|arm64-v8a|1.0.0|${module_zip}"

testcase "include-stock=disable omits the stock APK"
unset ENABLE_MODULE_UPDATE
package_out2=$(package_module TestApp "Test App" com.example.test 1.0.0 arm64-v8a \
	temp/stock.apk temp/patched.apk Morphe temp/patches-1.2.3.jar \
	temp/cli.jar "" disable '{table}-nostock-{arch}.zip')
module_zip2=$(printf '%s\n' "$package_out2" | tail -1)
assert_zip_contains "$module_zip2" "base.apk"
assert_zip_missing "$module_zip2" "stock/base.apk"

testcase "include-stock=split restores base.apk from a non-standard bundle"
rm -rf "$SANDBOX/temp/split-src" "$SANDBOX/temp/split-stock.apk.apkm"
mkdir -p "$SANDBOX/temp/split-src"
printf 'BASE' >"$SANDBOX/temp/split-src/com.example.test-42.apk"
printf 'CONFIG' >"$SANDBOX/temp/split-src/com.example.test-42-config.arm64_v8a.apk"
(
	cd "$SANDBOX/temp/split-src" || exit 1
	zip -q ../split-stock.apk.apkm ./*.apk
)
package_out3=$(package_module TestApp "Test App" com.example.test 1.0.0 arm64-v8a \
	temp/split-stock.apk temp/patched.apk Morphe temp/patches-1.2.3.jar \
	temp/cli.jar "" split '{table}-split-{arch}.zip')
module_zip3=$(printf '%s\n' "$package_out3" | tail -1)
assert_zip_contains "$module_zip3" "stock/base.apk"

testcase "module update is disabled when the global flag is unset"
module_prop2=$(zip_read "$module_zip2" module.prop)
assert_not_contains "updateJson=" "$module_prop2"

testcase "extra-module-files paths must exist"
cat >"$SANDBOX/config-bad-extra.json" <<'EOF'
{"Broken": {"app-name": "Broken", "extra-module-files": "does-not-exist"}}
EOF
config_load "$SANDBOX/config-bad-extra.json"
bad_extra_out=$(package_module Broken "Broken" com.example.broken 1.0.0 arm64-v8a \
	temp/stock.apk temp/patched.apk Morphe temp/patches-1.2.3.jar \
	temp/cli.jar "" disable '{table}.zip' 2>&1)
assert_ne "0" "$?"

testcase "build_variant does not mangle output names when global formats are set"
variant_output=$(
	(
		cd "$SANDBOX" || exit 1
		config_load "$SANDBOX/config-module.json"
		load_sources
		BUILD_DIR="build-variant-test"
		TEMP_DIR="temp-variant-test"
		BUILD_LOG="build-variant-test.md"
		APK_NAME_FORMAT='{app}-{brand}-v{version}-{arch}.apk'
		MODULE_NAME_FORMAT='{app}-{brand}-module-v{version}-{arch}.zip'
		mkdir -p "$TEMP_DIR" "$BUILD_DIR"
		printf 'JAR' >"$TEMP_DIR/patches-1.2.3.jar"
		printf 'CLI' >"$TEMP_DIR/cli.jar"
		get_prebuilts() { printf '%s\n%s\n' "$TEMP_DIR/patches-1.2.3.jar" "$TEMP_DIR/cli.jar"; }
		resolve_pkg_name() { printf 'com.example.test'; }
		patches_list() { printf 'Name: Custom branding\n'; }
		get_patch_last_supported_ver() { printf '1.0.0'; }
		download_stock_apk() { printf 'PK' >"$4"; }
		check_sig() { return 0; }
		patch_apk() { printf 'PA' >"$2"; }
		run_hooks() { :; }
		log() { :; }
		declare -A spec=([table]=TestApp [arch]=arm64-v8a [label]=TestApp)
		build_variant "$(declare -p spec)" >/dev/null 2>&1
		ls -1 "$BUILD_DIR" 2>/dev/null
	) 2>/dev/null
)
assert_contains "test-app-morphe-module-v1.0.0-arm64-v8a.zip" "$variant_output"
assert_contains "test-app-morphe-v1.0.0-arm64-v8a.apk" "$variant_output"

# ---------------------------------------------------------------------------
# config_update (mocked GitHub API)
# ---------------------------------------------------------------------------

gh_req() {
	local url=$1
	case "$url" in
	"https://api.github.com/repos/Owner/patches/releases")
		printf '%s' '[{"tag_name":"v1.2.2"},{"tag_name":"v1.2.3"}]'
		;;
	"https://api.github.com/repos/Owner/patches/releases/latest")
		printf '%s' '{"tag_name":"v1.2.3","assets":[{"name":"patches-1.2.3.jar.asc"},{"name":"patches-1.2.3.jar"},{"name":"patches-1.2.3.json"}]}'
		;;
	"https://api.github.com/repos/Owner/patches/releases/tags/v1.2.3")
		printf '%s' '{"tag_name":"v1.2.3","assets":[{"name":"patches-1.2.3.jar"}]}'
		;;
	"https://api.github.com/repos/Owner/patches2/releases/latest")
		printf '%s' '{"tag_name":"v2.0.0","assets":[{"name":"patches-2.0.0.jar"}]}'
		;;
	"https://api.github.com/repos/Owner/cli/releases/latest")
		printf '%s' '{"tag_name":"v9.9.9","assets":[{"name":"morphe-desktop-9.9.9-all.jar"},{"name":"morphe-desktop-9.9.9-all.jar.asc"}]}'
		;;
	"https://api.github.com/repos/Owner/multi/releases/latest")
		printf '%s' '{"tag_name":"v1.3.0","assets":[{"name":"patches-1.3.0-dev.1.jar"},{"name":"patches-1.3.0.jar"},{"name":"patches-1.3.0.jar.asc"}]}'
		;;
	*)
		return 1
		;;
	esac
}

clear_update_cache() { __UPDATE_ASSET_CACHE=(); }

testcase "release asset is normalised for patches"
clear_update_cache
assert_eq "patches-1.2.3.jar" "$(release_asset_name patches Owner/patches latest)"

testcase "release asset keeps the CLI asset name"
clear_update_cache
assert_eq "morphe-desktop-9.9.9-all.jar" "$(release_asset_name cli Owner/cli latest)"

testcase "dev patches resolve to the highest tag"
clear_update_cache
assert_eq "patches-1.2.3.jar" "$(release_asset_name patches Owner/patches dev)"

testcase "non-dev asset is preferred over a dev asset"
clear_update_cache
assert_eq "patches-1.3.0.jar" "$(release_asset_name patches Owner/multi latest)"

testcase "unknown releases fail cleanly"
clear_update_cache
if release_asset_name patches Owner/unknown latest >/dev/null 2>&1; then
	fail "expected failure for an unknown release"
else
	pass
fi

cat >"$SANDBOX/config-update.json" <<'EOF'
{
  "patches-source": "Owner/patches",
  "cli-source": "Owner/cli",
  "BasePreset": {"preset": true, "arch": "arm64-v8a"},
  "AppOne": {"inherits": "BasePreset", "enabled": true},
  "AppTwo": {"enabled": true, "patches-source": "Owner/patches2"},
  "DisabledApp": {"enabled": false}
}
EOF

config_load "$SANDBOX/config-update.json"

testcase "config_update prints nothing when everything is current"
cat >"$SANDBOX/build-current.md" <<'EOF'
Patches: Owner/patches/patches-1.2.3.jar
Patches: Owner/patches2/patches-2.0.0.jar
CLI: Owner/cli/morphe-desktop-9.9.9-all.jar
EOF
BUILD_LOG="$SANDBOX/build-current.md"
clear_update_cache
update_out=$(config_update)
assert_eq "" "$update_out"

testcase "config_update reports only changed apps"
cat >"$SANDBOX/build-partial.md" <<'EOF'
Patches: Owner/patches/patches-1.2.3.jar
CLI: Owner/cli/morphe-desktop-9.9.9-all.jar
EOF
BUILD_LOG="$SANDBOX/build-partial.md"
clear_update_cache
update_out=$(config_update)
assert_eq "AppTwo" "$(jq -r '[keys[] | select(. == "AppTwo" or . == "AppOne" or . == "BasePreset" or . == "DisabledApp")] | sort | join(" ")' <<<"$update_out")"

testcase "config_update includes inherited presets"
cat >"$SANDBOX/build-empty.md" <<'EOF'
EOF
BUILD_LOG="$SANDBOX/build-empty.md"
clear_update_cache
update_out=$(config_update)
assert_eq "AppOne AppTwo BasePreset" "$(jq -r '[keys[] | select(. == "AppOne" or . == "AppTwo" or . == "BasePreset" or . == "DisabledApp")] | sort | join(" ")' <<<"$update_out")"

testcase "a changed CLI alone does not trigger an update"
cat >"$SANDBOX/build-cli.md" <<'EOF'
Patches: Owner/patches/patches-1.2.3.jar
Patches: Owner/patches2/patches-2.0.0.jar
CLI: Owner/cli/morphe-desktop-9.9.8-all.jar
EOF
BUILD_LOG="$SANDBOX/build-cli.md"
clear_update_cache
update_out=$(config_update)
assert_eq "" "$update_out"

testcase "config_update fails when the build log is missing"
BUILD_LOG="$SANDBOX/no-such-build.md"
clear_update_cache
missing_out=$(config_update 2>&1)
assert_ne "0" "$?"
assert_contains "build.md is not available" "$missing_out"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if ((FAIL > 0)); then
	exit 1
fi
exit 0
