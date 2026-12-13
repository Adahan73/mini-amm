# Mini-AMM

[![test](https://github.com/Adahan73/mini-amm/actions/workflows/test.yml/badge.svg)](https://github.com/Adahan73/mini-amm/actions/workflows/test.yml)

A minimal constant-product automated market maker (the Uniswap V2 idea) for **one pair of ERC-20 tokens**, written in Solidity and tested with Foundry.

- Liquidity providers deposit both tokens and receive LP shares. The pool contract **is** the LP token (`ERC20`, symbol `MLP`).
- Traders swap one token for the other along the curve `x · y = k` and pay a **0.3 % fee** that stays in the pool and accrues to LPs.
- Reserves are tracked **internally**, never read from `balanceOf`, so direct token transfers cannot move the price.

```
src/MiniAMM.sol                 the pool
test/MiniAMM.t.sol              unit + fuzz tests (31)
test/MiniAMM.invariant.t.sol    invariant tests (k never decreases, reserves == balances, pool never drained)
test/mocks/                     MockERC20, ERC-777-style CallbackToken, re-entrancy Attacker
```

## Quick start

```bash
git clone --recursive https://github.com/Adahan73/mini-amm && cd mini-amm
forge build
forge test -vv
```

All 34 tests pass (31 unit/fuzz with 1000 fuzz runs each, 3 invariants with 256 runs × 50 calls).

## API

| Function | What it does |
|---|---|
| `quote(amountIn, reserveIn, reserveOut)` | Amount of the other token at the current ratio, no fee. |
| `getAmountOut(amountIn, reserveIn, reserveOut)` | Output of an exact-input swap with the 0.3 % fee. |
| `getAmountIn(amountOut, reserveIn, reserveOut)` | Input needed to receive exactly `amountOut`, rounded up. |
| `addLiquidity(aDesired, bDesired, minShares)` | Deposit at the pool ratio; only the *used* amounts are pulled. |
| `removeLiquidity(shares, minA, minB)` | Burn shares, receive a proportional part of both reserves. |
| `swap(tokenIn, amountIn, minAmountOut, to)` | Exact-input swap; output goes to `to`. |
| `sync()` | Set reserves to the real balances (accept donations). |
| `skim(to)` | Send `balance − reserve` of each token to `to`. |

## How this differs from Uniswap V2

To be honest about scope, this is a teaching-size AMM, not a Uniswap clone:

| | Uniswap V2 | Mini-AMM |
|---|---|---|
| Pairs | Factory deploys one pair per token pair, plus a Router for multi-hop | **One** pool, one pair, no factory or router |
| Swap style | Optimistic transfer: send output first, then check `k` (enables flash swaps) | Exact-input only: pull input, update reserves, send output |
| Flash swaps | Yes | **No** |
| Price oracle (TWAP) | `price0CumulativeLast` / `price1CumulativeLast` | **No** |
| Protocol fee (`feeTo`) | Optional 1/6 of the fee | No |
| Reserve type | `uint112` packed with a timestamp | `uint256` |
| Token transfer in | User sends tokens to the pair, pair measures balance diff | Pool calls `safeTransferFrom` (user `approve`s first) |
| Re-entrancy guard | Custom `lock` modifier | OpenZeppelin `ReentrancyGuard` |

The swap math, the 0.3 % fee, `MINIMUM_LIQUIDITY = 1000` and the `sqrt(a·b)` first-deposit share formula are the same as in Uniswap V2, so `getAmountOut` returns the same numbers as a real V2 pair with the same reserves.

## Deriving `getAmountOut` from `x · y = k`

Let `x = reserveIn`, `y = reserveOut`, the trader pays `Δx` and receives `Δy`. Only 99.7 % of the input counts toward the curve; the remaining 0.3 % stays in the pool as the fee.

```
Δx' = Δx · 997 / 1000                       (input after fee)

(x + Δx') · (y − Δy) = x · y                (the curve must hold for the fee-adjusted input)

y − Δy = x·y / (x + Δx')

Δy = y − x·y / (x + Δx') = y·Δx' / (x + Δx')

Multiply numerator and denominator by 1000 to stay in integers:

Δy = (Δx · 997) · y / (x · 1000 + Δx · 997)
```

That is exactly the code:

```solidity
uint256 inWithFee = amountIn * 997;
amountOut = inWithFee * reserveOut / (reserveIn * 1000 + inWithFee);   // rounds down
```

Two consequences you can read straight off the formula:

- `Δy < y` always, because the denominator is larger than `Δx'` times `y / y`. The pool can never be drained in one swap (fuzz-tested in `testFuzz_getAmountOut_lessThanReserveOut`).
- The full `Δx` (not `Δx'`) is added to the reserves, so after the trade `(x + Δx)(y − Δy) > x·y`: **k grows by the fee**.

Worked example (the one from the spec, checked in `test_swap_AtoB_exampleFromSpec`):

```
reserves  1,000,000 A / 4,000,000 B, trader pays 100,000 A
inWithFee = 99,700,000
out       = 99,700,000 · 4,000,000 / (1,000,000,000 + 99,700,000) = 362,644   (no fee: 363,636)
k         4,000,000,000,000  ->  1,100,000 · 3,637,356 = 4,001,091,600,000
```

Hand-computed values used in the tests:

| amountIn | reserveIn | reserveOut | amountOut |
|---:|---:|---:|---:|
| 100 | 1,000 | 1,000 | 90 |
| 1 | 1,000 | 1,000 | 0 |
| 5,000 | 1,000,000 | 1,000,000 | 4,960 |
| 500 | 2,000 | 8,000 | 1,596 |
| 100,000 | 1,000,000 | 4,000,000 | 362,644 |
| 1e18 | 10e18 | 20e18 | 1,813,221,787,760,298,263 |

The inverse, `getAmountIn`, solves the same equation for `Δx` and adds 1 to round **up** (the pool never undercharges): `Δx = x · Δy · 1000 / ((y − Δy) · 997) + 1`. Example: `getAmountIn(90, 1000, 1000) = 100`.

## Price impact: big trades move the price more

Pool with 1,000,000 A and 1,000,000 B (spot price 1 A = 1 B). The trader sells A:

| Trade size (% of reserveA) | amountIn | amountOut | Avg. price received (B per A) | Loss vs. spot (fee + impact) |
|---:|---:|---:|---:|---:|
| 0.1 % | 1,000 | 996 | 0.9960 | 0.40 % |
| 1 % | 10,000 | 9,871 | 0.9871 | 1.29 % |
| 5 % | 50,000 | 47,482 | 0.9496 | 5.04 % |
| 10 % | 100,000 | 90,661 | 0.9066 | 9.34 % |
| 25 % | 250,000 | 199,519 | 0.7981 | 20.19 % |
| 50 % | 500,000 | 332,665 | 0.6653 | 33.47 % |
| 100 % | 1,000,000 | 499,248 | 0.4992 | 50.08 % |

```
Average price received (B per A), spot = 1.00

0.1 % | ████████████████████████████████████████ 0.996
  1 % | ███████████████████████████████████████ 0.987
  5 % | ██████████████████████████████████████ 0.950
 10 % | ████████████████████████████████████ 0.907
 25 % | ████████████████████████████████ 0.798
 50 % | ███████████████████████████ 0.665
100 % | ████████████████████ 0.499
```

For tiny trades the cost is just the 0.3 % fee. As the trade grows, the curve bends: every extra unit of A buys less B than the previous one. Selling the whole reserve gets you only half of the B side. `test_swap_priceImpactGrowsWithSize` checks this.

## Security model

### Slippage
Between signing and inclusion, the price can move (other trades, or a front-runner). Every state-changing function takes a user-chosen floor and reverts if the pool would give less:

| Function | Guard |
|---|---|
| `addLiquidity` | `shares >= minShares` |
| `removeLiquidity` | `amountA >= minAmountA`, `amountB >= minAmountB` |
| `swap` | `amountOut >= minAmountOut` |

### Re-entrancy
A token with transfer hooks (ERC-777 style) can call back into the pool while a swap is in progress and try to trade against stale reserves. Two independent defences:

1. **`nonReentrant`** (OpenZeppelin `ReentrancyGuard`) on `addLiquidity`, `removeLiquidity`, `swap`, `sync`, `skim`. A nested call reverts with `ReentrancyGuardReentrantCall`.
2. **Checks → Effects → Interactions.** In `swap` the input is pulled, then **reserves are updated**, and only then is the output sent. In `removeLiquidity` shares are burned and reserves reduced before any token leaves. Even without the guard, a callback would see the new reserves, not stale ones.

`test_reentrancyAttackBlocked` uses `CallbackToken` + `Attacker`: the attacker's hook tries a second swap while receiving tokens; the nested call reverts, the outer swap finishes at the correct price, and reserves still equal balances.

### Share-inflation attack (first depositor)
Without protection, the first LP could mint 1 share, then donate a large amount to the pool so that 1 share is worth a fortune. Later depositors' shares would round down to zero and their deposit would be captured. Mitigations here:

- On the first deposit `MINIMUM_LIQUIDITY = 1000` shares are minted to `0x…dEaD` and locked forever, so `totalSupply` can never return to a tiny number and inflating one share costs the attacker 1000× more.
- The first deposit must produce `sqrt(a·b) > 1000`.
- Reserves are internal, so a plain donation does not change the share price at all; only an explicit `sync()` adds it, and then it is shared by **all** LPs including the locked 1000.
- `addLiquidity` reverts if the caller would get 0 shares, and `minShares` lets the depositor set a floor.

### Donations and price manipulation
Price comes from `reserveA` / `reserveB`, never from `balanceOf(address(this))`. Sending tokens directly to the pool changes nothing (`test_donationDoesNotMovePrice`). The extra balance can be taken by anyone with `skim(to)` or added to the reserves with `sync()`.

### Rounding
Every rounding goes in favour of the pool: `getAmountOut` and `removeLiquidity` round down, `getAmountIn` rounds up, `addLiquidity` takes the `min` of the two share ratios. `testFuzz_addRemoveNoProfit` checks that add-then-remove never returns more than was deposited, and the invariant suite checks that `k` never decreases.

## Known limitations

- **Fee-on-transfer tokens are not supported.** The pool credits `amountIn` to the reserves, but it would actually receive less, so reserves would drift above balances.
- **Rebasing tokens are not supported.** Balances change without transfers; internal reserves would get out of sync (`sync()` / `skim()` can partially repair this manually).
- **No sandwich-attack protection** beyond `minAmountOut`. A searcher can still front-run and back-run a trade up to the user's slippage tolerance. There is also no `deadline` parameter, so a transaction stuck in the mempool can be executed much later.
- No flash swaps, no TWAP oracle, no multi-hop routing, one pool per deployment.
- Not audited. For learning and portfolio use only.

Dependencies are git submodules: `forge-std` and OpenZeppelin Contracts pinned to **v5.4.0** (newer OZ releases need solc ≥ 0.8.31).

## License

MIT
