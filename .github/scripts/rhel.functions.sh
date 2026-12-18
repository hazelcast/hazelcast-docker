# shellcheck source=../.github/scripts/logging.functions.sh
. .github/scripts/logging.functions.sh

__get_certification_project_image_request()
{
  local image_id=$1
  local api_key=$2
  local operation=$3

  # https://catalog.redhat.com/api/containers/docs/endpoints/RESTGetImageRequestsByImageId.html
  curl --fail \
    --silent \
    --show-error \
    --header "X-API-KEY: ${api_key}" \
    "https://catalog.redhat.com/api/containers/v1/images/id/${image_id}/requests?filter=operation==${operation}" || return
}

__get_image_tags()
{
  local image_id=$1
  local api_key=$2

  local response
  # https://catalog.redhat.com/api/containers/docs/endpoints/RESTGetImage.html
  response=$( \
    curl --fail \
      --silent \
      --show-error \
      --header "X-API-KEY: ${api_key}" \
      "https://catalog.redhat.com/api/containers/v1/images/id/${image_id}") || return

  jq --raw-output '[.repositories[].tags[].name] | unique | .[]' <<< "${response}" || return
}

# Looks up a Pyxis image ID by digest within a certification project
get_image_id_by_digest()
{
  local project_id=$1
  local digest=$2
  local api_key=$3

  # https://catalog.redhat.com/api/containers/docs/endpoints/RESTGetCertProjectsForProductListing.html
  response=$( \
    curl --fail \
        --silent \
        --show-error \
        --header "X-API-KEY: ${api_key}" \
        "https://catalog.redhat.com/api/containers/v1/projects/certification/id/${project_id}/images?filter=docker_image_digest==${digest};deleted!=true") || return

  jq --raw-output '.data[0]._id' <<< "${response}" || return
}

__sync_tags()
{
  local project_id=$1
  local image_id=$2
  local api_key=$3

  # https://catalog.redhat.com/api/containers/docs/endpoints/RESTPostImageRequestByCertProjectId.html
  curl --fail \
        --silent \
        --show-error \
        --header "X-API-KEY: ${api_key}" \
        --header 'Content-Type: application/json' \
        --data "{\"image_id\":\"${image_id}\" , \"operation\" : \"sync-tags\" }" \
        "https://catalog.redhat.com/api/containers/v1/projects/certification/id/${project_id}/requests/images"

  return 0
}

contains_all_expected_tags() {
  local expected_tags=$1
  local actual_tags=$2

  for expected_tag in ${expected_tags}
  do
    if __contains_expected_tag "${expected_tag}" "${actual_tags}"; then
      echodebug "${expected_tag} found in:
${actual_tags}"
    else
      echo "${expected_tag} not found in:
${actual_tags}"
      return 1
    fi
  done

  return 0
}

__contains_expected_tag() {
  local expected_tag=$1
  local actual_tags=$2

  for actual_tag in ${actual_tags}
  do
    if [[ "${expected_tag}" == "${actual_tag}" ]]; then
      echodebug "${expected_tag} found in:
${actual_tags}"
      return 0
    fi
  done

  echo "${expected_tag} not found in:
${actual_tags}"
  return 1
}

# Blocks/waits until the specified image operation is completed
__await_image_operation()
{
  local image_id=$1
  local api_key=$2
  local operation=$3

  while true; do
    local request
    request=$(__get_certification_project_image_request "${image_id}" "${api_key}" "${operation}") || return
    
    # Print request for status purposes
    jq <<< "${request}"

    local status
    status=$(jq --raw-output --exit-status '.data[-1].status' <<< "${request}") || return

    # Check the status of the most recent repository entry
    case "${status}" in
      "completed")
        echo "Image '${image_id}' ${operation} operation completed"
        return 0
        ;;
      "aborted" | "failed")
        echo_group "Image '${image_id}' failed to complete ${operation}"
        echoerr "$(jq <<< "${request}" || true)"
        echo_group_end
        return 1
        ;;
      *)
        echo "Image '${image_id}' still not finished ${operation} (is ${status}), waiting..."
        sleep 5
        ;;
    esac
  done
}

# Checks image has expected tags - if not, calls "sync-tags" until it does
__check_image_tags()
{
  local project_id=$1
  local image_id=$2
  local api_key=$3
  local expected_tags=$4

  while true; do
    __await_image_operation "${image_id}" "${api_key}" "sync-tags" || return

    local actual_tags
    actual_tags=$(__get_image_tags "${image_id}" "${api_key}") || return

    echodebug "Checking actual tags (${actual_tags}) contains all expected tags (${expected_tags})"

    if contains_all_expected_tags "${expected_tags}" "${actual_tags}"; then
      return 0
    else
      echo "Resyncing tags"
      __sync_tags "${project_id}" "${image_id}" "${api_key}" || return
    fi
  done
}

publish()
{
  local project_id=$1
  local api_key=$2
  local image_source=$3
  local target_repository=$4
  local unique_destination_tag=$5
  local tags_to_push=$6
  local platform=$7

  # Copy new unique tag to RedHat Container Registry
  # Deliberately only copy a single architecture - https://github.com/hazelcast/hazelcast-docker/pull/1042#issuecomment-3141395993
  oras cp \
    --recursive \
    --platform "${platform}" \
    "${image_source}" \
    "${target_repository}:${unique_destination_tag}" || return

  # Run preflight scan
  local preflight_output
  preflight_output=$(preflight check container "${target_repository}:${unique_destination_tag}" \
    --submit \
    --certification-component-id="${project_id}" \
    --docker-config ~/.docker/config.json \
    --pyxis-api-token="${api_key}" \
    2>&1 || true)

  echo "${preflight_output}"

  # Multi-arch images will have multiple image IDs
  local image_ids
  image_ids=$(grep --perl-regexp --only-matching "image id is: \K[a-f0-9]+" <<< "${preflight_output}" || true)

  if [[ -z "${image_ids}" ]]; then
    echoerr "Unable to extract image ID from preflight output:"
    echoerr "${preflight_output}"
    return 1
  fi

  # Await publishing
  # Although we use autopublish, this simply triggers an asynchronous process on the server side
  # To _try_ to attain republish atomicity, we want to await the successful publishing of the new, unique tag _before_ we push (and implicitly replace) the existing tags
  # Otherwise we'd replace a published image with an unpublished one
  local image_id

  while IFS= read -r image_id; do
    __await_image_operation \
      "${image_id}" \
      "${api_key}" \
      "publish" || return
  done <<< "${image_ids}"

  # Copy remaining tags to the RedHat Container Registry
  oras cp \
    --recursive \
    --platform "${platform}" \
    "${image_source}" \
    "${target_repository}:${tags_to_push// /,}" || return

  # Check tags published
  # Just because the tag has been pushed to the registry, does not guarantee it's accessible
  # RedHat has a `sync-tags` operation that is performed asynchronously after publish - and there have been scenarios where this has gone wrong and the tag is not accessible
  # As such, await completion and test
  while IFS= read -r image_id; do
    __check_image_tags \
      "${project_id}" \
      "${image_id}" \
      "${api_key}" \
      "${tags_to_push}" || return
  done <<< "${image_ids}"

  return 0
}
