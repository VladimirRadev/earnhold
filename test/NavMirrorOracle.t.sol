// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";

contract NavMirrorOracleTest is Test {
    address internal owner = makeAddr("owner");
    address internal keeper = makeAddr("keeper");
    NavMirrorOracle internal o;

    function setUp() public {
        vm.warp(1_800_000_000);
        o = new NavMirrorOracle("mirror", address(0xFEED), owner, keeper);
    }

    function test_pushCopiesMainnetRound() public {
        vm.prank(keeper);
        o.push(42, 150e8, block.timestamp - 100);
        (uint80 id, int256 a, uint256 s, uint256 u, uint80 ans) = o.latestRoundData();
        assertEq(id, 42);
        assertEq(a, 150e8);
        assertEq(s, block.timestamp - 100);
        assertEq(u, block.timestamp - 100);
        assertEq(ans, 42);
        assertEq(o.decimals(), 8);
        assertEq(o.mainnetFeed(), address(0xFEED));
    }

    function test_pushRules() public {
        vm.expectRevert(NavMirrorOracle.NotKeeper.selector);
        o.push(1, 1, block.timestamp);
        vm.startPrank(keeper);
        vm.expectRevert(NavMirrorOracle.BadAnswer.selector);
        o.push(1, 0, block.timestamp);
        vm.expectRevert(NavMirrorOracle.BadTimestamp.selector);
        o.push(1, 1, block.timestamp + 1); // from the future
        o.push(1, 1, block.timestamp);
        vm.expectRevert(NavMirrorOracle.BadTimestamp.selector);
        o.push(2, 2, block.timestamp); // not newer
        vm.stopPrank();
    }

    function test_simulatedOverlay() public {
        vm.prank(keeper);
        o.push(7, 150e8, block.timestamp - 10);
        vm.expectRevert(NavMirrorOracle.NotOwner.selector);
        o.pushSimulated(100e8);
        vm.startPrank(owner);
        vm.expectRevert(NavMirrorOracle.BadAnswer.selector);
        o.pushSimulated(-1);
        vm.expectEmit(address(o));
        emit NavMirrorOracle.Simulated(100e8, block.timestamp);
        o.pushSimulated(100e8);
        (, int256 a,, uint256 u,) = o.latestRoundData();
        assertEq(a, 100e8);
        assertEq(u, block.timestamp);
        o.clearSimulated();
        (, a,,,) = o.latestRoundData();
        assertEq(a, 150e8);
        vm.stopPrank();
        vm.expectRevert(NavMirrorOracle.NotOwner.selector);
        o.clearSimulated();
    }

    function test_setKeeper() public {
        vm.expectRevert(NavMirrorOracle.NotOwner.selector);
        o.setKeeper(address(1));
        vm.prank(owner);
        o.setKeeper(address(1));
        assertEq(o.keeper(), address(1));
    }
}
