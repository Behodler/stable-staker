// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MockERC20} from "./MockERC20.sol";

/// @notice sUSDS stand-in with a settable dollar value per share.
contract MockSavingsUSDS is MockERC20("Savings USDS", "sUSDS", 18) {
    uint256 public rate = 1.12e18;

    function setRate(uint256 r) external {
        rate = r;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        return shares * rate / 1e18;
    }
}

/// @notice The phUSD/sUSDS pool and UniswapHelper's stablecoin route in one contract, with Uniswap V2's exact swap formula
///         (0.3% fee, integer rounding). The real helper and pair bytecode live in phase-2-staging.
contract MockPhUSDMarket {
    using SafeERC20 for IERC20;

    MockERC20 public immutable phUSD;
    MockSavingsUSDS public immutable sUSDS;
    MockERC20 public immutable stable;
    bool public immutable phUSDFirst;
    /// @notice Stands in for the Curve leg that USDe and DOLA take on the way to USDC.
    uint256 public conversionCostBps;

    constructor(MockERC20 phUSD_, MockSavingsUSDS sUSDS_, MockERC20 stable_, bool phUSDFirst_) {
        (phUSD, sUSDS, stable, phUSDFirst) = (phUSD_, sUSDS_, stable_, phUSDFirst_);
    }

    function setConversionCost(uint256 bps) external {
        conversionCostBps = bps;
    }

    function token0() external view returns (address) {
        return phUSDFirst ? address(phUSD) : address(sUSDS);
    }

    function token1() external view returns (address) {
        return phUSDFirst ? address(sUSDS) : address(phUSD);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        (uint112 p, uint112 s) = (uint112(phUSD.balanceOf(address(this))), uint112(sUSDS.balanceOf(address(this))));
        return phUSDFirst ? (p, s, 0) : (s, p, 0);
    }

    function _out(uint256 amountIn, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        uint256 withFee = amountIn * 997;
        return withFee * rOut / (rIn * 1000 + withFee);
    }

    function swapToPhUSD(address tokenIn, uint256 amountIn, uint256 minOut, address to, uint256)
        external
        returns (uint256 out)
    {
        require(tokenIn == address(stable), "token");
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 shares = amountIn * 10 ** (18 - stable.decimals()) * (10_000 - conversionCostBps) * 1e14 / sUSDS.rate();
        out = _out(shares, sUSDS.balanceOf(address(this)), phUSD.balanceOf(address(this)));
        require(out >= minOut, "InsufficientOutput");
        sUSDS.mint(address(this), shares);
        phUSD.transfer(to, out);
    }

    /// @dev Sells phUSD for dollars, paid in USDC.
    function sell(uint256 phIn) external returns (uint256 stableOut) {
        uint256 shares = _out(phIn, phUSD.balanceOf(address(this)), sUSDS.balanceOf(address(this)));
        phUSD.transferFrom(msg.sender, address(this), phIn);
        sUSDS.transfer(address(0xdead), shares);
        stableOut = shares * sUSDS.rate() / 10 ** (36 - stable.decimals());
        stable.mint(msg.sender, stableOut);
    }
}
