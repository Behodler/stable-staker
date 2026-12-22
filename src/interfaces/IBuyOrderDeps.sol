// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The part of {StableStakerV2} that {EarningBuyOrders} uses. The order contract is an ordinary staker:
///         nothing here is permissioned and the staker needs no change.
interface IBuyOrderStaker {
    function stake(address token, uint256 amount) external;
    function withdraw(address token, uint256 amount) external;
    function claim(address token) external;
    function emergencyWithdraw(address token) external;
    function userMigrate(address token) external;
    function claimableReward(address token, address account) external view returns (uint256);
    function userInfo(address token, address user) external view returns (uint256 amount, uint256 rewardDebt);
    /// @dev `StableStakerV2.PoolState`: 0 = Active, 1 = Migrating.
    function poolState(address token) external view returns (uint8);
    function antimatter() external view returns (address);
}

/// @notice The one function of phase-2-staging's `UniswapHelper` that a fill uses.
interface IBuyOrderSwap {
    function swapToPhUSD(address tokenIn, uint256 amountIn, uint256 minPhusdOut, address recipient, uint256 deadline)
        external
        returns (uint256 phusdOut);
}

/// @notice The Uniswap V2 pair reads used to find the market price.
interface IBuyOrderPair {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function token0() external view returns (address);
    function token1() external view returns (address);
}
