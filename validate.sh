#!/usr/bin/env bash
# Run the full CI gate locally: the same checks as the validate job in
# .github/workflows/deploy.yml, except that coverage (which enforces the
# thresholds in vite.config.js) runs last because it is by far the slowest. A
# green run here is exactly what CI checks on push/PR, so use it as the pre-push
# gate.
#
# Usage: ./validate.sh [--clean]
#   --clean   reinstall dependencies with `npm ci` first, matching CI's clean
#             install. Omit it to reuse the existing node_modules (faster); pass
#             it when package-lock.json changed or a dependency issue is suspected.
set -euo pipefail

cd "$(dirname "$0")"

do_clean=0
case "${1:-}" in
"") ;;
--clean) do_clean=1 ;;
*)
	echo "usage: ./validate.sh [--clean]" >&2
	exit 2
	;;
esac

# Versions pinned in .tool-versions. Asserted here (only when the tool is
# present) so a drifted local tool is caught before it surfaces as a mystery
# failure in CI. .tool-versions is the single source of truth; read each pin
# through one helper that matches the whole tool name (so "php" can't match
# "php-cs-fixer") rather than a prefix regex.
tool_version() { awk -v tool="$1" '$1 == tool {print $2}' .tool-versions; }
ci_node_version="$(tool_version nodejs)"
ci_php_version="$(tool_version php)"
SHELLCHECK_VERSION="$(tool_version shellcheck)"
SHFMT_VERSION="$(tool_version shfmt)"
PHPCSFIXER_VERSION="$(tool_version php-cs-fixer)"
PHPUNIT_VERSION="$(tool_version phpunit)"
ACTIONLINT_VERSION="$(tool_version actionlint)"

have() { command -v "$1" >/dev/null 2>&1; }
skip() { echo "note: $1 not installed - skipping $2 (CI enforces it)." >&2; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }

# vnu ships as an npm devDependency (package `vnu-jar`), so package-lock.json
# pins the exact jar - no rolling `latest` download that can change the
# validator under us between two runs on identical code. It still needs a JVM,
# which npm can't provide: prefer one on PATH, else JAVA_HOME (Homebrew's
# openjdk is keg-only, so it usually isn't on PATH). The package's postinstall
# would fetch its own Temurin; npm's allow-scripts gate denies it by default and
# it must stay denied - that download sits outside the lockfile's integrity
# checks, and CI (setup-java) and local (brew install openjdk) both supply a JVM.
#
# Probe each candidate by RUNNING it rather than trusting `command -v`: macOS
# ships a /usr/bin/java stub that is always on PATH and exits 1 with "Unable to
# locate a Java Runtime" when no JDK is installed, so a presence check would
# select it and fail the vnu step instead of falling through to JAVA_HOME.
VNU_JAR="node_modules/vnu-jar/build/dist/vnu.jar"
java_bin=""
for candidate in java "${JAVA_HOME:-}/bin/java"; do
	if "$candidate" -version >/dev/null 2>&1; then
		java_bin="$candidate"
		break
	fi
done

# Assert a tool reports the pinned version. Pull the dotted version token out of
# the --version line (so a leading "v" or trailing extra output doesn't matter)
# and require it to equal the pin exactly. A substring test would wrongly accept
# a superstring - e.g. shfmt 3.13.10 contains the pinned 3.13.1. Only called
# inside the command -v guards below, so an absent tool still skips gracefully
# rather than failing the version check.
require_version() {
	local name="$1" want="$2" got="$3" found=""
	[[ "$got" =~ ([0-9]+(\.[0-9]+)+) ]] && found="${BASH_REMATCH[1]}"
	if [[ "$found" != "$want" ]]; then
		echo "  $name version mismatch: want $want, got: $got" >&2
		echo "  install the pinned version (see .tool-versions) so local matches CI" >&2
		exit 1
	fi
}

# ─── Pinned tools ───────────────────────────────────────────────────────────
# CI never takes these from a package manager: it downloads the exact pinned
# release on every run. Mirror that locally into .tools/ (gitignored, cached per
# version) so a routine `brew upgrade` can't drift a tool out from under its pin
# - the pins belong to the project, not to the machine. Falls back to the PATH
# copy, still version-asserted, when the download is unavailable, so an offline
# machine degrades to the old behaviour instead of blocking. Bounded and
# fail-fast: a stalled release host costs seconds and a fallback, not the run.
TOOLS_DIR=.tools

