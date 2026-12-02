// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
}

/// Subset of Base's B20 / B20 Asset interface (base-std IB20, IB20Asset) used by Earnhold.
interface IB20Asset is IERC20 {
    function mint(address to, uint256 amount) external;
    function burn(uint256 amount) external;
    function policyId(bytes32 policyScope) external view returns (uint64);
    function balanceOfUI(address account) external view returns (uint256);
}

/// Base PolicyRegistry precompile (0x8453...0002). Policy id 0 is the built-in always-allow.
interface IPolicyRegistry {
    function isAuthorized(uint64 policyId, address account) external view returns (bool);
}

/// Chainlink AggregatorV3 subset. Coinbase NAV feeds (mainnet) and NavMirrorOracle (testnet) implement it.
interface INavFeed {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// Where the vault buys and sells stock tokens. MockStockDesk on testnet; a DEX adapter on mainnet.
interface IStockVenue {
    function quoteBuy(address stock, uint256 usdcIn) external view returns (uint256 unitsOut, uint256 price);
    function quoteSell(address stock, uint256 units) external view returns (uint256 usdcOut, uint256 price);
    function buy(address stock, uint256 usdcIn, uint256 minUnitsOut, address to) external returns (uint256 unitsOut);
    function sell(address stock, uint256 units, uint256 minUsdcOut, address to) external returns (uint256 usdcOut);
}

/// Lender the vault repays from revenue. Implemented by CreditPool (credit line step).
interface ICreditPool {
    function debtOf(address borrower) external view returns (uint256);
    function draw(uint256 usdc) external;
    function repay(uint256 usdc) external;
}
