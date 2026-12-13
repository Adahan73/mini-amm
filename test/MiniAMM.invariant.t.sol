// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice The fuzzer calls these functions in random order with random arguments.
contract Handler is Test {
    MiniAMM public pool;
    MockERC20 public tokenA;
    MockERC20 public tokenB;

    uint256 public lastK;
    bool public kDecreased;
    uint256 public swaps;

    constructor(MiniAMM _pool, MockERC20 a, MockERC20 b) {
        pool = _pool;
        tokenA = a;
        tokenB = b;
        a.approve(address(_pool), type(uint256).max);
        b.approve(address(_pool), type(uint256).max);
        lastK = _pool.reserveA() * _pool.reserveB();
    }

    function swapAtoB(uint256 amountIn) external {
        _swap(tokenA, bound(amountIn, 1, 1e24));
    }

    function swapBtoA(uint256 amountIn) external {
        _swap(tokenB, bound(amountIn, 1, 1e24));
    }

    function _swap(MockERC20 tIn, uint256 amountIn) internal {
        (uint256 rIn, uint256 rOut) =
            tIn == tokenA ? (pool.reserveA(), pool.reserveB()) : (pool.reserveB(), pool.reserveA());
        if (pool.getAmountOut(amountIn, rIn, rOut) == 0) return;
        tIn.mint(address(this), amountIn);
        pool.swap(IERC20(address(tIn)), amountIn, 0, address(this));
        uint256 k = pool.reserveA() * pool.reserveB();
        if (k < lastK) kDecreased = true;
        lastK = k;
        swaps++;
    }
}

contract MiniAMMInvariantTest is Test {
    MiniAMM pool;
    MockERC20 tokenA;
    MockERC20 tokenB;
    Handler handler;
    uint256 initialK;

    function setUp() public {
        tokenA = new MockERC20("A", "A");
        tokenB = new MockERC20("B", "B");
        pool = new MiniAMM(tokenA, tokenB);
        tokenA.mint(address(this), 1_000_000e18);
        tokenB.mint(address(this), 4_000_000e18);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        pool.addLiquidity(1_000_000e18, 4_000_000e18, 0);
        initialK = pool.reserveA() * pool.reserveB();

        handler = new Handler(pool, tokenA, tokenB);
        targetContract(address(handler));
    }

    /// reserveA * reserveB never decreases after any sequence of swaps.
    function invariant_kNeverDecreases() public view {
        assertFalse(handler.kDecreased());
        assertGe(pool.reserveA() * pool.reserveB(), initialK);
    }

    /// Internal accounting always matches real balances (nobody donates in this campaign).
    function invariant_reservesMatchBalances() public view {
        assertEq(pool.reserveA(), tokenA.balanceOf(address(pool)));
        assertEq(pool.reserveB(), tokenB.balanceOf(address(pool)));
    }

    /// The pool can never be drained.
    function invariant_reservesNeverZero() public view {
        assertGt(pool.reserveA(), 0);
        assertGt(pool.reserveB(), 0);
    }
}
