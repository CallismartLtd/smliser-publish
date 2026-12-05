#!/usr/bin/env bash
# Publish an app to a Smart License Server through its REST API.
#
# Run by action.yml, or by hand with the same SMLISER_* environment
# variables (see README.md). Needs bash, curl and jq.
#
# Order: artifacts, then images, then the main package, then a check. The
# package goes last because its version is what update clients see: by the
# time they see a new version, the files it needs are already there. A new
# app is created by its package first, since files attach to an app.

set -euo pipefail

# ----------------------------------------------------------------- helpers

say()  { printf '%s\n' "$*"; }
note() { if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::notice::%s\n' "$*"; else printf 'note: %s\n' "$*"; fi; }
warn() { if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::warning::%s\n' "$*"; else printf 'warning: %s\n' "$*" >&2; fi; }
fail() { if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::error::%s\n' "$*"; else printf 'error: %s\n' "$*" >&2; fi; exit 1; }

is_true() {
	case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
		1|true|yes|on) return 0 ;;
		*) return 1 ;;
	esac
}

output() {
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
	fi
}

# The error message in a JSON error body, or the start of the body.
error_text() {
	local text
	text=$(jq -r '[ .message, .error.message, .data.message, .error_description, (.error | strings) ] | map( select( . != null and . != "" ) ) | first // empty' "$BODY" 2>/dev/null || true)

	if [ -z "$text" ]; then
		text=$(head -c 300 "$BODY" | tr '\n' ' ')
	fi

	printf '%s' "${text:-no response body}"
}

# Paths go into curl -F "name=@path", where ; and " have a meaning.
check_path() {
	local label="$1" path="$2"

	[ -f "$path" ] || fail "$label $path does not exist."

	case "$path" in
		*';'*|*'"'*|*','*) fail "$label $path: rename it without ; , or \" in its path." ;;
	esac
}

# api METHOD PATH [curl arguments...]: sets STATUS, the body is in $BODY.
api() {
	local method="$1" path="$2"
	shift 2

	STATUS=$(curl --silent --show-error \
		--retry 3 --retry-delay 3 --connect-timeout 20 --max-time 900 \
		-H @"$HEADERS" \
		-X "$method" \
		-o "$BODY" -w '%{http_code}' \
		"$@" \
		"${API}/${path}") || fail "$method $path: the server could not be reached."
}

# ------------------------------------------------------------------ inputs

SERVER="${SMLISER_SERVER:-}"
API_KEY="${SMLISER_API_KEY:-}"
API_PATH="${SMLISER_API_PATH:-/smliser/v1}"
TYPE="${SMLISER_APP_TYPE:-}"
SLUG="${SMLISER_APP_SLUG:-}"
VERSION="${SMLISER_VERSION:-}"
PACKAGE="${SMLISER_PACKAGE:-}"
MANIFEST="${SMLISER_MANIFEST:-}"
APP_NAME="${SMLISER_APP_NAME:-}"
APP_AUTHOR="${SMLISER_APP_AUTHOR:-}"
ARTIFACTS="${SMLISER_ARTIFACTS:-}"
ASSETS_DIR="${SMLISER_ASSETS_DIR:-}"
FORCE="${SMLISER_FORCE:-false}"
DRY_RUN="${SMLISER_DRY_RUN:-false}"

command -v curl >/dev/null || fail "curl is not installed."
command -v jq >/dev/null || fail "jq is not installed."

[ -n "$SERVER" ]  || fail "The server URL is missing."
[ -n "$API_KEY" ] || fail "The API key is missing. Pass it from a secret."
[ -n "$TYPE" ]    || fail "The app type is missing."
[ -n "$SLUG" ]    || fail "The app slug is missing."

