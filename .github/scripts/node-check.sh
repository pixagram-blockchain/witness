#!/usr/bin/env bash
# What the node check does to the node of this setup, one step per command:
#
#   node-check.sh describe   print the node's service, container and image, read from the compose file
#   node-check.sh start      pull the node's image and start the node
#   node-check.sh wait       wait until the node follows the head of the chain
#   node-check.sh verify     check its version, that it holds the public node's block, that it keeps following
#   node-check.sh upgrade    apply the compose file of the current checkout to a running older setup,
#                            the way the README's upgrade sections do
#   node-check.sh logs       print the end of the node's log
#
# The node is the service that opens the P2P port (2001). Its name, its container and its image are
# read from the compose file of the current directory, so nothing here depends on what they are called.
set -euo pipefail

PUBLIC_NODE=${PUBLIC_NODE:-https://api.pixagram.com}

rpc() { curl -s -m 20 -X POST "$1" -H 'Content-Type: application/json' \
          -d "{\"jsonrpc\":\"2.0\",\"method\":\"$2\",\"params\":$3,\"id\":1}"; }
head_of() { rpc "$1" condenser_api.get_dynamic_global_properties '[]' | jq -r '.result.head_block_number // 0' 2>/dev/null || echo 0; }
say() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >> "$GITHUB_STEP_SUMMARY"; }

describe() {
  local json
  json=$(docker compose config --format json)
  SERVICE=$(jq -r '.services | to_entries[] | select(any(.value.ports[]?; .target == 2001)) | .key' <<<"$json")
  [ -n "$SERVICE" ] || { echo "No service of the compose file opens the P2P port 2001."; exit 1; }
  CONTAINER=$(jq -r --arg s "$SERVICE" '.services[$s].container_name' <<<"$json")
  NODE_IMAGE=$(jq -r --arg s "$SERVICE" '.services[$s].image' <<<"$json")
}
node_url() { echo "http://$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CONTAINER"):7777"; }
restarts() { docker inspect -f '{{.RestartCount}}' "$CONTAINER"; }

cmd_describe() { describe; echo "service $SERVICE, container $CONTAINER, image $NODE_IMAGE"; }

cmd_start() {
  describe
  echo "service $SERVICE, container $CONTAINER, image $NODE_IMAGE"
  docker compose pull "$SERVICE"
  docker compose up -d "$SERVICE"
  docker compose ps
}

cmd_wait() {
  describe
  local started mine theirs
  started=$(date +%s)
  for _ in $(seq 1 480); do                        # two hours at most
    if [ "$(restarts)" != 0 ]; then echo "The node stopped and was restarted $(restarts) time(s)."; exit 1; fi
    mine=$(head_of "$(node_url)"); mine=${mine:-0}
    theirs=$(head_of "$PUBLIC_NODE"); theirs=${theirs:-0}
    echo "$(date -u +%T)  node $mine  chain $theirs"
    if [ "$theirs" -gt 0 ] && [ "$mine" -ge $((theirs - 3)) ]; then
      say "$NODE_IMAGE caught up in $(( ($(date +%s) - started) / 60 )) minutes."
      return 0
    fi
    sleep 15
  done
  echo "The node did not catch up."; exit 1
}

cmd_verify() {
  describe
  local node want num id theirs same first last
  node=$(node_url)

  # the version the compose file pins (the tag of the node's image), a mainnet build
  want=${NODE_IMAGE##*:}
  rpc "$node" database_api.get_version '{}' | tee version.json; echo
  test "$(jq -r .result.blockchain_version version.json)" = "$want"
  test "$(jq -r .result.node_type version.json)" = mainnet

  # the same block as the public node at the same height
  same=no
  for _ in $(seq 1 10); do
    rpc "$node" database_api.get_dynamic_global_properties '{}' > mine.json
    num=$(jq -r .result.head_block_number mine.json); id=$(jq -r .result.head_block_id mine.json)
    sleep 6                                        # let the public node have that block for sure
    theirs=$(rpc "$PUBLIC_NODE" block_api.get_block "{\"block_num\":$num}" | jq -r '.result.block.block_id // empty')
    echo "block $num: node $id, public node ${theirs:-none}"
    if [ -n "$theirs" ] && [ "$theirs" = "$id" ]; then same=yes; break; fi
  done
  test "$same" = yes

  # it keeps following: ten more blocks within a minute (a block every 3 seconds), without a restart
  first=$(rpc "$node" database_api.get_dynamic_global_properties '{}' | jq -r .result.head_block_number)
  sleep 60
  last=$(rpc "$node" database_api.get_dynamic_global_properties '{}' | jq -r .result.head_block_number)
  echo "blocks $first to $last in a minute"
  test $((last - first)) -ge 10
  test "$(restarts)" = 0
  say "$NODE_IMAGE as $SERVICE: block $num is $id, as on the public node; $((last - first)) blocks in the next minute."
}

# The upgrade of the README: the compose file of the current checkout replaces the one the running
# containers were started from. The image is pulled while the old node still runs, so that a pull
# that fails leaves it running. `down --remove-orphans` also stops a node whose service was renamed.
cmd_upgrade() {
  describe
  echo "upgrading to service $SERVICE, container $CONTAINER, image $NODE_IMAGE"
  docker compose pull "$SERVICE"
  docker compose down --remove-orphans
  HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run -T --rm --no-deps "$SERVICE" 2>&1 | tail -n 25
  docker compose up -d "$SERVICE"
  docker compose ps -a
}

cmd_logs() { describe; docker compose logs --no-color --tail=120 "$SERVICE" 2>&1 | cut -c1-400; }

case "${1:-}" in
  describe|start|wait|verify|upgrade|logs) "cmd_$1" ;;
  *) sed -n '2,13p' "$0"; exit 2 ;;
esac
