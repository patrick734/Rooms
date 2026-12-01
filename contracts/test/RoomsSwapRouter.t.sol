// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {FeeTakingHook} from "@uniswap/v4-core/src/test/FeeTakingHook.sol";
import {RoomKeys} from "../src/RoomKeys.sol";
import {SplitterFactory} from "../src/RoomFeeSplitter.sol";
import {RoomsSwapRouter} from "../src/RoomsSwapRouter.sol";

contract RouterToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract RoomsSwapRouterTest is Test {
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    PoolManager manager;
    PoolModifyLiquidityTest lp;
    SplitterFactory splitters;
    RoomsSwapRouter router;
    RouterToken coin;
    RouterToken stock;
    address host = makeAddr("host");
    address user = makeAddr("user");
    address splitter;

    function setUp() public {
        manager = new PoolManager(address(this));
        lp = new PoolModifyLiquidityTest(manager);
        RoomKeys keys = new RoomKeys(address(this), address(this), 0.1 ether);
        splitters = new SplitterFactory(keys, address(0), makeAddr("treasury"), address(this));
        router = new RoomsSwapRouter(manager, splitters);
        coin = new RouterToken("Room coin", "ROOM");
        stock = new RouterToken("Tokenized NVDA", "NVDA");
        splitter = splitters.predict(host);
    }

    receive() external payable {}

    // ------------------------------------------------------------------ helpers

    function _pool(address quoteAsset, IHooks hooks) internal returns (PoolKey memory k) {
        (address a, address b) = address(coin) < quoteAsset ? (address(coin), quoteAsset) : (quoteAsset, address(coin));
        k = PoolKey({currency0: Currency.wrap(a), currency1: Currency.wrap(b), fee: 20_000, tickSpacing: 200, hooks: hooks});
        manager.initialize(k, SQRT_PRICE_1_1);
        coin.mint(address(this), 1e30);
        coin.approve(address(lp), type(uint256).max);
        uint256 value;
        if (quoteAsset == address(0)) {
            value = 2e22;
            vm.deal(address(this), 1e23);
        } else {
            stock.mint(address(this), 1e30);
            stock.approve(address(lp), type(uint256).max);
        }
        lp.modifyLiquidity{value: value}(k, ModifyLiquidityParams({tickLower: -887_200, tickUpper: 887_200, liquidityDelta: SafeCast.toInt256(1e22), salt: 0}), "");
    }

    function _quote(PoolKey memory k, bool buy, uint256 amountIn) internal returns (uint256 out) {
        try router.quote(k, address(coin), buy, amountIn) {
            revert("quote should revert");
        } catch (bytes memory err) {
            // QuoteResult(uint256): 4-byte selector, then the amount.
            bytes4 sel;
            assembly {
                sel := mload(add(err, 32))
                out := mload(add(err, 36))
            }
            require(sel == RoomsSwapRouter.QuoteResult.selector, "unexpected quote error");
        }
    }

    function _fundUser(uint256 stockAmount, uint256 coinAmount) internal {
        stock.mint(user, stockAmount);
        coin.mint(user, coinAmount);
        vm.startPrank(user);
        stock.approve(address(router), type(uint256).max);
        coin.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ stock-quoted pools (Montra)

    function test_buy_withStock_feeToSplitter() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        _fundUser(10 ether, 0);
        uint256 quoted = _quote(k, true, 10 ether);

        vm.prank(user);
        uint256 out = router.swap(k, address(coin), true, 10 ether, quoted, host, block.timestamp);

        assertEq(out, quoted, "quote matches the swap");
        assertEq(coin.balanceOf(user), out);
        assertEq(stock.balanceOf(user), 0, "spent everything");
        assertEq(stock.balanceOf(splitter), 0.1 ether, "1% room fee to the host's splitter");
        assertApproxEqRel(out, 9.69 ether, 0.01e18); // 9.9 swapped, less the 2% pool fee and a little impact
        _assertRouterEmpty();
    }

    function test_sell_forStock_feeFromOutput() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        _fundUser(0, 10 ether);
        uint256 quoted = _quote(k, false, 10 ether);

        vm.prank(user);
        uint256 out = router.swap(k, address(coin), false, 10 ether, quoted, host, block.timestamp);

        assertEq(out, quoted);
        assertEq(stock.balanceOf(user), out);
        assertEq(coin.balanceOf(user), 0);
        // The fee is 1% of the gross output, so user + fee = gross, and fee = gross / 100.
        uint256 fee = stock.balanceOf(splitter);
        assertEq(fee, (out + fee) / 100);
        _assertRouterEmpty();
    }

    function test_buy_partialFill_feeOnlyOnWhatThePoolTook() public {
        // A thin pool with liquidity only around the price: a big buy runs out of it and stops early.
        (address a, address b) = address(coin) < address(stock) ? (address(coin), address(stock)) : (address(stock), address(coin));
        PoolKey memory k = PoolKey({currency0: Currency.wrap(a), currency1: Currency.wrap(b), fee: 3000, tickSpacing: 60, hooks: IHooks(address(0))});
        manager.initialize(k, SQRT_PRICE_1_1);
        coin.mint(address(this), 1e24);
        stock.mint(address(this), 1e24);
        coin.approve(address(lp), type(uint256).max);
        stock.approve(address(lp), type(uint256).max);
        lp.modifyLiquidity(k, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1e20, salt: 0}), "");

        _fundUser(1000 ether, 0);
        vm.prank(user);
        uint256 out = router.swap(k, address(coin), true, 1000 ether, 0, host, block.timestamp);

        uint256 left = stock.balanceOf(user);
        uint256 fee = stock.balanceOf(splitter);
        uint256 paid = 1000 ether - left - fee;
        assertGt(left, 0, "unused input came back");
        assertLt(paid, 990 ether, "the pool took less than offered");
        assertEq(fee, (paid * 100) / 9900, "fee is 1% of what was actually spent, fee included");
        assertGt(out, 0);
        _assertRouterEmpty();
    }

    function test_emitsRoomSwapWithExactAmounts() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        _fundUser(5 ether, 0);
        uint256 quoted = _quote(k, true, 5 ether);
        vm.expectEmit(true, true, true, true, address(router));
        emit RoomsSwapRouter.RoomSwap(user, host, address(coin), address(stock), true, 5 ether, quoted, 0.05 ether);
        vm.prank(user);
        router.swap(k, address(coin), true, 5 ether, 0, host, block.timestamp);
    }

    // ------------------------------------------------------------------ HYPE-quoted pools

    function test_buy_withHype() public {
        PoolKey memory k = _pool(address(0), IHooks(address(0)));
        vm.deal(user, 3 ether);
        uint256 quoted = _quote(k, true, 3 ether);
        vm.prank(user);
        uint256 out = router.swap{value: 3 ether}(k, address(coin), true, 3 ether, quoted, host, block.timestamp);
        assertEq(coin.balanceOf(user), out);
        assertEq(user.balance, 0);
        assertEq(splitter.balance, 0.03 ether, "fee in HYPE, before the splitter even exists");
        _assertRouterEmpty();
    }

    function test_sell_forHype() public {
        PoolKey memory k = _pool(address(0), IHooks(address(0)));
        _fundUser(0, 4 ether);
        uint256 quoted = _quote(k, false, 4 ether);
        vm.prank(user);
        uint256 out = router.swap(k, address(coin), false, 4 ether, quoted, host, block.timestamp);
        assertEq(user.balance, out);
        assertEq(splitter.balance, (out + splitter.balance) / 100);
        _assertRouterEmpty();
    }

    function test_hypeFeeReachesTheSplitterOnceItIsCreated() public {
        PoolKey memory k = _pool(address(0), IHooks(address(0)));
        vm.deal(user, 1 ether);
        vm.prank(user);
        router.swap{value: 1 ether}(k, address(coin), true, 1 ether, 0, host, block.timestamp);
        address created = splitters.create(host);
        assertEq(created, splitter);
        assertEq(created.balance, 0.01 ether);
    }

    // ------------------------------------------------------------------ hooks, guards

    function test_buy_throughFeeTakingHook() public {
        address hookAddr = address(
            uint160(
                Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                    | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
            )
        );
        vm.etch(hookAddr, address(new FeeTakingHook(manager)).code);
        coin.mint(address(manager), 1e24);
        stock.mint(address(manager), 1e24);
        PoolKey memory k = _pool(address(stock), IHooks(hookAddr));
        _fundUser(10 ether, 0);
        uint256 quoted = _quote(k, true, 10 ether);
        vm.prank(user);
        uint256 out = router.swap(k, address(coin), true, 10 ether, quoted, host, block.timestamp);
        assertEq(out, quoted, "the quote includes the hook's cut");
        assertEq(coin.balanceOf(user), out);
        _assertRouterEmpty();
    }

    function test_revert_slippage() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        _fundUser(10 ether, 0);
        uint256 quoted = _quote(k, true, 10 ether);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(RoomsSwapRouter.Slippage.selector, quoted, quoted + 1));
        router.swap(k, address(coin), true, 10 ether, quoted + 1, host, block.timestamp);
    }

    function test_revert_expired() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        _fundUser(1 ether, 0);
        vm.prank(user);
        vm.expectRevert(RoomsSwapRouter.Expired.selector);
        router.swap(k, address(coin), true, 1 ether, 0, host, block.timestamp - 1);
    }

    function test_revert_wrongValue() public {
        PoolKey memory k = _pool(address(0), IHooks(address(0)));
        vm.deal(user, 2 ether);
        vm.prank(user);
        vm.expectRevert(RoomsSwapRouter.WrongValue.selector);
        router.swap{value: 1 ether}(k, address(coin), true, 2 ether, 0, host, block.timestamp);

        PoolKey memory s = _pool(address(stock), IHooks(address(0)));
        _fundUser(1 ether, 0);
        vm.prank(user);
        vm.expectRevert(RoomsSwapRouter.WrongValue.selector);
        router.swap{value: 1 ether}(s, address(coin), true, 1 ether, 0, host, block.timestamp);
    }

    function test_revert_coinNotInPool() public {
        PoolKey memory k = _pool(address(stock), IHooks(address(0)));
        RouterToken other = new RouterToken("Other", "OTH");
        vm.expectRevert(RoomsSwapRouter.NotInPool.selector);
        router.swap(k, address(other), true, 1 ether, 0, host, block.timestamp);
    }

    function test_unlockCallback_onlyPoolManager() public {
        vm.expectRevert(RoomsSwapRouter.NotPoolManager.selector);
        router.unlockCallback("");
    }

    function test_rejectsStrayHype() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function testFuzz_roundTrip(uint96 raw, bool hype) public {
        uint256 amount = bound(uint256(raw), 0.001 ether, 500 ether);
        PoolKey memory k = _pool(hype ? address(0) : address(stock), IHooks(address(0)));
        if (hype) vm.deal(user, amount);
        _fundUser(hype ? 0 : amount, 0);

        vm.prank(user);
        uint256 got = router.swap{value: hype ? amount : 0}(k, address(coin), true, amount, 0, host, block.timestamp);
        assertEq(coin.balanceOf(user), got);
        vm.prank(user);
        uint256 back = router.swap(k, address(coin), false, got, 0, host, block.timestamp);
        assertLt(back, amount, "fees and the pool's cut mean a round trip returns less");
        _assertRouterEmpty();
    }

    function _assertRouterEmpty() internal view {
        assertEq(coin.balanceOf(address(router)), 0, "router holds no coin");
        assertEq(stock.balanceOf(address(router)), 0, "router holds no stock");
        assertEq(address(router).balance, 0, "router holds no HYPE");
    }
}
