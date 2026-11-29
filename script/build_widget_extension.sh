#!/usr/bin/env bash
# 위젯의 App Intents 메타데이터와 지역화 리소스 생성. 실제 서명은 호스트 번들에 배치할 때 수행.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bundle_id="${1:?host bundle identifier required}"
version="${2:?host version required}"
build="${3:?host build number required}"
case "${4:?configuration required}" in
  debug) configuration=Debug ;;
  release) configuration=Release ;;
  *) echo "Unknown build configuration: $4" >&2; exit 1 ;;
esac
read -ra architectures <<< "${5:?architectures required}"
derived="$root/.build/widget-extension/$bundle_id"
xcodebuild -quiet -project "$root/EgasuWidgets.xcodeproj" -scheme EgasuWidgets \
  -configuration "$configuration" -destination 'generic/platform=macOS' -derivedDataPath "$derived" \
  "ARCHS=${architectures[*]}" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
  "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id.widgets" "MARKETING_VERSION=$version" \
  "CURRENT_PROJECT_VERSION=$build" build >&2
product="$derived/Build/Products/$configuration/EgasuWidgets.appex"
slices="$(lipo -archs "$product/Contents/MacOS/EgasuWidgets")"
for architecture in "${architectures[@]}"; do
  case " $slices " in
    *" $architecture "*) ;;
    *) echo "Missing $architecture desktop widget slice: $slices" >&2; exit 1 ;;
  esac
done
metadata="$product/Contents/Resources/Metadata.appintents/extract.actionsdata"
if [ ! -s "$metadata" ]; then
  echo "Missing desktop widget configuration metadata" >&2
  exit 1
fi
# 시스템 위젯 편집기는 Int.max 같은 거대한 선택 수 상한에서 정수 overflow로 종료. 무제한 대용 값 차단.
python3 - "$metadata" <<'PY'
import json
import sys

def sizes(node):
    if isinstance(node, dict):
        if "collectionSizes" in node:
            yield from node["collectionSizes"]["sizes"].values()
        for value in node.values():
            yield from sizes(value)
    elif isinstance(node, list):
        for value in node:
            yield from sizes(value)

with open(sys.argv[1]) as file:
    if any(size["max"] > 2**31 - 1 for size in sizes(json.load(file))):
        sys.exit("Desktop widget configuration uses an unbounded collection size")
PY
printf '%s\n' "$product"
