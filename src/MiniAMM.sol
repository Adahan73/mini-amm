// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MiniAMM — a constant-product market maker (Uniswap V2 idea) for ONE pair of tokens
/// @notice x * y = k. Liquidity providers deposit both tokens and receive LP shares (this contract IS the LP token).
///         Traders swap one token for the other and pay a 0.3% fee that stays in the pool.
contract MiniAMM is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============================================================
    //  PROVIDED PART (identical to the student starter file)
    // ============================================================
    uint256 public constant MINIMUM_LIQUIDITY = 1000;   // shares locked forever at the first deposit
    address public constant DEAD = address(0xdEaD);     // where the locked shares live
    uint256 public constant FEE_NUMERATOR = 997;        // 0.3% fee  ->  trader keeps 997/1000 of the input
    uint256 public constant FEE_DENOMINATOR = 1000;

    IERC20 public immutable tokenA;
    IERC20 public immutable tokenB;
    uint256 public reserveA;    // the pool's INTERNAL accounting of tokenA (not balanceOf!)
    uint256 public reserveB;

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(address indexed sender, address indexed tokenIn, uint256 amountIn, uint256 amountOut, address indexed to);

    constructor(IERC20 a, IERC20 b) ERC20("MiniAMM LP", "MLP") {
        require(address(a) != address(0) && address(b) != address(0), "zero token");
        require(address(a) != address(b), "identical tokens");
        tokenA = a;
        tokenB = b;
    }

    // ============================================================
    //  IMPLEMENTATION
    // ============================================================

    // ------------------------------------------------------------
    // STEP 1 — pure math
    // ------------------------------------------------------------

    /// @notice Amount of the other token that keeps the current pool ratio (no fee).
    /// @dev amountIn * reserveOut / reserveIn, rounded down. Used by addLiquidity.
    /// @param amountIn Amount of the token you have.
    /// @param reserveIn Pool reserve of that token.
    /// @param reserveOut Pool reserve of the other token.
    /// @return The equivalent amount of the other token at the current price.
    function quote(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        require(amountIn > 0, "insufficient amount");
        require(reserveIn > 0 && reserveOut > 0, "insufficient liquidity");
        return amountIn * reserveOut / reserveIn;
    }

    /// @notice Output of an exact-input swap with the 0.3% fee (Uniswap V2 formula).
    /// @dev out = in*997*reserveOut / (reserveIn*1000 + in*997), rounded down. May return 0 for dust inputs.
    /// @param amountIn Exact amount the trader pays in.
    /// @param reserveIn Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token.
    /// @return amountOut Amount of the output token the trader receives. Always < reserveOut.
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256 amountOut)
    {
        require(amountIn > 0, "insufficient input amount");
        require(reserveIn > 0 && reserveOut > 0, "insufficient liquidity");
        uint256 inWithFee = amountIn * FEE_NUMERATOR;
        amountOut = inWithFee * reserveOut / (reserveIn * FEE_DENOMINATOR + inWithFee);
    }

    // ------------------------------------------------------------
    // STEP 2 — add liquidity
    // ------------------------------------------------------------

    /// @notice Deposit both tokens and receive LP shares. Caller must `approve` both tokens first.
    /// @dev The first deposit sets the price and locks MINIMUM_LIQUIDITY shares at DEAD.
    ///      Later deposits keep the pool ratio: only the "used" amounts are pulled, the rest stays with the caller.
    /// @param amountADesired Maximum amount of tokenA the caller is willing to deposit.
    /// @param amountBDesired Maximum amount of tokenB the caller is willing to deposit.
    /// @param minShares Slippage guard: revert if fewer shares would be minted to the caller.
    /// @return usedA Amount of tokenA actually pulled from the caller.
    /// @return usedB Amount of tokenB actually pulled from the caller.
    /// @return shares LP shares minted to the caller.
    function addLiquidity(uint256 amountADesired, uint256 amountBDesired, uint256 minShares)
        external
        nonReentrant
        returns (uint256 usedA, uint256 usedB, uint256 shares)
    {
        require(amountADesired > 0 && amountBDesired > 0, "zero amount");

        uint256 supply = totalSupply();
        bool first = supply == 0;
        if (first) {
            usedA = amountADesired;
            usedB = amountBDesired;
            uint256 root = Math.sqrt(usedA * usedB);
            require(root > MINIMUM_LIQUIDITY, "insufficient initial liquidity");
            shares = root - MINIMUM_LIQUIDITY;
        } else {
            uint256 optimalB = quote(amountADesired, reserveA, reserveB);
            if (optimalB <= amountBDesired) {
                (usedA, usedB) = (amountADesired, optimalB);
            } else {
                uint256 optimalA = quote(amountBDesired, reserveB, reserveA);
                (usedA, usedB) = (optimalA, amountBDesired);
            }
            shares = Math.min(usedA * supply / reserveA, usedB * supply / reserveB);
        }
        require(shares > 0, "zero shares");
        require(shares >= minShares, "slippage: shares");

        tokenA.safeTransferFrom(msg.sender, address(this), usedA);
        tokenB.safeTransferFrom(msg.sender, address(this), usedB);

        if (first) _mint(DEAD, MINIMUM_LIQUIDITY);
        _mint(msg.sender, shares);

        reserveA += usedA;
        reserveB += usedB;

        emit LiquidityAdded(msg.sender, usedA, usedB, shares);
    }

    // ------------------------------------------------------------
    // STEP 3 — remove liquidity
    // ------------------------------------------------------------

    /// @notice Burn LP shares and receive the proportional part of both reserves.
    /// @dev Amounts are rounded down (in favour of the pool). Reserves are updated before tokens leave.
    /// @param shares Number of LP shares to burn.
    /// @param minAmountA Slippage guard: minimum tokenA to receive.
    /// @param minAmountB Slippage guard: minimum tokenB to receive.
    /// @return amountA tokenA sent to the caller.
    /// @return amountB tokenB sent to the caller.
    function removeLiquidity(uint256 shares, uint256 minAmountA, uint256 minAmountB)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB)
    {
        require(shares > 0, "zero shares");
        uint256 supply = totalSupply();
        amountA = shares * reserveA / supply;
        amountB = shares * reserveB / supply;
        require(amountA > 0 && amountB > 0, "insufficient liquidity burned");
        require(amountA >= minAmountA, "slippage: amountA");
        require(amountB >= minAmountB, "slippage: amountB");

        _burn(msg.sender, shares);
        reserveA -= amountA;
        reserveB -= amountB;

        tokenA.safeTransfer(msg.sender, amountA);
        tokenB.safeTransfer(msg.sender, amountB);

        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);
    }

    // ------------------------------------------------------------
    // STEP 4 — swap
    // ------------------------------------------------------------

    /// @notice Swap an exact amount of one pool token for as much of the other as the curve allows.
    /// @dev Pull input -> update reserves -> send output (checks-effects-interactions). Caller must `approve` tokenIn.
    /// @param tokenIn The token being sold: tokenA or tokenB.
    /// @param amountIn Exact amount of tokenIn to sell.
    /// @param minAmountOut Slippage guard: revert if the output is smaller.
    /// @param to Recipient of the output token.
    /// @return amountOut Amount of the other token sent to `to`.
    function swap(IERC20 tokenIn, uint256 amountIn, uint256 minAmountOut, address to)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        bool aToB = tokenIn == tokenA;
        require(aToB || tokenIn == tokenB, "invalid token");
        require(to != address(0), "zero recipient");
        require(reserveA > 0 && reserveB > 0, "no liquidity");

        (uint256 reserveIn, uint256 reserveOut) = aToB ? (reserveA, reserveB) : (reserveB, reserveA);
        amountOut = getAmountOut(amountIn, reserveIn, reserveOut);
        require(amountOut > 0, "zero output");
        require(amountOut >= minAmountOut, "slippage: amountOut");

        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        IERC20 tokenOut;
        if (aToB) {
            reserveA = reserveIn + amountIn;
            reserveB = reserveOut - amountOut;
            tokenOut = tokenB;
        } else {
            reserveB = reserveIn + amountIn;
            reserveA = reserveOut - amountOut;
            tokenOut = tokenA;
        }

        tokenOut.safeTransfer(to, amountOut);

        emit Swap(msg.sender, address(tokenIn), amountIn, amountOut, to);
    }

    // ------------------------------------------------------------
    // BONUS 1 — getAmountIn
    // ------------------------------------------------------------

    /// @notice Input needed to receive exactly `amountOut` (inverse of getAmountOut), rounded up.
    /// @param amountOut Desired output amount.
    /// @param reserveIn Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token.
    /// @return amountIn Minimum input that yields at least `amountOut`.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256 amountIn)
    {
        require(amountOut > 0, "insufficient output amount");
        require(reserveIn > 0, "insufficient liquidity");
        require(amountOut < reserveOut, "insufficient liquidity");
        uint256 numerator = reserveIn * amountOut * FEE_DENOMINATOR;
        uint256 denominator = (reserveOut - amountOut) * FEE_NUMERATOR;
        amountIn = numerator / denominator + 1;
    }

    // ------------------------------------------------------------
    // BONUS 2 — donations
    // ------------------------------------------------------------

    /// @notice Accept tokens sent directly to the pool into the reserves (reserves := real balances).
    /// @dev Callable by anyone. Donated value goes to the existing LPs.
    function sync() external nonReentrant {
        reserveA = tokenA.balanceOf(address(this));
        reserveB = tokenB.balanceOf(address(this));
    }

    /// @notice Send tokens that were transferred directly to the pool (balance - reserve) to `to`.
    /// @dev Callable by anyone. Reserves are not changed.
    /// @param to Recipient of the surplus tokens.
    function skim(address to) external nonReentrant {
        require(to != address(0), "zero recipient");
        uint256 balA = tokenA.balanceOf(address(this));
        uint256 balB = tokenB.balanceOf(address(this));
        if (balA > reserveA) tokenA.safeTransfer(to, balA - reserveA);
        if (balB > reserveB) tokenB.safeTransfer(to, balB - reserveB);
    }
}
