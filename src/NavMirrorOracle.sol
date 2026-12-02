// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {INavFeed} from "./Interfaces.sol";

/// @notice Testnet copy of one Coinbase NAV feed on Base mainnet. The keeper copies the mainnet round
///         (id, answer, updatedAt) unchanged, so staleness behaves exactly like mainnet: the price freezes
///         at night, on weekends and during corporate actions.
/// @dev A demo price shock (`pushSimulated`) is an overlay that is flagged onchain and can be cleared.
contract NavMirrorOracle is INavFeed {
    uint8 public constant decimals = 8;
    string public description;
    address public immutable mainnetFeed;
    address public owner;
    address public keeper;

    uint80 public roundId;
    int256 public answer;
    uint256 public updatedAt;

    bool public simulated;
    int256 public simulatedAnswer;
    uint256 public simulatedAt;

    event Mirrored(uint80 roundId, int256 answer, uint256 updatedAt);
    event Simulated(int256 answer, uint256 at);
    event SimulationCleared();
    event KeeperUpdated(address keeper);

    error NotOwner();
    error NotKeeper();
    error BadAnswer();
    error BadTimestamp();

    constructor(string memory description_, address mainnetFeed_, address owner_, address keeper_) {
        description = description_;
        mainnetFeed = mainnetFeed_;
        owner = owner_;
        keeper = keeper_;
    }

    function push(uint80 roundId_, int256 answer_, uint256 updatedAt_) external {
        if (msg.sender != keeper) revert NotKeeper();
        if (answer_ <= 0) revert BadAnswer();
        if (updatedAt_ > block.timestamp || updatedAt_ <= updatedAt) revert BadTimestamp();
        (roundId, answer, updatedAt) = (roundId_, answer_, updatedAt_);
        emit Mirrored(roundId_, answer_, updatedAt_);
    }

    function pushSimulated(int256 answer_) external {
        if (msg.sender != owner) revert NotOwner();
        if (answer_ <= 0) revert BadAnswer();
        (simulated, simulatedAnswer, simulatedAt) = (true, answer_, block.timestamp);
        emit Simulated(answer_, block.timestamp);
    }

    function clearSimulated() external {
        if (msg.sender != owner) revert NotOwner();
        simulated = false;
        emit SimulationCleared();
    }

    function setKeeper(address keeper_) external {
        if (msg.sender != owner) revert NotOwner();
        keeper = keeper_;
        emit KeeperUpdated(keeper_);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (simulated) return (roundId, simulatedAnswer, simulatedAt, simulatedAt, roundId);
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}
