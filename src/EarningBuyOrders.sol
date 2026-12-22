// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IPausable} from "pauser/interfaces/IPausable.sol";
import {IBuyOrderStaker, IBuyOrderSwap, IBuyOrderPair} from "./interfaces/IBuyOrderDeps.sol";

/**
 * @title EarningBuyOrders
 * @notice Limit orders to buy phUSD with one stablecoin, which is staked in Stable Staker and earns Antimatter while it
 *         waits. Deploy one contract per coin (USDC, USDe, DOLA): each draws on its own Stable Staker pool, so a pause,
 *         loss or migration in one pool cannot touch orders in another.
 *
 *         A user picks a limit in whole cents (a "tick", 50 to 99) and deposits the stablecoin. When the phUSD/sUSDS pool trades
 *         below a tick, anyone may call {fill}: it unstakes just enough stablecoin to bring the pool back up to that tick,
 *         buys phUSD, and shares it across that tick's orders. The caller earns a small cut of the phUSD bought.
 *
 * @dev    ### Accounting
 *         Orders at one tick share a {Book}. A user owns `shares` of it; their unspent stablecoin is
 *         `shares * principal / book.shares`, so a fill costs the same however many orders it touches. phUSD and
 *         Antimatter are distributed per share. A book that is spent (or nearly so) is retired and the tick moves on
 *         to a new `generation`, which keeps share prices bounded; retired books stay collectable for ever.
 *
 *         ### Price guarantee
 *         A user's average price, INCLUDING the keeper fee, pool fee and conversion costs, never exceeds their tick:
 *         {fill} passes the matching minimum output to the swap, measured against the stablecoin debited from the book.
 *         A strategy that credits less than was deposited (USDe) does so before the order is booked, so the limit
 *         applies to the credited amount. One unit of the stablecoin is taken to be one dollar.
 *         Pushing the pool around can therefore only make users buy at their limit or lower.
 *
 *         ### Antimatter
 *         Earnings are derived from a cumulative figure (claimable + held + already paid), not from claim calls, so a
 *         closed claim gate, or Antimatter delivered by a migration, cannot misallocate them.
 *
 *         ### Trust
 *         The owner can pause new orders and fills, set limits and the capped keeper fee, unwind from Stable Staker to
 *         idle stablecoin, and (after a delay, and only once the position has moved) point at a new Stable Staker. There is
 *         no function that sends user funds to the owner. {cancel} and {collect} are never pausable here.
 */