# pinned_fetch <dest> <url> [tar-member]. With a member the asset is a .tar.gz
# and that entry is extracted; without one it is the executable itself.
pinned_fetch() {
	local dest="$1" url="$2" member="${3:-}" tmp
	[[ -x "$dest" ]] && return 0
	have curl || return 1
	tmp="$(mktemp -d)" || return 1
	if ! curl -sSfL --retry 2 --retry-delay 1 --retry-all-errors --max-time 60 "$url" -o "$tmp/dl"; then
		rm -rf "$tmp"
		return 1
	fi
	if [[ -n "$member" ]]; then
		# `xf` without a compression flag, so one helper covers both the .tar.gz
		# assets and shellcheck's .tar.xz; both bsdtar (macOS) and GNU tar sniff
		# the format from the file.
		if ! tar xf "$tmp/dl" -C "$tmp" "$member"; then
			rm -rf "$tmp"
			return 1
		fi
		mv "$tmp/$member" "$tmp/dl"
	fi
	# The install status has to outlive the cleanup: ending on `rm -rf` would
	# return rm's status, reporting a failed mkdir/chmod/mv as a success. Each
	# call site is an `if` condition, so set -e is suppressed too — the
	# version-asserted PATH fallback would be skipped and the run would die later
	# invoking a binary that was never installed.
	local status=0
	mkdir -p "$TOOLS_DIR" && chmod +x "$tmp/dl" && mv "$tmp/dl" "$dest" || status=1
	rm -rf "$tmp"
	return "$status"
}

# Release-asset naming for this machine. The phars are platform-independent; the
# binaries are not, and the two projects disagree on how to spell a CPU: the Go
# tools use Go's own GOARCH (amd64/arm64), shellcheck uses the uname spelling
# (x86_64/aarch64). An unrecognised CPU leaves both slugs empty, the URL 404s,
# and the PATH fallback takes over.
tools_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
x86_64) tools_cpu=amd64 tools_arch=x86_64 ;;
arm64 | aarch64) tools_cpu=arm64 tools_arch=aarch64 ;;
*) tools_cpu="" tools_arch="" ;;
esac

# Resolve each pinned tool to a command array: the cached pinned copy when we can
# get it, else the PATH copy, else empty so the stage skips as it always has.
shellcheck_cmd=()
if pinned_fetch "$TOOLS_DIR/shellcheck-$SHELLCHECK_VERSION" \
	"https://github.com/koalaman/shellcheck/releases/download/v$SHELLCHECK_VERSION/shellcheck-v$SHELLCHECK_VERSION.${tools_os}.${tools_arch}.tar.xz" \
	"shellcheck-v$SHELLCHECK_VERSION/shellcheck"; then
	shellcheck_cmd=("$TOOLS_DIR/shellcheck-$SHELLCHECK_VERSION")
elif have shellcheck; then
	require_version shellcheck "$SHELLCHECK_VERSION" "$(shellcheck --version | grep -i '^version:')"
	shellcheck_cmd=(shellcheck)
fi

shfmt_cmd=()
if pinned_fetch "$TOOLS_DIR/shfmt-$SHFMT_VERSION" \
	"https://github.com/mvdan/sh/releases/download/v$SHFMT_VERSION/shfmt_v${SHFMT_VERSION}_${tools_os}_${tools_cpu}"; then
	shfmt_cmd=("$TOOLS_DIR/shfmt-$SHFMT_VERSION")
elif have shfmt; then
	require_version shfmt "$SHFMT_VERSION" "$(shfmt --version)"
	shfmt_cmd=(shfmt)
fi

actionlint_cmd=()
if pinned_fetch "$TOOLS_DIR/actionlint-$ACTIONLINT_VERSION" \
	"https://github.com/rhysd/actionlint/releases/download/v$ACTIONLINT_VERSION/actionlint_${ACTIONLINT_VERSION}_${tools_os}_${tools_cpu}.tar.gz" actionlint; then
	actionlint_cmd=("$TOOLS_DIR/actionlint-$ACTIONLINT_VERSION")
elif have actionlint; then
	require_version actionlint "$ACTIONLINT_VERSION" "$(actionlint --version | head -1)"
	actionlint_cmd=(actionlint)
fi

# The phars are run as `php <phar>`, exactly as CI invokes them - a shell wrapper
# on PATH breaks php-cs-fixer's parallel runner, which re-execs itself and cannot
# resolve its own path through the wrapper.
phpcsfixer_cmd=()
if have php && pinned_fetch "$TOOLS_DIR/php-cs-fixer-$PHPCSFIXER_VERSION.phar" \
	"https://github.com/PHP-CS-Fixer/PHP-CS-Fixer/releases/download/v$PHPCSFIXER_VERSION/php-cs-fixer.phar"; then
	phpcsfixer_cmd=(php "$TOOLS_DIR/php-cs-fixer-$PHPCSFIXER_VERSION.phar")
elif have php-cs-fixer; then
	require_version php-cs-fixer "$PHPCSFIXER_VERSION" "$(php-cs-fixer --version)"
	phpcsfixer_cmd=(php-cs-fixer)
fi

