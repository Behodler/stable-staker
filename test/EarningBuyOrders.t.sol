// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Antimatter} from "antimatter/Antimatter.sol";
import {ERC4626YieldStrategy} from "reflax-yield-vault/concreteYieldStrategies/ERC4626YieldStrategy.sol";
import {ERC4626MarketYieldStrategy} from "reflax-yield-vault/concreteYieldStrategies/ERC4626MarketYieldStrategy.sol";
import {IAMMAdapter} from "reflax-yield-vault/AMMAdapters/IAMMAdapter.sol";
import {IYieldStrategy} from "reflax-yield-vault/interfaces/IYieldStrategy.sol";
import {StableStakerV2, IAntimatter} from "../src/StableStakerV2.sol";
import {CrossVersionMigrator} from "../src/CrossVersionMigrator.sol";
import {EarningBuyOrders} from "../src/EarningBuyOrders.sol";
import {IBuyOrderStaker, IBuyOrderSwap, IBuyOrderPair} from "../src/interfaces/IBuyOrderDeps.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockERC4626Vault} from "./mocks/MockERC4626Vault.sol";
import {MockPhUSDMarket, MockSavingsUSDS} from "./mocks/MockPhUSDMarket.sol";

/// @dev Real StableStakerV2, Antimatter and ERC4626YieldStrategy; only the tokens, vault and pool are stand-ins.
///      Pool reserves are the live ones of 2026-12-22 (34,423 phUSD against $30,560).
abstract contract BuyOrdersFixture is Test {
    MockERC20 usdc;
    MockERC20 phUSD;
    MockSavingsUSDS sUSDS;
    MockPhUSDMarket market;
    MockERC4626Vault vault;
    IYieldStrategy strategy;
    Antimatter antimatter;
    StableStakerV2 staker;
    EarningBuyOrders orders;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address keeper = makeAddr("keeper");
    address whale = makeAddr("whale");
    uint256 constant AM_PER_DAY = 10 ether;
    /// @dev One whole stablecoin.
    uint256 U;

    function _decimals() internal pure virtual returns (uint8) {
        return 6;
    }

    function _conversionCostBps() internal pure virtual returns (uint256) {
        return 0;
    }

    function _deployStrategy() internal virtual returns (IYieldStrategy) {
        return new ERC4626YieldStrategy(address(this), address(usdc), address(vault));
    }

    function setUp() public virtual {
        usdc = new MockERC20("Coin", "COIN", _decimals());
        U = 10 ** _decimals();
        phUSD = new MockERC20("Phoenix USD", "phUSD", 18);
        sUSDS = new MockSavingsUSDS();
        market = new MockPhUSDMarket(phUSD, sUSDS, usdc, true);
        phUSD.mint(address(market), 34_423 ether);
        sUSDS.mint(address(market), 27_285 ether);

        antimatter = new Antimatter(address(this));
        staker = _newStaker();
        vault = new MockERC4626Vault(usdc);
        strategy = _deployStrategy();
        strategy.setClient(address(staker), true);
        staker.setYieldStrategy(address(usdc), strategy);

        orders = new EarningBuyOrders(
            IBuyOrderStaker(address(staker)),
            usdc,
            phUSD,
            IERC4626(address(sUSDS)),
            IBuyOrderPair(address(market)),
            IBuyOrderSwap(address(market)),
            50_000 * U,
            10_000 * U,
            50,
            _conversionCostBps(),
            address(this)
        );
        // Another depositor and some yield, so the vault share price is not a round number.
        _fund(whale, 1_000_000 * U);
        vm.prank(whale);
        staker.stake(address(usdc), 5_000 * U);
        usdc.mint(address(this), 77 * U + 7);
        usdc.approve(address(vault), type(uint256).max);
        vault.accrue(77 * U + 7);
        _fund(alice, 100_000 * U);
        _fund(bob, 100_000 * U);
    }

    function _newStaker() internal returns (StableStakerV2 s) {
        s = new StableStakerV2(IAntimatter(address(antimatter)), address(this));
        antimatter.setApprovedMinter(address(s), true);
        s.addToken(address(usdc));
        s.antimatterPerDay(address(usdc), AM_PER_DAY);
        s.setClaimEnabled(true);
        s.setPauser(address(this));
    }

    function _fund(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(orders), type(uint256).max);
        usdc.approve(address(staker), type(uint256).max);
        phUSD.approve(address(market), type(uint256).max);
        vm.stopPrank();
    }

    function _place(address who, uint8 tick, uint256 amount) internal {
        vm.prank(who);
        orders.place(tick, amount);
    }

    function _dump(uint256 amount) internal returns (uint256 proceeds) {
        phUSD.mint(whale, amount);
        vm.prank(whale);
        proceeds = market.sell(amount);
    }

    function _fill() internal returns (uint256 spent, uint256 fee) {
        vm.prank(keeper);
        return orders.fill(10);
    }

    function _staked() internal view returns (uint256 amount) {
        (amount,) = staker.userInfo(address(usdc), address(orders));
    }

    function _one(address who) internal view returns (EarningBuyOrders.OrderView memory v) {
        EarningBuyOrders.OrderView[] memory l = orders.ordersOf(who);
        assertEq(l.length, 1, "one order");
        return l[0];
    }
}

