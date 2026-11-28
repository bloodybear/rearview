#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"
SCRIPT_PATH="${0:A}"

REPOSITORY="bloodybear/rearview"
APPCAST_PATH="$ROOT/appcast.xml"
RELEASE_ROOT="$ROOT/.local/release"
DRAFT_ROOT="$ROOT/release-draft"
RELEASE_NOTES_DRAFT="$DRAFT_ROOT/release-notes.md"
WHATS_NEW_DRAFT="$DRAFT_ROOT/whats-new.json"
WHATS_NEW_TOOL="$ROOT/scripts/prepare_whats_new.py"
typeset -a MEDIA_ASSETS OMITTED_MEDIA UPLOAD_MEDIA BUNDLED_IMAGES
MEDIA_ASSETS=()
OMITTED_MEDIA=()
UPLOAD_MEDIA=()
BUNDLED_IMAGES=()
RELEASE_INPUTS_TEMP=""
HAS_RELEASE_NOTES=0
HAS_WHATS_NEW=0
RELEASE_TIMEZONE="${REARVIEW_RELEASE_TIMEZONE:-Asia/Seoul}"
SPARKLE_KEY_ACCOUNT="${REARVIEW_SPARKLE_KEY_ACCOUNT:-ed25519}"
GH_COMMAND="${commands[gh]:-}"

MODE="publish"
RESUME_VERSION=""
RELEASE_VERSION=""
RELEASE_TAG=""
RELEASE_BUILD=""
RELEASE_DIR=""
RELEASE_ARCHIVE=""
RELEASE_DMG=""
RELEASE_APPCAST_DIRECTORY=""
RELEASE_NOTES_SNAPSHOT=""
RELEASE_NOTES_CONTENT=""
RELEASE_COMMIT=""
RELEASE_ATTEMPTED=0

print_usage() {
  print -- "usage: $SCRIPT_PATH [--dry-run | --resume YY.M.Patch]"
  print -- "  no arguments: publish the next automatic release from main"
  print -- "  --dry-run:    calculate and validate without building or publishing"
  print -- "  --resume:     finish appcast commit and push for an existing GitHub release"
  print -- "  prepare release-draft/release-notes.md for GitHub release notes"
  print -- "  add release-draft/whats-new.json for in-app notes and any referenced MP4s beside it"
  print -- "  missing inputs are shown before building and require confirmation to skip"
}

usage() {
  print_usage >&2
  exit 2
}

fail() {
  print -u2 -- "error: $*"
  exit 1
}

on_exit() {
  local exit_status=$?
  if (( exit_status != 0 )) && [[ "$MODE" != "dry-run" ]] && (( RELEASE_ATTEMPTED )); then
    print -u2 -- "The remote Release/tag was preserved."
    print -u2 -- "Resume with: $SCRIPT_PATH --resume $RELEASE_VERSION (with the same release environment)"
  fi
  if [[ -n "$RELEASE_INPUTS_TEMP" ]]; then
    /bin/rm -rf "$RELEASE_INPUTS_TEMP"
  fi
  return "$exit_status"
}
trap on_exit EXIT

