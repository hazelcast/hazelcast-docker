#!/usr/bin/env bash

set -o errexit -o nounset -o pipefail ${RUNNER_DEBUG:+-x}

function echoinfo() {
  echo "$@" >&2
}

function run_curl() {
  curl \
    --fail \
    --silent \
    --show-error \
    --retry 5 \
    --retry-delay 2 \
    "$@"
}

# Returns an output _like_:
# - 5, 5-jdk21, 5.5, 5.5-jdk21, 5.5.0, 5.5.0-jdk21, latest, latest-jdk21
# - 5-jdk11, 5.3.7, 5.3.7-jdk11, latest-jdk11
# - 5-jdk17, 5.5-jdk17, 5.5.0-jdk17, latest-jdk17
function get_formatted_latest_docker_tags() {
  local repo_name=$1
  local page=1
  local tags=""
  local token=$(get_docker_access_token)

  while true; do
    local response
    echoinfo "Fetching tags for ${repo_name} (page ${page})..."
    response=$(run_curl \
      --header "Authorization: Bearer ${token}" \
      "https://hub.docker.com/v2/repositories/$repo_name/tags/?page=${page}&page_size=100")
    local current_tags=$(
      echo "${response}" | jq \
        --raw-output \
        '.results | group_by(.digest) | .[] | {image: .[0].name, tags: [.[].name]}'
    )
    local tags="${tags}${current_tags}"
    local has_next=$(
      echo "${response}" | jq \
        --raw-output \
        '.next'
    )
    if [[ "$has_next" == "null" ]]; then
      break
    else
      page=$((page + 1))
    fi
  done

  local latest_tags=$(
    echo "${tags}" | jq \
      --slurp \
      --raw-output \
      '.[] | select(any(.tags[]; match("^5\\..(-slim)?$|latest")))'
  )

  echo "${latest_tags}" | jq \
    --slurp \
    --raw-output \
    '.[] | " - " + (.tags | sort_by(.) | join(", "))' | sort -V
}

# https://docs.docker.com/reference/api/hub/latest/#tag/authentication-api/operation/AuthCreateAccessToken
function get_docker_access_token() {
  echoinfo "Requesting Docker Hub access token..."
  run_curl \
    --header "Content-Type: application/json" \
    --data "{\"identifier\":\"${USERNAME}\",\"secret\":\"${PASSWORD}\"}" \
    https://hub.docker.com/v2/auth/token |
    jq \
      --raw-output \
      '.access_token'
}

function fill_readme_with_tags() {
   local filename=$1
   local repo_name=$2
   local matching_line="$3"
   local tags_file="tags-$(basename "$repo_name").md"
   get_formatted_latest_docker_tags "$repo_name" > "$tags_file"

   sed -i -e "/$matching_line/ {
a\\

a\\
#### Latest Versions
a\\

r $tags_file
    }" "$filename"

   rm "$tags_file"
}

cp README.md README-docker.md
fill_readme_with_tags README-docker.md "${NAMESPACE}/${OSS_IMAGE_NAME}" "### Hazelcast Versions"
fill_readme_with_tags README-docker.md "${NAMESPACE}/${EE_IMAGE_NAME}" "### Hazelcast Enterprise Versions"
