#!/bin/bash

SCRIPT_DIR="$(realpath "$(dirname "${BASH_SOURCE[0]}")")"

# Preflight: this script needs the Go yq (mikefarah, v4+), not the Python
# "yq" wrapper around jq that many distros ship as /usr/bin/yq.
for cmd in kubectl yq uv; do
  if ! command -v "$cmd" > /dev/null 2>&1; then
    echo "Error: required command '$cmd' not found in PATH." >&2
    exit 1
  fi
done

yq_version="$(yq --version 2>&1)"
if ! echo "$yq_version" | grep -q 'mikefarah/yq' || \
   ! echo "$yq_version" | grep -Eq 'version v?([4-9]|[1-9][0-9]+)\.'; then
  echo "Error: this script requires mikefarah/yq v4+ (https://github.com/mikefarah/yq)." >&2
  echo "Found: $yq_version" >&2
  echo "Install it, e.g.: sudo wget -qO /usr/local/bin/yq https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 && sudo chmod +x /usr/local/bin/yq" >&2
  echo "Make sure it comes before the Python yq in PATH (check with 'which -a yq')." >&2
  exit 1
fi

# Output directory
output_dir="${SCRIPT_DIR}/resources"

# Source directory where the resources.yaml metadata file is located
# it drives the menu on the home page.
src_lib_dir="${SCRIPT_DIR}/../src/lib"

# Preserve historical per-version YAML on disk unless explicitly wiping.
# Set FORCE_CLEAN_RESOURCES=1 to delete and recreate the resources directory.
if [ "${FORCE_CLEAN_RESOURCES:-0}" = "1" ]; then
  if [ -d "$output_dir" ]; then
    echo "FORCE_CLEAN_RESOURCES=1: removing '$output_dir/' ..."
    rm -rf "$output_dir"
  fi
else
  echo "Preserving existing files under '$output_dir/' (unset FORCE_CLEAN_RESOURCES or use FORCE_CLEAN_RESOURCES=0)."
fi

mkdir -p "$output_dir"

uv --project ${SCRIPT_DIR} sync --all-groups

# YAML dictionary for CRD versions + group + kind
crd_meta_file="$src_lib_dir/resources.yaml"
crd_meta_tmp_file="$src_lib_dir/resources_tmp.yaml"

# Create temp directory for metadata files
temp_dir=$(mktemp -d)
trap "rm -rf $temp_dir" EXIT

# Get installed manifests
manifests_file="$src_lib_dir/manifests.yaml"
kubectl get -n eda-system manifests -o yaml > "$manifests_file"

# Function to process a single CRD
process_crd() {
  local crd_name="$1"
  local output_dir="$2"
  local temp_dir="$3"
  local manifests="$(cat $4)"

  echo "Processing $crd_name"

  crd_dir="$output_dir/$crd_name"
  mkdir -p "$crd_dir"

  # get full CRD in yaml
  crd_yaml=$(kubectl get crd "$crd_name" -o yaml)

  # metadata
  group=$(echo "$crd_yaml" | yq eval '.spec.group')
  kind=$(echo "$crd_yaml" | yq eval '.spec.names.kind')
  versions=$(echo "$crd_yaml" | yq eval '.spec.versions[].name' | xargs)

  # temp file for this CRD
  tmp_file="$temp_dir/$crd_name.yaml"
  > "$tmp_file"

  # add CRD entry (2 spaces indent under group)
  echo "- name: $crd_name" >> "$tmp_file"
  echo "  group: $group" >> "$tmp_file"
  echo "  kind: $kind" >> "$tmp_file"
  echo "  versions:" >> "$tmp_file"

  # per-version loop
  for version in $versions; do
    deprecated=$(echo "$crd_yaml" | yq eval ".spec.versions[] | select(.name == \"$version\") | .deprecated")
    if [ -z "$deprecated" ] || [ "$deprecated" == "null" ]; then
      deprecated=false
    fi

    # 4 spaces for version list
    echo "    - name: $version" >> "$tmp_file"
    echo "      deprecated: $deprecated" >> "$tmp_file"

    appVersion=$(echo "$manifests" | yq eval ".items[] | select(.metadata.name == \"$group\" and .spec.version == \"$version\") | .metadata.annotations.[\"appstore.eda.nokia.com/version-value\"]")
    if [ -n "$appVersion" ]; then
      echo "      appVersion: $appVersion" >> "$tmp_file"
    fi

    # extract only this version block
    echo "$crd_yaml" \
      | yq eval ".spec.versions[] | select(.name == \"$version\")" \
      | yq eval -P > "$crd_dir/$version.yaml"
  done
}

# Get all CRD names and process them concurrently
crd_names=()
while IFS= read -r crd_name; do
  # populate list with EDA CRDs
  if [[ "$crd_name" == *".eda.nokia.com"* ]]; then
    crd_names+=("$crd_name")
  else
    echo "Skipping $crd_name"
  fi
done < <(kubectl get crds -o custom-columns=NAME:.metadata.name --no-headers)

# parallel CRD processing
echo
export -f process_crd
printf "%s\n" "${crd_names[@]}" \
  | xargs -P64 -I{} bash -c 'process_crd "$1" "$2" "$3" "$4"' _ {} "$output_dir" "$temp_dir" "$manifests_file"

rm -rf "$manifests_file"

# Filter out files ending with 'states.eda.nokia.com.yaml' and cat only the non-states files
find "$temp_dir" -name "*.yaml" -not -name "*states.*.eda.nokia.com.yaml" -exec cat {} \; \
  | yq eval 'group_by(.group) | map({(.[0].group): (. | sort_by(.name))}) | .[] as $first | $first' > "$crd_meta_tmp_file"

# Merging new CRD metadata into existing (if necessary)
if [ -f "$crd_meta_file" ]; then
  echo
  echo "Merging meta file with new information..."
  uv run ${SCRIPT_DIR}/merge-crds.py "$crd_meta_file" "$crd_meta_tmp_file" > "$crd_meta_file.tmp" \
    && mv "$crd_meta_file.tmp" "$crd_meta_file"
  rm -rf "$crd_meta_tmp_file"
else
  mv "$crd_meta_tmp_file" "$crd_meta_file"
fi

# Sort the top-level groups alphabetically
yq eval 'to_entries | sort_by(.key) | from_entries' -i "$crd_meta_file"

echo
echo "CRDs saved in $output_dir"
echo "CRD metadata written to $(realpath $crd_meta_file)"