contract EarningBuyOrdersTest is BuyOrdersFixture {
    // ---------- earning while waiting ----------

    function test_waitingUSDC_isStaked_andEarnsAntimatter() public {
        _place(alice, 85, 5_000e6);
        assertApproxEqAbs(_staked(), 5_000e6, 1); // the strategy credits 1 wei less at this share price
        assertEq(usdc.balanceOf(address(orders)), 0);
        vm.warp(block.timestamp + 2 days);
        // Alice is half of the pool.
        assertApproxEqAbs(_one(alice).antimatter, AM_PER_DAY, 1e10);
        vm.prank(alice);
        (, uint256 am) = orders.collect(85, 0);
        assertApproxEqAbs(am, AM_PER_DAY, 1e10);
        assertEq(antimatter.balanceOf(alice), am);
        assertApproxEqAbs(_one(alice).stableLeft, 5_000e6, 1); // views round down
    }

    function test_antimatter_splitsByAmountAndTime_acrossTicks() public {
        _place(alice, 85, 1_000e6);
        vm.warp(block.timestamp + 1 days);
        _place(bob, 80, 3_000e6);
        uint256 aliceFirst = _one(alice).antimatter;
        vm.warp(block.timestamp + 1 days);
        assertApproxEqRel(_one(bob).antimatter, 3 * (_one(alice).antimatter - aliceFirst), 1e9);
    }

    // ---------- filling ----------

    function test_noFill_whileMarketIsAboveLimit() public {
        _place(alice, 85, 5_000e6);
        assertEq(orders.fillable(85), 0);
        vm.expectRevert(EarningBuyOrders.NothingToFill.selector);
        orders.fill(10);
    }

    function test_fill_liftsPriceBackToLimit_andRespectsIt() public {
        _place(alice, 85, 5_000e6);
        _dump(5_000 ether);
        assertApproxEqRel(orders.marketPrice(), 0.677e18, 0.01e18);
        (uint256 spent, uint256 fee) = _fill();
        EarningBuyOrders.OrderView memory v = _one(alice);
        assertApproxEqAbs(v.stableLeft + spent, 5_000e6, 1); // views round down
        assertEq(phUSD.balanceOf(keeper), fee);
        assertApproxEqRel(fee, (v.phUSD + fee) * 50 / 10_000, 1e12);
        // Average paid, fees and all, is at or under the limit.
        assertLe(spent * 1e12 * 100, v.phUSD * 85);
        // The next phUSD would cost 85c with fees: the pool sits just under the limit.
        assertApproxEqRel(orders.marketPrice(), 0.85e18 * 0.997 * 0.995, 0.001e18);
        assertLt(orders.fillable(85), 25e6);
    }

    function test_partialFill_sharedByDeposit_lateOrderGetsNoneOfIt() public {
        _place(alice, 85, 3_000e6);
        _place(bob, 85, 1_000e6);
        _dump(2_000 ether);
        _fill();
        uint256 a = _one(alice).phUSD;
        assertApproxEqRel(a, 3 * _one(bob).phUSD, 1e9);
        address carol = makeAddr("carol");
        _fund(carol, 1_000e6);
        _place(carol, 85, 1_000e6);
        assertEq(_one(carol).phUSD, 0);
        assertApproxEqAbs(_one(carol).stableLeft, 1_000e6, 2);
        assertEq(_one(alice).phUSD, a);
        _dump(2_000 ether);
        _fill();
        assertGt(_one(carol).phUSD, 0);
    }

    function test_highestLimitFillsFirst() public {
        _place(alice, 80, 1_000e6);
        _place(bob, 85, 500e6);
        _dump(6_000 ether);
        (uint256 spent,) = _fill();
        assertGt(spent, 500e6);
        assertEq(_one(bob).stableLeft, 0);
        assertGt(_one(alice).phUSD, 0);
        uint256 bobAvg = 500e18 * 1e18 / _one(bob).phUSD;
        assertLt(bobAvg, 0.85e18);
    }

    function test_spentBook_startsNewGeneration_oldStaysCollectable() public {
        _place(alice, 85, 100e6);
        _dump(5_000 ether);
        _fill();
        assertEq(orders.currentGeneration(85), 1);
        _place(bob, 85, 100e6);
        assertEq(_one(bob).generation, 1);
        uint256 due = _one(alice).phUSD;
        vm.prank(alice);
        (uint256 got,) = orders.collect(85, 0);
        assertEq(got, due);
        assertEq(orders.ordersOf(alice).length, 0);
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.NothingToCollect.selector);
        orders.collect(85, 0);
    }

    function test_dailyCap_limitsFills_thenResets() public {
        orders.setLimits(50_000e6, 100e6, 50, 0);
        _place(alice, 85, 5_000e6);
        _dump(5_000 ether);
        (uint256 spent,) = _fill();
        assertEq(spent, 100e6);
        vm.expectRevert(EarningBuyOrders.NothingToFill.selector);
        orders.fill(10);
        // Lowering the cap mid-window must not brick filling.
        orders.setLimits(50_000e6, 50e6, 50, 0);
        vm.expectRevert(EarningBuyOrders.NothingToFill.selector);
        orders.fill(10);
        vm.warp(block.timestamp + 1 days);
        (spent,) = _fill();
        assertEq(spent, 50e6);
    }

    /// @dev Pushing the price down to trigger orders and buying back afterwards loses money.
    function test_manipulator_losesMoney() public {
        _place(alice, 85, 5_000e6);
        uint256 stake = 4_000 ether;
        uint256 proceeds = _dump(stake);
        vm.startPrank(whale);
        orders.fill(10); // keeps the keeper fee too
        usdc.approve(address(market), type(uint256).max);
        uint256 back = market.swapToPhUSD(address(usdc), proceeds, 0, whale, 0);
        vm.stopPrank();
        assertGt(back, 0);
        assertLt(phUSD.balanceOf(whale), stake); // includes both the buy-back and the fee
        assertLe(uint256(5_000e6 - _one(alice).stableLeft) * 1e14, _one(alice).phUSD * 85);
    }

    function testFuzz_priceGuarantee(uint8 tick, uint256 dep, uint256 dump, uint256 rate) public {
        tick = uint8(bound(tick, 1, 99));
        dep = bound(dep, 10e6, 50_000e6);
        dump = bound(dump, 0, 1_000_000 ether);
        sUSDS.setRate(bound(rate, 1e18, 1.5e18));
        _place(alice, tick, dep);
        if (dump > 0) _dump(dump);
        uint256 expected = orders.fillable(tick);
        if (expected == 0) return;
        (uint256 spent,) = _fill();
        assertEq(spent, expected);
        assertLe(spent * 1e14, _one(alice).phUSD * tick);
    }

    /// @dev The bottom of the range: a one cent order waits, fills after a crash, and never pays more than a cent.
    function test_lowestTick_fillsAfterACrash() public {
        _place(alice, 1, 1_000e6);
        assertEq(orders.depth()[0], _one(alice).stableLeft);
        assertEq(orders.depth().length, 99);
        assertEq(orders.fillable(1), 0);
        _dump(1_000_000 ether);
        (uint256 spent,) = _fill();
        assertGt(spent, 0);
        assertLe(spent * 1e14, _one(alice).phUSD);
    }

    // ---------- cancelling ----------

    function test_cancel_partThenAll() public {
        _place(alice, 85, 1_000e6);
        _place(bob, 85, 500e6);
        vm.warp(block.timestamp + 1 days);
        uint256 before = usdc.balanceOf(alice);
        vm.startPrank(alice);
        orders.cancel(85, 0, 400e6);
        assertApproxEqAbs(usdc.balanceOf(alice) - before, 400e6, 2);
        orders.cancel(85, 0, type(uint256).max);
        vm.stopPrank();
        assertApproxEqAbs(usdc.balanceOf(alice) - before, 1_000e6, 4);
        assertGt(antimatter.balanceOf(alice), 0);
        assertEq(orders.ordersOf(alice).length, 0);
        assertApproxEqAbs(_one(bob).stableLeft, 500e6, 1);
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.InsufficientOrder.selector);
        orders.cancel(85, 0, 1);
    }

    function test_limits_onPlacing() public {
        vm.startPrank(alice);
        vm.expectRevert(EarningBuyOrders.BadTick.selector);
        orders.place(0, 100e6);
        vm.expectRevert(EarningBuyOrders.BadTick.selector);
        orders.place(100, 100e6);
        vm.expectRevert(EarningBuyOrders.AmountTooSmall.selector);
        orders.place(85, 10e6 - 1);
        vm.expectRevert(EarningBuyOrders.CapExceeded.selector);
        orders.place(85, 50_001e6);
        vm.stopPrank();
    }

    // ---------- safety ----------

    function test_pause_stopsOrdersAndFills_neverExits() public {
        orders.setPauser(keeper);
        _place(alice, 85, 1_000e6);
        vm.warp(block.timestamp + 1 days);
        _dump(5_000 ether);
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.NotAuthorised.selector);
        orders.pause();
        vm.prank(keeper);
        orders.pause();
        vm.expectRevert(EarningBuyOrders.IsPaused.selector);
        orders.fill(1);
        vm.startPrank(alice);
        vm.expectRevert(EarningBuyOrders.IsPaused.selector);
        orders.place(85, 100e6);
        orders.collect(85, 0);
        orders.cancel(85, 0, type(uint256).max);
        vm.stopPrank();
    }

    function test_closedClaimGate_keepsAntimatterOwed() public {
        staker.setClaimEnabled(false);
        _place(alice, 85, 5_000e6);
        vm.warp(block.timestamp + 1 days);
        uint256 due = _one(alice).antimatter;
        vm.prank(alice);
        orders.cancel(85, 0, type(uint256).max);
        assertEq(antimatter.balanceOf(alice), 0);
        assertEq(_one(alice).antimatter, due);
        // Bob arrives before the gate opens and must not receive any of it.
        _place(bob, 85, 5_000e6);
        staker.setClaimEnabled(true);
        vm.prank(alice);
        orders.collect(85, 0);
        assertApproxEqAbs(antimatter.balanceOf(alice), due, 1);
        assertLt(_one(bob).antimatter, 1e10);
    }

    function test_emergencyUnwind_whenStakerPaused_sharesLossEvenly() public {
        _place(alice, 85, 3_000e6);
        _place(bob, 80, 1_000e6);
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        orders.collect(85, 0); // claims for everyone, so Bob's day-one share is held here
        vm.warp(block.timestamp + 1 days);
        staker.pause();
        vm.prank(alice);
        vm.expectRevert();
        orders.cancel(85, 0, type(uint256).max);

        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.NotAuthorised.selector);
        orders.emergencyUnwind();
        uint256 aliceDue = _one(alice).antimatter;
        uint256 bobDue = _one(bob).antimatter;
        orders.emergencyUnwind();
        assertEq(usdc.balanceOf(address(this)), 0, "owner receives nothing");

        uint256 a0 = antimatter.balanceOf(alice);
        vm.prank(alice);
        uint256 aliceBack = orders.cancel(85, 0, type(uint256).max);
        vm.prank(bob);
        uint256 bobBack = orders.cancel(80, 0, type(uint256).max);
        assertApproxEqAbs(aliceBack, 3_000e6, 3);
        assertApproxEqAbs(bobBack, 1_000e6, 3);
        // Both keep the same fraction of what they were owed.
        assertApproxEqRel((antimatter.balanceOf(alice) - a0) * bobDue, antimatter.balanceOf(bob) * aliceDue, 1e12);
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.IsClosed.selector);
        orders.place(85, 100e6);
    }

    function test_evacuate_duringMigration_withVaultLoss() public {
        _place(alice, 85, 3_000e6);
        _place(bob, 80, 1_000e6);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(EarningBuyOrders.NotMigrating.selector);
        orders.evacuate();
        uint256 due = _one(alice).antimatter;
        // The vault loses 10%, then Stable Staker starts a terminal migration.
        uint256 held = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(0xdead), held / 10);
        staker.setMigrator(address(this));
        staker.initiateMigration(address(usdc));
        vm.prank(keeper);
        orders.evacuate();
        vm.prank(alice);
        uint256 a = orders.cancel(85, 0, type(uint256).max);
        vm.prank(bob);
        uint256 b = orders.cancel(80, 0, type(uint256).max);
        assertLt(a, 3_000e6);
        assertApproxEqAbs(a, 3 * b, 6);
        assertApproxEqRel(antimatter.balanceOf(alice), due, 1e12);
    }

    function test_operatorMigratesPosition_followedAfterDelay() public {
        _place(alice, 85, 3_000e6);
        vm.warp(block.timestamp + 1 days);
        uint256 due = _one(alice).antimatter;
        StableStakerV2 next = _newStaker();
        CrossVersionMigrator migrator = new CrossVersionMigrator(staker, next, address(this));
        staker.setMigrator(address(migrator));
        next.setMigrator(address(migrator));
        migrator.initiateMigration(address(usdc));
        address[] memory who = new address[](1);
        who[0] = address(orders);
        migrator.migrate(address(usdc), who);

        // Nothing can be cashed out against the empty old position in the meantime.
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.PositionMoved.selector);
        orders.cancel(85, 0, type(uint256).max);

        orders.proposeStaker(address(next));
        vm.expectRevert(EarningBuyOrders.NotReady.selector);
        orders.acceptStaker();
        vm.warp(block.timestamp + 3 days);
        orders.acceptStaker();
        assertGt(_one(alice).antimatter, due);
        vm.prank(alice);
        assertApproxEqAbs(orders.cancel(85, 0, type(uint256).max), 3_000e6, 3);
    }

    function test_migrationHaircut_isShared_andBlocksNewOrders() public {
        _place(alice, 85, 3_000e6);
        _place(bob, 80, 1_000e6);
        uint256 held = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(0xdead), held / 10);
        StableStakerV2 next = _newStaker();
        CrossVersionMigrator migrator = new CrossVersionMigrator(staker, next, address(this));
        staker.setMigrator(address(migrator));
        next.setMigrator(address(migrator));
        migrator.initiateMigration(address(usdc));
        address[] memory who = new address[](1);
        who[0] = address(orders);
        migrator.migrate(address(usdc), who);
        orders.proposeStaker(address(next));
        vm.warp(block.timestamp + 3 days);
        orders.acceptStaker();

        vm.prank(bob);
        vm.expectRevert(EarningBuyOrders.PositionMoved.selector);
        orders.place(80, 100e6);
        vm.prank(alice);
        uint256 a = orders.cancel(85, 0, type(uint256).max);
        vm.prank(bob);
        uint256 b = orders.cancel(80, 0, type(uint256).max);
        assertLt(a, 3_000e6);
        assertApproxEqAbs(a, 3 * b, 6);
        assertEq(_staked(), 0);
    }

    /// @dev A crumb left at the top tick must not block the orders below it.
    function test_dustAtTopTick_cannotBlockFills() public {
        _place(bob, 99, 10e6);
        vm.prank(bob);
        orders.cancel(99, 0, 10e6 - 10);
        _place(alice, 85, 1_000e6);
        _dump(5_000 ether);
        vm.prank(keeper);
        (uint256 spent,) = orders.fill(1);
        assertApproxEqAbs(spent, 1_000e6, 1);
        assertEq(orders.currentGeneration(99), 1);
    }

    function test_acceptStaker_refusedWhilePositionIsInPlace() public {
        _place(alice, 85, 3_000e6);
        orders.proposeStaker(address(_newStaker()));
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert(EarningBuyOrders.BadConfig.selector);
        orders.acceptStaker();
    }

    function test_config_refusesUnsafeValues() public {
        vm.expectRevert(EarningBuyOrders.BadConfig.selector);
        orders.setLimits(0, 1_000e6, 50, 0);
        vm.expectRevert(EarningBuyOrders.BadConfig.selector);
        orders.setLimits(1_000e6, 0, 50, 0);
        vm.expectRevert(EarningBuyOrders.BadConfig.selector);
        orders.setLimits(1_000e6, 1_000e6, 101, 0);
        vm.prank(alice);
        vm.expectRevert();
        orders.setLimits(1_000e6, 1_000e6, 50, 0);
    }
}

