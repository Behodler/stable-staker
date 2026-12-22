# Earning buy orders

**Status: prototype. Not deployed, not externally reviewed.** Do not deploy before an outside review.

`src/EarningBuyOrders.sol` lets a user leave a limit order for phUSD in USDC. While the order waits, its USDC is staked in
Stable Staker and earns Antimatter. `StableStakerV2` needs no change: the order contract is one ordinary staker.

## Flow

1. `place(tick, amount)`: a limit from 50 to 99 cents, 10 USDC or more. The USDC is staked at once.
2. When the phUSD/sUSDS pool is below a limit, anyone calls `fill(maxBooks)`. It unstakes only as much USDC as brings the
   pool back to that limit, buys phUSD through `UniswapHelper`, and shares it by order size. The caller gets a small cut.
3. `collect` pays phUSD and Antimatter. `cancel` returns any unspent USDC at any time.

## Rules worth knowing

- The average price paid, fees included, never exceeds the limit. It is not always the best price available: someone can
  buy first, and the order then fills nearer its limit.
- Orders do not hold phUSD at any price. Once they are spent, the price is free to fall further.
- Antimatter comes out of the USDC pool's existing daily budget, so other USDC stakers earn less while orders wait.
- `cancel` depends on Stable Staker's `withdraw`. If that is paused or its vault is below par, exits wait, or the owner or
  pauser calls `emergencyUnwind`, which returns USDC and forfeits Antimatter not yet claimed.
- If Stable Staker starts a terminal migration, anyone can call `evacuate`, which moves the USDC here and closes the
  contract to new orders. If the operator migrated the position first, exits wait for `proposeStaker` and `acceptStaker`
  (3 days).

## Values to choose before any deployment

`totalCap`, `dailyFillCap`, `keeperFeeBps` (at most 100), `owner` and `pauser`. None has a default.
