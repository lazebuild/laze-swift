#!/bin/sh
# Points the binary target of Package.swift at the release of laze that laze.version names, for the commit
# that a release of this package tags. main keeps the path into .laze.
set -eu
cd "$(dirname "$0")/.."
read -r tag sum <laze.version
echo "$sum  .laze/SHA256SUMS" | shasum -a 256 -c - >/dev/null
checksum=$(sed -n 's/  CLaze.artifactbundle.zip$//p' .laze/SHA256SUMS)
url=https://github.com/lazebuild/laze/releases/download/$tag/CLaze.artifactbundle.zip
sed "s|path: \".laze/CLaze.artifactbundle\"|url: \"$url\", checksum: \"$checksum\"|" Package.swift >.laze/Package.swift
if cmp -s .laze/Package.swift Package.swift; then
	echo "tools/release.sh: the binary target of Package.swift is not in .laze" >&2
	exit 1
fi
mv .laze/Package.swift Package.swift
