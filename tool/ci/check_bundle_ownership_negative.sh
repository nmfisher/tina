#!/bin/sh
# Negative cases for install.sh's owned_bundle(): the allow-list must keep
# refusing anything that is not tina's own file, however it is named. Each
# case starts from a copy of a known-good bundle, adds one hostile entry and
# expects REJECT. Run against a real extracted release bundle:
#
#   tool/ci/check_bundle_ownership_negative.sh <install.sh> <good-bundle-dir>
#
# Exit 0 when every hostile variant is refused; 1 when any is accepted.
set -e
script="$1"
good="$2"
[ -f "$script" ] && [ -d "$good" ] || {
  echo "usage: $0 <install.sh> <good-bundle-dir>" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Plant the hostile entry for case $1 inside $2 (the bundle copy).
plant() {
  b="$2/bundle"
  case "$1" in
    foreign-lib)          echo x > "$b/lib/libforeign.so" ;;
    foreign-bin)          echo x > "$b/bin/other" ;;
    foreign-top)          echo x > "$b/README" ;;
    dart-prefix-bad-ext)  echo x > "$b/lib/libdartaottina.txt" ;;
    symlink-lib)          ln -s /etc/hosts "$b/lib/libtina_link.so" ;;
    symlink-bin)          ln -s /bin/sh "$b/bin/tina2" ;;
    dir-as-lib-file)      rm -f "$b/lib/libdartaottina.so"; mkdir "$b/lib/libdartaottina.so" ;;
    dir-as-bin-file)      rm -f "$b/bin/tina"; mkdir "$b/bin/tina" ;;
    linked-marker)        rm -f "$b/.tina-bundle"; ln -s /etc/hosts "$b/.tina-bundle" ;;
    subdir-in-lib)        mkdir "$b/lib/nested" ;;
    no-marker)            rm -f "$b/.tina-bundle" ;;
    no-binary)            rm -f "$b/bin/tina" ;;
    *) echo "unknown case: $1" >&2; return 2 ;;
  esac
}

status=0
for case_name in \
  foreign-lib foreign-bin foreign-top dart-prefix-bad-ext \
  symlink-lib symlink-bin dir-as-lib-file dir-as-bin-file \
  linked-marker subdir-in-lib no-marker no-binary
do
  w="$work/case"
  rm -rf "$w"
  mkdir -p "$w"
  cp -R "$good" "$w/bundle"
  plant "$case_name" "$w"
  if sh "$here/check_bundle_ownership.sh" "$script" "$w/bundle" >/dev/null 2>&1; then
    echo "FAIL  accepted: $case_name"
    status=1
  else
    echo "ok    refused:  $case_name"
  fi
done
[ "$status" = 0 ] && echo "all hostile variants refused"
exit "$status"
