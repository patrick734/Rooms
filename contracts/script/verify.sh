#!/usr/bin/env bash
# Verifies the four Rooms contracts on the Elysium explorer (Blockscout), reading addresses and settings from
# deployments/elysium.json.
#
#   ./script/verify.sh
set -euo pipefail
cd "$(dirname "$0")/.."
J=deployments/elysium.json
get() { python3 -c "import json;print(json.load(open('$J'))['$1'])"; }
OWNER=$(get owner); TREASURY=$(get treasury); PRICE=$(get keyStartPrice)
KEYS=$(get RoomKeys); ACCESS=$(get RoomAccess); FACTORY=$(get SplitterFactory); ROUTER=$(get RoomsSwapRouter)
WHYPE=${WETH:-0x0269031ace34a7821e9D9980d087c35cE7c19EEF}
PM=${POOL_MANAGER:-0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1}
V=(--chain 99901 --verifier blockscout --verifier-url https://elysium.kinetiq.xyz/api/ --watch)
forge verify-contract "$KEYS" src/RoomKeys.sol:RoomKeys "${V[@]}" --constructor-args "$(cast abi-encode 'constructor(address,address,uint256)' "$OWNER" "$TREASURY" "$PRICE")"
forge verify-contract "$ACCESS" src/RoomAccess.sol:RoomAccess "${V[@]}" --constructor-args "$(cast abi-encode 'constructor(address)' "$KEYS")"
forge verify-contract "$FACTORY" src/RoomFeeSplitter.sol:SplitterFactory "${V[@]}" --constructor-args "$(cast abi-encode 'constructor(address,address,address,address)' "$KEYS" "$WHYPE" "$TREASURY" "$OWNER")"
forge verify-contract "$ROUTER" src/RoomsSwapRouter.sol:RoomsSwapRouter "${V[@]}" --constructor-args "$(cast abi-encode 'constructor(address,address)' "$PM" "$FACTORY")"
echo "Explorer: https://elysium.kinetiq.xyz/explorer/address/$KEYS"
