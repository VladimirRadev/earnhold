// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, IB20Asset, IPolicyRegistry, INavFeed, IStockVenue, ICreditPool} from "./Interfaces.sol";

/// @title EarnholdVault
/// @notice The treasury of one research agent. USDC revenue (x402 payments land here directly) is booked by a
///         fixed waterfall: debt repayment, then an operating reserve, then a share of the surplus that may be
///         invested in tokenized stocks, then retained profit for the owner. The agent key can only act inside
///         the owner's mandate; every refusal reverts with a named rule.
contract EarnholdVault {
    struct Mandate {
        uint128 reserveTarget; // USDC (6 decimals) the reserve is filled to before any surplus exists
        uint16 repayShareBps; // share of new revenue that repays debt first
        uint16 investShareBps; // share of the surplus that becomes investable
        uint128 maxTradeUsdc; // per invest call
        uint16 maxSlippageBps; // venue price vs NAV
        uint32 maxOracleAge; // seconds; an older price means the market is closed or the feed is frozen
        uint128 dailyExpenseCap; // payExpense total per UTC day
    }

    struct Stock {
        INavFeed feed;
        uint16 maxWeightBps; // cap on this stock's share of the investment portfolio
        bool allowed; // may be bought
        uint256 scale; // 10**(tokenDecimals + feedDecimals - 6)
    }

    IPolicyRegistry public constant POLICY_REGISTRY = IPolicyRegistry(0x8453000000000000000000000000000000000002);
    bytes32 public constant MINT_RECEIVER_POLICY = keccak256("MINT_RECEIVER_POLICY");
    bytes32 public constant TRANSFER_RECEIVER_POLICY = keccak256("TRANSFER_RECEIVER_POLICY");

    IERC20 public immutable usdc;
    address public owner;
    address public agent;
    IStockVenue public venue;
    ICreditPool public creditPool;
    Mandate internal _mandate;

    uint256 public reserve;
    uint256 public investable;
    uint256 public retained;
    uint256 public booked; // USDC the buckets account for; anything above it is new revenue

    bool public attested;
    uint256 public attestedAt;

    mapping(address => Stock) public stockConfig;
    address[] internal _stocks;
    mapping(address => bool) public payees;
    uint256 public expenseDay;
    uint256 public spentToday;
    uint256 private _lock = 1;

    event RevenueBooked(uint256 amount, uint256 toRepay, uint256 toReserve, uint256 toInvestable, uint256 toRetained);
    event ExpensePaid(address indexed payee, uint256 usdc, bytes32 memo);
    event Invested(address indexed stock, uint256 usdcIn, uint256 unitsOut, uint256 navPrice);
    event Divested(address indexed stock, uint256 units, uint256 usdcOut, uint256 navPrice);
    event Repaid(uint256 usdc, bytes32 source);
    event Attested(address indexed owner, uint256 at);
    event RetainedWithdrawn(address indexed to, uint256 usdc);
    event MandateUpdated(Mandate mandate);
    event StockUpdated(address indexed stock, address feed, uint16 maxWeightBps, bool allowed);
    event PayeeUpdated(address indexed payee, bool allowed);
    event AgentUpdated(address agent);
    event VenueUpdated(address venue);
    event CreditPoolUpdated(address pool);

    error MandateViolation(bytes32 rule);
    error NotOwner();
    error NotAgent();
    error BadConfig();
    error Reentrancy();
    error TransferFailed();

    constructor(IERC20 usdc_, address owner_, address agent_, IStockVenue venue_, Mandate memory m) {
        if (address(usdc_) == address(0) || owner_ == address(0) || agent_ == address(0)) revert BadConfig();
        usdc = usdc_;
        owner = owner_;
        agent = agent_;
        venue = venue_;
        _setMandate(m);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyAgent() {
        if (msg.sender != agent) revert NotAgent();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ------------------------------------------------------------------ revenue

    /// @notice Books every USDC that arrived since the last call through the waterfall. Anyone may call it.
    function sync() external nonReentrant returns (uint256 amount) {
        uint256 bal = usdc.balanceOf(address(this));
        if (bal <= booked) return 0;
        amount = bal - booked;
        Mandate memory m = _mandate;

        uint256 debt = debtOf();
        uint256 toRepay = _min(amount * m.repayShareBps / 10_000, debt);
        if (toRepay > 0) {
            _ok(usdc.approve(address(creditPool), toRepay));
            creditPool.repay(toRepay);
            emit Repaid(toRepay, "REVENUE");
        }
        uint256 rest = amount - toRepay;
        uint256 toReserve = reserve < m.reserveTarget ? _min(rest, m.reserveTarget - reserve) : 0;
        rest -= toReserve;
        uint256 toInvestable = rest * m.investShareBps / 10_000;
        uint256 toRetained = rest - toInvestable;

        reserve += toReserve;
        investable += toInvestable;
        retained += toRetained;
        booked = usdc.balanceOf(address(this));
        emit RevenueBooked(amount, toRepay, toReserve, toInvestable, toRetained);
    }

    // ------------------------------------------------------------------ agent actions

    /// @notice Operating costs come first: paid only from the reserve, only to allowlisted payees, capped per day.
    function payExpense(address payee, uint256 amount, bytes32 memo) external onlyAgent nonReentrant {
        if (!payees[payee]) revert MandateViolation("PAYEE");
        if (amount == 0) revert MandateViolation("ZERO_AMOUNT");
        if (amount > reserve) revert MandateViolation("RESERVE_EXCEEDED");
        uint256 day = block.timestamp / 1 days;
        uint256 spent = day == expenseDay ? spentToday : 0;
        if (spent + amount > _mandate.dailyExpenseCap) revert MandateViolation("DAILY_CAP");
        (expenseDay, spentToday) = (day, spent + amount);
        reserve -= amount;
        booked -= amount;
        _ok(usdc.transfer(payee, amount));
        emit ExpensePaid(payee, amount, memo);
    }

    /// @notice Buys a stock with money from the investable bucket only; the reserve can never be invested.
    function invest(address stock, uint256 usdcIn, uint256 minUnitsOut)
        external
        onlyAgent
        nonReentrant
        returns (uint256 units)
    {
        (bool ok, bytes32 rule) = checkInvest(stock, usdcIn);
        if (!ok) revert MandateViolation(rule);
        (uint256 nav,) = _price(stock);
        uint256 before = usdc.balanceOf(address(this));
        _ok(usdc.approve(address(venue), usdcIn));
        units = venue.buy(stock, usdcIn, minUnitsOut, address(this));
        // Move bookkeeping by what actually left, so unsynced revenue is never absorbed unsplit.
        uint256 spent = before - usdc.balanceOf(address(this));
        investable -= spent;
        booked -= spent;
        emit Invested(stock, spent, units, nav);
    }

    /// @notice Sells a listed stock back to the venue; proceeds return to the investable bucket.
    function divest(address stock, uint256 units, uint256 minUsdcOut)
        external
        onlyAgent
        nonReentrant
        returns (uint256 usdcOut)
    {
        Stock memory s = stockConfig[stock];
        if (address(s.feed) == address(0)) revert MandateViolation("NOT_LISTED");
        if (units == 0) revert MandateViolation("ZERO_AMOUNT");
        (uint256 nav, uint256 updatedAt) = _price(stock);
        if (!_fresh(updatedAt)) revert MandateViolation("STALE_PRICE");
        (, uint256 bid) = venue.quoteSell(stock, units);
        if (bid < nav * (10_000 - _mandate.maxSlippageBps) / 10_000) revert MandateViolation("SLIPPAGE");
        uint256 before = usdc.balanceOf(address(this));
        _ok(IERC20(stock).approve(address(venue), units));
        venue.sell(stock, units, minUsdcOut, address(this));
        usdcOut = usdc.balanceOf(address(this)) - before;
        investable += usdcOut;
        booked += usdcOut;
        emit Divested(stock, units, usdcOut, nav);
    }

    // ------------------------------------------------------------------ owner

    /// @notice The owner states onchain that they are not a US person and live in an eligible jurisdiction.
    ///         Coinbase tokenized stocks are offered only outside the US; no purchase happens before this.
    function attestEligibleNonUS() external onlyOwner {
        (attested, attestedAt) = (true, block.timestamp);
        emit Attested(msg.sender, block.timestamp);
    }

    function setMandate(Mandate calldata m) external onlyOwner {
        _setMandate(m);
    }

    function setStock(address stock, INavFeed feed, uint16 maxWeightBps, bool allowed) external onlyOwner {
        if (stock == address(0) || address(feed) == address(0) || maxWeightBps > 10_000) revert BadConfig();
        uint256 d = uint256(IERC20(stock).decimals()) + feed.decimals();
        if (d < 6) revert BadConfig();
        if (address(stockConfig[stock].feed) == address(0)) _stocks.push(stock);
        stockConfig[stock] = Stock(feed, maxWeightBps, allowed, 10 ** (d - 6));
        emit StockUpdated(stock, address(feed), maxWeightBps, allowed);
    }

    function setPayee(address payee, bool allowed) external onlyOwner {
        payees[payee] = allowed;
        emit PayeeUpdated(payee, allowed);
    }

    function setAgent(address agent_) external onlyOwner {
        if (agent_ == address(0)) revert BadConfig();
        agent = agent_;
        emit AgentUpdated(agent_);
    }

    function setVenue(IStockVenue venue_) external onlyOwner {
        venue = venue_;
        emit VenueUpdated(address(venue_));
    }

    function setCreditPool(ICreditPool pool) external onlyOwner {
        creditPool = pool;
        emit CreditPoolUpdated(address(pool));
    }

    function withdrawRetained(address to, uint256 amount) external onlyOwner nonReentrant {
        if (amount > retained) revert MandateViolation("RETAINED_EXCEEDED");
        retained -= amount;
        booked -= amount;
        _ok(usdc.transfer(to, amount));
        emit RetainedWithdrawn(to, amount);
    }

    // ------------------------------------------------------------------ views

    /// @notice Pre-flight of `invest`: the first mandate rule the trade would break, in a fixed order.
    function checkInvest(address stock, uint256 usdcIn) public view returns (bool ok, bytes32 rule) {
        Mandate memory m = _mandate;
        Stock memory s = stockConfig[stock];
        if (!attested) return (false, "NOT_ATTESTED");
        if (!s.allowed) return (false, "NOT_ALLOWED");
        if (usdcIn == 0) return (false, "ZERO_AMOUNT");
        if (usdcIn > m.maxTradeUsdc) return (false, "TRADE_CAP");
        if (usdcIn > investable) return (false, "RESERVE_PROTECTED");
        (uint256 nav, uint256 updatedAt) = _price(stock);
        if (!_fresh(updatedAt)) return (false, "STALE_PRICE");
        if (!issuerAllows(stock)) return (false, "POLICY");
        if ((valueOf(stock) + usdcIn) * 10_000 > uint256(s.maxWeightBps) * portfolioValue()) {
            return (false, "WEIGHT_CAP");
        }
        (, uint256 ask) = venue.quoteBuy(stock, usdcIn);
        if (ask > nav * (10_000 + m.maxSlippageBps) / 10_000) return (false, "SLIPPAGE");
        return (true, "");
    }

    /// @notice Whether the token issuer's B20 policies let this vault receive the token (by mint or transfer).
    function issuerAllows(address stock) public view returns (bool) {
        IB20Asset t = IB20Asset(stock);
        return POLICY_REGISTRY.isAuthorized(t.policyId(MINT_RECEIVER_POLICY), address(this))
            && POLICY_REGISTRY.isAuthorized(t.policyId(TRANSFER_RECEIVER_POLICY), address(this));
    }

    /// @notice Value in USDC (6 decimals) of the vault's units of `stock` at the last NAV.
    ///         NAV already includes the B20 multiplier, so raw units x NAV is the value.
    function valueOf(address stock) public view returns (uint256) {
        Stock memory s = stockConfig[stock];
        if (address(s.feed) == address(0)) return 0;
        (uint256 nav,) = _price(stock);
        return IERC20(stock).balanceOf(address(this)) * nav / s.scale;
    }

    /// @notice The investment portfolio: stock value plus USDC waiting to be invested. Weight caps refer to it.
    function portfolioValue() public view returns (uint256 total) {
        total = investable;
        for (uint256 i; i < _stocks.length; ++i) {
            total += valueOf(_stocks[i]);
        }
    }

    function holding(address stock)
        external
        view
        returns (
            uint256 units,
            uint256 shareUnits,
            uint256 valueUsdc,
            uint256 weightBps,
            uint16 maxWeightBps,
            uint256 priceUpdatedAt
        )
    {
        units = IERC20(stock).balanceOf(address(this));
        shareUnits = IB20Asset(stock).balanceOfUI(address(this));
        valueUsdc = valueOf(stock);
        uint256 p = portfolioValue();
        weightBps = p == 0 ? 0 : valueUsdc * 10_000 / p;
        maxWeightBps = stockConfig[stock].maxWeightBps;
        (, priceUpdatedAt) = _price(stock);
    }

    function buckets() external view returns (uint256, uint256, uint256, uint256) {
        return (reserve, investable, retained, debtOf());
    }

    function debtOf() public view returns (uint256) {
        return address(creditPool) == address(0) ? 0 : creditPool.debtOf(address(this));
    }

    function stocks() external view returns (address[] memory) {
        return _stocks;
    }

    function mandate() external view returns (Mandate memory) {
        return _mandate;
    }

    // ------------------------------------------------------------------ internal

    function _setMandate(Mandate memory m) internal {
        if (m.repayShareBps > 10_000 || m.investShareBps > 10_000 || m.maxSlippageBps > 10_000 || m.maxOracleAge == 0)
        {
            revert BadConfig();
        }
        _mandate = m;
        emit MandateUpdated(m);
    }

    /// @dev A non-positive answer counts as "no price" and is reported as stale (updatedAt 0).
    function _price(address stock) internal view returns (uint256 nav, uint256 updatedAt) {
        (, int256 answer,, uint256 upd,) = stockConfig[stock].feed.latestRoundData();
        if (answer <= 0) return (0, 0);
        return (uint256(answer), upd);
    }

    function _fresh(uint256 updatedAt) internal view returns (bool) {
        return updatedAt != 0 && block.timestamp - updatedAt <= _mandate.maxOracleAge;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _ok(bool success) internal pure {
        if (!success) revert TransferFailed();
    }
}
