// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, ICreditPool} from "./Interfaces.sol";

/// @notice DISCLOSED SIMULATION. A test-USDC lender for Earnhold: fixed simple interest, one credit limit per
///         borrower set by the owner. Collateral rules live in the borrowing vault, not here.
contract CreditPool is ICreditPool {
    struct Loan {
        uint256 debt; // principal plus interest booked so far
        uint256 since; // when `debt` was last brought up to date
    }

    IERC20 public immutable usdc;
    address public owner;
    uint16 public immutable aprBps;
    mapping(address => uint256) public creditLimit;
    mapping(address => Loan) public loans;

    event CreditLimitSet(address indexed borrower, uint256 limit);
    event Drawn(address indexed borrower, uint256 usdc, uint256 debt);
    event Repaid(address indexed borrower, uint256 usdc, uint256 debt);

    error NotOwner();
    error ZeroAmount();
    error OverLimit(uint256 attempted, uint256 limit);
    error NoLiquidity(uint256 have, uint256 need);
    error TransferFailed();

    constructor(IERC20 usdc_, address owner_, uint16 aprBps_) {
        (usdc, owner, aprBps) = (usdc_, owner_, aprBps_);
    }

    function setCreditLimit(address borrower, uint256 limit) external {
        if (msg.sender != owner) revert NotOwner();
        creditLimit[borrower] = limit;
        emit CreditLimitSet(borrower, limit);
    }

    function withdraw(address to, uint256 amount) external {
        if (msg.sender != owner) revert NotOwner();
        _ok(usdc.transfer(to, amount));
    }

    function debtOf(address borrower) public view returns (uint256) {
        Loan memory l = loans[borrower];
        return l.debt + l.debt * aprBps * (block.timestamp - l.since) / (10_000 * 365 days);
    }

    function draw(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        uint256 debt = debtOf(msg.sender) + amount;
        if (debt > creditLimit[msg.sender]) revert OverLimit(debt, creditLimit[msg.sender]);
        uint256 have = usdc.balanceOf(address(this));
        if (have < amount) revert NoLiquidity(have, amount);
        loans[msg.sender] = Loan(debt, block.timestamp);
        _ok(usdc.transfer(msg.sender, amount));
        emit Drawn(msg.sender, amount, debt);
    }

    /// @notice Pulls at most the outstanding debt from the caller.
    function repay(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        uint256 debt = debtOf(msg.sender);
        if (amount > debt) amount = debt;
        loans[msg.sender] = Loan(debt - amount, block.timestamp);
        _ok(usdc.transferFrom(msg.sender, address(this), amount));
        emit Repaid(msg.sender, amount, debt - amount);
    }

    function _ok(bool success) internal pure {
        if (!success) revert TransferFailed();
    }
}