if (( $# == 1 )) && [[ "$1" == "--help" || "$1" == "-h" ]]; then
  print_usage
  exit 0
elif (( $# == 0 )); then
  MODE="publish"
elif (( $# == 1 )) && [[ "$1" == "--dry-run" ]]; then
  MODE="dry-run"
elif (( $# == 2 )) && [[ "$1" == "--resume" ]]; then
  MODE="resume"
  RESUME_VERSION="$2"
else
  usage
fi

validate_version() {
  local version="$1"
  [[ "$version" =~ '^[0-9]{2}\.(1[0-2]|[1-9])\.[0-9]+$' ]] || \
    fail "version must use YY.M.Patch format: $version"

  local year month patch
  IFS='.' read -r year month patch <<< "$version"
  (( 10#$month >= 1 && 10#$month <= 12 )) || \
    fail "version month must be between 1 and 12: $version"
}

check_origin() {
  local origin_url
  origin_url="$(git remote get-url origin 2>/dev/null)" || \
    fail "origin remote is not configured"

  case "$origin_url" in
    "git@github.com:${REPOSITORY}.git"|\
    "ssh://git@github.com/${REPOSITORY}.git"|\
    "https://github.com/${REPOSITORY}.git")
      ;;
    *)
      fail "origin must point to github.com/${REPOSITORY}; found: $origin_url"
      ;;
  esac
}

check_ssh_authentication() {
  local ssh_output
  ssh_output="$(/usr/bin/ssh -o BatchMode=yes -T git@github.com 2>&1 || true)"
  [[ "$ssh_output" == *"successfully authenticated"* ]] || \
    fail "GitHub SSH authentication failed; run: ssh -T git@github.com"
}

check_gh_authentication() {
  [[ -x "$GH_COMMAND" ]] || \
    fail "GitHub CLI (gh) is not available in PATH"
  "$GH_COMMAND" auth status >/dev/null 2>&1 || \
    fail "GitHub CLI authentication is unavailable; run: gh auth login --hostname github.com --git-protocol ssh --web"

  local account
  account="$("$GH_COMMAND" api user --jq .login 2>/dev/null)" || \
    fail "GitHub CLI API authentication failed"
  [[ -n "$account" ]] || fail "GitHub CLI returned no authenticated account"
}

check_main_worktree() {
  [[ "$(git branch --show-current)" == "main" ]] || \
    fail "release must run from the main branch"

  [[ -z "$(git status --porcelain --untracked-files=all)" ]] || \
    fail "working tree must be clean before release"
}

check_resume_worktree() {
  [[ "$(git branch --show-current)" == "main" ]] || \
    fail "resume must run from the main branch"

  check_publication_paths "$(git diff --name-only HEAD; git ls-files --others --exclude-standard)"
}

check_publication_paths() {
  local changed_file
  for changed_file in "${(@f)1}"; do
    case "$changed_file" in
      ''|appcast.xml|"Resources/WhatsNew/$RELEASE_VERSION.json"|"Resources/WhatsNew/$RELEASE_VERSION/"*.heic) ;;
      *) fail "unexpected publication change: $changed_file" ;;
    esac
  done
}

fetch_main_and_tags() {
  git fetch origin main --tags --quiet || fail "unable to fetch origin/main and release tags"
}

check_main_is_current() {
  local head origin_head
  head="$(git rev-parse HEAD)"
  origin_head="$(git rev-parse origin/main)"
  [[ "$head" == "$origin_head" ]] || \
    fail "local main is not synchronized with origin/main; pull or push it before releasing"
}

check_main_resume_state() {
  local head origin_head changed_files
  head="$(git rev-parse HEAD)"
  origin_head="$(git rev-parse origin/main)"
  if [[ "$head" == "$origin_head" ]]; then
    return
  fi

  git merge-base --is-ancestor "$origin_head" "$head" || \
    fail "resume requires origin/main to be an ancestor of local main"
  changed_files="$(git diff --name-only "$origin_head" "$head")"
  check_publication_paths "$changed_files"
}

check_signing_identity() {
  local identity="${REARVIEW_SIGNING_IDENTITY:-}"
  [[ -n "$identity" ]] || \
    fail "export REARVIEW_SIGNING_IDENTITY with your macOS code-signing identity"
  /usr/bin/security find-identity -v -p codesigning \
    | /usr/bin/grep -Fq "\"$identity\"" || \
    fail "required code-signing identity was not found: $identity"
}

next_patch_from_tags() {
  local object ref tag patch_value remote_tags
  typeset -i max_patch=-1

  remote_tags="$(git ls-remote --tags origin)" || \
    fail "unable to read release tags from origin"
  while IFS=$'\t' read -r object ref; do
    [[ -n "$ref" ]] || continue
    [[ "$ref" == *'^{}' ]] && continue
    tag="${ref#refs/tags/}"
    if [[ "$tag" =~ '^v([0-9]{2})\.([0-9]{1,2})\.([0-9]+)$' ]]; then
      patch_value=$(( 10#${match[3]} ))
      (( patch_value > max_patch )) && max_patch="$patch_value"
    fi
  done <<< "$remote_tags"

  print -- $(( max_patch + 1 ))
}

automatic_version_and_build() {
  local year month_padded month patch commit_number
  year="$(TZ="$RELEASE_TIMEZONE" /bin/date '+%y')"
  month_padded="$(TZ="$RELEASE_TIMEZONE" /bin/date '+%m')"
  month="${month_padded#0}"
  [[ -n "$month" ]] || month="0"
  patch="$(next_patch_from_tags)"
  commit_number="$(git rev-list --count HEAD)" || \
    fail "unable to calculate the commit number for the release build"

  RELEASE_VERSION="${year}.${month}.${patch}"
  RELEASE_BUILD="$(TZ="$RELEASE_TIMEZONE" /bin/date '+%y%m%d').$commit_number"
  RELEASE_TAG="v$RELEASE_VERSION"
  RELEASE_DIR="$RELEASE_ROOT/$RELEASE_VERSION"
  RELEASE_ARCHIVE="$RELEASE_DIR/Rearview-$RELEASE_VERSION.zip"
  RELEASE_DMG="$RELEASE_DIR/Rearview-$RELEASE_VERSION.dmg"
  RELEASE_APPCAST_DIRECTORY="$RELEASE_DIR/appcast-archives"
  RELEASE_NOTES_SNAPSHOT="$RELEASE_DIR/release-notes.md"
}

resume_version_and_paths() {
  RELEASE_VERSION="$RESUME_VERSION"
  validate_version "$RELEASE_VERSION"
  RELEASE_TAG="v$RELEASE_VERSION"
  RELEASE_DIR="$RELEASE_ROOT/$RELEASE_VERSION"
  RELEASE_ARCHIVE="$RELEASE_DIR/Rearview-$RELEASE_VERSION.zip"
  RELEASE_DMG="$RELEASE_DIR/Rearview-$RELEASE_VERSION.dmg"
  RELEASE_APPCAST_DIRECTORY="$RELEASE_DIR/appcast-archives"
  RELEASE_NOTES_SNAPSHOT="$RELEASE_DIR/release-notes.md"
}

check_release_does_not_exist() {
  [[ -z "$(git tag --list "$RELEASE_TAG")" ]] || \
    fail "tag already exists: $RELEASE_TAG"
  if "$GH_COMMAND" release view "$RELEASE_TAG" --repo "$REPOSITORY" >/dev/null 2>&1; then
    fail "GitHub Release already exists: $RELEASE_TAG"
  fi
  [[ ! -e "$RELEASE_DIR" ]] || \
    fail "local release directory already exists: $RELEASE_DIR"
}

check_existing_release() {
  "$GH_COMMAND" release view "$RELEASE_TAG" --repo "$REPOSITORY" >/dev/null 2>&1 || \
    fail "GitHub Release does not exist for resume: $RELEASE_TAG"
}

print_release_plan() {
  print -- "Repository: $REPOSITORY"
  print -- "Branch: main"
  print -- "Version: $RELEASE_VERSION"
  print -- "Build: $RELEASE_BUILD"
  print -- "Tag: $RELEASE_TAG"
  print -- "Archive: $RELEASE_ARCHIVE"
  print -- "DMG: $RELEASE_DMG"
  if [[ "$MODE" != resume || -f "$RELEASE_DIR/uninstall.sh" ]]; then
    print -- "Release assets: ZIP + DMG + uninstall.sh (appcast uses ZIP)"
  else
    print -- "Release assets: ZIP + DMG (appcast uses ZIP)"
  fi
  if (( ${#MEDIA_ASSETS[@]} )); then
    print -- "Announcement media: ${(j:, :)MEDIA_ASSETS}"
  fi
}

check_release_inputs() {
  local asset names answer
  local missing=0
  print -- "Release inputs ($DRAFT_ROOT)"
  if [[ -f "$RELEASE_NOTES_DRAFT" ]]; then
    /usr/bin/awk 'NF && $0 !~ /^[[:space:]]*#/ { found=1 } END { exit(found ? 0 : 1) }' \
      "$RELEASE_NOTES_DRAFT" || fail "release notes have no readable note text: $RELEASE_NOTES_DRAFT"
    HAS_RELEASE_NOTES=1
    print -- "  ready: $RELEASE_NOTES_DRAFT"
  else
    print -- "  warning: missing $RELEASE_NOTES_DRAFT — GitHub-generated notes only"
    missing=1
  fi
  if [[ -f "$WHATS_NEW_DRAFT" ]]; then
    names="$(python3 "$WHATS_NEW_TOOL" "$WHATS_NEW_DRAFT")"
    HAS_WHATS_NEW=1
    print -- "  ready: $WHATS_NEW_DRAFT"
    for asset in "${(@f)names}"; do
      [[ -n "$asset" ]] || continue
      if [[ -s "$DRAFT_ROOT/$asset" && -r "$DRAFT_ROOT/$asset" ]]; then
        MEDIA_ASSETS+=("$asset")
        print -- "  ready: $DRAFT_ROOT/$asset"
      else
        print -- "  warning: missing or unreadable $DRAFT_ROOT/$asset — omit this media file"
        OMITTED_MEDIA+=(--omit "$asset")
        missing=1
      fi
    done
  else
    print -- "  warning: missing $WHATS_NEW_DRAFT — no in-app announcement"
    missing=1
  fi
  if (( missing )) && [[ "$MODE" != "dry-run" ]]; then
    [[ -t 0 ]] || fail "missing release inputs require interactive confirmation"
    printf '%s' 'Continue with the listed omissions? [y/N] '
    read -r answer || fail "release canceled"
    [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]] || fail "release canceled"
  fi
}

snapshot_release_inputs() {
  local asset
  RELEASE_INPUTS_TEMP="$(/usr/bin/mktemp -d "$RELEASE_ROOT/inputs.XXXXXXXX")"
  /bin/cp "$ROOT/scripts/uninstall.sh" "$RELEASE_INPUTS_TEMP/uninstall.sh"
  if (( HAS_RELEASE_NOTES )); then
    /bin/cp "$RELEASE_NOTES_DRAFT" "$RELEASE_INPUTS_TEMP/release-notes.md"
    RELEASE_NOTES_CONTENT="$(/bin/cat "$RELEASE_INPUTS_TEMP/release-notes.md")"
  fi
  if (( HAS_WHATS_NEW )); then
    /bin/cp "$WHATS_NEW_DRAFT" "$RELEASE_INPUTS_TEMP/whats-new-draft.json"
    local names
    names="$(python3 "$WHATS_NEW_TOOL" "$RELEASE_INPUTS_TEMP/whats-new-draft.json" \
      "${OMITTED_MEDIA[@]}" --output "$RELEASE_INPUTS_TEMP/whats-new.json")"
    [[ "$names" == "${(F)MEDIA_ASSETS}" ]] || fail "media references changed during preparation; rerun release"
    export REARVIEW_WHATS_NEW_SOURCE="$RELEASE_INPUTS_TEMP/whats-new.json"
    export REARVIEW_WHATS_NEW_MEDIA_DIR="$RELEASE_INPUTS_TEMP/media"
    /bin/mkdir -p "$REARVIEW_WHATS_NEW_MEDIA_DIR"
    for asset in "${MEDIA_ASSETS[@]}"; do
      /bin/cp "$DRAFT_ROOT/$asset" "$RELEASE_INPUTS_TEMP/media/$asset"
    done
  else
    export REARVIEW_WHATS_NEW_SOURCE=""
  fi
}

release_media_path() {
  local asset="$1"
  if [[ -f "$RELEASE_DIR/videos/$asset" && ! -f "$RELEASE_DIR/media/$asset" ]]; then
    print -r -- "$RELEASE_DIR/videos/$asset"
  else
    print -r -- "$RELEASE_DIR/media/$asset"
  fi
}

cleanup_release_inputs() {
  local asset
  for asset in release-notes.md whats-new.json "${MEDIA_ASSETS[@]}"; do
    local snapshot="$(release_media_path "$asset")"
    case "$asset" in
      release-notes.md) snapshot="$RELEASE_NOTES_SNAPSHOT" ;;
      whats-new.json) snapshot="$RELEASE_DIR/whats-new-draft.json" ;;
    esac
    if [[ -f "$snapshot" && -f "$DRAFT_ROOT/$asset" ]] &&
       /usr/bin/cmp -s "$snapshot" "$DRAFT_ROOT/$asset"; then
      /bin/rm "$DRAFT_ROOT/$asset" ||
        print -u2 -- "warning: could not remove published draft: $DRAFT_ROOT/$asset"
    fi
  done
}

load_packaged_whats_new() {
  local entry="Rearview.app/Contents/Resources/whats-new.json" entries names asset
  local packaged="$RELEASE_DIR/whats-new-packaged.json"
  entries="$(/usr/bin/unzip -Z1 "$RELEASE_ARCHIVE")"
  MEDIA_ASSETS=()
  UPLOAD_MEDIA=()
  if [[ -f "$RELEASE_DIR/uninstall.sh" ]]; then
    UPLOAD_MEDIA+=("$RELEASE_DIR/uninstall.sh")
  fi
  BUNDLED_IMAGES=()
  if /usr/bin/grep -Fxq "$entry" <<< "$entries"; then
    /usr/bin/unzip -p "$RELEASE_ARCHIVE" "$entry" > "$packaged"
    if [[ "$MODE" == "publish" ]]; then
      /usr/bin/cmp -s "$packaged" "$RELEASE_DIR/whats-new.json" ||
        fail "packaged announcement differs from the release snapshot"
    fi
    /bin/mv "$packaged" "$RELEASE_DIR/whats-new.json"
    names="$(python3 "$WHATS_NEW_TOOL" "$RELEASE_DIR/whats-new.json")"
    for asset in "${(@f)names}"; do
      [[ -n "$asset" ]] || continue
      MEDIA_ASSETS+=("$asset")
      local image_entry="Rearview.app/Contents/Resources/WhatsNewMedia/$asset.heic"
      if [[ "$asset" != *.mp4 ]] && /usr/bin/grep -Fxq "$image_entry" <<< "$entries"; then
        BUNDLED_IMAGES+=("$asset.heic")
      elif [[ "$asset" == *.mp4 || "$MODE" == "resume" ]]; then
        UPLOAD_MEDIA+=("$(release_media_path "$asset")")
      else
        fail "packaged announcement image is missing: $asset"
      fi
    done
  elif [[ -f "$RELEASE_DIR/whats-new.json" ]]; then
    fail "announcement snapshot exists but the archived app has no announcement"
  fi
}

verify_sparkle_key() {
  local generate_keys="$ROOT/.build/artifacts/sparkle/Sparkle/bin/generate_keys"
  [[ -x "$generate_keys" ]] || \
    fail "Sparkle publishing tools are not available; package the app first"
  "$generate_keys" --account "$SPARKLE_KEY_ACCOUNT" -p >/dev/null || \
    fail "Sparkle EdDSA key was not found in the macOS keychain"
}

verify_built_app() {
  local app="$ROOT/dist/Rearview.app"
  local built_version built_build
  [[ -d "$app" ]] || fail "release app was not created: $app"

  built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
  built_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
  [[ "$built_version" == "$RELEASE_VERSION" ]] || \
    fail "packaged app version mismatch: expected $RELEASE_VERSION, found $built_version"
  [[ "$built_build" == "$RELEASE_BUILD" ]] || \
    fail "packaged app build mismatch: expected $RELEASE_BUILD, found $built_build"
  /usr/bin/codesign --verify --deep --strict "$app" || \
    fail "packaged app signature verification failed"
}

prepare_archive() {
  [[ -f "$ROOT/dist/Rearview.zip" ]] || \
    fail "release ZIP was not created: $ROOT/dist/Rearview.zip"
  [[ -f "$ROOT/dist/Rearview.dmg" ]] || \
    fail "release DMG was not created: $ROOT/dist/Rearview.dmg"
  /bin/mkdir -p "$RELEASE_DIR"
  /usr/bin/ditto "$ROOT/dist/Rearview.zip" "$RELEASE_ARCHIVE"
  /usr/bin/ditto "$ROOT/dist/Rearview.dmg" "$RELEASE_DMG"
}

check_release_asset() {
  local expected_name="$1"
  local local_path="$2"
  local local_size remote_size
  [[ -f "$local_path" ]] || fail "release asset is not available locally: $local_path"
  local_size="$(/usr/bin/stat -f '%z' "$local_path")"
  remote_size="$("$GH_COMMAND" release view "$RELEASE_TAG" \
    --repo "$REPOSITORY" --json assets \
    --jq ".assets[] | select(.name == \"$expected_name\" and .state == \"uploaded\") | .size")" || \
    fail "unable to inspect GitHub Release asset"
  [[ -n "$remote_size" ]] || fail "GitHub Release has no asset named $expected_name"
  [[ "$remote_size" == "$local_size" ]] || \
    fail "uploaded asset size mismatch: local $local_size, remote $remote_size"
}

check_release_assets() {
  check_release_asset "Rearview-$RELEASE_VERSION.zip" "$RELEASE_ARCHIVE"
  check_release_asset "Rearview-$RELEASE_VERSION.dmg" "$RELEASE_DMG"
  local asset remote_assets
  remote_assets="$("$GH_COMMAND" release view "$RELEASE_TAG" --repo "$REPOSITORY" \
    --json assets --jq '.assets[] | select(.state == "uploaded" and .size > 0) | .name')"
  for asset in "${UPLOAD_MEDIA[@]}"; do
    if [[ -f "$asset" ]]; then
      check_release_asset "${asset:t}" "$asset"
    else
      /usr/bin/grep -Fxq "${asset:t}" <<< "$remote_assets" || fail "missing release media: ${asset:t}"
    fi
  done
}

upload_missing_release_assets() {
  local remote_assets
  remote_assets="$("$GH_COMMAND" release view "$RELEASE_TAG" \
    --repo "$REPOSITORY" --json assets --jq '.assets[].name')" || \
    fail "unable to inspect GitHub Release assets for resume"

  if ! /usr/bin/grep -Fxq "Rearview-$RELEASE_VERSION.zip" <<< "$remote_assets"; then
    [[ -f "$RELEASE_ARCHIVE" ]] || fail "resume ZIP is not available locally: $RELEASE_ARCHIVE"
    "$GH_COMMAND" release upload "$RELEASE_TAG" "$RELEASE_ARCHIVE" \
      --repo "$REPOSITORY" || fail "unable to upload the missing release ZIP"
  fi
  if ! /usr/bin/grep -Fxq "Rearview-$RELEASE_VERSION.dmg" <<< "$remote_assets"; then
    [[ -f "$RELEASE_DMG" ]] || fail "resume DMG is not available locally: $RELEASE_DMG"
    "$GH_COMMAND" release upload "$RELEASE_TAG" "$RELEASE_DMG" \
      --repo "$REPOSITORY" || fail "unable to upload the missing release DMG"
  fi
  local asset
  for asset in "${UPLOAD_MEDIA[@]}"; do
    if ! /usr/bin/grep -Fxq "${asset:t}" <<< "$remote_assets"; then
      [[ -s "$asset" ]] || fail "restore the original release media at $asset before resuming"
      "$GH_COMMAND" release upload "$RELEASE_TAG" "$asset" --repo "$REPOSITORY"
    fi
  done
}

generate_and_verify_appcast() {
  export REARVIEW_VERSION="$RELEASE_VERSION"
  /bin/mkdir -p "$RELEASE_APPCAST_DIRECTORY"
  /usr/bin/ditto "$RELEASE_ARCHIVE" \
    "$RELEASE_APPCAST_DIRECTORY/Rearview-$RELEASE_VERSION.zip"
  "$ROOT/scripts/generate_appcast.sh" "$RELEASE_APPCAST_DIRECTORY" "$APPCAST_PATH"

  /usr/bin/xmllint --noout "$APPCAST_PATH" || \
    fail "generated appcast is not valid XML"
  /usr/bin/grep -Fq "<sparkle:version>" "$APPCAST_PATH" || \
    fail "generated appcast has no Sparkle version"
  /usr/bin/grep -Fq "<sparkle:shortVersionString>$RELEASE_VERSION</sparkle:shortVersionString>" "$APPCAST_PATH" || \
    fail "generated appcast has an unexpected short version"
  /usr/bin/grep -Fq "Rearview-$RELEASE_VERSION.zip" "$APPCAST_PATH" || \
    fail "generated appcast does not reference the release ZIP"
  /usr/bin/grep -Fq 'sparkle:edSignature=' "$APPCAST_PATH" || \
    fail "generated appcast has no EdDSA signature"

  local archive_size signature
  archive_size="$(/usr/bin/stat -f '%z' "$RELEASE_ARCHIVE")"
  /usr/bin/grep -Fq "length=\"$archive_size\"" "$APPCAST_PATH" || \
    fail "appcast archive length does not match the release ZIP"
  signature="$(/usr/bin/xmllint --xpath \
    "string((//*[local-name()='item'][*[local-name()='shortVersionString' and text()='$RELEASE_VERSION']]/enclosure[contains(@url, 'Rearview-$RELEASE_VERSION.zip')]/@*[local-name()='edSignature'])[1])" \
    "$APPCAST_PATH" 2>/dev/null)" || \
    fail "unable to extract the appcast EdDSA signature"
  [[ -n "$signature" ]] || fail "unable to extract the appcast EdDSA signature"
  "$ROOT/.build/artifacts/sparkle/Sparkle/bin/sign_update" \
    --account "$SPARKLE_KEY_ACCOUNT" --verify "$RELEASE_ARCHIVE" "$signature" || \
    fail "appcast EdDSA signature does not verify the release ZIP"
}

commit_and_push_appcast() {
  local archive="Resources/WhatsNew/$RELEASE_VERSION.json"
  check_publication_paths "$(git diff --name-only HEAD; git ls-files --others --exclude-standard)"
  if [[ -f "$RELEASE_DIR/whats-new.json" ]]; then
    if [[ -f "$archive" ]]; then
      /usr/bin/cmp -s "$archive" "$RELEASE_DIR/whats-new.json" ||
        fail "existing announcement differs from the packaged announcement: $archive"
    else
      /bin/mkdir -p "${archive:h}"
      /bin/cp "$RELEASE_DIR/whats-new.json" "$archive"
    fi
    git add -- "$archive"
  elif [[ -e "$archive" ]]; then
    fail "unexpected announcement archive for a release without an announcement: $archive"
  fi
  local image image_archive image_entry image_snapshot
  for image in "${BUNDLED_IMAGES[@]}"; do
    image_archive="Resources/WhatsNew/$RELEASE_VERSION/$image"
    image_entry="Rearview.app/Contents/Resources/WhatsNewMedia/$image"
    image_snapshot="$RELEASE_DIR/$image"
    /usr/bin/unzip -p "$RELEASE_ARCHIVE" "$image_entry" > "$image_snapshot"
    if [[ -f "$image_archive" ]]; then
      /usr/bin/cmp -s "$image_archive" "$image_snapshot" ||
        fail "existing announcement image differs from the packaged image: $image_archive"
    else
      /bin/mkdir -p "${image_archive:h}"
      /bin/cp "$image_snapshot" "$image_archive"
    fi
    git add -- "$image_archive"
  done
  git add -- appcast.xml
  check_publication_paths "$(git diff --cached --name-only)"
  if ! git diff --cached --quiet; then
    git commit -m "Publish appcast for $RELEASE_VERSION"
  fi
  git push origin main
}

check_origin
check_ssh_authentication
check_gh_authentication
if [[ "$MODE" == "resume" ]]; then
  resume_version_and_paths
  check_resume_worktree
else
  check_main_worktree
fi
fetch_main_and_tags

if [[ "$MODE" == "resume" ]]; then
  check_main_resume_state
  check_existing_release
  RELEASE_ATTEMPTED=1
  /bin/mkdir -p "$RELEASE_DIR"
  if [[ ! -f "$RELEASE_ARCHIVE" ]]; then
    "$GH_COMMAND" release download "$RELEASE_TAG" \
      --repo "$REPOSITORY" --pattern "Rearview-$RELEASE_VERSION.zip" \
      --dir "$RELEASE_DIR" || fail "unable to download the existing release ZIP for resume"
  fi
  if [[ ! -f "$RELEASE_DMG" ]]; then
    "$GH_COMMAND" release download "$RELEASE_TAG" \
      --repo "$REPOSITORY" --pattern "Rearview-$RELEASE_VERSION.dmg" \
      --dir "$RELEASE_DIR" || fail "unable to download the existing release DMG for resume"
  fi
  [[ -f "$RELEASE_ARCHIVE" ]] || fail "resume archive not found: $RELEASE_ARCHIVE"
  [[ -f "$RELEASE_DMG" ]] || fail "resume DMG not found: $RELEASE_DMG"
  load_packaged_whats_new
  upload_missing_release_assets
  check_release_assets
  verify_sparkle_key
  print_release_plan
  generate_and_verify_appcast
  commit_and_push_appcast
  cleanup_release_inputs
  print -- "Resumed and published appcast for $RELEASE_VERSION"
  exit 0
fi

check_main_is_current
check_signing_identity
automatic_version_and_build
validate_version "$RELEASE_VERSION"
check_release_does_not_exist
check_release_inputs
print_release_plan

if [[ "$MODE" == "dry-run" ]]; then
  print -- "Dry run: no build, Release, appcast, commit, or push was performed."
  exit 0
fi

export REARVIEW_VERSION="$RELEASE_VERSION"
export REARVIEW_BUILD="$RELEASE_BUILD"
/bin/mkdir -p "$RELEASE_ROOT"
snapshot_release_inputs
"$ROOT/scripts/rebuild_and_run.sh" zip dmg
verify_built_app
verify_sparkle_key
/bin/mv "$RELEASE_INPUTS_TEMP" "$RELEASE_DIR"
RELEASE_INPUTS_TEMP=""
prepare_archive
load_packaged_whats_new

RELEASE_COMMIT="$(git rev-parse HEAD)"
RELEASE_ATTEMPTED=1
"$GH_COMMAND" release create "$RELEASE_TAG" "$RELEASE_ARCHIVE" "$RELEASE_DMG" "${UPLOAD_MEDIA[@]}" \
  --repo "$REPOSITORY" \
  --target "$RELEASE_COMMIT" \
  --title "Rearview $RELEASE_VERSION" \
  --generate-notes \
  --notes "$RELEASE_NOTES_CONTENT"

check_release_assets
generate_and_verify_appcast
commit_and_push_appcast
cleanup_release_inputs

print -- "Published release: $RELEASE_VERSION ($RELEASE_BUILD)"
print -- "GitHub Release: https://github.com/$REPOSITORY/releases/tag/$RELEASE_TAG"
print -- "Appcast: https://raw.githubusercontent.com/$REPOSITORY/main/appcast.xml"
