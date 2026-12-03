// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {IERC20, INavFeed} from "../src/Interfaces.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";
import {MockStockDesk} from "../src/MockStockDesk.sol";

/// Test double: decimals 0 (token and feed) and transfers that report failure.
contract ZeroDecFalseToken {
    function decimals() external pure returns (uint8) {
        return 0;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

contract MockStockDeskTest is Fixture {
    address internal trader = makeAddr("trader");

    /// The desk trades only with the vault; these unit tests stand in `trader` as that vault.
    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        desk.setVault(trader);
    }

    function test_onlyTheVaultCanTrade() public {
        assertEq(desk.vault(), trader);
        deal(address(USDC), customer, 10e6);
        vm.startPrank(customer);
        USDC.approve(address(desk), 10e6);
        vm.expectRevert(MockStockDesk.NotVault.selector);
        desk.buy(nvda, 1e6, 0, customer);
        vm.expectRevert(MockStockDesk.NotVault.selector);
        desk.sell(nvda, 1, 0, customer);
        vm.stopPrank();
        vm.prank(owner); // not even the owner
        vm.expectRevert(MockStockDesk.NotVault.selector);
        desk.buy(nvda, 1e6, 0, owner);
    }

    function test_ownerOnly() public {
        vm.startPrank(trader);
        vm.expectRevert(MockStockDesk.NotOwner.selector);
        desk.setVault(trader);
        vm.expectRevert(MockStockDesk.NotOwner.selector);
        desk.list(nvda, oNvda);
        vm.expectRevert(MockStockDesk.NotOwner.selector);
        desk.setParams(10, 1);
        vm.expectRevert(MockStockDesk.NotOwner.selector);
        desk.withdraw(trader, 1);
        vm.stopPrank();
    }

    function test_badParams() public {
        vm.startPrank(owner);
        vm.expectRevert(MockStockDesk.BadParams.selector);
        desk.setParams(10_000, 1 hours);
        vm.expectRevert(MockStockDesk.BadParams.selector);
        desk.setParams(30, 0);
        vm.stopPrank();
        vm.expectRevert(MockStockDesk.BadParams.selector);
        new MockStockDesk(USDC, owner, 10_000, 1 hours);
    }

    function test_quoteMath() public view {
        (uint256 units, uint256 ask) = desk.quoteBuy(nvda, 150.45e6);
        assertEq(ask, 150.45e8); // NAV + 0.30 %
        assertEq(units, 1e8); // exactly one token
        (uint256 out, uint256 bid) = desk.quoteSell(nvda, 1e8);
        assertEq(bid, 149.55e8);
        assertEq(out, 149.55e6);
    }

    function test_notListed() public {
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.NotListed.selector, trader));
        desk.quoteBuy(trader, 1e6);
    }

    function test_noPrice() public {
        NavMirrorOracle empty = new NavMirrorOracle("empty", address(0), owner, agent);
        vm.prank(owner);
        desk.list(nvda, empty);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.BadPrice.selector, nvda));
        desk.quoteBuy(nvda, 1e6);
    }

    function test_buyAndSell_roundTrip() public {
        deal(address(USDC), trader, 10e6);
        vm.startPrank(trader);
        USDC.approve(address(desk), 10e6);
        uint256 units = desk.buy(nvda, 10e6, 0, trader);
        assertEq(IERC20(nvda).balanceOf(trader), units);
        IERC20(nvda).approve(address(desk), units);
        uint256 out = desk.sell(nvda, units, 0, trader);
        vm.stopPrank();
        assertEq(IERC20(nvda).balanceOf(trader), 0);
        assertEq(IERC20(nvda).balanceOf(address(desk)), 0); // burned, not kept
        assertApproxEqAbs(out, 10e6 * uint256(9970) / 10030, 1); // lost the spread twice
    }

    function test_marketClosed() public {
        deal(address(USDC), trader, 10e6);
        vm.startPrank(trader);
        USDC.approve(address(desk), 10e6);
        uint256 units = desk.buy(nvda, 1e6, 0, trader);
        vm.warp(block.timestamp + 26 hours + 1);
        uint256 last = oNvda.updatedAt();
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.MarketClosed.selector, nvda, last));
        desk.buy(nvda, 1e6, 0, trader);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.MarketClosed.selector, nvda, last));
        desk.sell(nvda, units, 0, trader);
        vm.stopPrank();
    }

    function test_minOut() public {
        deal(address(USDC), trader, 10e6);
        vm.startPrank(trader);
        USDC.approve(address(desk), 10e6);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.MinOut.selector, 0, 0));
        desk.buy(nvda, 1, 0, trader); // dust buys zero units
        uint256 units = desk.buy(nvda, 1e6, 0, trader);
        (uint256 out,) = desk.quoteSell(nvda, units);
        IERC20(nvda).approve(address(desk), units);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.MinOut.selector, out, out + 1));
        desk.sell(nvda, units, out + 1, trader);
        vm.stopPrank();
    }

    function test_insufficientLiquidity() public {
        deal(address(USDC), trader, 10e6);
        vm.startPrank(trader);
        USDC.approve(address(desk), 10e6);
        uint256 units = desk.buy(nvda, 10e6, 0, trader);
        vm.stopPrank();
        uint256 all = USDC.balanceOf(address(desk));
        vm.prank(owner);
        desk.withdraw(owner, all);
        (uint256 out,) = desk.quoteSell(nvda, units);
        vm.startPrank(trader);
        IERC20(nvda).approve(address(desk), units);
        vm.expectRevert(abi.encodeWithSelector(MockStockDesk.InsufficientLiquidity.selector, 0, out));
        desk.sell(nvda, units, 0, trader);
        vm.stopPrank();
    }

    function test_tooFewDecimals_andFailedTransfer() public {
        ZeroDecFalseToken z = new ZeroDecFalseToken();
        MockStockDesk d = new MockStockDesk(IERC20(address(z)), owner, 30, 1 hours);
        vm.startPrank(owner);
        vm.expectRevert(MockStockDesk.BadParams.selector);
        d.list(address(z), INavFeed(address(z)));
        vm.expectRevert(MockStockDesk.TransferFailed.selector);
        d.withdraw(owner, 1);
        vm.expectRevert(EarnholdVault.BadConfig.selector);
        vault.setStock(address(z), INavFeed(address(z)), 1, true);
        vm.stopPrank();
    }

    function test_onlyDeskCanMint() public {
        vm.prank(trader);
        vm.expectRevert(); // B20 AccessControlUnauthorizedAccount
        (bool ok,) = nvda.call(abi.encodeWithSignature("mint(address,uint256)", trader, 1));
        ok;
    }
}
