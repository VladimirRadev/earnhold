// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20, INavFeed} from "../src/Interfaces.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";
import {MockStockDesk} from "../src/MockStockDesk.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";
import {CreditPool} from "../src/CreditPool.sol";

interface IB20Factory {
    function createB20(uint8 variant, bytes32 salt, bytes calldata params, bytes[] calldata initCalls)
        external
        returns (address token);
}

interface IB20Roles {
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
}

struct AssetParams {
    uint8 version;
    string name;
    string symbol;
    address initialAdmin;
    uint8 decimals;
}

/// Deploys Earnhold on Base Sepolia and writes the addresses to DEPLOY_OUT (default deployments/base-sepolia.json).
///   run():          desk, one NAV mirror oracle and one B20 mirror token per stock in config/stocks.json, vault, pool.
///   upgradeVault(): keeps the desk, oracles and tokens from DEPLOY_OUT; deploys a new vault and credit pool.
///                   There is no upgrade in place: the old vault stays as it was and is recorded as previousVault.
///   redeployDesk(): replaces the desk of DEPLOY_OUT with one that trades only with the vault (see below).
/// Env: AGENT (agent address), KEEPER (price keeper, defaults to AGENT), VENDOR (allowlisted compute vendor).
contract Deploy is Script {
    IERC20 constant USDC = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);
    IB20Factory constant FACTORY = IB20Factory(0xB20f000000000000000000000000000000000000);
    uint256 constant N = 5;

    struct Stocks {
        string[N] tickers;
        address[N] tokens;
        address[N] oracles;
        address[N] feeds;
    }

    function run() external {
        string memory cfg = vm.readFile("config/stocks.json");
        (, address deployer,) = vm.readCallers();
        Stocks memory st;
        vm.startBroadcast();
        MockStockDesk desk = new MockStockDesk(USDC, deployer, 30, 26 hours);
        for (uint256 i; i < N; ++i) {
            _deployStock(cfg, i, desk, deployer, st);
        }
        (EarnholdVault vault, CreditPool pool) = _deployVault(desk, deployer, st);
        vm.stopBroadcast();
        _write(desk, vault, pool, address(0), deployer, st);
    }

    function upgradeVault() external {
        string memory out = vm.readFile(_outPath());
        (, address deployer,) = vm.readCallers();
        MockStockDesk desk = MockStockDesk(vm.parseJsonAddress(out, ".desk"));
        string memory cfg = vm.readFile("config/stocks.json");
        Stocks memory st;
        for (uint256 i; i < N; ++i) {
            string memory t = vm.parseJsonString(cfg, string.concat(".stocks[", vm.toString(i), "].ticker"));
            st.tickers[i] = t;
            st.tokens[i] = vm.parseJsonAddress(out, string.concat(".stocks.", t, ".token"));
            st.oracles[i] = vm.parseJsonAddress(out, string.concat(".stocks.", t, ".oracle"));
            st.feeds[i] = vm.parseJsonAddress(out, string.concat(".stocks.", t, ".mainnetFeed"));
        }
        address previous = vm.parseJsonAddress(out, ".vault");
        vm.startBroadcast();
        (EarnholdVault vault, CreditPool pool) = _deployVault(desk, deployer, st);
        vm.stopBroadcast();
        _write(desk, vault, pool, previous, deployer, st);
    }

    /// A new desk that trades only with the vault in DEPLOY_OUT. The deployer, admin of every mirror token, grants it
    /// MINT_ROLE and BURN_ROLE and takes both roles from the old desk, so the old desk can no longer trade at all.
    function redeployDesk() external {
        string memory out = vm.readFile(_outPath());
        string memory cfg = vm.readFile("config/stocks.json");
        (, address deployer,) = vm.readCallers();
        EarnholdVault vault = EarnholdVault(vm.parseJsonAddress(out, ".vault"));
        address old = vm.parseJsonAddress(out, ".desk");
        vm.startBroadcast();
        MockStockDesk desk = new MockStockDesk(USDC, deployer, 30, 26 hours);
        desk.setVault(address(vault));
        for (uint256 i; i < N; ++i) {
            string memory t = vm.parseJsonString(cfg, string.concat(".stocks[", vm.toString(i), "].ticker"));
            address token = vm.parseJsonAddress(out, string.concat(".stocks.", t, ".token"));
            IB20Roles(token).grantRole(keccak256("MINT_ROLE"), address(desk));
            IB20Roles(token).grantRole(keccak256("BURN_ROLE"), address(desk));
            IB20Roles(token).revokeRole(keccak256("MINT_ROLE"), old);
            IB20Roles(token).revokeRole(keccak256("BURN_ROLE"), old);
            desk.list(token, INavFeed(vm.parseJsonAddress(out, string.concat(".stocks.", t, ".oracle"))));
        }
        vault.setVenue(desk);
        vm.stopBroadcast();
        vm.writeJson(vm.toString(address(desk)), _outPath(), ".desk");
    }

    function _deployVault(MockStockDesk desk, address deployer, Stocks memory st)
        internal
        returns (EarnholdVault vault, CreditPool pool)
    {
        vault = new EarnholdVault(
            USDC,
            deployer,
            vm.envAddress("AGENT"),
            desk,
            EarnholdVault.Mandate({
                reserveTarget: 1e6, // 1 USDC operating reserve
                reserveFloor: 0.6e6, // below 0.6 the agent may borrow working capital
                repayShareBps: 3_000,
                investShareBps: 5_000,
                maxTradeUsdc: 0.5e6,
                maxSlippageBps: 100,
                maxOracleAge: 26 hours,
                dailyExpenseCap: 1e6,
                maxBorrowLtvBps: 3_000,
                deleverageLtvBps: 4_500,
                liquidationLtvBps: 6_000
            })
        );
        for (uint256 i; i < N; ++i) {
            vault.setStock(st.tokens[i], INavFeed(st.oracles[i]), 4_000, true);
        }
        desk.setVault(address(vault)); // the desk trades only with this vault
        vault.setPayee(vm.envAddress("VENDOR"), true);
        pool = new CreditPool(USDC, deployer, 1_000); // 10 % a year
        pool.setCreditLimit(address(vault), 5e6);
        vault.setCreditPool(pool);
    }

    function _deployStock(string memory cfg, uint256 i, MockStockDesk desk, address deployer, Stocks memory st)
        internal
    {
        string memory p = string.concat(".stocks[", vm.toString(i), "]");
        string memory ticker = vm.parseJsonString(cfg, string.concat(p, ".ticker"));
        string memory symbol = vm.parseJsonString(cfg, string.concat(p, ".mirrorSymbol"));
        address feed = vm.parseJsonAddress(cfg, string.concat(p, ".mainnetFeed"));

        NavMirrorOracle oracle = new NavMirrorOracle(
            string.concat("Earnhold mirror of Coinbase ", ticker, " NAV (Base mainnet feed)"),
            feed,
            deployer,
            _keeper()
        );
        bytes[] memory init = new bytes[](3);
        init[0] = abi.encodeCall(IB20Roles.grantRole, (keccak256("MINT_ROLE"), address(desk)));
        init[1] = abi.encodeCall(IB20Roles.grantRole, (keccak256("BURN_ROLE"), address(desk)));
        init[2] = abi.encodeCall(IB20Roles.grantRole, (keccak256("OPERATOR_ROLE"), deployer));
        bytes memory params =
            abi.encode(AssetParams(1, string.concat("Earnhold test mirror ", symbol, " (no value)"), symbol, deployer, 8));
        address token = FACTORY.createB20(0, keccak256(bytes(string.concat("earnhold-v1-", symbol))), params, init);
        desk.list(token, oracle);
        st.tickers[i] = ticker;
        st.tokens[i] = token;
        st.oracles[i] = address(oracle);
        st.feeds[i] = feed;
    }

    function _write(
        MockStockDesk desk,
        EarnholdVault vault,
        CreditPool pool,
        address previousVault,
        address deployer,
        Stocks memory st
    ) internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "deployedAtBlock", block.number);
        vm.serializeAddress(o, "owner", deployer);
        vm.serializeAddress(o, "agent", vm.envAddress("AGENT"));
        vm.serializeAddress(o, "keeper", _keeper());
        vm.serializeAddress(o, "vendor", vm.envAddress("VENDOR"));
        vm.serializeAddress(o, "usdc", address(USDC));
        vm.serializeAddress(o, "desk", address(desk));
        vm.serializeAddress(o, "creditPool", address(pool));
        vm.serializeAddress(o, "previousVault", previousVault);
        vm.serializeAddress(o, "vault", address(vault));
        vm.writeJson(vm.serializeString(o, "stocks", _stocksJson(st)), _outPath());
    }

    function _stocksJson(Stocks memory st) internal returns (string memory json) {
        for (uint256 i; i < N; ++i) {
            string memory key = string.concat("stock-", st.tickers[i]);
            vm.serializeAddress(key, "token", st.tokens[i]);
            vm.serializeAddress(key, "oracle", st.oracles[i]);
            json = vm.serializeString("stocks", st.tickers[i], vm.serializeAddress(key, "mainnetFeed", st.feeds[i]));
        }
    }

    function _keeper() internal view returns (address) {
        return vm.envOr("KEEPER", vm.envAddress("AGENT"));
    }

    function _outPath() internal view returns (string memory) {
        return vm.envOr("DEPLOY_OUT", string("deployments/base-sepolia.json"));
    }
}
