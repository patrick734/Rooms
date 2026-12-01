// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {RoomKeys} from "../../src/RoomKeys.sol";
import {RoomAccess} from "../../src/RoomAccess.sol";
import {SplitterFactory} from "../../src/RoomFeeSplitter.sol";
import {RoomsSwapRouter} from "../../src/RoomsSwapRouter.sol";

contract LocalToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/**
 * Local end-to-end chain for the in-room swap flow (anvil only): a v4 PoolManager, Rooms' contracts, and a room coin
 * with pools against a tokenized stock (deepest), HYPE and a 6-decimal USD stablecoin.
 *   1 COIN = 1 STK,  1 COIN = 0.01 HYPE,  1 HYPE = 40 USD,  1 STK = 150 USD
 *
 *   anvil --balance 10000000 &
 *   forge script script/local/LocalSwap.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key 0>
 */
contract LocalSwap is Script {
    PoolManager manager;
    PoolModifyLiquidityTest lp;

    function run() external {
        address user = vm.envOr("USER", address(0x70997970C51812dc3A010C7d01b50e0d17dc79C8));
        vm.startBroadcast();
        address me = msg.sender;
        manager = new PoolManager(me);
        lp = new PoolModifyLiquidityTest(manager);
        RoomKeys keys = new RoomKeys(me, me, 0.1 ether);
        RoomAccess access = new RoomAccess(keys);
        SplitterFactory splitters = new SplitterFactory(keys, address(0), me, me);
        RoomsSwapRouter router = new RoomsSwapRouter(manager, splitters);

        LocalToken coin = new LocalToken("Room coin", "ROOM", 18);
        LocalToken stock = new LocalToken("Tokenized stock", "STK", 18);
        LocalToken usd = new LocalToken("USD coin", "USDX", 6);
        coin.mint(me, 1e30);
        stock.mint(me, 1e30);
        usd.mint(me, 1e30);
        coin.approve(address(lp), type(uint256).max);
        stock.approve(address(lp), type(uint256).max);
        usd.approve(address(lp), type(uint256).max);

        _pool(address(coin), address(stock), 1, 1, 1e22, 0);
        _pool(address(coin), address(0), 1, 100, 1e20, 20 ether);
        _pool(address(0), address(usd), 40e6, 1e18, 1e16, 2000 ether);
        _pool(address(stock), address(usd), 150e6, 1e18, 1e16, 0);

        coin.mint(user, 1e24);
        stock.mint(user, 1e24);
        vm.stopBroadcast();

        console.log("POOL_MANAGER", address(manager));
        console.log("KEYS", address(keys));
        console.log("ROOM_ACCESS", address(access));
        console.log("SPLITTER_FACTORY", address(splitters));
        console.log("SWAP_ROUTER", address(router));
        console.log("COIN", address(coin));
        console.log("STOCK", address(stock));
        console.log("USD", address(usd));
    }

    /// @dev Full-range pool where 1 whole `a` is worth num/den raw units of `b` per raw unit of `a`.
    function _pool(address a, address b, uint256 num, uint256 den, uint256 liquidity, uint256 value) internal {
        (address c0, address c1, uint256 n, uint256 d) = a < b ? (a, b, num, den) : (b, a, den, num);
        uint160 sqrtPrice = uint160(Math.sqrt(Math.mulDiv(n, 1 << 192, d)));
        PoolKey memory k = PoolKey({currency0: Currency.wrap(c0), currency1: Currency.wrap(c1), fee: 3000, tickSpacing: 60, hooks: IHooks(address(0))});
        manager.initialize(k, sqrtPrice);
        lp.modifyLiquidity{value: value}(k, ModifyLiquidityParams({tickLower: -887_220, tickUpper: 887_220, liquidityDelta: int256(liquidity), salt: 0}), "");
    }
}