phpunit_cmd=()
if have php && pinned_fetch "$TOOLS_DIR/phpunit-$PHPUNIT_VERSION.phar" \
	"https://phar.phpunit.de/phpunit-$PHPUNIT_VERSION.phar"; then
	phpunit_cmd=(php "$TOOLS_DIR/phpunit-$PHPUNIT_VERSION.phar")
elif have phpunit; then
	require_version phpunit "$PHPUNIT_VERSION" "$(phpunit --version | head -1)"
	phpunit_cmd=(phpunit)
fi

# CI pins Node through this same file, so a local mismatch means the JS stages
# below prove nothing about CI. The pin names an exact release, which is what
# setup-node then installs - a bare major would let CI silently follow whatever
# the newest 26.x happened to be that week, so "the same Node as CI" would be a
# different engine from one run to the next.
#
# Two bars, because Node is the one pin validate.sh cannot fetch for you (every
# other pinned tool lands in .tools/ on its own; a Node engine has to be
# installed). A different MAJOR blocks: the JS stages would prove nothing about
# CI. A minor or patch difference warns: worth fixing so local matches CI
# exactly, not worth refusing to run over. `mise install node` applies the pin
# (see .mise.toml for why mise supplies node here but not php or the phars).
local_node_version="$(node -v | sed 's/^v//')"
ci_node_major="${ci_node_version%%.*}"
local_node_major="${local_node_version%%.*}"
if [[ "$local_node_major" != "$ci_node_major" ]]; then
	echo "  Node version mismatch: want v$ci_node_version, got: $(node -v)" >&2
	echo "  install the pinned version (see .tool-versions) so local matches CI" >&2
	exit 1
elif [[ "$local_node_version" != "$ci_node_version" ]]; then
	echo "note: Node v$local_node_version is not the pinned v$ci_node_version" \
		"(same major, so the gate still runs; \`mise install node\` applies the pin)." >&2
fi

# PHP is the one runtime that also serves production, so the pin tracks the live
# server (8.4 is the latest it supports) and both CI and this script must agree
# with it - a syntax check or a test suite passing on a newer PHP says nothing
# about the engine the API actually runs on. Compare major.minor: the patch
# release is whatever the local package manager and setup-php each resolve to.
# Guarded like the PHP stages below, so a machine without PHP still skips them
# rather than failing on a version it was never going to run.
if have php; then
	local_php_version="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')"
	if [[ "$local_php_version" != "$ci_php_version" ]]; then
		echo "  PHP version mismatch: want $ci_php_version, got: $local_php_version" >&2
		echo "  install the pinned version (see .tool-versions) so local matches CI" >&2
		exit 1
	fi
fi

if [[ "$do_clean" -eq 1 ]]; then
	step "Install (npm ci)"
	npm ci
fi

# Shell scripts: shellcheck for correctness, shfmt (defaults) for formatting.
# Each is resolved and skipped on its own: they are separate tools, and gating
# one on the other meant a machine missing shellcheck also skipped the pinned
# shfmt it had already downloaded. Skipped with a notice so validate.sh stays
# runnable everywhere; CI always enforces both. When present, either tool's
# findings fail the run via set -e.
sh_files=()
while IFS= read -r file; do
	sh_files+=("$file")
done < <(git ls-files '*.sh')