/// @dev DOLA: 18 decimals, a plain vault, and a Curve leg on the way to the pool.
contract EarningBuyOrdersDolaTest is BuyOrdersFixture {
    function _decimals() internal pure virtual override returns (uint8) {
        return 18;
    }

    function _conversionCostBps() internal pure virtual override returns (uint256) {
        return 20;
    }

    function setUp() public virtual override {
        super.setUp();
        market.setConversionCost(10);
    }

    function test_minimums_scaleWithDecimals() public {
        assertEq(orders.MIN_ORDER(), 10 ether);
        vm.prank(alice);
        vm.expectRevert(EarningBuyOrders.AmountTooSmall.selector);
        orders.place(85, 10 ether - 1);
    }

    function test_earnFillCollectCancel() public {
        _place(alice, 85, 5_000 ether);
        vm.warp(block.timestamp + 1 days);
        assertGt(_one(alice).antimatter, 4 ether);
        _dump(3_000 ether);
        uint256 booked = _one(alice).stableLeft;
        (uint256 spent,) = _fill();
        EarningBuyOrders.OrderView memory v = _one(alice);
        assertApproxEqAbs(v.stableLeft + spent, booked, 2);
        assertGt(v.stableLeft, 0);
        assertLe(spent * 100, v.phUSD * 85);
        assertApproxEqRel(orders.marketPrice(), 0.843e18, 0.003e18);

        vm.startPrank(alice);
        orders.collect(85, 0);
        uint256 back = orders.cancel(85, 0, type(uint256).max);
        vm.stopPrank();
        assertEq(phUSD.balanceOf(alice), v.phUSD);
        // An exit may cost up to 0.3% for USDe and nothing for DOLA.
        assertGe(back, v.stableLeft * 997 / 1000);
        assertEq(orders.totalPrincipal(), 0);
    }

    function testFuzz_priceGuarantee(uint8 tick, uint256 dep, uint256 dump) public {
        tick = uint8(bound(tick, 1, 99));
        _place(alice, tick, bound(dep, 10 ether, 50_000 ether));
        _dump(bound(dump, 1 ether, 1_000_000 ether));
        uint256 expected = orders.fillable(tick);
        if (expected == 0) return;
        (uint256 spent,) = _fill();
        assertEq(spent, expected);
        assertLe(spent * 100, _one(alice).phUSD * tick);
    }

    /// @dev If conversion turns out dearer than configured, a fill near the limit reverts instead of overpaying.
    function test_unexpectedConversionCost_neverBreaksTheLimit() public {
        _place(alice, 85, 5_000 ether);
        _dump(1_000 ether);
        market.setConversionCost(300);
        vm.expectRevert("InsufficientOutput");
        orders.fill(1);
        assertApproxEqRel(_one(alice).stableLeft, 5_000 ether, 0.004e18);
    }
}

