# SPDX-License-Identifier: MIT
#
# The git of a build from the lockfile. The initial cache names a wrapper
# around this script in GIT_EXECUTABLE, so every clone that CMake's own
# modules make goes through it: ExternalProject_Add(), FetchContent
# outside FetchContent_MakeAvailable(), and wrappers on top of them such as
# CPM.cmake.
#
# The wrapper sets three variables. CMAKE_PURIFIER_GIT_TABLE names the
# table of locked checkouts, a line per checkout with the repository URL,
# the ref the build asked for, the commit and the store path of the
# checkout, separated by tabs. CMAKE_PURIFIER_REAL_GIT is the git that
# runs every command this script does not answer itself, and
# CMAKE_PURIFIER_PRUNE is prune-submodules.sh.
#
# ExternalProject clones in three steps: `git clone --no-checkout <options>
# <url> <dir>`, then `git checkout <ref>` in <dir>, then `git submodule
# update` there. Its update step asks `git rev-parse` for the commits of
# HEAD and the ref, and finds nothing to do when they agree. The script
# answers those commands from the table: the clone makes <dir> and marks
# it with the URL, the checkout copies the locked checkout of that URL and
# ref into it, and every later command in <dir> sees the locked commit.
# The fetchgit checkout already holds the submodules the lock run
# initialized.
#
# A clone without `--no-checkout`, which a project makes with
# execute_process(), copies the locked checkout of its `--branch` into
# <dir> at once, or the checkout of the URL when the table holds only one.
#
# `git sparse-checkout` works in cone mode, the default of git: the
# checkout holds the files in its root directory, the files directly in
# each parent of a listed directory, and everything under a listed
# directory. A clone with `--sparse` starts with the files of the root
# directory only. Patterns of `--no-cone` fail with a message that names
# them.
#
# The marker file in <dir> holds the URL, the locked commit and the ref of
# the checkout, the last two empty until a checkout, then `cone` while the
# checkout is sparse, and its directories, a line each.
#
# The script reads the table with bash alone, and needs only coreutils
# besides, since a configure outside the sandbox has whatever PATH the
# user has.
set -eu
shopt -s dotglob nullglob

table=$CMAKE_PURIFIER_GIT_TABLE
real=$CMAKE_PURIFIER_REAL_GIT
marker=.cmake-purifier-checkout

die() {
  echo "cmake-purifier: $*" >&2
  exit 128
}

dir=$PWD
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    -C)
      dir=$(cd "$dir" && cd "${args[$((i + 1))]}" && pwd)
      i=$((i + 2))
      ;;
    -c) i=$((i + 2)) ;;
    --git-dir=* | --work-tree=* | --no-pager | --literal-pathspecs | --no-replace-objects) i=$((i + 1)) ;;
    *) break ;;
  esac
done
sub=${args[$i]:-}
rest=("${args[@]:$((i + 1))}")