[[ "$SERVER" =~ ^https?://[^[:space:]]+$ ]] || fail "The server URL must start with https://."
[[ "$SERVER" =~ ^https:// ]] || warn "The server URL is not https: the API key travels unencrypted."
[[ "$TYPE" =~ ^[A-Za-z0-9_-]+$ ]] || fail "The app type \"$TYPE\" is not a valid slug."
[[ "$SLUG" =~ ^[A-Za-z0-9_-]+$ ]] || fail "The app slug \"$SLUG\" is not a valid slug."
[[ "$API_PATH" =~ ^/[A-Za-z0-9/_.-]*$ ]] || fail "The API path \"$API_PATH\" is not valid."

API="${SERVER%/}/${API_PATH#/}"
API="${API%/}"
APP="repository/${TYPE}/${SLUG}"

[ -n "$PACKAGE" ]  && check_path "The package" "$PACKAGE"
[ -n "$MANIFEST" ] && check_path "The manifest" "$MANIFEST"
[ -n "$MANIFEST" ] && [ -z "$PACKAGE" ] && fail "A manifest is sent with a package; no package was given."
# The server checks the version field, not the version inside the ZIP: a
# package sent without one could replace a newer one unnoticed.
[ -n "$PACKAGE" ] && [ -z "$VERSION" ] && fail "A package needs its version: set version to the version inside the package."

if [ -n "$ASSETS_DIR" ] && [ ! -d "$ASSETS_DIR" ]; then
	fail "The assets folder $ASSETS_DIR does not exist."
fi

# Expand the artifact globs. A pattern that matches nothing is an error:
# a missing signature must not be published as a release without one.
declare -a ARTIFACT_FILES=()

if [ -n "$ARTIFACTS" ]; then
	shopt -s nullglob
	while IFS= read -r pattern; do
		pattern="${pattern#"${pattern%%[![:space:]]*}"}"
		pattern="${pattern%"${pattern##*[![:space:]]}"}"
		[ -z "$pattern" ] && continue

		# Only the glob expands: with IFS empty, a path with spaces stays whole.
		IFS=
		# shellcheck disable=SC2206
		matches=( $pattern )
		IFS=$' \t\n'
		[ ${#matches[@]} -gt 0 ] || fail "No file matches the artifact pattern \"$pattern\"."

		for file in "${matches[@]}"; do
			[ -f "$file" ] || continue
			check_path "The artifact" "$file"
			[[ "$(basename -- "$file")" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] \
				|| fail "The artifact name $(basename -- "$file") may hold only letters, digits, . _ + and -, and must not start with a dot."
			ARTIFACT_FILES+=( "$file" )
		done
	done <<< "$ARTIFACTS"
	shopt -u nullglob
fi

# The images in the assets folder: [type, name, path] triples.
declare -a ASSET_TYPES=() ASSET_NAMES=() ASSET_FILES=()

if [ -n "$ASSETS_DIR" ]; then
	for file in "$ASSETS_DIR"/*; do
		[ -f "$file" ] || continue
		base=$(basename -- "$file")
		ext="${base##*.}"
		name="${base%.*}"

		case "$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')" in
			png|jpg|jpeg|gif|webp|svg) ;;
			*) continue ;;
		esac

		case "$name" in
			icon|icon-*)                type=icon ;;
			cover|cover-*)              type=cover ;;
			banner|banner-*)            type=banner ;;
			screenshot-[0-9]*)          type=screenshot ;;
			*) note "Skipped $base: images are named icon*, cover*, banner* or screenshot-N*."; continue ;;
		esac

		[[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || fail "The image name $base may hold only letters, digits, _ and -."
		check_path "The image" "$file"

		ASSET_TYPES+=( "$type" )
		ASSET_NAMES+=( "$name" )
		ASSET_FILES+=( "$file" )
	done
fi

if [ -z "$PACKAGE" ] && [ ${#ARTIFACT_FILES[@]} -eq 0 ] && [ ${#ASSET_FILES[@]} -eq 0 ]; then
	fail "Nothing to publish: give a package, artifacts or an assets folder."
fi

# ----------------------------------------------------------------- session

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
HEADERS="$WORK/headers"
BODY="$WORK/body"

# The key goes in a header file, not on the command line, so it never shows
# in the process list.
( umask 077; {
	printf 'Authorization: Bearer %s\n' "$API_KEY"
	printf 'Accept: application/json\n'
	printf 'User-Agent: smliser-publish/1\n'
} > "$HEADERS" )

say "Publishing ${TYPE}/${SLUG} to ${API}"

# ------------------------------------------------------- the app right now

api GET "$APP"

CREATED=false
PREVIOUS=""

case "$STATUS" in
	200)
		PREVIOUS=$(jq -r --arg t "$TYPE" '.[$t].version // empty' "$BODY" 2>/dev/null || true)
		say "The server has version ${PREVIOUS:-(none)}."
		;;
	404)
		CREATED=true
		say "The app does not exist yet; this publish creates it."
		[ -n "$PACKAGE" ]    || fail "The app ${TYPE}/${SLUG} does not exist: a new app needs a package."
		[ -n "$APP_NAME" ]   || fail "The app ${TYPE}/${SLUG} does not exist: a new app needs app-name."
		[ -n "$APP_AUTHOR" ] || fail "The app ${TYPE}/${SLUG} does not exist: a new app needs app-author."
		;;
	401) fail "The server refused the API key (401): $(error_text)" ;;
	403) fail "The service account may not read ${TYPE}/${SLUG} (403): $(error_text)" ;;
	*)   fail "Reading ${TYPE}/${SLUG} failed with HTTP $STATUS: $(error_text)" ;;
esac

output previous-version "$PREVIOUS"
output created "$CREATED"

if [ -n "$VERSION" ] && [ -n "$PREVIOUS" ] && ! is_true "$FORCE"; then
	newest=$(printf '%s\n%s\n' "$VERSION" "$PREVIOUS" | sort -V | tail -n 1)

	if [ "$newest" != "$VERSION" ]; then
		fail "Version $VERSION is older than $PREVIOUS on the server. Set force: true to replace it anyway."
	fi
fi

if is_true "$DRY_RUN"; then
	say ""
	say "Dry run: nothing is uploaded. This publish would:"
	plan_package() {
		[ -n "$PACKAGE" ] && say "  $( [ "$CREATED" = true ] && echo create || echo update ) the package from $(basename -- "$PACKAGE") ($(wc -c < "$PACKAGE") bytes), version ${VERSION}"
		return 0
	}

	[ "$CREATED" = true ] && plan_package
	for file in "${ARTIFACT_FILES[@]}"; do say "  put artifact $(basename -- "$file") ($(wc -c < "$file") bytes)"; done
	for i in "${!ASSET_FILES[@]}"; do say "  put ${ASSET_TYPES[$i]} ${ASSET_NAMES[$i]} from $(basename -- "${ASSET_FILES[$i]}")"; done
	[ "$CREATED" = false ] && plan_package
	output version "$PREVIOUS"
	exit 0
fi

# --------------------------------------------------------------- artifacts

put_artifacts() {
	local file name

	for file in "${ARTIFACT_FILES[@]}"; do
		name=$(basename -- "$file")

		api PUT "$APP/artifacts/$name" -F "artifact_file=@${file};filename=${name}"

		case "$STATUS" in
			200)
				if [ "$(jq -r '.data.unchanged // false' "$BODY" 2>/dev/null)" = true ]; then
					say "Artifact $name: unchanged."
				else
					say "Artifact $name: replaced."
				fi
				;;
			201) say "Artifact $name: uploaded." ;;
			403) fail "Artifact $name was refused (403): $(error_text) Replacing a different file under the same name needs the hosted_apps.edit_assets permission." ;;
			413) fail "Artifact $name is larger than the server accepts (413)." ;;
			*)   fail "Artifact $name failed with HTTP $STATUS: $(error_text)" ;;
		esac
	done
}

# ------------------------------------------------------------------ images

put_assets() {
	local i type name file base failed

	# PUT creates or replaces an image and needs hosted_apps.edit_assets.
	# Without it, POST still adds images the app does not have yet (it needs
	# hosted_apps.upload_assets) but cannot replace one.
	local can_replace=true

	for i in "${!ASSET_FILES[@]}"; do
		type="${ASSET_TYPES[$i]}"
		name="${ASSET_NAMES[$i]}"
		file="${ASSET_FILES[$i]}"
		base=$(basename -- "$file")

		if [ "$can_replace" = true ]; then
			api PUT "$APP/assets/$type/$name" -F "asset_file=@${file};filename=${base}"

			case "$STATUS" in
				200|201) say "Image $base: uploaded as $type."; continue ;;
				403)
					can_replace=false
					note "The service account may not replace images (it lacks hosted_apps.edit_assets): new images are added, existing ones are kept."
					;;
				*) fail "Image $base failed with HTTP $STATUS: $(error_text)" ;;
			esac
		fi

		api POST "$APP/assets/$type" -F "asset_file=@${file};filename=${base}"

		case "$STATUS" in
			200)
				if [ "$(jq -r '(.result.uploaded // {}) | length' "$BODY")" != 0 ]; then
					say "Image $base: uploaded as $type."
					continue
				fi

				failed=$(jq -r '[ (.result.failed // {}) | .. | strings ] | join( " " )' "$BODY")

				case "$failed" in
					*"already exists"*) say "Image $base: already on the server, kept." ;;
					*) fail "Image $base was not stored: ${failed:-$(error_text)}" ;;
				esac
				;;
			403) fail "Image $base was refused (403): $(error_text) Images need the hosted_apps.upload_assets permission." ;;
			*)   fail "Image $base failed with HTTP $STATUS: $(error_text)" ;;
		esac
	done
}

# ----------------------------------------------------------------- package

put_package() {
	[ -n "$PACKAGE" ] || return 0

	local -a form=( -F "app_zip_file=@${PACKAGE};filename=${SLUG}.zip;type=application/zip" )

	[ -n "$VERSION" ]    && form+=( --form-string "app_version=${VERSION}" )
	[ -n "$APP_NAME" ]   && form+=( --form-string "app_name=${APP_NAME}" )
	[ -n "$APP_AUTHOR" ] && form+=( --form-string "app_author=${APP_AUTHOR}" )
	[ -n "$MANIFEST" ]   && form+=( -F "app_json_file=@${MANIFEST};filename=app.json;type=application/json" )
	is_true "$FORCE"     && form+=( --form-string "force=true" )

	api PUT "$APP" "${form[@]}"

	case "$STATUS" in
		201) say "Package: created ${TYPE}/${SLUG}." ;;
		200|204) say "Package: updated." ;;
		409) fail "Package refused (409): $(error_text)" ;;
		413) fail "The package is larger than the server accepts (413). Raise upload_max_filesize and post_max_size on the server." ;;
		401) fail "The server refused the API key (401): $(error_text)" ;;
		403) fail "The service account may not $( [ "$CREATED" = true ] && echo create || echo update ) ${TYPE}/${SLUG} (403): $(error_text)" ;;
		*)   fail "Package upload failed with HTTP $STATUS: $(error_text)" ;;
	esac
}

# A new app must exist before files can be attached to it; an existing one
# gets its package last, so clients never see a version without its files.
if [ "$CREATED" = true ]; then
	put_package
	put_artifacts
	put_assets
else
	put_artifacts
	put_assets
	put_package
fi

# ------------------------------------------------------------------- check

api GET "$APP/release"

if [ "$STATUS" = 200 ]; then
	CURRENT=$(jq -r '.release.version // empty' "$BODY")
	say "The server now offers version ${CURRENT:-(none)}."

	if [ -n "$VERSION" ] && [ -n "$PACKAGE" ] && [ "$CURRENT" != "$VERSION" ]; then
		fail "The server offers version ${CURRENT:-(none)}, not $VERSION: check the version inside the package."
	fi

	if [ "$(jq -r '.release.integrity == null' "$BODY")" = true ]; then
		note "The main package carries no marketplace signature on this server."
	fi
else
	CURRENT="$PREVIOUS"
	[ -n "$PACKAGE" ] && fail "The release could not be read after the upload (HTTP $STATUS): $(error_text)"
fi

# Every ZIP artifact is offered as a release of its own: ask for each one, so
# a missing checksum or signature shows here and not on a client.
for file in "${ARTIFACT_FILES[@]}"; do
	name=$(basename -- "$file")
	[[ "$name" == *.zip ]] || continue

	api GET "$APP/release" -G --data-urlencode "artifact=${name}"

	if [ "$STATUS" != 200 ]; then
		fail "The server does not offer $name as a release (HTTP $STATUS): $(error_text)"
	fi

	if [ "$(jq -r '.release.integrity == null' "$BODY")" = true ]; then
		warn "$name has no ${name%.zip}.sha256 beside it: clients cannot check it. Its checksum is ${name%.zip}.sha256 and its signature ${name%.zip}.sha256.sig."
	else
		say "Artifact $name is offered with its checksum and signature."
	fi
done

output version "$CURRENT"
say "Done."
