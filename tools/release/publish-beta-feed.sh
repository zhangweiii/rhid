#!/usr/bin/env bash
# Release 已公开后，从公开附件推进测试通道。旧任务重跑时保留较新的 beta。
set -euo pipefail
tag=${1:?需要 beta 标签}
source tools/release/version.sh
read_release_tag "$tag"
[[ $release_channel == beta ]] || exit 1
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
gh release download "$tag" --pattern appcast.xml --dir "$stage"
feed_version() {
  python3 -c 'import sys, xml.etree.ElementTree as E
item = E.parse(sys.argv[1]).find("./channel/item")
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
if item is None or item.findtext(ns+"channel") != "beta": sys.exit("需要 beta 更新清单")
print(item.findtext(ns+"shortVersionString"))' "$1"
}
[[ $(feed_version "$stage/appcast.xml") == "$release_version" ]] || exit 1
ref=refs/heads/beta-updates
remote=$(git ls-remote --heads origin "$ref")
commit_args=(-m "更新 RHID Beta 清单至 $tag")
if [[ -n $remote ]]; then
  git fetch -q --depth=1 origin "$ref"
  parent=$(git rev-parse FETCH_HEAD)
  [[ $(git ls-tree --name-only "$parent") == appcast.xml ]] || { echo "测试通道分支内容不符" >&2; exit 1; }
  git show "$parent:appcast.xml" > "$stage/previous.xml"
  previous=$(feed_version "$stage/previous.xml")
  if [[ $(printf '%s\n' "$previous" "$release_version" | sort -V | tail -1) != "$release_version" ]]; then
    exit 0
  fi
  if cmp -s "$stage/previous.xml" "$stage/appcast.xml"; then exit 0; fi
  commit_args+=(-p "$parent")
fi
blob=$(git hash-object -w "$stage/appcast.xml")
tree=$(printf '100644 blob %s\tappcast.xml\n' "$blob" | git mktree)
commit=$(git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit-tree "$tree" "${commit_args[@]}")
git push origin "$commit:$ref"
