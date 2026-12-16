#!/bin/sh
# What release.yml does with a tag, also to be run before pushing one:
#
#   scripts/release.sh check v0.3.0   the tag is the version in mix.exs, and
#                                     CHANGELOG.md has a dated section for it
#   scripts/release.sh notes v0.3.0   prints that section, without its title
set -eu

usage() {
  echo "usage: scripts/release.sh check|notes v<version>" >&2
  exit 2
}

fail() {
  echo "$1" >&2
  exit 1
}

[ $# -eq 2 ] || usage
version=${2#v}
[ "v$version" = "$2" ] || usage

# The lines from `## [<version>] - <date>` to the next section, or to the
# links at the end. Nothing if the section has no date.
notes() {
  awk -v title="## [$version] - " '
    /^## / || /^\[[^]]*\]: / { inside = 0 }
    inside { print }
    index($0, title) == 1 &&
      substr($0, length(title) + 1) ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ { inside = 1 }
  ' CHANGELOG.md
}

check() {
  in_mix=$(sed -n 's/^  @version "\(.*\)"$/\1/p' mix.exs)
  [ "$in_mix" = "$version" ] || fail "the tag is v$version, mix.exs has version $in_mix"

  notes | grep -q '[^[:space:]]' ||
    fail "CHANGELOG.md has no section \"## [$version] - <yyyy-mm-dd>\", or an empty one"
}

case $1 in
  check) check ;;
  notes) notes ;;
  *) usage ;;
esac
