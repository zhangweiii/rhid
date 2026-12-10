# 由打包和发布脚本共用。Sparkle 比较 build_version，下载页显示 release_version。
read_release_tag() {
  local tag=$1
  if [[ ! $tag =~ ^v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.([1-9][0-9]{0,2}))?$ ]]; then
    echo "版本标签应为 vX.Y.Z 或 vX.Y.Z-beta.N" >&2
    return 1
  fi
  local base=${BASH_REMATCH[1]} beta=${BASH_REMATCH[3]:-}
  release_version=${tag#v}
  build_version=$base
  release_channel=stable
  if [[ -n $beta ]]; then
    (( beta <= 255 )) || { echo "beta 编号应在 1–255 之间" >&2; return 1; }
    build_version="${base}b$beta"
    release_channel=beta
  fi
}
