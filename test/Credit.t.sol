// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {IERC20} from "../src/Interfaces.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";

contract CreditPoolTest is Fixture {
    address internal borrower = makeAddr("borrower");

    function test_ownerOnly() public {
        vm.startPrank(borrower);
        vm.expectRevert(CreditPool.NotOwner.selector);
        pool.setCreditLimit(borrower, 1);
        vm.expectRevert(CreditPool.NotOwner.selector);
        pool.withdraw(borrower, 1);
        vm.stopPrank();
    }

    function test_drawRules() public {
        vm.startPrank(borrower);
        vm.expectRevert(CreditPool.ZeroAmount.selector);
        pool.draw(0);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.OverLimit.selector, 1, 0));
        pool.draw(1); // no credit line
        vm.stopPrank();
        vm.prank(owner);
        pool.setCreditLimit(borrower, 10e6);
        vm.startPrank(borrower);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.OverLimit.selector, 10e6 + 1, 10e6));
        pool.draw(10e6 + 1);
        pool.draw(4e6);
        vm.stopPrank();
        assertEq(USDC.balanceOf(borrower), 4e6);
        assertEq(pool.debtOf(borrower), 4e6);
    }

    function test_noLiquidity() public {
        vm.startPrank(owner);
        pool.setCreditLimit(borrower, 1_000e6);
        pool.withdraw(owner, USDC.balanceOf(address(pool)) - 1e6);
        vm.stopPrank();
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NoLiquidity.selector, 1e6, 2e6));
        pool.draw(2e6);
    }

    function test_interestAccruesAtApr() public {
        vm.prank(owner);
        pool.setCreditLimit(borrower, 10e6);
        vm.prank(borrower);
        pool.draw(10e6);
        vm.warp(block.timestamp + 365 days);
        assertEq(pool.debtOf(borrower), 11e6); // 10 % a year, simple interest
    }

    function test_repayPullsAtMostTheDebt() public {
        vm.prank(owner);
        pool.setCreditLimit(borrower, 10e6);
        vm.startPrank(borrower);
        pool.draw(3e6);
        deal(address(USDC), borrower, 10e6);
        USDC.approve(address(pool), type(uint256).max);
        vm.expectRevert(CreditPool.ZeroAmount.selector);
        pool.repay(0);
        pool.repay(1e6);
        assertEq(pool.debtOf(borrower), 2e6);
        pool.repay(5e6); // more than owed
        vm.stopPrank();
        assertEq(pool.debtOf(borrower), 0);
        assertEq(USDC.balanceOf(borrower), 10e6 - 3e6);
    }
}

