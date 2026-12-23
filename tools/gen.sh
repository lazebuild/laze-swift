#!/bin/sh
# Regenerates every file that laze gen writes in this package, with templates/swift and the release of laze
# in .laze:
# - Sources/Laze/Html, of the built-in package laze:html;
# - Examples/Hello/Hello, of its schema.json;
# - Examples/Bookstore/Bookstore, of the release's examples/bookstore, and Pages, of pages.json;
# - Tests/LazeTests/Generated, of the release's conformance/gen and maps.json.
# With check, it changes nothing, and fails if a file is not what it would write, or if the code of one of
# these does not compile: the schemas of conformance/values, gen/trusted.json and gen/linked/cycle.json.
# That needs a debug build of Laze.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
gen() {
	.laze/bin/laze gen -t templates/swift -L laze:html=Laze.Html "$@"
}
suite=.laze/conformance
tests=$tmp/out/Tests/LazeTests/Generated
gen -D access=public -o "$tmp/out/Sources/Laze" .laze/spec/html.json
# The file is part of the module Laze, which it cannot import.
sed '/^import Laze$/,/^$/d' "$tmp/out/Sources/Laze/Html.swift" >"$tmp/html"
mv "$tmp/html" "$tmp/out/Sources/Laze/Html.swift"
gen -D access=internal -o "$tmp/out/Examples/Hello" Examples/Hello/schema.json
gen -D access=internal -use .laze/examples/bookstore/schema.json -o "$tmp/out/Examples/Bookstore" \
	Examples/Bookstore/pages.json
for schema in $suite/gen/basecase/schema.json $suite/gen/extra.json $suite/gen/catalog.json Tests/LazeTests/Generated/maps.json; do
	gen -D access=internal -o "$tests" "$schema"
done
gen -D access=internal -use $suite/gen/set/shop.json -o "$tests" $suite/gen/set/pages/package.json
linked=$suite/gen/linked
gen -D access=internal -use $linked/api.json -use $linked/library.json -o "$tests" $linked/branch.json

if [ "${1:-}" != check ]; then
	cp -R "$tmp/out/" .
	exit
fi
(cd "$tmp/out" && find . -type f) | while read -r file; do
	cmp "$tmp/out/$file" "$file"
done
# Each schema has the package example:case. The file of each is the resource that SwiftPM would embed.
python3 -I - "$suite/values/schemas.json" "$tmp" <<'EOF'
import json, sys
for i, s in enumerate(json.load(open(sys.argv[1]))["schemas"]):
    open(f"{sys.argv[2]}/s{i}.json", "w").write(s.replace("example:case", f"example:s{i}"))
EOF
for schema in "$tmp"/s*.json $suite/gen/trusted.json; do
	gen -D access=internal -o "$tmp/values" "$schema"
done
gen -D access=internal -use $linked/api.json -o "$tmp/values" $linked/cycle.json
{
	echo 'enum PackageResources {'
	for file in "$tmp"/values/*.laze; do
		echo "    static let $(basename "$file" .laze)_laze: [UInt8] = []"
	done
	echo '}'
} >"$tmp/values/PackageResources.swift"
swiftc -typecheck -warnings-as-errors -swift-version 6 -strict-memory-safety -parse-as-library \
	-target "$(uname -m)-apple-macosx26.0" -I .laze/CLaze.artifactbundle/include \
	-I "$(dirname "$(find .build/ -name Laze.swiftmodule -path '*Debug*' | head -1)")" \
	"$tmp"/values/*.swift
