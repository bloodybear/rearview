#!/bin/zsh
# Build a testable version of the current product, never patch its translation logic.
set -eu
cd "${0:A:h:h:h}"
d=${1:-.local/mt/product}
mkdir -p "$d"
if [[ ${2:-} != link && ${2:-} != module ]]; then
  swift build -c release --product Rearview > "$d/build.log" 2>&1 || { tail -30 "$d/build.log"; exit 1; }
fi
b=$(swift build -c release --show-bin-path)
common=(-O -whole-module-optimization -parse-as-library -target "$(uname -m)-apple-macosx15.0" -swift-version 6 -package-name ax_mode -Xfrontend -strict-concurrency=minimal -I "$b/Modules" -F "$b")
if [[ ${2:-} != link ]]; then
  files=(Sources/Rearview/*.swift)
  swiftc $common -enable-testing -DSWIFT_PACKAGE -module-name Rearview -emit-module -emit-module-path "$d/Rearview.swiftmodule" -emit-object -o "$d/Rearview.o" ${files:#*/main.swift}
  git rev-parse HEAD > "$d/revision"
  git diff -- Sources/ > "$d/source.diff"
fi
grep -v '/Rearview.build/' "$b/Rearview.product/Objects.LinkFileList" > "$d/objects"
swiftc -I "$d" $common -Xlinker -rpath -Xlinker "$b" -module-name TranslationLab tools/translation/*.swift "$d/Rearview.o" @"$d/objects" -o "$d/lab"
