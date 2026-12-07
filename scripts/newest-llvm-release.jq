# Picks the LLVM release the kernel is compiled with, from a GitHub releases list
# (repos/llvm/llvm-project/releases). Prints "<version> <sha256>", or nothing.
#
#   jq -r --arg arch X64 -f scripts/newest-llvm-release.jq      (ARM64 for the Oracle helper)
#
# The highest version wins, not the newest creation date, so a late patch release on an older
# branch cannot move the compiler backwards. Only releases whose Linux-<arch> archive is already
# uploaded with a sha256 digest count: LLVM creates the release first and uploads the binaries
# later, and a build that ran in that window would otherwise fail on the missing archive.
[ .[] | select((.draft or .prerelease) | not)
  | (.tag_name | capture("^llvmorg-(?<v>[0-9]+[.][0-9]+[.][0-9]+)$")? | .v) as $v
  | select($v != null)
  | ([.assets[] | select(.name == "LLVM-\($v)-Linux-\($arch).tar.zst") | .digest // ""
      | select(test("^sha256:[0-9a-f]{64}$"))][0]) as $d
  | select($d != null)
  | {v: $v, d: $d[7:], k: ($v | split(".") | map(tonumber))} ]
| sort_by(.k) | last // empty | "\(.v) \(.d)"