if [[ ${#shellcheck_cmd[@]} -gt 0 ]]; then
	step "Shell scripts (shellcheck)"
	"${shellcheck_cmd[@]}" "${sh_files[@]}"
else
	skip shellcheck "shellcheck"
fi

if [[ ${#shfmt_cmd[@]} -gt 0 ]]; then
	step "Shell scripts (shfmt)"
	"${shfmt_cmd[@]}" -d "${sh_files[@]}"
else
	skip shfmt "shfmt formatting check"
fi

# PHP: syntax check the share API + OG renderer (and the config template). Guarded
# like the shell checks; CI always runs it.
if have php; then
	step "PHP syntax (php -l)"
	while IFS= read -r f; do php -l "$f"; done < <(git ls-files '*.php' '*.php.example')
else
	skip php "PHP checks"
fi

if [[ ${#phpcsfixer_cmd[@]} -gt 0 ]]; then
	step "PHP format (php-cs-fixer)"
	"${phpcsfixer_cmd[@]}" fix --dry-run --config .php-cs-fixer.dist.php
else
	skip php-cs-fixer "php-cs-fixer"
fi

if [[ ${#phpunit_cmd[@]} -gt 0 ]]; then
	step "PHP tests (phpunit)"
	"${phpunit_cmd[@]}"
else
	skip phpunit "phpunit"
fi

if [[ ${#actionlint_cmd[@]} -gt 0 ]]; then
	step "Workflows (actionlint)"
	"${actionlint_cmd[@]}"
else
	skip actionlint "actionlint"
fi

step "Lint"
npm run lint

step "Format (Prettier)"
npm run format:check

step "CSS (stylelint)"
npm run lint:css

step "Markdown (markdownlint)"
npm run lint:md

step "SVG (svgo)"
# Run svgo into a temp file so a svgo crash (bad fetch, config error) is
# distinguished from a genuinely unoptimised SVG, instead of pipefail turning
# both into the same misleading "not optimised" message. Discover every tracked
# SVG (git ls-files), like the shell-script lint above, so a newly added SVG is
# optimisation-checked too instead of silently skipped.
svgo_out="$(mktemp)"
trap 'rm -f "$svgo_out"' EXIT
svg_files=()
while IFS= read -r file; do
	svg_files+=("$file")
done < <(git ls-files '*.svg')
for f in "${svg_files[@]}"; do
	if ! npx svgo -i "$f" -o "$svgo_out" >/dev/null; then
		echo "  svgo failed to process $f"
		exit 1
	fi
	if ! diff -q "$svgo_out" "$f" >/dev/null; then
		echo "  $f is not optimised; run: npx svgo $f"
		exit 1
	fi
done

# The mirrored tools/shared/ bundle is stdlib-only (node:test + node:assert), so
# vitest cannot collect it — it reports "No test suite found" and fails the file
# while Node's runner executes the assertions unseen. vite.config.js excludes it
# from the vitest include; this is where those tests actually run.
step "Shared bundle tests"
npm run test:shared

step "Build"
npm run build

# Verify the CSP hash for the inline anti-flash theme script still matches the
# built script's bytes — runs against dist/ so it checks exactly what ships.
step "CSP guard"
npm run check:csp

step "OG image guard"
npm run check:og

# Verify every local asset the built markup, stylesheets and manifest reference
# actually exists. Runs against dist/ like the CSP guard, because Vite rewrites
# the source URLs (the font preload and the module script become hashed emits)
# and injects the stylesheet link, while the public/ references it does NOT
# rewrite are exactly the unchecked ones.
step "Asset reference guard"
npm run check:asset-refs

# Verify deploy.sh's API_ASSETS still covers every tracked api/ file and every
# require the shipped PHP makes. Runs after the build, because the array names
# api/current_layouts.json, which the build generates.
step "Deploy set guard"
npm run check:deploy-assets

# Verify tools/shared/ still matches its manifest, so a shared parser cannot be
# edited here without consciously re-hashing — and so being told to mirror the
# change into acurioustale/acurioustale-de. The cross-repo half is the weekly,
# non-gating shared-sync workflow.
step "Shared bundle guard"
npm run check:shared

# Validate the freshly built sitemap is well-formed XML — the surest guard against
# a templating bug in prerenderSpecs (e.g. an unescaped character in a URL). Plain
# --noout is well-formedness only (no network). xmllint comes from libxml2-utils:
# bundled on macOS, but NOT on the CI runner image (the workflow apt-installs it
# there). Guarded like the other non-npm CLIs above: skipped with a notice when
# absent so validate.sh stays runnable everywhere; CI always enforces it.
if have xmllint; then
	step "Sitemap (xmllint)"
	xmllint --noout dist/sitemap.xml
else
	skip xmllint "sitemap check"
fi

# Validate the built markup with the Nu Html Checker. Runs against dist/ so it
# checks exactly what ships — the entry page plus every prerendered spec landing
# page, and the SVG favicon — catching a markup or prerender-template bug before
# deploy. The jar comes from the lockfile (see the VNU_JAR probe above), so this
# is the same validator CI runs; only the JVM has to be present locally. Two
# benign infos are filtered: the void-element trailing slash (Vite/Prettier house
# style) and the CSP meta check (a file:// false positive where script-src 'self'
# plus the inline-script hashes can't resolve without an origin; served over https
# the policy allows them, verified in-browser). The generated Tailwind CSS is not
# checked — vnu rejects modern properties it doesn't yet recognise.
if [[ -n "$java_bin" && -f "$VNU_JAR" ]]; then
	step "Built HTML + SVG (vnu)"
	html_files=()
	while IFS= read -r file; do
		html_files+=("$file")
	done < <(find dist -name '*.html')
	"$java_bin" -jar "$VNU_JAR" \
		--filterpattern '.*(Trailing slash on void elements|Content Security Policy).*' \
		--also-check-svg "${html_files[@]}" dist/favicon.svg
elif [[ ! -f "$VNU_JAR" ]]; then
	skip "vnu-jar (run npm install)" "built HTML/SVG validation"
else
	skip "a Java runtime (brew install openjdk, or set JAVA_HOME)" "built HTML/SVG validation"
fi

# Last because it is by far the slowest step: a cheaper failure shows first.
step "Tests + coverage thresholds"
npm run coverage

step "All CI checks passed."
