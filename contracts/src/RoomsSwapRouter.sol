// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SplitterFactory} from "./RoomFeeSplitter.sol";

/**
 * @title RoomsSwapRouter
 * @notice In-room swaps on Elysium. A room's coin trades against its pool's quote asset (a tokenized stock or native
 *         HYPE) in a Uniswap v4 pool; this router swaps straight through the PoolManager and takes the room fee (1%)
 *         in the quote asset, sending it to the host's fee splitter (its CREATE2 address, so fees can arrive before
 *         the splitter is deployed). Buys pay the fee from the input, sells from the output.
 *
 *         Every swap emits RoomSwap with the exact amounts, which is what verified PnL is built from.
 *         `quote` runs the same swap and reverts with the result, so the site can quote any pool without approvals.
 *         The router holds nothing between calls and has no owner.
 */
contract RoomsSwapRouter is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    /// @notice The room fee, in basis points of the quote side of each swap.
    uint256 public constant FEE_BPS = 100;

    IPoolManager public immutable poolManager;
    SplitterFactory public immutable splitters;

    /// @param quoteAmount Quote asset paid (buy, fee included) or received (sell, after the fee).
    event RoomSwap(
        address indexed user, address indexed host, address indexed coin, address quote, bool buy, uint256 quoteAmount, uint256 coinAmount, uint256 fee
    );

    error QuoteResult(uint256 amountOut);
    error NotPoolManager();
    error NotInPool();
    error ZeroAmount();
    error Expired();
    error WrongValue();
    error Slippage(uint256 amountOut, uint256 minOut);
    error Overpaid(uint256 paid, uint256 budget);
    error TransferFailed();

    struct Job {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        address payer; // who provides the input (the router itself; tokens were pulled in first)
        address recipient; // where the output is taken to
        bool quoting;
        bool sell; // a sell pays the room fee from the output (used when quoting)
    }

    constructor(IPoolManager poolManager_, SplitterFactory splitters_) {
        poolManager = poolManager_;
        splitters = splitters_;
    }

    receive() external payable {
        // Only the PoolManager sends HYPE here (native output of a sell, taken to the router first).
        if (msg.sender != address(poolManager)) revert TransferFailed();
    }

    // ------------------------------------------------------------------ swaps

    /**
     * @notice Swap in a room's pool. Buy: spend `amountIn` of the quote asset for the coin. Sell: spend `amountIn` of
     *         the coin for the quote asset. For native HYPE input, send it as msg.value; for tokens, approve first.
     * @param key The coin's v4 pool (coin against its quote asset).
     * @param coin The room's coin (one of the pool's currencies).
     * @param host The room's host: the fee goes to their splitter.
     * @param minOut Least the caller accepts (coin for buys, quote asset after the fee for sells).
     */
    function swap(PoolKey calldata key, address coin, bool buy, uint256 amountIn, uint256 minOut, address host, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (amountIn == 0) revert ZeroAmount();
        (address quoteAsset, bool coinIs0) = _sides(key, coin);
        address splitter = splitters.predict(host);
        address input = buy ? quoteAsset : coin;
        if (input == address(0) ? msg.value != amountIn : msg.value != 0) revert WrongValue();

        // Buys hold the fee back from the input until the pool has taken its part.
        uint256 fee = buy ? (amountIn * FEE_BPS) / BPS : 0;
        uint256 spend = amountIn - fee;
        if (input != address(0)) IERC20(input).safeTransferFrom(msg.sender, address(this), amountIn);

        // Buying the coin means swapping toward it: zeroForOne when the coin is currency1.
        bool zeroForOne = buy ? !coinIs0 : coinIs0;
        Job memory job = Job({
            key: key,
            zeroForOne: zeroForOne,
            amountIn: spend,
            payer: address(this),
            recipient: buy ? msg.sender : address(this),
            quoting: false,
            sell: !buy
        });
        (uint256 paid, uint256 out) = abi.decode(poolManager.unlock(abi.encode(job)), (uint256, uint256));

        uint256 quoteAmount;
        if (buy) {
            // An exact-input swap only stops early if the pool runs out of liquidity. Then the fee is charged on what
            // the pool took, and the rest of the input goes back.
            if (paid < spend) fee = (paid * FEE_BPS) / (BPS - FEE_BPS);
            _pay(quoteAsset, splitter, fee);
            _pay(input, msg.sender, amountIn - paid - fee);
            amountOut = out;
            quoteAmount = paid + fee;
        } else {
            if (paid < spend) _pay(input, msg.sender, spend - paid);
            fee = (out * FEE_BPS) / BPS;
            amountOut = out - fee;
            if (fee != 0) _pay(quoteAsset, splitter, fee);
            _pay(quoteAsset, msg.sender, amountOut);
            quoteAmount = amountOut;
        }
        if (amountOut < minOut) revert Slippage(amountOut, minOut);
        emit RoomSwap(msg.sender, host, coin, quoteAsset, buy, quoteAmount, buy ? amountOut : paid, fee);
    }

    /// @notice What `swap` would return right now (after the fee). Always reverts with QuoteResult; call it with eth_call.
    function quote(PoolKey calldata key, address coin, bool buy, uint256 amountIn) external returns (uint256) {
        if (amountIn == 0) revert ZeroAmount();
        (, bool coinIs0) = _sides(key, coin);
        uint256 spend = buy ? amountIn - (amountIn * FEE_BPS) / BPS : amountIn;
        bool zeroForOne = buy ? !coinIs0 : coinIs0;
        Job memory job = Job({
            key: key, zeroForOne: zeroForOne, amountIn: spend, payer: address(this), recipient: address(this), quoting: true, sell: !buy
        });
        poolManager.unlock(abi.encode(job));
        return 0; // unreachable: the callback always reverts with QuoteResult
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        Job memory j = abi.decode(data, (Job));
        BalanceDelta delta = poolManager.swap(
            j.key,
            SwapParams({
                zeroForOne: j.zeroForOne,
                amountSpecified: -SafeCast.toInt256(j.amountIn),
                sqrtPriceLimitX96: j.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        (int128 inDelta, int128 outDelta) = j.zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        // Signs are checked before each cast: negative is owed by the router, positive is owed to it.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 paid = inDelta < 0 ? uint256(uint128(-inDelta)) : 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 out = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        if (paid > j.amountIn) revert Overpaid(paid, j.amountIn);

        // For sells the room fee comes off the output.
        if (j.quoting) revert QuoteResult(j.sell ? out - (out * FEE_BPS) / BPS : out);

        Currency input = j.zeroForOne ? j.key.currency0 : j.key.currency1;
        Currency output = j.zeroForOne ? j.key.currency1 : j.key.currency0;
        if (paid != 0) {
            if (input.isAddressZero()) {
                poolManager.settle{value: paid}();
            } else {
                poolManager.sync(input);
                IERC20(Currency.unwrap(input)).safeTransfer(address(poolManager), paid);
                poolManager.settle();
            }
        }
        if (out != 0) poolManager.take(output, j.recipient, out);
        return abi.encode(paid, out);
    }

    // ------------------------------------------------------------------ internals

    /// @dev The quote asset (the pool's other currency) and whether the coin is currency0.
    function _sides(PoolKey calldata key, address coin) internal pure returns (address quoteAsset, bool coinIs0) {
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        if (coin == c0 && coin != address(0)) return (c1, true);
        if (coin == c1 && coin != address(0)) return (c0, false);
        revert NotInPool();
    }

    function _pay(address asset, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (asset == address(0)) _sendNative(to, amount);
        else IERC20(asset).safeTransfer(to, amount);
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
