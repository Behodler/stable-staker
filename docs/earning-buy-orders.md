# Earning buy orders

**Status: prototype. Not deployed, not externally reviewed.** Do not deploy before an outside review.

`src/EarningBuyOrders.sol` lets a user leave a limit order for phUSD in USDC, USDe or DOLA. While the order waits, it is staked in
Stable Staker and earns Antimatter. `StableStakerV2` needs no change: the order contract is one ordinary staker.

## One contract per coin

Deploy it three times, once per Stable Staker pool. Orders earn from their own coin's existing Antimatter budget, so nothing
extra is issued, and a pause, loss or migration in one pool cannot touch orders in another. All three buy from the same
phUSD/sUSDS pool, so an operator should call `fill` on each.

USDe differs in two ways. Its strategy books 0.3% less than was deposited, and an exit pays the market price, so a cancelled
USDe order can return slightly less than it was given.

## Flow

1. `place(tick, amount)`: a limit from 50 to 99 cents, 10 or more of the coin. It is staked at once.
2. When the phUSD/sUSDS pool is below a limit, anyone calls `fill(maxBooks)`. It unstakes only as much as brings the
   pool back to that limit, buys phUSD through `UniswapHelper`, and shares it by order size. The caller gets a small cut.
3. `collect` pays phUSD and Antimatter. `cancel` returns whatever is unspent at any time.

## Rules worth knowing

- The average price paid, fees included, never exceeds the limit. It is not always the best price available: someone can
  buy first, and the order then fills nearer its limit.
- One unit of the coin counts as one dollar. If USDe or DOLA trades lower, fills get harder, not dearer for the user.
- Orders do not hold phUSD at any price. Once they are spent, the price is free to fall further.
- Antimatter comes out of that coin's existing daily budget, so its other stakers earn less while orders wait.
- `cancel` depends on Stable Staker's `withdraw`. If that is paused or its vault is below par, exits wait, or the owner or
  pauser calls `emergencyUnwind`, which returns the coin and forfeits Antimatter not yet claimed.
- If Stable Staker starts a terminal migration, anyone can call `evacuate`, which moves the coins here and closes the
  contract to new orders. If the operator migrated the position first, exits wait for `proposeStaker` and `acceptStaker`
  (3 days).

## Values to choose before any deployment

`totalCap`, `dailyFillCap`, `keeperFeeBps` (at most 100), `conversionCostBps` (at most 100; the cost of turning the coin into
sUSDS, near zero for USDC), `owner` and `pauser`. None has a default.