contract VaultCreditTest is Fixture {
    uint256 internal nvdaUnits;
    uint256 internal tslaUnits;

    /// Revenue 25 (reserve 5, investable 10, retained 10), 2 USDC in each stock, then a 1 USDC bill:
    /// reserve 4 is below a 4.5 floor, collateral is ~3.99 USDC.
    function _setUpLowReserve() internal {
        _earn(25e6);
        vm.startPrank(agent);
        nvdaUnits = vault.invest(nvda, 2e6, 0);
        tslaUnits = vault.invest(tsla, 2e6, 0);
        vault.payExpense(payee, 1e6, "gpu");
        vm.stopPrank();
        EarnholdVault.Mandate memory m = defaultMandate();
        m.reserveFloor = 4.5e6;
        vm.prank(owner);
        vault.setMandate(m);
    }

    function _shock(uint256 nvdaPrice, uint256 tslaPrice) internal {
        vm.startPrank(owner);
        oNvda.pushSimulated(int256(nvdaPrice));
        oTsla.pushSimulated(int256(tslaPrice));
        vm.stopPrank();
    }

    function test_borrow_onlyAgent() public {
        _setUpLowReserve();
        vm.expectRevert(EarnholdVault.NotAgent.selector);
        vault.borrow(1e6);
    }

    function test_borrow_needsACreditPool() public {
        _setUpLowReserve();
        vm.prank(owner);
        vault.setCreditPool(CreditPool(address(0)));
        vm.prank(agent);
        vm.expectRevert(_violation("NO_CREDIT"));
        vault.borrow(1e6);
    }

    function test_borrow_zero() public {
        _setUpLowReserve();
        vm.prank(agent);
        vm.expectRevert(_violation("ZERO_AMOUNT"));
        vault.borrow(0);
    }

    function test_borrow_onlyWhenReserveIsLow() public {
        _earn(25e6); // reserve full at 5, floor 2
        vm.prank(agent);
        vm.expectRevert(_violation("RESERVE_NOT_LOW"));
        vault.borrow(1e6);
    }

    function test_borrow_onlyUpToTheReserveTarget() public {
        _setUpLowReserve();
        vm.prank(agent);
        vm.expectRevert(_violation("ABOVE_RESERVE_TARGET"));
        vault.borrow(1e6 + 1);
    }

    function test_borrow_ltvCap() public {
        _setUpLowReserve();
        EarnholdVault.Mandate memory m = vault.mandate();
        m.maxBorrowLtvBps = 2_000; // 1 USDC on ~3.99 collateral is ~25 %
        vm.prank(owner);
        vault.setMandate(m);
        vm.prank(agent);
        vm.expectRevert(_violation("LTV"));
        vault.borrow(1e6);
    }

    function test_borrow_noCollateralNoCredit() public {
        _earn(25e6);
        vm.startPrank(agent);
        vault.payExpense(payee, 1e6, "gpu");
        vm.stopPrank();
        EarnholdVault.Mandate memory m = defaultMandate();
        m.reserveFloor = 4.5e6;
        vm.prank(owner);
        vault.setMandate(m);
        vm.prank(agent);
        vm.expectRevert(_violation("LTV"));
        vault.borrow(0.1e6);
    }

    function test_borrow_neverOnAFrozenPrice() public {
        _setUpLowReserve();
        vm.warp(block.timestamp + 26 hours + 1);
        vm.prank(agent);
        vm.expectRevert(_violation("STALE_PRICE"));
        vault.borrow(1e6);
    }

    function test_borrow_fillsTheReserve() public {
        _setUpLowReserve();
        uint256 ltv = 1e6 * 10_000 / _collateral();
        vm.prank(agent);
        vm.expectEmit(address(vault));
        emit EarnholdVault.Borrowed(1e6, ltv);
        vault.borrow(1e6);
        (uint256 r, uint256 i,, uint256 d) = _buckets();
        assertEq(r, 5e6);
        assertEq(i, 6e6);
        assertEq(d, 1e6);
        assertEq(vault.ltvBps(), 1e6 * 10_000 / _collateral());
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_revenueRepaysDebtFirst() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(1e6);
        _earn(1e6); // 30 % repays
        (,,, uint256 d) = _buckets();
        assertEq(d, 0.7e6);
    }

    function test_repay_fromInvestable() public {
        _setUpLowReserve();
        vm.startPrank(agent);
        vault.borrow(1e6);
        vm.expectRevert(_violation("ZERO_AMOUNT"));
        vault.repay(0);
        vm.expectRevert(_violation("INVESTABLE_EXCEEDED"));
        vault.repay(6e6 + 1);
        vault.repay(5e6); // capped at the debt
        vm.stopPrank();
        (uint256 r, uint256 i,, uint256 d) = _buckets();
        assertEq(d, 0);
        assertEq(i, 5e6);
        assertEq(r, 5e6);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
        vm.expectRevert(EarnholdVault.NotAgent.selector);
        vault.repay(1);
    }

    function test_divest_repaysDebtFirst() public {
        _setUpLowReserve();
        vm.startPrank(agent);
        vault.borrow(1e6);
        uint256 out = vault.divest(nvda, nvdaUnits, 0);
        vm.stopPrank();
        (, uint256 i,, uint256 d) = _buckets();
        assertEq(d, 0);
        assertEq(i, 6e6 + out - 1e6);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_invest_refusedWhileLtvAboveDeleverageLevel() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(1e6);
        _shock(60e8, 160e8); // collateral falls 60 %: LTV ~63 %
        (bool ok, bytes32 rule) = vault.checkInvest(nvda, 1e6);
        assertFalse(ok);
        assertEq(rule, "LTV_HIGH");
        vm.prank(agent);
        vm.expectRevert(_violation("LTV_HIGH"));
        vault.invest(nvda, 1e6, 0);
    }

    function test_agentDeleveragesAfterADrop() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(1e6);
        _shock(75e8, 200e8); // -50 %: LTV ~50 %, above the 45 % deleverage level
        assertGt(vault.ltvBps(), 4_500);
        vm.prank(agent);
        vault.divest(tsla, tslaUnits, 0); // sale proceeds repay the debt first
        assertLt(vault.ltvBps(), 4_500);
    }

    function test_forceDeleverage_rules() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(1e6);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(_violation("NOT_LIQUIDATABLE"));
        vault.forceDeleverage(nvda, nvdaUnits, 0);

        _shock(30e8, 80e8); // -80 %: LTV ~125 %, above 60 %
        vm.prank(stranger);
        vm.expectRevert(_violation("ZERO_AMOUNT"));
        vault.forceDeleverage(nvda, 0, 0);
        vm.prank(stranger);
        vm.expectRevert(_violation("NOT_LISTED"));
        vault.forceDeleverage(stranger, 1, 0);

        vm.prank(owner);
        desk.setParams(200, 26 hours);
        vm.prank(stranger);
        vm.expectRevert(_violation("SLIPPAGE"));
        vault.forceDeleverage(nvda, nvdaUnits, 0);
        vm.prank(owner);
        desk.setParams(30, 26 hours);

        vm.warp(block.timestamp + 26 hours + 1); // the shock price is now frozen too
        vm.prank(stranger);
        vm.expectRevert(_violation("STALE_PRICE"));
        vault.forceDeleverage(nvda, nvdaUnits, 0);
    }

    function test_forceDeleverage_cannotSellMoreThanTheDebt() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(0.1e6);
        _shock(10e8, 1e8); // collateral ~0.138: LTV ~72 %, but the NVDA units are worth ~0.133 > debt 0.1
        vm.expectRevert(_violation("FORCE_TOO_LARGE"));
        vault.forceDeleverage(nvda, nvdaUnits, 0);
    }

    function test_forceDeleverage_repaysAndEmits() public {
        _setUpLowReserve();
        vm.prank(agent);
        vault.borrow(1e6);
        _shock(30e8, 80e8);
        (uint256 quoted,) = desk.quoteSell(nvda, nvdaUnits);
        vm.expectEmit(address(vault));
        emit EarnholdVault.Divested(nvda, nvdaUnits, quoted, 30e8, true);
        vault.forceDeleverage(nvda, nvdaUnits, 0);
        (,,, uint256 d) = _buckets();
        assertEq(d, 1e6 - quoted);
        assertEq(IERC20(nvda).balanceOf(address(vault)), 0);
        assertEq(vault.booked(), USDC.balanceOf(address(vault)));
    }

    function test_mandateLtvLevelsMustBeOrdered() public {
        EarnholdVault.Mandate memory m = defaultMandate();
        m.maxBorrowLtvBps = 5_000; // above the 4,500 deleverage level
        vm.prank(owner);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
        m = defaultMandate();
        m.liquidationLtvBps = 10_001;
        vm.prank(owner);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setMandate(m);
    }

    function _collateral() internal view returns (uint256) {
        return vault.valueOf(nvda) + vault.valueOf(tsla);
    }
}
