#!/bin/bash
# Build the Cinnamon desktop for Solus: fetch recipes, compare them, build packages.
# Requires: git, fzf, go-task, diff, less, rsync and a clone of the Solus packages
# repository (default: ~/solus-packages) to copy Taskfile.yml and common/Tasks from.

# ---------- Settings ----------

BASE="${CINNAMON_BUILD_DIR:-$HOME/cinnamon-build}"
REPO_OUT="$BASE/repo"
PUBLISH_TARGET="user@SERVER_IP:/var/www/eopkg"	#replace with credentials for your server.
GIT_URL="https://github.com/androidnisse/packages.git"
GIT_BRANCH="cinnamon"
REPO="$BASE/recipes-git"     # one-time clone, only updated on later downloads
SOLUS_PACKAGES="${SOLUS_PACKAGES:-$HOME/solus-packages}"   # source of Taskfile.yml and common/Tasks
KEEP=25                       # number of download folders to keep, older ones are deleted

# The package list lives ONLY here. Order = build order (dependencies!)
PKGS=(
  py/python-libsass
  py/python-pam
  c/cjs
  m/muffin
  m/mint-themes
  m/mint-y-icons
  l/libtimezonemap
  t/touchegg
  py/python-icalendar
  py/python-google-auth-httplib2
  py/python-google-api-python-client
  py/python-google-api-core
  py/python-caldav
  c/clockenstein
  l/libcinnamon-desktop
  c/cinnamon-menus
  c/cinnamon-settings-daemon
  c/cinnamon-translations
  c/cinnamon-control-center
  c/cinnamon-session
  c/cinnamon
  n/nemo
)

# Second list with folder names only (py/python-pam -> python-pam)
NAMES=()
for p in "${PKGS[@]}"; do
  NAMES+=("$(basename "$p")")
done

# ---------- Small helpers ----------

info()  { echo -e "\033[1;33m$*\033[0m"; }
error() { echo -e "\033[1;31m$*\033[0m"; }

