// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, IB20Asset, INavFeed, IStockVenue} from "./Interfaces.sol";

/// @notice DISCLOSED SIMULATION. A testnet "market maker" for Earnhold's B20 mirror tokens: it mints units
///         at NAV plus a spread when paid in USDC and burns them at NAV minus the spread when bought back.
///         It refuses to trade when the price feed is stale, as a real market would be closed.
///         Only the Earnhold vault may trade: nobody else can buy or sell stock tokens here.
/// @dev Holds MINT_ROLE and BURN_ROLE on each listed mirror token. On mainnet a DEX adapter implementing
///      IStockVenue takes its place.
contract MockStockDesk is IStockVenue {
    struct Listing {
        INavFeed feed;
        uint256 scale; // 10**(tokenDecimals + feedDecimals - 6): units * price / scale = USDC (6 decimals)
    }

    IERC20 public immutable usdc;
    address public owner;
    address public vault; // the only account that may buy or sell
    uint16 public spreadBps;
    uint32 public maxPriceAge;
    mapping(address => Listing) public listings;

    event Listed(address indexed stock, address feed);
    event Bought(address indexed stock, address indexed to, uint256 usdcIn, uint256 units, uint256 price);
    event Sold(address indexed stock, address indexed to, uint256 units, uint256 usdcOut, uint256 price);
    event ParamsUpdated(uint16 spreadBps, uint32 maxPriceAge);
    event VaultUpdated(address vault);

    error NotOwner();
    error NotVault();
    error NotListed(address stock);
    error MarketClosed(address stock, uint256 updatedAt);
    error BadPrice(address stock);
    error BadParams();
    error MinOut(uint256 got, uint256 min);
    error InsufficientLiquidity(uint256 have, uint256 need);
    error TransferFailed();

    constructor(IERC20 usdc_, address owner_, uint16 spreadBps_, uint32 maxPriceAge_) {
        usdc = usdc_;
        owner = owner_;
        _setParams(spreadBps_, maxPriceAge_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault();
        _;
    }

    function setVault(address vault_) external onlyOwner {
        vault = vault_;
        emit VaultUpdated(vault_);
    }

    function list(address stock, INavFeed feed) external onlyOwner {
        uint256 d = uint256(IERC20(stock).decimals()) + feed.decimals();
        if (d < 6) revert BadParams();
        listings[stock] = Listing(feed, 10 ** (d - 6));
        emit Listed(stock, address(feed));
    }

    function setParams(uint16 spreadBps_, uint32 maxPriceAge_) external onlyOwner {
        _setParams(spreadBps_, maxPriceAge_);
    }

    function withdraw(address to, uint256 amount) external onlyOwner {
        _ok(usdc.transfer(to, amount));
    }

    function quoteBuy(address stock, uint256 usdcIn) public view returns (uint256 unitsOut, uint256 price) {
        (Listing memory l, uint256 nav,) = _nav(stock);
        price = nav * (10_000 + spreadBps) / 10_000;
        unitsOut = usdcIn * l.scale * 10_000 / (nav * (10_000 + spreadBps));
    }

    function quoteSell(address stock, uint256 units) public view returns (uint256 usdcOut, uint256 price) {
        (Listing memory l, uint256 nav,) = _nav(stock);
        price = nav * (10_000 - spreadBps) / 10_000;
        usdcOut = units * nav * (10_000 - spreadBps) / (l.scale * 10_000);
    }

    function buy(address stock, uint256 usdcIn, uint256 minUnitsOut, address to)
        external
        onlyVault
        returns (uint256 units)
    {
        _requireOpen(stock);
        uint256 price;
        (units, price) = quoteBuy(stock, usdcIn);
        if (units == 0 || units < minUnitsOut) revert MinOut(units, minUnitsOut);
        _ok(usdc.transferFrom(msg.sender, address(this), usdcIn));
        IB20Asset(stock).mint(to, units);
        emit Bought(stock, to, usdcIn, units, price);
    }

    function sell(address stock, uint256 units, uint256 minUsdcOut, address to)
        external
        onlyVault
        returns (uint256 usdcOut)
    {
        _requireOpen(stock);
        uint256 price;
        (usdcOut, price) = quoteSell(stock, units);
        if (usdcOut == 0 || usdcOut < minUsdcOut) revert MinOut(usdcOut, minUsdcOut);
        uint256 have = usdc.balanceOf(address(this));
        if (have < usdcOut) revert InsufficientLiquidity(have, usdcOut);
        _ok(IB20Asset(stock).transferFrom(msg.sender, address(this), units));
        IB20Asset(stock).burn(units);
        _ok(usdc.transfer(to, usdcOut));
        emit Sold(stock, to, units, usdcOut, price);
    }

    function _setParams(uint16 spreadBps_, uint32 maxPriceAge_) internal {
        if (spreadBps_ >= 10_000 || maxPriceAge_ == 0) revert BadParams();
        (spreadBps, maxPriceAge) = (spreadBps_, maxPriceAge_);
        emit ParamsUpdated(spreadBps_, maxPriceAge_);
    }

    function _nav(address stock) internal view returns (Listing memory l, uint256 nav, uint256 updatedAt) {
        l = listings[stock];
        if (address(l.feed) == address(0)) revert NotListed(stock);
        int256 answer;
        (, answer,, updatedAt,) = l.feed.latestRoundData();
        if (answer <= 0) revert BadPrice(stock);
        nav = uint256(answer);
    }

    function _ok(bool success) internal pure {
        if (!success) revert TransferFailed();
    }

    function _requireOpen(address stock) internal view {
        (,, uint256 updatedAt) = _nav(stock);
        if (block.timestamp - updatedAt > maxPriceAge) revert MarketClosed(stock, updatedAt);
    }
}