contract EarningBuyOrders is Ownable, ReentrancyGuard, IPausable {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.UintSet;

    // ============ Types ============

    struct Book {
        uint256 shares;
        /// Unspent stablecoin booked to this book.
        uint256 principal;
        /// phUSD bought per share, scaled by ACC.
        uint256 phUSDPerShare;
        /// Antimatter earned per share, scaled by ACC.
        uint256 amPerShare;
        /// Global Antimatter index at the last sync.
        uint256 amIndex;
    }

    struct Order {
        uint256 shares;
        uint256 phUSDPaid;
        uint256 amPaid;
        uint256 phUSDOwed;
        uint256 amOwed;
    }

    struct OrderView {
        uint8 tick;
        uint32 generation;
        uint256 stableLeft;
        uint256 phUSD;
        uint256 antimatter;
    }

    // ============ Constants ============

    uint256 internal constant ACC = 1e18;
    uint256 internal constant BPS = 10_000;
    uint8 public constant MIN_TICK = 50;
    uint8 public constant MAX_TICK = 99;
    uint256 public constant MAX_KEEPER_FEE_BPS = 100;
    uint256 public constant MAX_CONVERSION_COST_BPS = 100;
    uint256 public constant STAKER_CHANGE_DELAY = 3 days;
    /// @dev A book is retired once a share is worth under 1e-6 of a stablecoin unit's starting value.
    uint256 internal constant MAX_SHARE_INFLATION = 1e6;

    // ============ Immutables ============

    /// @dev Turns an amount of `stable` into 18 decimals.
    uint256 internal immutable scale;
    /// @notice 10 of the stablecoin.
    uint256 public immutable MIN_ORDER;
    /// @notice Smallest purchase (25 of the stablecoin), unless it finishes a book.
    uint256 public immutable MIN_FILL;
    /// @dev A book holding less than this is retired unfilled: a purchase of a few units can round to nothing and revert,
    ///      which would let a crumb left at the top tick block every order below it. Its stablecoin stays cancellable.
    uint256 internal immutable DUST;

    IERC20 public immutable stable;
    IERC20 public immutable phUSD;
    IERC20 public immutable antimatter;
    IERC4626 public immutable sUSDS;
    IBuyOrderPair public immutable pair;
    IBuyOrderSwap public immutable swapHelper;
    bool internal immutable phUSDIsToken0;

    // ============ Storage ============

    IBuyOrderStaker public staker;
    address public pendingStaker;
    uint256 public pendingStakerReadyAt;

    address public override pauser;
    bool public paused;
    /// @notice True once the position was unwound to idle stablecoin. Final: no more orders or fills, only exits.
    bool public closed;

    uint256 public totalCap;
    uint256 public dailyFillCap;
    uint256 public keeperFeeBps;
    /// @notice Expected cost of leaving the strategy and swapping `stable` into the pool's currency. Only sizes
    ///         purchases so that they stop at the limit: if it is set too low a fill reverts, it never overpays.
    uint256 public conversionCostBps;
    uint256 public filledInWindow;
    uint256 public windowStart;

    /// @notice Stablecoin booked across every book.
    uint256 public totalPrincipal;
    uint256 public amIndex;
    uint256 internal amCumulative;
    uint256 internal amPaidOut;
    /// @dev Below ACC only if an emergency unwind forfeited Antimatter; spreads that loss evenly.
    uint256 public amScale = ACC;

    /// @dev Bit t is set while tick t's current book has unspent stablecoin.
    uint256 internal activeTicks;
    mapping(uint8 tick => uint32) public currentGeneration;
    mapping(uint8 tick => mapping(uint32 generation => Book)) public books;
    mapping(address user => mapping(uint256 key => Order)) internal orders;
    mapping(address user => EnumerableSet.UintSet) internal orderKeys;

    // ============ Events ============

    event OrderPlaced(address indexed user, uint8 indexed tick, uint32 generation, uint256 amount);
    event OrderCancelled(address indexed user, uint8 indexed tick, uint32 generation, uint256 booked, uint256 received);
    event Collected(address indexed user, uint8 indexed tick, uint32 generation, uint256 phUSD, uint256 antimatter);
    event Filled(
        uint8 indexed tick,
        uint32 generation,
        address indexed keeper,
        uint256 spent,
        uint256 phUSDBought,
        uint256 keeperFee
    );
    event LimitsSet(uint256 totalCap, uint256 dailyFillCap, uint256 keeperFeeBps, uint256 conversionCostBps);
    event PauserSet(address pauser);
    event Paused(address by);
    event Unpaused(address by);
    event Closed(uint256 idle, uint256 booked, uint256 amScale);
    event StakerProposed(address staker, uint256 readyAt);
    event StakerChanged(address oldStaker, address newStaker);

    // ============ Errors ============

    error ZeroAddress();
    error BadConfig();
    error BadTick();
    error AmountTooSmall();
    error CapExceeded();
    error IsPaused();
    error IsClosed();
    error NotAuthorised();
    error NothingToFill();
    error NothingToCollect();
    error InsufficientOrder();
    error PositionMoved();
    error NotMigrating();
    error NotReady();

    // ============ Setup ============

    constructor(
        IBuyOrderStaker staker_,
        IERC20 stable_,
        IERC20 phUSD_,
        IERC4626 sUSDS_,
        IBuyOrderPair pair_,
        IBuyOrderSwap swapHelper_,
        uint256 totalCap_,
        uint256 dailyFillCap_,
        uint256 keeperFeeBps_,
        uint256 conversionCostBps_,
        address owner_
    ) Ownable(owner_) {
        if (
            address(staker_) == address(0) || address(stable_) == address(0) || address(phUSD_) == address(0)
                || address(sUSDS_) == address(0) || address(pair_) == address(0) || address(swapHelper_) == address(0)
        ) revert ZeroAddress();
        (address t0, address t1) = (pair_.token0(), pair_.token1());
        phUSDIsToken0 = t0 == address(phUSD_);
        if (!(phUSDIsToken0 ? t1 == address(sUSDS_) : (t0 == address(sUSDS_) && t1 == address(phUSD_)))) {
            revert BadConfig();
        }
        // A token with more than 18 decimals is refused below.
        uint256 unit = 10 ** IERC20Metadata(address(stable_)).decimals();
        scale = 1e18 / unit;
        if (scale == 0) revert BadConfig();
        (MIN_ORDER, MIN_FILL, DUST) = (10 * unit, 25 * unit, unit);
        staker = staker_;
        stable = stable_;
        phUSD = phUSD_;
        sUSDS = sUSDS_;
        pair = pair_;
        swapHelper = swapHelper_;
        antimatter = IERC20(staker_.antimatter());
        _setLimits(totalCap_, dailyFillCap_, keeperFeeBps_, conversionCostBps_);
    }

    // ============ Users ============

    /// @notice Deposits `amount` stablecoin to buy phUSD at `tick` cents or lower. Adds to an open order at the same tick.
    function place(uint8 tick, uint256 amount) external nonReentrant returns (uint32 generation) {
        if (paused) revert IsPaused();
        if (closed) revert IsClosed();
        if (tick < MIN_TICK || tick > MAX_TICK) revert BadTick();
        if (amount < MIN_ORDER) revert AmountTooSmall();
        if (totalPrincipal + amount > totalCap) revert CapExceeded();
        // A new order must never share an earlier haircut.
        if (_backing() < totalPrincipal) revert PositionMoved();
        _accrue();

        generation = currentGeneration[tick];
        Book storage book = books[tick][generation];
        _syncBook(book);
        uint256 key = _key(tick, generation);
        Order storage order = orders[msg.sender][key];
        _settle(order, book);

        stable.safeTransferFrom(msg.sender, address(this), amount);
        (uint256 before,) = staker.userInfo(address(stable), address(this));
        stable.forceApprove(address(staker), amount);
        staker.stake(address(stable), amount);
        (uint256 afterwards,) = staker.userInfo(address(stable), address(this));
        uint256 credited = afterwards - before;

        uint256 minted = book.shares == 0 ? credited : Math.mulDiv(credited, book.shares, book.principal);
        book.shares += minted;
        book.principal += credited;
        totalPrincipal += credited;
        order.shares += minted;
        _rebase(order, book);
        orderKeys[msg.sender].add(key);
        activeTicks |= 1 << tick;
        emit OrderPlaced(msg.sender, tick, generation, credited);
    }

    /// @notice Takes back unspent stablecoin. `amount` above what is left (such as `type(uint256).max`) takes all of it.
    /// @dev Only blocked while Stable Staker itself refuses withdrawals (paused, or its vault below par).
    function cancel(uint8 tick, uint32 generation, uint256 amount) external nonReentrant returns (uint256 received) {
        _accrue();
        Book storage book = books[tick][generation];
        _syncBook(book);
        Order storage order = orders[msg.sender][_key(tick, generation)];
        _settle(order, book);

        uint256 left = book.shares == 0 ? 0 : Math.mulDiv(order.shares, book.principal, book.shares);
        if (amount > left) amount = left;
        if (amount == 0) revert InsufficientOrder();
        uint256 burned =
            amount == left ? order.shares : Math.mulDiv(amount, book.shares, book.principal, Math.Rounding.Ceil);
        // The last holder out takes the rounding dust, so a book never holds stablecoin without shares.
        if (burned == book.shares) amount = book.principal;

        uint256 toPull = _toReal(amount);
        order.shares -= burned;
        book.shares -= burned;
        book.principal -= amount;
        totalPrincipal -= amount;
        _rebase(order, book);
        if (book.principal == 0 && generation == currentGeneration[tick]) activeTicks &= ~(1 << tick);

        received = closed ? toPull : _unstake(toPull);
        stable.safeTransfer(msg.sender, received);
        emit OrderCancelled(msg.sender, tick, generation, amount, received);
        _collect(tick, generation, order);
    }

    /// @notice Pays out the phUSD bought and Antimatter earned by one order. The order itself stays open.
    /// @dev Antimatter that Stable Staker will not release yet (claims switched off) stays owed.
    function collect(uint8 tick, uint32 generation) external nonReentrant returns (uint256 phUSDOut, uint256 amOut) {
        _accrue();
        Book storage book = books[tick][generation];
        _syncBook(book);
        Order storage order = orders[msg.sender][_key(tick, generation)];
        _settle(order, book);
        (phUSDOut, amOut) = _collect(tick, generation, order);
        if (phUSDOut == 0 && amOut == 0) revert NothingToCollect();
    }

    // ============ Keepers ============

    /// @notice Fills orders the market has reached, highest price first. Open to anyone; the caller earns
    ///         `keeperFeeBps` of the phUSD bought.
    /// @param maxBooks How many ticks to fill at most, to bound gas.
    function fill(uint256 maxBooks) external nonReentrant returns (uint256 spent, uint256 keeperFee) {
        if (paused) revert IsPaused();
        if (closed) revert IsClosed();
        _checkPosition();
        _accrue();
        if (block.timestamp >= windowStart + 1 days) {
            windowStart = block.timestamp;
            filledInWindow = 0;
        }
        uint256 filled;
        while (filled < maxBooks && activeTicks != 0) {
            uint8 tick = uint8(Math.log2(activeTicks));
            if (_retireIfSpent(tick)) continue;
            uint256 amount = _fillable(tick, dailyFillCap - Math.min(filledInWindow, dailyFillCap));
            if (amount == 0) break;
            keeperFee += _fillBook(tick, amount);
            spent += amount;
            filledInWindow += amount;
            filled++;
        }
        if (spent == 0) revert NothingToFill();
        phUSD.safeTransfer(msg.sender, keeperFee);
    }

    function _fillBook(uint8 tick, uint256 amount) internal returns (uint256 fee) {
        uint32 generation = currentGeneration[tick];
        Book storage book = books[tick][generation];
        _syncBook(book);

        uint256 real = _toReal(amount);
        book.principal -= amount;
        totalPrincipal -= amount;
        uint256 received = _unstake(real);

        // The users' guarantee: net of the fee, at least amount / limit phUSD.
        uint256 minNet = Math.mulDiv(amount * scale, 100, tick, Math.Rounding.Ceil);
        uint256 minGross = Math.mulDiv(minNet, BPS, BPS - keeperFeeBps, Math.Rounding.Ceil);
        uint256 before = phUSD.balanceOf(address(this));
        stable.forceApprove(address(swapHelper), received);
        swapHelper.swapToPhUSD(address(stable), received, minGross, address(this), block.timestamp);
        uint256 bought = phUSD.balanceOf(address(this)) - before;
        if (bought < minGross) revert NothingToFill();

        fee = Math.mulDiv(bought, keeperFeeBps, BPS);
        book.phUSDPerShare += Math.mulDiv(bought - fee, ACC, book.shares);
        emit Filled(tick, generation, msg.sender, amount, bought, fee);

        _retireIfSpent(tick);
    }

    /// @dev Moves a tick on to a fresh book. Whatever is left in the old one stays owned by its holders.
    function _retireIfSpent(uint8 tick) internal returns (bool) {
        uint32 generation = currentGeneration[tick];
        Book storage book = books[tick][generation];
        if (book.principal >= DUST && book.principal * MAX_SHARE_INFLATION >= book.shares) return false;
        currentGeneration[tick] = generation + 1;
        activeTicks &= ~(1 << tick);
        return true;
    }

    // ============ Views ============

    /// @notice Stablecoin that {fill} would spend on `tick`'s book right now, ignoring higher ticks.
    function fillable(uint8 tick) external view returns (uint256) {
        if (paused || closed || tick < MIN_TICK || tick > MAX_TICK) return 0;
        uint256 used = block.timestamp >= windowStart + 1 days ? 0 : filledInWindow;
        return _fillable(tick, dailyFillCap - Math.min(used, dailyFillCap));
    }

    /// @notice Pool price of one phUSD in dollars (USDS), 18 decimals, before the pool fee.
    function marketPrice() external view returns (uint256) {
        (uint256 rPh, uint256 rUsd) = _reserves();
        return Math.mulDiv(rUsd, 1e18, rPh);
    }

    /// @notice Unspent stablecoin waiting at each tick from MIN_TICK to MAX_TICK.
    function depth() external view returns (uint256[] memory stableAtTick) {
        stableAtTick = new uint256[](MAX_TICK - MIN_TICK + 1);
        for (uint8 t = MIN_TICK; t <= MAX_TICK; t++) {
            stableAtTick[t - MIN_TICK] = books[t][currentGeneration[t]].principal;
        }
    }

    /// @notice Every order of `user` that still holds stablecoin or uncollected earnings.
    function ordersOf(address user) external view returns (OrderView[] memory list) {
        uint256 idx = _projectedIndex();
        uint256 n = orderKeys[user].length();
        list = new OrderView[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 key = orderKeys[user].at(i);
            (uint8 tick, uint32 gen) = (uint8(key), uint32(key >> 8));
            Book storage b = books[tick][gen];
            Order storage o = orders[user][key];
            uint256 amPer = b.amPerShare;
            if (b.shares > 0) amPer += Math.mulDiv(b.principal, idx - b.amIndex, b.shares);
            list[i] = OrderView({
                tick: tick,
                generation: gen,
                stableLeft: b.shares == 0 ? 0 : Math.mulDiv(o.shares, b.principal, b.shares),
                phUSD: o.phUSDOwed + Math.mulDiv(o.shares, b.phUSDPerShare - o.phUSDPaid, ACC),
                antimatter: Math.mulDiv(o.amOwed + Math.mulDiv(o.shares, amPer - o.amPaid, ACC), amScale, ACC)
            });
        }
    }

    // ============ Safety ============

    /// @notice Leaves a Stable Staker pool that has started its terminal migration. Open to anyone, because the
    ///         payout is fixed at the snapshot and waiting only risks the operator moving the position first.
    function evacuate() external nonReentrant {
        if (closed) revert IsClosed();
        if (staker.poolState(address(stable)) != 1) revert NotMigrating();
        _accrue();
        staker.userMigrate(address(stable));
        _close();
    }

    /// @notice Pulls everything out through Stable Staker's emergency exit, for when its normal withdrawals are stuck.
    ///         Unclaimed Antimatter is forfeited, spread evenly over every order.
    function emergencyUnwind() external nonReentrant {
        if (msg.sender != owner() && msg.sender != pauser) revert NotAuthorised();
        if (closed) revert IsClosed();
        _accrue();
        // Save what can be saved; fails harmlessly while the staker is paused or claims are off.
        try staker.claim(address(stable)) {} catch {}
        staker.emergencyWithdraw(address(stable));
        _close();
    }

    function _close() internal {
        closed = true;
        uint256 owed = amCumulative - amPaidOut;
        uint256 held = antimatter.balanceOf(address(this));
        if (held < owed) amScale = Math.mulDiv(held, ACC, owed);
        emit Closed(stable.balanceOf(address(this)), totalPrincipal, amScale);
    }

    // ============ Admin ============

    function pause() external override {
        if (msg.sender != pauser && msg.sender != owner()) revert NotAuthorised();
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external override {
        if (msg.sender != pauser && msg.sender != owner()) revert NotAuthorised();
        paused = false;
        emit Unpaused(msg.sender);
    }

    function setPauser(address newPauser) external onlyOwner {
        pauser = newPauser;
        emit PauserSet(newPauser);
    }

    function setLimits(
        uint256 newTotalCap,
        uint256 newDailyFillCap,
        uint256 newKeeperFeeBps,
        uint256 newConversionCostBps
    ) external onlyOwner {
        _setLimits(newTotalCap, newDailyFillCap, newKeeperFeeBps, newConversionCostBps);
    }

    function _setLimits(uint256 cap, uint256 daily, uint256 feeBps, uint256 costBps) internal {
        // Zero caps would silently disable the feature or read as "no limit"; use {pause} to stop.
        if (cap == 0 || daily < MIN_FILL || feeBps > MAX_KEEPER_FEE_BPS || costBps > MAX_CONVERSION_COST_BPS) {
            revert BadConfig();
        }
        (totalCap, dailyFillCap, keeperFeeBps, conversionCostBps) = (cap, daily, feeBps, costBps);
        emit LimitsSet(cap, daily, feeBps, costBps);
    }

    /// @notice Step one of following a position that a Stable Staker migration moved to a new contract.
    function proposeStaker(address newStaker) external onlyOwner {
        if (newStaker == address(0)) revert ZeroAddress();
        pendingStaker = newStaker;
        pendingStakerReadyAt = block.timestamp + STAKER_CHANGE_DELAY;
        emit StakerProposed(newStaker, pendingStakerReadyAt);
    }

    /// @notice Step two. Requires the old position to be gone and the new one to be there, so it can never abandon funds.
    function acceptStaker() external onlyOwner nonReentrant {
        if (pendingStaker == address(0) || block.timestamp < pendingStakerReadyAt) revert NotReady();
        if (closed) revert IsClosed();
        IBuyOrderStaker next = IBuyOrderStaker(pendingStaker);
        (uint256 oldAmount,) = staker.userInfo(address(stable), address(this));
        if (oldAmount != 0 || next.antimatter() != address(antimatter)) revert BadConfig();
        emit StakerChanged(address(staker), address(next));
        staker = next;
        pendingStaker = address(0);
        _checkPosition();
        _accrue();
    }

    // ============ Internal: position ============

    function _backing() internal view returns (uint256 amount) {
        if (closed) return stable.balanceOf(address(this));
        (amount,) = staker.userInfo(address(stable), address(this));
    }

    /// @dev Stops everything while the staked position is somewhere else. A position that merely shrank (a migration
    ///      haircut) stays open for exits, and {_toReal} shares the loss evenly.
    function _checkPosition() internal view {
        if (!closed && totalPrincipal > 0 && _backing() == 0) revert PositionMoved();
    }

    /// @dev Booked amount to the amount that is really there. One to one unless an exit or migration took a haircut.
    function _toReal(uint256 booked) internal view returns (uint256) {
        _checkPosition();
        uint256 backing = _backing();
        return backing >= totalPrincipal ? booked : Math.mulDiv(booked, backing, totalPrincipal);
    }

    function _unstake(uint256 amount) internal returns (uint256) {
        uint256 before = stable.balanceOf(address(this));
        staker.withdraw(address(stable), amount);
        return stable.balanceOf(address(this)) - before;
    }

    // ============ Internal: pricing ============

    /// @dev Pool reserves as (phUSD, dollars), both 18 decimals.
    function _reserves() internal view returns (uint256 rPh, uint256 rUsd) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (uint256 ph, uint256 s) = phUSDIsToken0 ? (r0, r1) : (r1, r0);
        return (ph, sUSDS.convertToAssets(s));
    }

    /// @dev Stablecoin that lifts the last phUSD bought to exactly the tick, counting the 0.3% pool fee, the keeper fee
    ///      and the conversion cost: solves (Q + f*c*x)^2 = f * c * limit * P * Q for x, with f = 0.997.
    function _toLimit(uint8 tick) internal view returns (uint256) {
        (uint256 p, uint256 q) = _reserves();
        uint256 c = BPS - conversionCostBps;
        uint256 target =
            Math.sqrt(Math.mulDiv(p * q, 997 * uint256(tick) * (BPS - keeperFeeBps) * c, 1000 * 100 * BPS * BPS));
        return target <= q ? 0 : Math.mulDiv(target - q, 1000 * BPS, 997 * c) / scale;
    }

    function _fillable(uint8 tick, uint256 dayLeft) internal view returns (uint256 amount) {
        uint256 principal = books[tick][currentGeneration[tick]].principal;
        if (principal < DUST) return 0;
        amount = Math.min(Math.min(_toLimit(tick), principal), dayLeft);
        if (amount < MIN_FILL && amount < principal) return 0;
    }

    // ============ Internal: accounting ============

    function _key(uint8 tick, uint32 generation) internal pure returns (uint256) {
        return (uint256(generation) << 8) | tick;
    }

    function _cumulative() internal view returns (uint256) {
        return staker.claimableReward(address(stable), address(this)) + antimatter.balanceOf(address(this)) + amPaidOut;
    }

    function _projectedIndex() internal view returns (uint256) {
        if (closed || totalPrincipal == 0) return amIndex;
        uint256 cum = _cumulative();
        return cum > amCumulative ? amIndex + Math.mulDiv(cum - amCumulative, ACC, totalPrincipal) : amIndex;
    }

    function _accrue() internal {
        if (closed || totalPrincipal == 0) return;
        amIndex = _projectedIndex();
        uint256 cum = _cumulative();
        if (cum > amCumulative) amCumulative = cum;
    }

    function _syncBook(Book storage book) internal {
        if (book.shares > 0) book.amPerShare += Math.mulDiv(book.principal, amIndex - book.amIndex, book.shares);
        book.amIndex = amIndex;
    }

    function _settle(Order storage order, Book storage book) internal {
        order.phUSDOwed += Math.mulDiv(order.shares, book.phUSDPerShare - order.phUSDPaid, ACC);
        order.amOwed += Math.mulDiv(order.shares, book.amPerShare - order.amPaid, ACC);
        _rebase(order, book);
    }

    function _rebase(Order storage order, Book storage book) internal {
        order.phUSDPaid = book.phUSDPerShare;
        order.amPaid = book.amPerShare;
    }

    function _collect(uint8 tick, uint32 generation, Order storage order)
        internal
        returns (uint256 phUSDOut, uint256 amOut)
    {
        phUSDOut = Math.min(order.phUSDOwed, phUSD.balanceOf(address(this)));
        order.phUSDOwed -= phUSDOut;

        uint256 owed = Math.mulDiv(order.amOwed, amScale, ACC);
        uint256 held = antimatter.balanceOf(address(this));
        if (held < owed && !closed) {
            try staker.claim(address(stable)) {} catch {}
            held = antimatter.balanceOf(address(this));
        }
        amOut = Math.min(owed, held);
        order.amOwed = amOut == owed ? 0 : order.amOwed - amOut;
        amPaidOut += amOut;

        // A spent book can never pay out again, so its orders drop off the user's list once collected.
        if (books[tick][generation].principal == 0) order.shares = 0;
        if (order.shares == 0 && order.phUSDOwed == 0 && order.amOwed == 0) {
            orderKeys[msg.sender].remove(_key(tick, generation));
        }
        if (phUSDOut > 0) phUSD.safeTransfer(msg.sender, phUSDOut);
        if (amOut > 0) antimatter.safeTransfer(msg.sender, amOut);
        emit Collected(msg.sender, tick, generation, phUSDOut, amOut);
    }
}