/// @dev USDe: its strategy buys and sells vault shares on a market, books 0.3% less than was deposited, and pays a
///      little less than was asked for on the way out. Runs every DOLA test again.
contract EarningBuyOrdersUsdeTest is EarningBuyOrdersDolaTest {
    HaircutAMM amm;

    function _conversionCostBps() internal pure override returns (uint256) {
        return 30;
    }

    function _deployStrategy() internal override returns (IYieldStrategy) {
        amm = new HaircutAMM(vault);
        usdc.mint(address(amm), 5_000_000 ether);
        usdc.mint(address(this), 2_000_000 ether);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(2_000_000 ether, address(amm));
        ERC4626MarketYieldStrategy s =
            new ERC4626MarketYieldStrategy(address(this), address(usdc), address(vault), address(amm));
        s.setSlippageTolerance(30);
        return s;
    }

    function test_orderIsBookedAtTheCreditedAmount() public {
        _place(alice, 85, 1_000 ether);
        assertApproxEqAbs(_one(alice).stableLeft, 997 ether, 1);
        assertEq(orders.totalPrincipal(), _staked());
    }
}

/// @dev Swaps between a vault's asset and its shares at fair value less 0.1%.
contract HaircutAMM is IAMMAdapter {
    MockERC4626Vault immutable vault;

    constructor(MockERC4626Vault vault_) {
        vault = vault_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut) external returns (uint256 out) {
        out = tokenIn == address(vault) ? vault.convertToAssets(amountIn) : vault.convertToShares(amountIn);
        out = out * 999 / 1000;
        require(out >= minOut, "slippage");
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).transfer(msg.sender, out);
    }
}

