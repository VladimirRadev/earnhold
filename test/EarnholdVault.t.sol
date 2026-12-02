// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture, IB20Admin, IPolicyAdmin} from "./Fixture.sol";
import {IERC20, INavFeed, IStockVenue, ICreditPool} from "../src/Interfaces.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";
import {MockStockDesk} from "../src/MockStockDesk.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";

/// Test double: a lender the vault repays from revenue.
contract MockCreditPool is ICreditPool {
    IERC20 internal immutable usdc;
    uint256 public debt;

    constructor(IERC20 usdc_, uint256 debt_) {
        (usdc, debt) = (usdc_, debt_);
    }

    function debtOf(address) external view returns (uint256) {
        return debt;
    }

    function repay(uint256 amount) external {
        usdc.transferFrom(msg.sender, address(this), amount);
        debt -= amount;
    }
    function draw(uint256) external {}
}

/// Test double: a venue that calls back into the vault during a trade.
contract ReenteringVenue is IStockVenue {
    function quoteBuy(address, uint256) external pure returns (uint256, uint256) {
        return (1e8, 150e8);
    }

    function quoteSell(address, uint256) external pure returns (uint256, uint256) {
        return (1e6, 150e8);
    }

    function buy(address, uint256, uint256, address) external returns (uint256) {
        EarnholdVault(msg.sender).sync();
        return 0;
    }

    function sell(address, uint256, uint256, address) external pure returns (uint256) {
        return 0;
    }
}

/// Test double: an ERC-20 whose transfers report failure instead of reverting.
contract FalseToken {
    mapping(address => uint256) public balanceOf;

    function setBalance(address a, uint256 v) external {
        balanceOf[a] = v;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }

    function approve(address, uint256) external pure returns (bool) {
        return false;
    }

    function decimals() external pure returns (uint8) {
        return 6;
    }
}