# Finds the newest (NEW) and the previous (OLD) download folder.
# Building always happens in NEW, OLD is only used for comparing.
find_dirs() {
  mapfile -t DIRS < <(ls -1d "$BASE"/20* 2>/dev/null | sort)
  local count=${#DIRS[@]}
  NEW=""
  OLD=""
  if [ "$count" -ge 1 ]; then NEW="${DIRS[count-1]}"; fi
  if [ "$count" -ge 2 ]; then OLD="${DIRS[count-2]}"; fi
}

# Fails with a message if nothing has been downloaded yet
need_download() {
  find_dirs
  if [ -z "$NEW" ]; then
    error "Nothing downloaded yet. Please choose 'Download + compare' first."
    return 1
  fi
}

# Returns 0 ("yes, changed") if package.yml or the files/ folder (patches) differ
# between the old and the new download. Everything else (build output like
# pspec_x86_64.xml, abi_* files, *.eopkg) is ignored on purpose.
has_changes() {
  local name="$1"

  diff -q "$OLD/$name/package.yml" "$NEW/$name/package.yml" >/dev/null 2>&1 || return 0

  if [ -d "$OLD/$name/files" ] && [ -d "$NEW/$name/files" ]; then
    diff -rq "$OLD/$name/files" "$NEW/$name/files" >/dev/null 2>&1 || return 0
  elif [ -d "$OLD/$name/files" ] || [ -d "$NEW/$name/files" ]; then
    return 0     # files/ was added or removed
  fi

  return 1
}

# Fills the array CHANGED with all packages that have changes
find_changes() {
  find_dirs
  CHANGED=()
  for name in "${NAMES[@]}"; do
    if [ -z "$OLD" ] || has_changes "$name"; then
      CHANGED+=("$name")
    fi
  done
  find_removed
}

# Fills the array REMOVED with packages that were in the old download but are no
# longer in the package list. (The loop in find_changes only looks at the current list.)
find_removed() {
  REMOVED=()
  [ -n "$OLD" ] || return 0
  for yml in "$OLD"/*/package.yml; do
    [ -f "$yml" ] || continue
    local name
    name=$(basename "$(dirname "$yml")")
    [ -f "$NEW/$name/package.yml" ] || REMOVED+=("$name")
  done
}

# The removed packages as one line of text: "a, b, c"
removed_text() {
  printf '%s, ' "${REMOVED[@]}" | sed 's/, $//'
}

# Deletes old download folders, the newest $KEEP stay
cleanup_old() {
  ls -1d "$BASE"/20* 2>/dev/null | sort | head -n -"$KEEP" | xargs -r rm -rf
}

# ---------- Working folder setup ----------

# Makes sure the working folder has everything go-task needs to build:
# Taskfile.yml, the common/Tasks folder and a git repository (the Taskfile calls
# "git rev-parse --show-toplevel" and similar). Missing parts are created,
# existing ones are left alone. To refresh Taskfile.yml or common/Tasks from the
# Solus repository, delete them in the working folder and start the script again.
setup_workdir() {
  if [ ! -f "$BASE/Taskfile.yml" ] || [ ! -d "$BASE/common/Tasks" ]; then
    if [ ! -f "$SOLUS_PACKAGES/Taskfile.yml" ] || [ ! -d "$SOLUS_PACKAGES/common/Tasks" ]; then
      error "Taskfile.yml and/or common/Tasks are missing in $BASE"
      error "and could not be copied from $SOLUS_PACKAGES."
      error "Clone the Solus packages repository there, or run with SOLUS_PACKAGES=/path/to/solus-packages"
      return 1
    fi
    if [ ! -f "$BASE/Taskfile.yml" ]; then
      info "Copying Taskfile.yml ..."
      cp "$SOLUS_PACKAGES/Taskfile.yml" "$BASE/" || return 1
    fi
    if [ ! -d "$BASE/common/Tasks" ]; then
      info "Copying common/Tasks ..."
      mkdir -p "$BASE/common" || return 1
      cp -r "$SOLUS_PACKAGES/common/Tasks" "$BASE/common/" || return 1
    fi
  fi

  if [ ! -d "$BASE/.git" ]; then
    info "Creating git repository in $BASE ..."
    git init -q "$BASE" || return 1
  fi

  # Some Taskfile commands use "git rev-list HEAD", which needs at least one commit
  if ! git -C "$BASE" rev-parse --verify -q HEAD >/dev/null; then
    git -C "$BASE" -c user.name="cinnamon-build" -c user.email="cinnamon-build@localhost" \
      commit -q --allow-empty --no-gpg-sign -m "Initial commit" || return 1
  fi
}

# ---------- Download (via git) ----------

# Gets the current recipes into the clone $REPO.
# First run: clone. Later runs: only update.
update_clone() {
  # Only check out the folders of our packages, not the whole Solus repo
  local paths=()
  for p in "${PKGS[@]}"; do
    paths+=("packages/$p")
  done

  if [ ! -d "$REPO/.git" ]; then
    info "Cloning $GIT_URL (one-time) ..."
    git clone --depth 1 --filter=blob:none --sparse --branch "$GIT_BRANCH" "$GIT_URL" "$REPO" || return 1
  fi

  info "Updating recipes ..."
  git -C "$REPO" sparse-checkout set "${paths[@]}" || return 1
  git -C "$REPO" fetch --depth 1 origin "$GIT_BRANCH" || return 1
  git -C "$REPO" reset --hard FETCH_HEAD || return 1
}

# Adjusts package names so they do not clash with other Solus packages
modify_ymls() {
  info "Modifying package.ymls"

  sed -i 's/^[[:space:]]*name       : libtimezonemap$/name       : cinnamon-libtimezonemap/' "$NEW/libtimezonemap/package.yml"
  sed -i 's/^[[:space:]]*- libtimezonemap$/    - cinnamon-libtimezonemap/' "$NEW/cinnamon-control-center/package.yml"

  sed -i 's/^[[:space:]]*name       : python-google-api-core$/name       : cinnamon-python-google-api-core/' "$NEW/python-google-api-core/package.yml"
  sed -i 's/^[[:space:]]*name       : python-google-auth-httplib2$/name       : cinnamon-python-google-auth-httplib2/' "$NEW/python-google-auth-httplib2/package.yml"
  sed -i 's/^[[:space:]]*- python-google-api-core$/    - cinnamon-python-google-api-core/' "$NEW/clockenstein/package.yml"
  sed -i 's/^[[:space:]]*- python-google-auth-httplib2$/    - cinnamon-python-google-auth-httplib2/' "$NEW/clockenstein/package.yml"
}

download() {
  # Update the clone first. If that fails, no new folder is created at all.
  if ! update_clone; then
    error "Download error: git could not fetch the recipes (internet connection?)."
    return 1
  fi

  NEW="$BASE/$(date +%Y-%m-%d--%H-%M)"
  mkdir -p "$NEW"

  # Copy the packages from the clone into the new folder (the clone itself stays untouched)
  for pkg in "${PKGS[@]}"; do
    cp -r "$REPO/packages/$pkg" "$NEW/"
  done

  # Check: are there as many package.yml files as entries in the list?
  local found
  found=$(ls -1 "$NEW"/*/package.yml 2>/dev/null | wc -l)

  if [ "$found" -ne "${#PKGS[@]}" ]; then
    error "Download error: found $found of ${#PKGS[@]} package.yml files."
    error "(Is a package missing in the repo, or is a path in the list wrong?)"
    rm -rf "$NEW"      # throw away the incomplete folder
    return 1
  fi

  info "Download complete: $found of ${#PKGS[@]} packages."
  modify_ymls
  cleanup_old
  show_changed

  # Compared with an older download, nothing changed and nothing was removed:
  # offer to delete the new folder
  if [ -n "$OLD" ] && [ ${#CHANGED[@]} -eq 0 ] && [ ${#REMOVED[@]} -eq 0 ]; then
    offer_delete_new
  fi
}

# Asks whether the folder that was just downloaded should be deleted again.
# After deleting, the previous download automatically becomes the working folder.
# Small yes/no question using fzf.
# Usage: confirm "question" "yes label" "no label"
# The "no" answer is listed first, so Enter or Esc never confirms by accident.
# Returns 0 only if the "yes" label was chosen.
confirm() {
  local answer
  answer=$(printf '%s\n' "$3" "$2" | fzf --reverse --height=7 --prompt="> " --header="$1")
  [ "$answer" = "$2" ]
}

# Asks whether the folder that was just downloaded should be deleted again.
# After deleting, the previous download automatically becomes the working folder.
offer_delete_new() {
  if confirm "There are no new changes. Do you want to delete the last download?"$'\n'"($(basename "$NEW"))" \
             "Yes, delete it" "No, keep it"; then
    if [ -n "$NEW" ] && [ -d "$NEW" ]; then
      rm -rf "$NEW"
      find_dirs
      info "Deleted. Working folder is now: $(basename "$NEW")"
    fi
  fi
}

# ---------- Compare ----------

# One line telling which two download folders are being compared
comparison_line() {
  echo "Comparing: $(basename "$OLD")  ->  $(basename "$NEW")"
}

show_changed() {
  need_download || return 1
  find_changes

  if [ -z "$OLD" ]; then
    info "No older download to compare with (all packages count as new)."
  else
    info "$(comparison_line)"
  fi

  if [ ${#CHANGED[@]} -gt 0 ]; then
    info "${#CHANGED[@]} package(s) changed:"
    printf '  %s\n' "${CHANGED[@]}"
  elif [ ${#REMOVED[@]} -eq 0 ]; then
    info "No changes compared to the previous download."
  else
    info "No packages changed."
  fi

  if [ ${#REMOVED[@]} -gt 0 ]; then
    info "Removed from the package list: $(removed_text)"
  fi
}

# Shows the diff of package.yml and of the files/ folder (patches) for one package
show_one_diff() {
  local name="$1"
  local old_files="$OLD/$name/files"
  local new_files="$NEW/$name/files"
  local empty label
  empty=$(mktemp -d)

  # If files/ exists on one side only, compare against an empty folder.
  # "label" remembers the real (missing) path, so it can be shown instead of the temp folder.
  if [ ! -d "$old_files" ]; then label="$old_files"; old_files="$empty"; fi
  if [ ! -d "$new_files" ]; then label="$new_files"; new_files="$empty"; fi

  {
    echo "=== $name: package.yml ==="
    diff -uN --color=always "$OLD/$name/package.yml" "$NEW/$name/package.yml"
    echo
    echo "=== $name: files/ (patches) ==="
    diff -ruN --color=always "$old_files" "$new_files" | sed "s#$empty#$label#g"
  } | less -R

  rmdir "$empty"
}

show_diffs() {
  need_download || return 1
  find_changes

  if [ -z "$OLD" ]; then
    error "No older download to compare with."
    return 1
  fi

  # Nothing changed and nothing removed: just print the summary (with the pause afterwards)
  if [ ${#CHANGED[@]} -eq 0 ] && [ ${#REMOVED[@]} -eq 0 ]; then
    show_changed
    return 0
  fi

  # The summary goes into the fzf header, because fzf covers the whole screen
  local header
  header="$(comparison_line)"
  if [ ${#CHANGED[@]} -gt 0 ]; then
    header+=$'\n'"${#CHANGED[@]} package(s) changed:"
  else
    header+=$'\n'"No packages changed."
  fi
  if [ ${#REMOVED[@]} -gt 0 ]; then
    header+=$'\n'"Removed from the package list: $(removed_text)"
  fi

  # Changed packages first, then removed ones (marked, so their last state can be viewed)
  local entries=("${CHANGED[@]}")
  for name in "${REMOVED[@]}"; do
    entries+=("$name (removed)")
  done

  # Keep asking until the user presses Esc
  while true; do
    local choice
    choice=$(printf '%s\n' "${entries[@]}" | fzf --prompt="Show diff (Esc = back) > " --header="$header" --reverse)
    [ -z "$choice" ] && return 99     # 99 = cancelled with Esc, go straight back to the menu

    show_one_diff "${choice% (removed)}"
  done
}

# ---------- Build ----------

build_pkg() {
  info "Building $1 ..."
  ( cd "$NEW/$1" && go-task build-localcp ) || return 1
  cp "$NEW/$1"/*.eopkg "$NEW/"
}

# Builds all given packages in order, stops at the first failure
build_list() {
  need_download || return 1

  if [ $# -eq 0 ]; then
    info "Nothing to build."
    return 0
  fi

  for name in "$@"; do
    if ! build_pkg "$name"; then
      error "Build of $name failed. Aborting."
      return 1
    fi
  done

  # Remove -devel packages and write an install list
  rm -f "$NEW"/*-devel-*.eopkg
  ( cd "$NEW" && ls -1 *.eopkg > eopkg-it.list )
  info "Done. Packages are in: $NEW"
}

# Pick packages with fzf (Tab = select several), then sort them into list order
build_selected() {
  need_download || return 1

  local selection
  selection=$(printf '%s\n' "${NAMES[@]}" | fzf -m --prompt="Build (Tab = select several, Enter = ok) > " --reverse)
  [ -z "$selection" ] && return 99     # 99 = cancelled with Esc, go straight back to the menu

  # Keep the order of the main list, no matter in which order the packages were clicked
  local ordered=()
  for name in "${NAMES[@]}"; do
    if grep -qx "$name" <<< "$selection"; then
      ordered+=("$name")
    fi
  done

  build_list "${ordered[@]}"
}

build_changed() {
  need_download || return 1
  find_changes

  if [ ${#CHANGED[@]} -eq 0 ]; then
    info "Nothing to build: no changed packages."
    return 0
  fi

  # 99 = cancelled, go straight back to the menu
  confirm "Build ${#CHANGED[@]} changed package(s)?"$'\n'"Working folder: $(basename "$NEW")" \
          "Yes, build" "No, cancel" || return 99

  build_list "${CHANGED[@]}"
}

build_all() {
  need_download || return 1

  confirm "Build all ${#NAMES[@]} packages?"$'\n'"Working folder: $(basename "$NEW")" \
          "Yes, build" "No, cancel" || return 99

  build_list "${NAMES[@]}"
}

publish() {
  need_download || return 1
  mkdir -p "$REPO_OUT"
  cp -f "$NEW"/*.eopkg "$REPO_OUT/" || return 1
  ( cd "$REPO_OUT" && rm -f eopkg-index.xml* && eopkg index --skip-signing . ) || return 1
  rsync -av "$REPO_OUT"/ "$PUBLISH_TARGET"
}

# ---------- Menu ----------

# Rebuilds the menu each time: build and compare entries only appear once a download exists.
# The numbers stay fixed, so the case statement below does not need to change.
make_menu() {
  find_dirs
  MENU=("1  Download + compare")

  if [ -n "$NEW" ]; then
    MENU+=(
      "2  View changes (diff)"
      "3  Build selected packages"
      "4  Build changed packages only"
      "5  Build all packages"
      "6  Publish to server"
    )
  fi

  MENU+=("7  Quit")
}

for tool in fzf git go-task eopkg rsync; do
  if ! command -v "$tool" >/dev/null; then
    error "$tool is not installed."
    exit 1
  fi
done

mkdir -p "$BASE"
setup_workdir || exit 1

while true; do
  make_menu

  if [ -n "$NEW" ]; then
    header="Working folder: $(basename "$NEW")"
  else
    header="Nothing downloaded yet"
  fi

  choice=$(printf '%s\n' "${MENU[@]}" | fzf --prompt="Cinnamon > " --header="$header" --reverse)

  # Quit (entry 7 or Esc) without clearing the screen first
  case "$choice" in
    ""|7*) exit 0 ;;
  esac

  clear

  case "$choice" in
    1*) download ;;
    2*) show_diffs ;;
    3*) build_selected ;;
    4*) build_changed ;;
    5*) build_all ;;
    6*) publish ;;
  esac

  # Cancelled with Esc: straight back to the menu, no pause
  if [ $? -eq 99 ]; then continue; fi

  # Pause so the output can be read before the menu covers it
  echo
  read -rp "Press Enter to return to the menu ..."
done