/// @dev Random users, prices, sales, fills, cancels and time.
contract BuyOrdersHandler is BuyOrdersFixture {
    address[4] users;
    uint256 public fills;

    function init() external {
        BuyOrdersFixture.setUp();
        for (uint256 i = 0; i < 4; i++) {
            users[i] = address(uint160(0x1000 + i));
            _fund(users[i], 1_000_000e6);
        }
    }

    function place(uint256 u, uint8 tick, uint256 amt) external {
        uint256 room = orders.totalCap() - orders.totalPrincipal();
        if (room < 10e6) return;
        _place(users[u % 4], uint8(bound(tick, 78, 92)), bound(amt, 10e6, room > 5_000e6 ? 5_000e6 : room));
    }

    function dump(uint256 amt) external {
        _dump(bound(amt, 1 ether, 3_000 ether));
    }

    function buy(uint256 amt) external {
        vm.startPrank(whale);
        usdc.mint(whale, 5_000e6);
        usdc.approve(address(market), type(uint256).max);
        market.swapToPhUSD(address(usdc), bound(amt, 1e6, 3_000e6), 0, whale, 0);
        vm.stopPrank();
    }

    function fill(uint256 n) external {
        vm.prank(keeper);
        try orders.fill(bound(n, 1, 5)) {
            fills++;
        } catch (bytes memory e) {
            require(bytes4(e) == EarningBuyOrders.NothingToFill.selector, "unexpected fill revert");
        }
    }

    function exit(uint256 u, uint256 which, uint256 amt) external {
        address who = users[u % 4];
        EarningBuyOrders.OrderView[] memory l = orders.ordersOf(who);
        if (l.length == 0) return;
        EarningBuyOrders.OrderView memory v = l[which % l.length];
        if (v.stableLeft + v.phUSD + v.antimatter == 0) return;
        vm.prank(who);
        if (v.stableLeft > 0) orders.cancel(v.tick, v.generation, bound(amt, 1, v.stableLeft * 2));
        else orders.collect(v.tick, v.generation);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 2 days));
    }

    function solvency()
        external
        view
        returns (uint256 usdcOwed, uint256 phOwed, uint256 amOwed, uint256 st, uint256 ph, uint256 am)
    {
        for (uint256 i = 0; i < 4; i++) {
            EarningBuyOrders.OrderView[] memory l = orders.ordersOf(users[i]);
            for (uint256 j = 0; j < l.length; j++) {
                usdcOwed += l[j].stableLeft;
                phOwed += l[j].phUSD;
                amOwed += l[j].antimatter;
            }
        }
        st = _staked();
        ph = phUSD.balanceOf(address(orders));
        am = antimatter.balanceOf(address(orders)) + staker.claimableReward(address(usdc), address(orders));
        require(st == orders.totalPrincipal(), "booked == staked");
    }

    function exitAll() external {
        for (uint256 i = 0; i < 4; i++) {
            EarningBuyOrders.OrderView[] memory l = orders.ordersOf(users[i]);
            for (uint256 j = 0; j < l.length; j++) {
                if (l[j].stableLeft + l[j].phUSD + l[j].antimatter == 0) continue;
                vm.prank(users[i]);
                if (l[j].stableLeft > 0) orders.cancel(l[j].tick, l[j].generation, type(uint256).max);
                else orders.collect(l[j].tick, l[j].generation);
            }
        }
    }
}

contract EarningBuyOrdersInvariantTest is Test {
    BuyOrdersHandler h;

    function setUp() public {
        h = new BuyOrdersHandler();
        h.init();
        bytes4[] memory s = new bytes4[](6);
        (s[0], s[1], s[2]) = (h.place.selector, h.dump.selector, h.buy.selector);
        (s[3], s[4], s[5]) = (h.fill.selector, h.exit.selector, h.warp.selector);
        targetSelector(FuzzSelector(address(h), s));
        targetContract(address(h));
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_everythingOwedIsThere() public view {
        (uint256 u, uint256 p, uint256 a, uint256 st, uint256 ph, uint256 am) = h.solvency();
        assertLe(u, st, "USDC");
        assertLe(p, ph, "phUSD");
        assertLe(a, am + 1e6, "Antimatter"); // Stable Staker's own per-settlement rounding, in wei
    }

    function afterInvariant() public {
        h.exitAll();
    }
}
