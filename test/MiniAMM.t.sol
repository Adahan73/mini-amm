// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {CallbackToken} from "./mocks/CallbackToken.sol";
import {Attacker} from "./mocks/Attacker.sol";

contract MiniAMMTest is Test {
    MiniAMM pool;
    MockERC20 tokenA;
    MockERC20 tokenB;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    uint256 constant START = 1e30;

    function setUp() public {
        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(tokenA, tokenB);
        address[3] memory users = [alice, bob, carol];
        for (uint256 i; i < users.length; i++) {
            tokenA.mint(users[i], START);
            tokenB.mint(users[i], START);
            vm.startPrank(users[i]);
            tokenA.approve(address(pool), type(uint256).max);
            tokenB.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- helpers
    function _seed(uint256 a, uint256 b) internal returns (uint256 shares) {
        vm.prank(alice);
        (,, shares) = pool.addLiquidity(a, b, 0);
    }

    // ================================================================ STEP 1: math

    /// Values computed by hand / in a separate script (see README).
    function test_getAmountOut_handComputedValues() public view {
        assertEq(pool.getAmountOut(100, 1000, 1000), 90);
        assertEq(pool.getAmountOut(100_000, 1_000_000, 4_000_000), 362_644);
        assertEq(pool.getAmountOut(5_000, 1_000_000, 1_000_000), 4_960);
        assertEq(pool.getAmountOut(500, 2_000, 8_000), 1_596);
        assertEq(pool.getAmountOut(1e18, 10e18, 20e18), 1_813_221_787_760_298_263);
    }

    function test_getAmountOut_dustReturnsZero() public view {
        assertEq(pool.getAmountOut(1, 1000, 1000), 0);
    }

    function test_getAmountOut_revertsOnZero() public {
        vm.expectRevert();
        pool.getAmountOut(0, 1000, 1000);
        vm.expectRevert();
        pool.getAmountOut(100, 0, 1000);
        vm.expectRevert();
        pool.getAmountOut(100, 1000, 0);
    }

    function test_quote() public {
        assertEq(pool.quote(100, 1000, 4000), 400);
        assertEq(pool.quote(3, 4000, 1000), 0); // rounds down
        vm.expectRevert();
        pool.quote(0, 1, 1);
        vm.expectRevert();
        pool.quote(1, 0, 1);
        vm.expectRevert();
        pool.quote(1, 1, 0);
    }

    function test_getAmountIn() public {
        assertEq(pool.getAmountIn(90, 1000, 1000), 100);
        assertEq(pool.getAmountIn(362_644, 1_000_000, 4_000_000), 100_000);
        vm.expectRevert();
        pool.getAmountIn(0, 1000, 1000);
        vm.expectRevert();
        pool.getAmountIn(1000, 1000, 1000); // amountOut >= reserveOut
        vm.expectRevert();
        pool.getAmountIn(10, 0, 1000);
    }

    /// FUZZ: the pool can never be drained by a single swap.
    function testFuzz_getAmountOut_lessThanReserveOut(uint256 x, uint256 rIn, uint256 rOut) public view {
        x = bound(x, 1, 1e36);
        rIn = bound(rIn, 1, 1e36);
        rOut = bound(rOut, 1, 1e36);
        assertLt(pool.getAmountOut(x, rIn, rOut), rOut);
    }

    /// FUZZ: paying getAmountIn(out) always yields at least `out` (rounding favours the pool).
    function testFuzz_getAmountIn_isEnough(uint256 out, uint256 rIn, uint256 rOut) public view {
        rIn = bound(rIn, 1000, 1e24);
        rOut = bound(rOut, 1000, 1e24);
        out = bound(out, 1, rOut - 1);
        uint256 amountIn = pool.getAmountIn(out, rIn, rOut);
        assertGe(pool.getAmountOut(amountIn, rIn, rOut), out);
    }

    // ================================================================ STEP 2: addLiquidity

    function test_addLiquidity_first() public {
        vm.expectEmit(true, false, false, true);
        emit MiniAMM.LiquidityAdded(alice, 1_000_000, 4_000_000, 1_999_000);
        uint256 shares = _seed(1_000_000, 4_000_000);

        assertEq(shares, 1_999_000);
        assertEq(pool.balanceOf(alice), 1_999_000);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        assertEq(pool.totalSupply(), 2_000_000);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(pool.reserveB(), 4_000_000);
        assertEq(tokenA.balanceOf(address(pool)), 1_000_000);
    }

    function test_addLiquidity_firstTooSmallReverts() public {
        vm.prank(alice);
        vm.expectRevert(bytes("insufficient initial liquidity"));
        pool.addLiquidity(1000, 1000, 0); // sqrt = 1000, not > MINIMUM_LIQUIDITY
    }

    function test_addLiquidity_zeroReverts() public {
        vm.startPrank(alice);
        vm.expectRevert(bytes("zero amount"));
        pool.addLiquidity(0, 1000, 0);
        vm.expectRevert(bytes("zero amount"));
        pool.addLiquidity(1000, 0, 0);
        vm.stopPrank();
    }

    function test_addLiquidity_proportional() public {
        _seed(1_000_000, 4_000_000);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 2_000_000, 0);
        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        assertEq(shares, 1_000_000); // half of the existing supply
        assertEq(pool.reserveA(), 1_500_000);
        assertEq(pool.reserveB(), 6_000_000);
    }

    /// Too much B offered: only the B that matches the ratio is pulled.
    function test_addLiquidity_unbalanced_extraB_notTaken() public {
        _seed(1_000_000, 4_000_000);
        uint256 bBefore = tokenB.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(100_000, 1_000_000, 0);
        assertEq(usedA, 100_000);
        assertEq(usedB, 400_000);
        assertEq(shares, 200_000);
        assertEq(bBefore - tokenB.balanceOf(bob), 400_000); // the extra 600_000 stays with bob
    }

    /// Too much A offered: only the A that matches the ratio is pulled.
    function test_addLiquidity_unbalanced_extraA_notTaken() public {
        _seed(1_000_000, 4_000_000);
        uint256 aBefore = tokenA.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB,) = pool.addLiquidity(900_000, 400_000, 0);
        assertEq(usedA, 100_000);
        assertEq(usedB, 400_000);
        assertEq(aBefore - tokenA.balanceOf(bob), 100_000);
    }

    function test_addLiquidity_minSharesSlippage() public {
        _seed(1_000_000, 4_000_000);
        vm.prank(bob);
        vm.expectRevert(bytes("slippage: shares"));
        pool.addLiquidity(500_000, 2_000_000, 1_000_001);
    }

    function test_addLiquidity_withoutApproveReverts_noSideEffects() public {
        _seed(1_000_000, 4_000_000);
        address eve = makeAddr("eve");
        tokenA.mint(eve, 1e18);
        tokenB.mint(eve, 1e18);
        vm.prank(eve);
        tokenA.approve(address(pool), type(uint256).max); // B is NOT approved
        vm.prank(eve);
        vm.expectRevert();
        pool.addLiquidity(1000, 4000, 0);
        assertEq(tokenA.balanceOf(eve), 1e18);
        assertEq(pool.balanceOf(eve), 0);
        assertEq(pool.reserveA(), 1_000_000);
    }

    // ================================================================ STEP 3: removeLiquidity

    function test_removeLiquidity_partial() public {
        _seed(1_000_000, 4_000_000);
        uint256 a0 = tokenA.balanceOf(alice);
        uint256 b0 = tokenB.balanceOf(alice);
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1_000_000, 0, 0);
        assertEq(outA, 500_000);
        assertEq(outB, 2_000_000);
        assertEq(tokenA.balanceOf(alice) - a0, 500_000);
        assertEq(tokenB.balanceOf(alice) - b0, 2_000_000);
        assertEq(pool.totalSupply(), 1_000_000);
        assertEq(pool.reserveA(), 500_000);
    }

    function test_removeLiquidity_lastProvider_lockedSharesStay() public {
        uint256 shares = _seed(1_000_000, 4_000_000);
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 0, 0);
        assertEq(outA, 999_500);
        assertEq(outB, 3_998_000);
        assertEq(pool.totalSupply(), 1000);
        assertEq(pool.reserveA(), 500);
        assertEq(pool.reserveB(), 2_000);

        // the pool is still alive: a new LP can join at the same price
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 s) = pool.addLiquidity(1_000, 10_000, 0);
        assertEq(usedA, 1_000);
        assertEq(usedB, 4_000);
        assertEq(s, 2_000);
    }

    function test_removeLiquidity_reverts() public {
        _seed(1_000_000, 4_000_000);
        vm.startPrank(alice);
        vm.expectRevert(bytes("zero shares"));
        pool.removeLiquidity(0, 0, 0);
        vm.expectRevert(bytes("slippage: amountA"));
        pool.removeLiquidity(1_000_000, 500_001, 0);
        vm.expectRevert(bytes("slippage: amountB"));
        pool.removeLiquidity(1_000_000, 0, 2_000_001);
        vm.stopPrank();

        vm.prank(bob); // bob has no shares
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1000));
        pool.removeLiquidity(1000, 0, 0);
    }

    function test_removeLiquidity_roundsToZeroReverts() public {
        _seed(1_000_000, 1_000_000_000_000); // 1 share = 0.5 A
        vm.prank(alice);
        vm.expectRevert(bytes("insufficient liquidity burned"));
        pool.removeLiquidity(1, 0, 0);
    }

    // ================================================================ STEP 4: swap

    function test_swap_AtoB_exampleFromSpec() public {
        _seed(1_000_000, 4_000_000);
        uint256 b0 = tokenB.balanceOf(carol);
        vm.expectEmit(true, true, true, true);
        emit MiniAMM.Swap(bob, address(tokenA), 100_000, 362_644, carol);
        vm.prank(bob);
        uint256 out = pool.swap(tokenA, 100_000, 362_644, carol);
        assertEq(out, 362_644);
        assertEq(tokenB.balanceOf(carol) - b0, 362_644);
        assertEq(pool.reserveA(), 1_100_000);
        assertEq(pool.reserveB(), 3_637_356);
        assertEq(pool.reserveA() * pool.reserveB(), 4_001_091_600_000); // k grew by the fee
    }

    function test_swap_BtoA() public {
        _seed(1_000_000, 4_000_000);
        uint256 expected = pool.getAmountOut(400_000, 4_000_000, 1_000_000);
        vm.prank(bob);
        uint256 out = pool.swap(tokenB, 400_000, 0, bob);
        assertEq(out, expected);
        assertEq(pool.reserveB(), 4_400_000);
        assertEq(pool.reserveA(), 1_000_000 - expected);
    }

    function test_swap_minAmountOut() public {
        _seed(1_000_000, 4_000_000);
        vm.prank(bob);
        vm.expectRevert(bytes("slippage: amountOut"));
        pool.swap(tokenA, 100_000, 362_645, bob);
    }

    function test_swap_reverts() public {
        vm.prank(bob);
        vm.expectRevert(bytes("no liquidity"));
        pool.swap(tokenA, 100, 0, bob);

        _seed(1_000_000, 1_000_000);
        MockERC20 other = new MockERC20("X", "X");
        vm.startPrank(bob);
        vm.expectRevert(bytes("invalid token"));
        pool.swap(other, 100, 0, bob);
        vm.expectRevert(bytes("zero recipient"));
        pool.swap(tokenA, 100, 0, address(0));
        vm.expectRevert(bytes("zero output"));
        pool.swap(tokenA, 1, 0, bob);
        vm.stopPrank();
    }

    function test_swap_withoutBalanceReverts_noSideEffects() public {
        _seed(1_000_000, 4_000_000);
        address eve = makeAddr("eve");
        vm.prank(eve);
        tokenA.approve(address(pool), type(uint256).max);
        vm.prank(eve);
        vm.expectRevert();
        pool.swap(tokenA, 1000, 0, eve);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(pool.reserveB(), 4_000_000);
    }

    /// A bigger trade gets a worse average price (price impact).
    function test_swap_priceImpactGrowsWithSize() public {
        _seed(1_000_000e18, 1_000_000e18);
        uint256 small = pool.getAmountOut(1_000e18, 1_000_000e18, 1_000_000e18);
        uint256 big = pool.getAmountOut(100_000e18, 1_000_000e18, 1_000_000e18);
        // average price = out / in
        assertGt(small * 100_000e18, big * 1_000e18);
    }

    // ================================================================ STEP 5: security

    function test_donationDoesNotMovePrice() public {
        _seed(1_000_000, 4_000_000);
        uint256 before = pool.getAmountOut(100_000, pool.reserveA(), pool.reserveB());
        vm.prank(carol);
        tokenB.transfer(address(pool), 10_000_000); // donation
        assertEq(pool.reserveB(), 4_000_000);
        vm.prank(bob);
        uint256 out = pool.swap(tokenA, 100_000, 0, bob);
        assertEq(out, before);
    }

    function test_reentrancyAttackBlocked() public {
        CallbackToken cbk = new CallbackToken();
        MockERC20 usd = new MockERC20("USD", "USD");
        MiniAMM p = new MiniAMM(cbk, usd);

        cbk.mint(alice, 1e24);
        usd.mint(alice, 1e24);
        vm.startPrank(alice);
        cbk.approve(address(p), type(uint256).max);
        usd.approve(address(p), type(uint256).max);
        p.addLiquidity(1e24, 1e24, 0);
        vm.stopPrank();

        Attacker attacker = new Attacker(p);
        usd.mint(address(attacker), 1e22);
        cbk.setHook(address(attacker), true);

        uint256 expectedOut = p.getAmountOut(1e21, 1e24, 1e24);
        attacker.attack(1e21);

        assertTrue(attacker.reentryReverted(), "nested swap must revert");
        assertEq(bytes4(attacker.reentryError()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        // the outer swap completed normally at the correct price, reserves match balances
        assertEq(cbk.balanceOf(address(attacker)), expectedOut);
        assertEq(p.reserveA(), cbk.balanceOf(address(p)));
        assertEq(p.reserveB(), usd.balanceOf(address(p)));
    }

    /// FUZZ: after any swap the value of one LP share (sqrt(k)/supply) does not drop.
    function testFuzz_shareValueNeverDecreases(uint256 seedA, uint256 seedB, uint256 amountIn, bool aToB) public {
        seedA = bound(seedA, 1e6, 1e27);
        seedB = bound(seedB, 1e6, 1e27);
        amountIn = bound(amountIn, 1, 1e27);
        _seed(seedA, seedB);
        uint256 k0 = pool.reserveA() * pool.reserveB();
        IERC20 tIn = aToB ? IERC20(address(tokenA)) : IERC20(address(tokenB));
        (uint256 rIn, uint256 rOut) = aToB ? (pool.reserveA(), pool.reserveB()) : (pool.reserveB(), pool.reserveA());
        vm.assume(pool.getAmountOut(amountIn, rIn, rOut) > 0);
        vm.prank(bob);
        pool.swap(tIn, amountIn, 0, bob);
        assertGe(pool.reserveA() * pool.reserveB(), k0);
    }

    /// FUZZ: add then immediately remove never returns more than was put in.
    function testFuzz_addRemoveNoProfit(uint256 a, uint256 b) public {
        _seed(1_000_000e18, 3_000_000e18);
        a = bound(a, 1e6, 1e27);
        b = bound(b, 1e6, 1e27);
        vm.startPrank(bob);
        (uint256 usedA, uint256 usedB, uint256 s) = pool.addLiquidity(a, b, 0);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(s, 0, 0);
        vm.stopPrank();
        assertLe(outA, usedA);
        assertLe(outB, usedB);
    }

    // ================================================================ BONUS 2: sync / skim

    function test_skim() public {
        _seed(1_000_000, 4_000_000);
        vm.startPrank(carol);
        tokenA.transfer(address(pool), 123);
        tokenB.transfer(address(pool), 456);
        vm.stopPrank();
        uint256 a0 = tokenA.balanceOf(bob);
        uint256 b0 = tokenB.balanceOf(bob);
        pool.skim(bob);
        assertEq(tokenA.balanceOf(bob) - a0, 123);
        assertEq(tokenB.balanceOf(bob) - b0, 456);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(tokenA.balanceOf(address(pool)), 1_000_000);
    }

    function test_sync() public {
        _seed(1_000_000, 4_000_000);
        vm.prank(carol);
        tokenA.transfer(address(pool), 1_000_000);
        pool.sync();
        assertEq(pool.reserveA(), 2_000_000);
        assertEq(pool.reserveB(), 4_000_000);
        // donated value now belongs to LPs
        vm.prank(alice);
        (uint256 outA,) = pool.removeLiquidity(1_999_000, 0, 0);
        assertEq(outA, 1_999_000);
    }
}
