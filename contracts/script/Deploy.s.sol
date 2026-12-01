// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {RoomKeys} from "../src/RoomKeys.sol";
import {RoomAccess} from "../src/RoomAccess.sol";
import {SplitterFactory} from "../src/RoomFeeSplitter.sol";
import {RoomsSwapRouter} from "../src/RoomsSwapRouter.sol";

/// Deploys RoomKeys, RoomAccess, SplitterFactory and RoomsSwapRouter on Elysium mainnet (chain 99901).
///   OWNER            admin (use a Safe); required on mainnet, defaults to the deployer elsewhere
///   TREASURY         receives the protocol fee and the treasury share of swap fees; required on mainnet
///   KEY_START_PRICE  price of a room's first key, in HYPE wei (e.g. 0.1 HYPE = 100000000000000000); required on mainnet
///   WETH             wrapped native coin for the splitters (defaults to Elysium's WHYPE)
///   POOL_MANAGER     Uniswap v4 PoolManager the swap router trades through (defaults to Elysium's)
contract Deploy is Script {
    uint256 constant ELYSIUM = 99901;
    address constant ELYSIUM_WHYPE = 0x0269031ace34a7821e9D9980d087c35cE7c19EEF;
    address constant ELYSIUM_POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;

    function run() external {
        address deployer = msg.sender;
        if (block.chainid == ELYSIUM) {
            require(vm.envOr("OWNER", address(0)) != address(0), "Set OWNER (the admin; use a Safe) for mainnet");
            require(vm.envOr("TREASURY", address(0)) != address(0), "Set TREASURY for mainnet");
            require(vm.envOr("KEY_START_PRICE", uint256(0)) != 0, "Set KEY_START_PRICE (first key's price in HYPE wei) for mainnet");
        }
        address owner = vm.envOr("OWNER", deployer);
        address treasury = vm.envOr("TREASURY", owner);
        uint256 startPrice = vm.envOr("KEY_START_PRICE", uint256(0.002 ether));
        address weth = vm.envOr("WETH", ELYSIUM_WHYPE);
        IPoolManager pm = IPoolManager(vm.envOr("POOL_MANAGER", ELYSIUM_POOL_MANAGER));
        require(address(pm).code.length > 0, "No Uniswap v4 PoolManager at POOL_MANAGER");

        vm.startBroadcast();
        RoomKeys keys = new RoomKeys(owner, treasury, startPrice);
        RoomAccess access = new RoomAccess(keys);
        SplitterFactory splitters = new SplitterFactory(keys, weth, treasury, owner);
        RoomsSwapRouter router = new RoomsSwapRouter(pm, splitters);
        vm.stopBroadcast();

        console.log("NEXT_PUBLIC_KEYS_ADDRESS=%s", address(keys));
        console.log("NEXT_PUBLIC_ROOM_ACCESS_ADDRESS=%s", address(access));
        console.log("NEXT_PUBLIC_SPLITTER_FACTORY_ADDRESS=%s", address(splitters));
        console.log("NEXT_PUBLIC_SWAP_ROUTER_ADDRESS=%s", address(router));
        console.log("NEXT_PUBLIC_KEY_START_PRICE=%s", startPrice);
        console.log("START_BLOCK=%s", block.number);
    }
}