contract EarnholdVaultTest is Fixture {
    // ------------------------------------------------------------------ waterfall

    function test_sync_noNewMoney_booksNothing() public {
        assertEq(vault.sync(), 0);
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r + i + t, 0);
    }

    function test_sync_fillsReserveFirst() public {
        _earn(3e6);
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r, 3e6);
        assertEq(i, 0);
        assertEq(t, 0);
    }

    function test_sync_splitsSurplusAfterReserveIsFull() public {
        deal(address(USDC), customer, 9e6);
        vm.prank(customer);
        USDC.transfer(address(vault), 9e6);
        vm.expectEmit(address(vault));
        emit EarnholdVault.RevenueBooked(9e6, 0, 5e6, 2e6, 2e6);
        vault.sync();
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r, 5e6);
        assertEq(i, 2e6);
        assertEq(t, 2e6);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_sync_repaysDebtFirst_cappedByDebt() public {
        MockCreditPool pool = new MockCreditPool(USDC, 2e6);
        vm.prank(owner);
        vault.setCreditPool(pool);
        _earn(10e6); // 30 % = 3, but only 2 is owed
        assertEq(pool.debt(), 0);
        assertEq(USDC.balanceOf(address(pool)), 2e6);
        (uint256 r, uint256 i, uint256 t, uint256 d) = _buckets();
        assertEq(d, 0);
        assertEq(r, 5e6);
        assertEq(i, 1.5e6);
        assertEq(t, 1.5e6);
    }

    function test_sync_repaysDebtFirst_cappedByShare() public {
        MockCreditPool pool = new MockCreditPool(USDC, 100e6);
        vm.prank(owner);
        vault.setCreditPool(pool);
        _earn(10e6);
        assertEq(pool.debt(), 97e6);
        (uint256 r,,, uint256 d) = _buckets();
        assertEq(d, 97e6);
        assertEq(r, 5e6); // 7 left after repayment: reserve takes 5
    }

    function test_unsyncedRevenue_isNotAbsorbedByATrade() public {
        _earn(25e6); // reserve 5, investable 10, retained 10
        deal(address(USDC), customer, 1e6);
        vm.prank(customer);
        USDC.transfer(address(vault), 1e6); // arrives, not yet booked
        vm.prank(agent);
        vault.invest(nvda, 1e6, 0);
        assertEq(vault.sync(), 1e6); // still booked later, through the waterfall
    }

    // ------------------------------------------------------------------ expenses

    function test_payExpense_onlyAgent() public {
        _earn(5e6);
        vm.expectRevert(EarnholdVault.NotAgent.selector);
        vault.payExpense(payee, 1, "x");
    }

    function test_payExpense_payeeMustBeAllowlisted() public {
        _earn(5e6);
        vm.prank(agent);
        vm.expectRevert(_violation("PAYEE"));
        vault.payExpense(customer, 1e5, "x");
    }

    function test_payExpense_zero() public {
        vm.prank(agent);
        vm.expectRevert(_violation("ZERO_AMOUNT"));
        vault.payExpense(payee, 0, "x");
    }

    function test_payExpense_onlyFromReserve() public {
        _earn(25e6); // reserve 5, investable 10, retained 10
        vm.prank(owner);
        vault.setMandate(_mandateWithCap(100e6));
        vm.prank(agent);
        vm.expectRevert(_violation("RESERVE_EXCEEDED"));
        vault.payExpense(payee, 5e6 + 1, "x");
    }

    function test_payExpense_dailyCap_andResetNextDay() public {
        _earn(5e6);
        vm.startPrank(agent);
        vault.payExpense(payee, 0.6e6, "gpu");
        vm.expectRevert(_violation("DAILY_CAP"));
        vault.payExpense(payee, 0.5e6, "gpu");
        vm.warp(block.timestamp + 1 days);
        vault.payExpense(payee, 0.5e6, "gpu");
        vm.stopPrank();
        assertEq(USDC.balanceOf(payee), 1.1e6);
    }

    function test_payExpense_reducesReserveOnly() public {
        _earn(25e6);
        vm.prank(agent);
        vm.expectEmit(address(vault));
        emit EarnholdVault.ExpensePaid(payee, 1e6, "gpu");
        vault.payExpense(payee, 1e6, "gpu");
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r, 4e6);
        assertEq(i, 10e6);
        assertEq(t, 10e6);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    // ------------------------------------------------------------------ invest: every rule

    function test_invest_onlyAgent() public {
        _earn(25e6);
        vm.expectRevert(EarnholdVault.NotAgent.selector);
        vault.invest(nvda, 1e6, 0);
    }

    function test_invest_refusedBeforeAttestation() public {
        vm.startPrank(owner);
        EarnholdVault v = new EarnholdVault(USDC, owner, agent, desk, defaultMandate());
        v.setStock(nvda, oNvda, 4_000, true);
        vm.stopPrank();
        (bool ok, bytes32 rule) = v.checkInvest(nvda, 1e6);
        assertFalse(ok);
        assertEq(rule, "NOT_ATTESTED");
        vm.prank(agent);
        vm.expectRevert(_violation("NOT_ATTESTED"));
        v.invest(nvda, 1e6, 0);
    }

    function test_invest_stockMustBeAllowed() public {
        _earn(25e6);
        vm.prank(owner);
        vault.setStock(nvda, oNvda, 4_000, false);
        _expectRefusal(nvda, 1e6, "NOT_ALLOWED");
        _expectRefusal(makeAddr("unknown"), 1e6, "NOT_ALLOWED");
    }

    function test_invest_zero() public {
        _earn(25e6);
        _expectRefusal(nvda, 0, "ZERO_AMOUNT");
    }

    function test_invest_tradeCap() public {
        _earn(25e6);
        _expectRefusal(nvda, 2e6 + 1, "TRADE_CAP");
    }

    function test_invest_reserveIsProtected() public {
        _earn(5e6); // all of it is reserve
        _expectRefusal(nvda, 1e6, "RESERVE_PROTECTED");
        (uint256 r,,,) = _buckets();
        assertEq(r, 5e6);
    }

    function test_invest_stalePrice_marketClosed() public {
        _earn(25e6);
        vm.warp(block.timestamp + 26 hours + 1);
        _expectRefusal(nvda, 1e6, "STALE_PRICE");
    }

    function test_invest_noPriceYet_countsAsStale() public {
        NavMirrorOracle empty = new NavMirrorOracle("empty", address(0), owner, agent);
        vm.prank(owner);
        vault.setStock(nvda, empty, 4_000, true);
        _earn(25e6);
        _expectRefusal(nvda, 1e6, "STALE_PRICE");
    }

    function test_invest_issuerTransferPolicyBlocksVault() public {
        _setPolicy(keccak256("TRANSFER_RECEIVER_POLICY"));
        _earn(25e6);
        assertFalse(vault.issuerAllows(nvda));
        _expectRefusal(nvda, 1e6, "POLICY");
    }

    function test_invest_issuerMintPolicyBlocksVault() public {
        _setPolicy(keccak256("MINT_RECEIVER_POLICY"));
        _earn(25e6);
        _expectRefusal(nvda, 1e6, "POLICY");
    }

    function test_invest_weightCap() public {
        _earn(9e6); // investable 2: 1 USDC in one stock would be 50 % > 40 %
        _expectRefusal(nvda, 1e6, "WEIGHT_CAP");
        vm.prank(agent);
        vault.invest(nvda, 0.8e6, 0); // exactly 40 % is allowed
    }

    function test_invest_weightCapCountsExistingHolding() public {
        _earn(25e6); // investable 10
        vm.startPrank(agent);
        vault.invest(nvda, 2e6, 0);
        vault.invest(nvda, 1.9e6, 0); // ~39 % of the portfolio after spread
        vm.stopPrank();
        _expectRefusal(nvda, 0.2e6, "WEIGHT_CAP");
        vm.prank(agent);
        vault.invest(tsla, 2e6, 0); // another stock is still fine
    }

    function test_invest_slippageVsNav() public {
        _earn(25e6);
        vm.prank(owner);
        desk.setParams(200, 26 hours); // venue asks 2 % over NAV, mandate allows 1 %
        _expectRefusal(nvda, 1e6, "SLIPPAGE");
    }

    function test_invest_minUnitsOutEnforcedByVenue() public {
        _earn(25e6);
        (uint256 units,) = desk.quoteBuy(nvda, 1e6);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.MinOut.selector, units, units + 1));
        vault.invest(nvda, 1e6, units + 1);
    }

    function test_invest_success() public {
        _earn(25e6);
        (uint256 quoted,) = desk.quoteBuy(nvda, 2e6);
        vm.prank(agent);
        vm.expectEmit(address(vault));
        emit EarnholdVault.Invested(nvda, 2e6, quoted, NVDA_PRICE);
        uint256 units = vault.invest(nvda, 2e6, quoted);
        // 2 USDC at 150.00 + 0.30 % = 0.01329345 tokens (8 decimals)
        assertEq(units, 1_329_345);
        assertEq(IERC20(nvda).balanceOf(address(vault)), units);
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r, 5e6);
        assertEq(i, 8e6);
        assertEq(t, 10e6);
        (uint256 u, uint256 shareUnits, uint256 value, uint256 weight, uint16 cap,) = vault.holding(nvda);
        assertEq(u, units);
        assertEq(shareUnits, units); // multiplier 1.0
        assertEq(value, units * NVDA_PRICE / 1e10);
        assertEq(cap, 4_000);
        assertEq(weight, value * 10_000 / (8e6 + value)); // portfolio = investable 8 + this holding
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_holding_multiplierChangesSharesNotValue() public {
        _earn(25e6);
        vm.prank(agent);
        uint256 units = vault.invest(nvda, 2e6, 0);
        (,, uint256 valueBefore,,,) = vault.holding(nvda);
        vm.prank(owner);
        IB20Admin(nvda).updateUIMultiplier(2e18, block.timestamp + 10); // e.g. a 2-for-1 split
        vm.warp(block.timestamp + 11);
        (uint256 u, uint256 shareUnits, uint256 valueAfter,,,) = vault.holding(nvda);
        assertEq(u, units);
        assertEq(shareUnits, 2 * units);
        assertEq(valueAfter, valueBefore); // NAV is total-return: the value comes from units x NAV
    }

    function testFuzz_reserveIsNeverInvested(uint64 revenue, uint64 amount) public {
        _earn(bound(revenue, 1, 1_000e6));
        (uint256 r0, uint256 i0,,) = _buckets();
        vm.prank(agent);
        try vault.invest(nvda, bound(amount, 1, 10_000e6), 0) {} catch {}
        (uint256 r1, uint256 i1,,) = _buckets();
        assertEq(r1, r0);
        assertLe(i1, i0);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    // ------------------------------------------------------------------ divest

    function test_divest_rules() public {
        _earn(25e6);
        vm.prank(agent);
        uint256 units = vault.invest(nvda, 2e6, 0);
        vm.startPrank(agent);
        vm.expectRevert(_violation("NOT_LISTED"));
        vault.divest(makeAddr("unknown"), 1, 0);
        vm.expectRevert(_violation("ZERO_AMOUNT"));
        vault.divest(nvda, 0, 0);
        vm.stopPrank();

        vm.prank(owner);
        desk.setParams(200, 26 hours);
        vm.prank(agent);
        vm.expectRevert(_violation("SLIPPAGE"));
        vault.divest(nvda, units, 0);

        vm.warp(block.timestamp + 26 hours + 1);
        vm.prank(agent);
        vm.expectRevert(_violation("STALE_PRICE"));
        vault.divest(nvda, units, 0);

        vm.expectRevert(EarnholdVault.NotAgent.selector);
        vault.divest(nvda, units, 0);
    }

    function test_divest_proceedsReturnToInvestable() public {
        _earn(25e6);
        vm.startPrank(agent);
        uint256 units = vault.invest(nvda, 2e6, 0);
        (uint256 quoted,) = desk.quoteSell(nvda, units);
        uint256 out = vault.divest(nvda, units, quoted);
        vm.stopPrank();
        assertEq(out, quoted);
        assertEq(IERC20(nvda).balanceOf(address(vault)), 0);
        (, uint256 i,,) = _buckets();
        assertEq(i, 8e6 + out);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    // ------------------------------------------------------------------ owner and config

    function test_ownerOnly() public {
        EarnholdVault.Mandate memory m = defaultMandate();
        bytes[] memory calls = new bytes[](8);
        calls[0] = abi.encodeCall(EarnholdVault.setMandate, (m));
        calls[1] = abi.encodeCall(EarnholdVault.setStock, (nvda, INavFeed(address(oNvda)), 1, true));
        calls[2] = abi.encodeCall(EarnholdVault.setPayee, (customer, true));
        calls[3] = abi.encodeCall(EarnholdVault.setAgent, (customer));
        calls[4] = abi.encodeCall(EarnholdVault.setVenue, (IStockVenue(customer)));
        calls[5] = abi.encodeCall(EarnholdVault.setCreditPool, (ICreditPool(customer)));
        calls[6] = abi.encodeCall(EarnholdVault.attestEligibleNonUS, ());
        calls[7] = abi.encodeCall(EarnholdVault.withdrawRetained, (customer, 0));
        for (uint256 k; k < calls.length; ++k) {
            vm.prank(agent); // not even the agent
            (bool ok, bytes memory ret) = address(vault).call(calls[k]);
            assertFalse(ok);
            assertEq(bytes4(ret), EarnholdVault.NotOwner.selector);
        }
    }

    function test_withdrawRetained() public {
        _earn(25e6);
        vm.startPrank(owner);
        vm.expectRevert(_violation("RETAINED_EXCEEDED"));
        vault.withdrawRetained(owner, 10e6 + 1);
        vault.withdrawRetained(owner, 10e6);
        vm.stopPrank();
        assertEq(USDC.balanceOf(owner), 10e6);
        (uint256 r, uint256 i, uint256 t,) = _buckets();
        assertEq(r + i + t, 15e6);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_configValidation() public {
        EarnholdVault.Mandate memory m = defaultMandate();
        vm.startPrank(owner);
        m.investShareBps = 10_001;
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
        m = defaultMandate();
        m.repayShareBps = 10_001;
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
        m = defaultMandate();
        m.maxSlippageBps = 10_001;
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
        m = defaultMandate();
        m.maxOracleAge = 0;
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setStock(nvda, oNvda, 10_001, true);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setStock(address(0), oNvda, 1, true);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setStock(nvda, INavFeed(address(0)), 1, true);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setAgent(address(0));
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        new EarnholdVault(USDC, address(0), agent, desk, defaultMandate());
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        new EarnholdVault(USDC, owner, address(0), desk, defaultMandate());
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        new EarnholdVault(IERC20(address(0)), owner, agent, desk, defaultMandate());
        vm.stopPrank();
    }

    function test_setStockTwice_listsOnce() public {
        vm.prank(owner);
        vault.setStock(nvda, oNvda, 3_000, true);
        assertEq(vault.stocks().length, 2);
    }

    function test_reentrancyIsBlocked() public {
        _earn(25e6);
        ReenteringVenue bad = new ReenteringVenue();
        vm.prank(owner);
        vault.setVenue(bad);
        vm.prank(agent);
        vm.expectRevert(EarnholdVault.Reentrancy.selector);
        vault.invest(nvda, 1e6, 0);
    }

    function test_failedTransferReverts() public {
        FalseToken t = new FalseToken();
        EarnholdVault v = new EarnholdVault(IERC20(address(t)), owner, agent, desk, defaultMandate());
        vm.prank(owner);
        v.setPayee(payee, true);
        t.setBalance(address(v), 5e6);
        v.sync();
        vm.prank(agent);
        vm.expectRevert(EarnholdVault.TransferFailed.selector);
        v.payExpense(payee, 1e5, "x");
    }

    // ------------------------------------------------------------------ helpers

    function _expectRefusal(address stock, uint256 usdcIn, bytes32 rule) internal {
        (bool ok, bytes32 got) = vault.checkInvest(stock, usdcIn);
        assertFalse(ok);
        assertEq(got, rule);
        vm.prank(agent);
        vm.expectRevert(_violation(rule));
        vault.invest(stock, usdcIn, 0);
    }

    function _setPolicy(bytes32 scope) internal {
        address[] memory onlyCustomer = new address[](1);
        onlyCustomer[0] = customer;
        vm.startPrank(owner);
        uint64 id = REGISTRY.createPolicyWithAccounts(owner, 1, onlyCustomer); // ALLOWLIST without the vault
        IB20Admin(nvda).updatePolicy(scope, id);
        vm.stopPrank();
    }

    function _mandateWithCap(uint128 cap) internal pure returns (EarnholdVault.Mandate memory m) {
        m = defaultMandate();
        m.dailyExpenseCap = cap;
    }
}
