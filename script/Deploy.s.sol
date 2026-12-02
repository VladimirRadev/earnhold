// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20, INavFeed} from "../src/Interfaces.sol";
import {NavMirrorOracle} from "../src/NavMirrorOracle.sol";
import {MockStockDesk} from "../src/MockStockDesk.sol";
import {EarnholdVault} from "../src/EarnholdVault.sol";

interface IB20Factory {
    function createB20(uint8 variant, bytes32 salt, bytes calldata params, bytes[] calldata initCalls)
        external
        returns (address token);
}

interface IB20Roles {
    function grantRole(bytes32 role, address account) external;
}

struct AssetParams {
    uint8 version;
    string name;
    string symbol;
    address initialAdmin;
    uint8 decimals;
}

/// Deploys Earnhold on Base Sepolia: desk, one NAV mirror oracle and one B20 mirror token per stock in
/// config/stocks.json, and the vault. Writes deployments/base-sepolia.json.
/// Env: AGENT (agent and keeper address), VENDOR (allowlisted compute vendor).
contract Deploy is Script {
    IERC20 constant USDC = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);
    IB20Factory constant FACTORY = IB20Factory(0xB20f000000000000000000000000000000000000);

    function run() external {
        address agent = vm.envAddress("AGENT");
        address vendor = vm.envAddress("VENDOR");
        string memory cfg = vm.readFile("config/stocks.json");
        (, address deployer,) = vm.readCallers();

        vm.startBroadcast();
        MockStockDesk desk = new MockStockDesk(USDC, deployer, 30, 26 hours);
        EarnholdVault vault = new EarnholdVault(
            USDC,
            deployer,
            agent,
            desk,
            EarnholdVault.Mandate({
                reserveTarget: 1e6, // 1 USDC of operating reserve
                repayShareBps: 3_000,
                investShareBps: 5_000,
                maxTradeUsdc: 0.5e6,
                maxSlippageBps: 100,
                maxOracleAge: 26 hours,
                dailyExpenseCap: 0.2e6
            })
        );
        string memory stocksJson;
        for (uint256 i; i < 5; ++i) {
            stocksJson = _deployStock(cfg, i, desk, vault, deployer, agent);
        }
        vault.setPayee(vendor, true);
        vm.stopBroadcast();

        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "deployedAtBlock", block.number);
        vm.serializeAddress(o, "owner", deployer);
        vm.serializeAddress(o, "agent", agent);
        vm.serializeAddress(o, "vendor", vendor);
        vm.serializeAddress(o, "usdc", address(USDC));
        vm.serializeAddress(o, "desk", address(desk));
        vm.serializeAddress(o, "vault", address(vault));
        string memory out = vm.serializeString(o, "stocks", stocksJson);
        vm.writeJson(out, vm.envOr("DEPLOY_OUT", string("deployments/base-sepolia.json")));
    }

    function _deployStock(
        string memory cfg,
        uint256 i,
        MockStockDesk desk,
        EarnholdVault vault,
        address deployer,
        address agent
    ) internal returns (string memory stocksJson) {
        string memory p = string.concat(".stocks[", vm.toString(i), "]");
        string memory ticker = vm.parseJsonString(cfg, string.concat(p, ".ticker"));
        string memory symbol = vm.parseJsonString(cfg, string.concat(p, ".mirrorSymbol"));
        address feed = vm.parseJsonAddress(cfg, string.concat(p, ".mainnetFeed"));

        NavMirrorOracle oracle = new NavMirrorOracle(
            string.concat("Earnhold mirror of Coinbase ", ticker, " NAV (Base mainnet feed)"), feed, deployer, agent
        );
        bytes[] memory init = new bytes[](3);
        init[0] = abi.encodeCall(IB20Roles.grantRole, (keccak256("MINT_ROLE"), address(desk)));
        init[1] = abi.encodeCall(IB20Roles.grantRole, (keccak256("BURN_ROLE"), address(desk)));
        init[2] = abi.encodeCall(IB20Roles.grantRole, (keccak256("OPERATOR_ROLE"), deployer));
        bytes memory params =
            abi.encode(AssetParams(1, string.concat("Earnhold test mirror ", symbol, " (no value)"), symbol, deployer, 8));
        address token = FACTORY.createB20(0, keccak256(bytes(string.concat("earnhold-v1-", symbol))), params, init);
        desk.list(token, oracle);
        vault.setStock(token, oracle, 4_000, true);

        string memory key = string.concat("stock-", ticker);
        vm.serializeAddress(key, "token", token);
        vm.serializeAddress(key, "oracle", address(oracle));
        string memory one = vm.serializeAddress(key, "mainnetFeed", feed);
        stocksJson = vm.serializeString("stocks", ticker, one);
    }
}