# Sets found_rev and found_path from the table line of URL $1 and ref $2,
# where the ref may also be the commit. With no $2, the first line of the
# URL matches.
lookup() {
  found_rev=
  found_path=
  while IFS=$'\t' read -r t_url t_ref t_rev t_path; do
    if [ "$t_url" = "$1" ] && { [ $# -lt 2 ] || [ "$t_ref" = "$2" ] || [ "$t_rev" = "$2" ]; }; then
      found_rev=$t_rev
      found_path=$t_path
      return 0
    fi
  done < "$table"
  return 1
}

# Sets found_rev and found_path when the table holds exactly one line of
# URL $1.
sole() {
  local count=0 t_url
  while IFS=$'\t' read -r t_url _; do
    [ "$t_url" != "$1" ] || count=$((count + 1))
  done < "$table"
  [ "$count" -eq 1 ] && lookup "$1"
}

read_marker() {
  url='' rev='' ref='' sparse='' dirs=()
  {
    IFS= read -r url
    IFS= read -r rev || true
    IFS= read -r ref || true
    IFS= read -r sparse || true
    while IFS= read -r line; do dirs+=("$line"); done
  } < "$dir/$marker"
}

write_marker() {
  {
    printf '%s\n%s\n%s\n%s\n' "$url" "$rev" "$ref" "$sparse"
    [ "${#dirs[@]}" -eq 0 ] || printf '%s\n' "${dirs[@]}"
  } > "$dir/$marker"
}

# Copies the files directly in directory $1, and no directory, into $2.
copy_files() {
  local entry
  for entry in "$1"/*; do
    if [ -d "$entry" ] && [ ! -L "$entry" ]; then continue; fi
    [ -e "$2/${entry##*/}" ] || [ -L "$2/${entry##*/}" ] || cp -P "$entry" "$2/"
  done
}

# Replaces the files of <dir> with the locked checkout $1, or with its
# sparse part.
place() {
  local src=$1 entry listed prefix part parts
  for entry in "$dir"/*; do
    [ "${entry##*/}" = "$marker" ] || rm -rf "$entry"
  done
  if [ "$sparse" != cone ]; then
    cp -R "$src/." "$dir/"
  else
    copy_files "$src" "$dir"
    for listed in "${dirs[@]}"; do
      IFS=/ read -ra parts <<< "$listed"
      prefix=
      for part in "${parts[@]:0:$((${#parts[@]} - 1))}"; do
        prefix=$prefix/$part
        [ -d "$src$prefix" ] && [ ! -L "$src$prefix" ] || continue 2
        mkdir -p "$dir$prefix"
        copy_files "$src$prefix" "$dir$prefix"
      done
      if [ -d "$src/$listed" ] && [ ! -L "$src/$listed" ]; then
        mkdir -p "$dir/$listed"
        cp -R "$src/$listed/." "$dir/$listed/"
      fi
    done
  fi
  chmod -R u+w "$dir"
}

case "$sub" in
  clone)
    positional=()
    branch=
    checkout=1
    sparse=
    j=0
    while [ "$j" -lt "${#rest[@]}" ]; do
      arg=${rest[$j]}
      j=$((j + 1))
      case "$arg" in
        -b | --branch) branch=${rest[$j]:-}; j=$((j + 1)) ;;
        --branch=*) branch=${arg#--branch=} ;;
        -n | --no-checkout | --bare | --mirror) checkout= ;;
        --sparse) sparse=cone ;;
        -o | --origin | --depth | -c | --config | --reference | --reference-if-able | --template | -j | --jobs | \
          -u | --upload-pack | --separate-git-dir | --filter | --shallow-since | --shallow-exclude | \
          --server-option | --bundle-uri | --ref-format) j=$((j + 1)) ;;
        --) positional+=("${rest[@]:$j}"); break ;;
        -*) ;;
        *) positional+=("$arg") ;;
      esac
    done
    [ "${#positional[@]}" -ge 1 ] || exec "$real" "$@"
    url=${positional[0]}
    if [ "${#positional[@]}" -ge 2 ]; then
      dest=${positional[1]}
    else
      dest=${url%/}
      dest=${dest##*/}
      dest=${dest%.git}
    fi
    case "$dest" in /*) ;; *) dest=$dir/$dest ;; esac
    lookup "$url" ||
      die "the build clones $url, which the lockfile does not hold. Run \`cmake-purifier lock\` to lock it."
    dir=$dest
    rev=
    ref=
    dirs=()
    mkdir -p "$dir"
    if [ -n "$checkout" ] && { { [ -n "$branch" ] && lookup "$url" "$branch"; } || sole "$url"; }; then
      rev=$found_rev
      ref=${branch:-$found_rev}
      write_marker
      place "$found_path"
    else
      write_marker
    fi
    exit 0
    ;;
esac

if [ ! -f "$dir/$marker" ]; then
  exec "$real" "$@"
fi

read_marker

# Sets dirs to the directories of a cone-mode `sparse-checkout set` or
# `add` ($1) with the arguments after it, the way git writes them:
# without `./`, doubled or trailing slashes, sorted, and without a
# directory under another one.
cone() {
  local mode=$1 skip='' stdin='' arg line kept listed other
  local -a given=() all=()
  shift
  for arg in "$@"; do
    case "$arg" in
      --no-cone) no_cone ;;
      --skip-checks) skip=1 ;;
      --stdin) stdin=1 ;;
      -*) ;;
      *) given+=("$arg") ;;
    esac
  done
  if [ -n "$stdin" ]; then
    while IFS= read -r line; do given+=("$line"); done
  fi
  [ "$mode" != add ] || all=("${dirs[@]}")
  for arg in "${given[@]}"; do
    if [ -z "$skip" ]; then
      case "$arg" in
        /*) die "git sparse-checkout: specify directories rather than patterns (no leading slash): $arg" ;;
        *[*?[\]\\]*) die "git sparse-checkout: specify directories rather than patterns: $arg" ;;
      esac
    fi
    while :; do
      case "$arg" in
        ./*) arg=${arg#./} ;;
        *//*) arg=${arg//\/\//\/} ;;
        */) arg=${arg%/} ;;
        *) break ;;
      esac
    done
    [ -n "$arg" ] && [ "$arg" != . ] || continue
    if [ -z "$skip" ] && [ -n "$rev" ] && { [ -L "$dir/$arg" ] || { [ -e "$dir/$arg" ] && [ ! -d "$dir/$arg" ]; }; }; then
      die "git sparse-checkout: '$arg' is not a directory"
    fi
    all+=("$arg")
  done
  dirs=()
  [ "${#all[@]}" -gt 0 ] || return 0
  while IFS= read -r listed; do
    kept=1
    for other in "${all[@]}"; do
      case "$listed" in "$other"/*) kept= ;; esac
    done
    [ -z "$kept" ] || dirs+=("$listed")
  done < <(printf '%s\n' "${all[@]}" | LC_ALL=C sort -u)
}

no_cone() {
  die "git sparse-checkout --no-cone is not supported on the locked checkout of $url in $dir, only the directories of cone mode"
}

case "$sub" in
  checkout)
    ref=
    for arg in "${rest[@]}"; do
      case "$arg" in -*) ;; *) ref=$arg; break ;; esac
    done
    lookup "$url" "$ref" ||
      die "the build checks out $ref of $url, which the lockfile does not hold. Run \`cmake-purifier lock\` to lock it."
    rev=$found_rev
    write_marker
    place "$found_path"
    ;;
  rev-parse)
    [ -n "$rev" ] || die "git rev-parse before a checkout of $url"
    printf '%s\n' "$rev"
    ;;
  describe)
    # A dependency that names its version by `git describe` gets the ref
    # the build checked out, which is a tag when the build asked for one.
    [ -n "$ref" ] || die "git describe before a checkout of $url"
    printf '%s\n' "$ref"
    ;;
  submodule)
    # The checkout holds every submodule. A `submodule update` that names
    # paths, from a GIT_SUBMODULES list, leaves the others out.
    paths=()
    for arg in "${rest[@]:1}"; do
      case "$arg" in -*) ;; *) paths+=("$arg") ;; esac
    done
    if [ "${rest[0]:-}" = update ] && [ "${#paths[@]}" -gt 0 ]; then
      bash "$CMAKE_PURIFIER_PRUNE" "$dir" "${paths[@]}"
    fi
    ;;
  sparse-checkout)
    case "${rest[0]:-}" in
      set)
        cone set "${rest[@]:1}"
        sparse=cone
        ;;
      add)
        [ "$sparse" = cone ] || die "git sparse-checkout add: no sparse-checkout to add to, in $dir"
        cone add "${rest[@]:1}"
        ;;
      init)
        # Like git, `init` takes up the directories that a `disable`
        # left.
        for arg in "${rest[@]:1}"; do
          [ "$arg" != --no-cone ] || no_cone
        done
        sparse=cone
        ;;
      reapply) ;;
      disable) sparse= ;;
      list)
        [ "$sparse" = cone ] || die "git sparse-checkout list: this worktree is not sparse, in $dir"
        [ "${#dirs[@]}" -eq 0 ] || printf '%s\n' "${dirs[@]}"
        exit 0
        ;;
      *) die "git sparse-checkout ${rest[0]:-} is not supported on the locked checkout of $url in $dir" ;;
    esac
    write_marker
    # A checkout that a clone left for a later `git checkout` gets its
    # files then.
    if [ -n "$rev" ]; then
      lookup "$url" "$rev" || die "the lockfile no longer holds $rev of $url"
      place "$found_path"
    fi
    ;;
  fetch | config | status | remote | reset | stash) ;;
  symbolic-ref | show-ref) exit 1 ;;
  *) die "git $sub is not supported on the locked checkout of $url in $dir" ;;
esac
