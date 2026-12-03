// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20, INavFeed, IStockVenue} from "../src/Interfaces.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";
import {MockStockDesk} from "../src/MockStockDesk.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";
import {CreditPool} from "../src/CreditPool.sol";

interface IB20Factory {
    function createB20(uint8 variant, bytes32 salt, bytes calldata params, bytes[] calldata initCalls)
        external
        returns (address token);
}

interface IB20Admin {
    function grantRole(bytes32 role, address account) external;
    function updatePolicy(bytes32 policyScope, uint64 newPolicyId) external;
    function updateUIMultiplier(uint256 newMultiplier, uint256 effectiveAt) external;
}

interface IPolicyAdmin {
    function createPolicyWithAccounts(address admin, uint8 policyType, address[] calldata accounts)
        external
        returns (uint64);
}

struct AssetParams {
    uint8 version;
    string name;
    string symbol;
    address initialAdmin;
    uint8 decimals;
}

/// Shared setup. Runs on a Base Sepolia fork (foundry.toml eth_rpc_url): real B20 factory, real PolicyRegistry,
/// real Circle test USDC.
abstract contract Fixture is Test {
    IERC20 internal constant USDC = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);
    IB20Factory internal constant FACTORY = IB20Factory(0xB20f000000000000000000000000000000000000);
    IPolicyAdmin internal constant REGISTRY = IPolicyAdmin(0x8453000000000000000000000000000000000002);
    bytes32 internal constant MINT_ROLE = keccak256("MINT_ROLE");
    bytes32 internal constant BURN_ROLE = keccak256("BURN_ROLE");
    bytes32 internal constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

    uint256 internal constant NVDA_PRICE = 150e8; // 150.00 USD, 8 decimals
    uint256 internal constant TSLA_PRICE = 400e8;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal payee = makeAddr("computeVendor");
    address internal customer = makeAddr("customer");

    NavMirrorOracle internal oNvda;
    NavMirrorOracle internal oTsla;
    MockStockDesk internal desk;
    EarnholdVault internal vault;
    CreditPool internal pool;
    address internal nvda;
    address internal tsla;

    function setUp() public virtual {
        desk = new MockStockDesk(USDC, owner, 30, 26 hours); // 0.30 % spread
        oNvda = new NavMirrorOracle("mirror NVDA", address(0x1), owner, agent);
        oTsla = new NavMirrorOracle("mirror TSLA", address(0x2), owner, agent);
        vm.startPrank(agent);
        oNvda.push(1, int256(NVDA_PRICE), block.timestamp - 60);
        oTsla.push(1, int256(TSLA_PRICE), block.timestamp - 60);
        vm.stopPrank();

        nvda = _createMirror("tNVDAc");
        tsla = _createMirror("tTSLAc");

        vm.startPrank(owner);
        desk.list(nvda, oNvda);
        desk.list(tsla, oTsla);
        vault = new EarnholdVault(USDC, owner, agent, desk, defaultMandate());
        desk.setVault(address(vault));
        vault.setStock(nvda, oNvda, 4_000, true);
        vault.setStock(tsla, oTsla, 4_000, true);
        vault.setPayee(payee, true);
        vault.attestEligibleNonUS();
        pool = new CreditPool(USDC, owner, 1_000); // 10 % a year
        pool.setCreditLimit(address(vault), 50e6);
        vault.setCreditPool(pool);
        vm.stopPrank();
        deal(address(USDC), address(pool), 100e6); // test lender liquidity

        deal(address(USDC), address(desk), 1_000e6); // desk liquidity for buy-backs
    }

    function defaultMandate() internal pure returns (EarnholdVault.Mandate memory) {
        return EarnholdVault.Mandate({
            reserveTarget: 5e6,
            reserveFloor: 2e6,
            repayShareBps: 3_000,
            investShareBps: 5_000,
            maxTradeUsdc: 2e6,
            maxSlippageBps: 100,
            maxOracleAge: 26 hours,
            dailyExpenseCap: 1e6,
            maxBorrowLtvBps: 3_000,
            deleverageLtvBps: 4_500,
            liquidationLtvBps: 6_000
        });
    }

    function _createMirror(string memory symbol) internal returns (address token) {
        bytes[] memory init = new bytes[](3);
        init[0] = abi.encodeCall(IB20Admin.grantRole, (MINT_ROLE, address(desk)));
        init[1] = abi.encodeCall(IB20Admin.grantRole, (BURN_ROLE, address(desk)));
        init[2] = abi.encodeCall(IB20Admin.grantRole, (OPERATOR_ROLE, owner));
        token = FACTORY.createB20(
            0, keccak256(bytes(symbol)), abi.encode(AssetParams(1, symbol, symbol, owner, 8)), init
        );
    }

    /// A customer pays the vault directly, as an x402 settlement does, then anyone books it.
    function _earn(uint256 amount) internal {
        deal(address(USDC), customer, amount);
        vm.prank(customer);
        USDC.transfer(address(vault), amount);
        vault.sync();
    }

    function _buckets() internal view returns (uint256 r, uint256 i, uint256 t, uint256 d) {
        return vault.buckets();
    }

    function _violation(bytes32 rule) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(EarnholdVault.MandateViolation.selector, rule);
    }
}
