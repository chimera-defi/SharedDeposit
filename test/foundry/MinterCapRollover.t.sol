// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack, MockERC20} from "./utils/Stack.sol";
import {Rollover} from "../../contracts/v2/core/Rollover.sol";

contract FalseTransferToken is MockERC20 {
  constructor() MockERC20("False") {}

  function transfer(address, uint256) public pure override returns (bool) {
    return false;
  }
}

contract MinterCapRolloverTest is Stack {
  address internal user = makeAddr("user");

  function setUp() public {
    _deployStack(address(0), 1);
  }

  function test_remainingSpaceZeroAboveCap() public {
    vm.deal(user, 32 ether + 1);
    vm.prank(user);
    minter.deposit{value: 32 ether + 1}();
    assertEq(minter.remainingSpaceInEpoch(), 0);
  }

  function test_remainingSpaceZeroAtCap() public {
    vm.deal(user, 32 ether);
    vm.prank(user);
    minter.deposit{value: 32 ether}();
    assertEq(minter.curValidatorShares(), minter.maxValidatorShares());
    assertEq(minter.remainingSpaceInEpoch(), 0);
  }

  function testFuzz_remainingSpaceBelowCap(uint256 amount) public {
    amount = bound(amount, 1, 32 ether - 1);
    vm.deal(user, amount);
    vm.prank(user);
    minter.deposit{value: amount}();
    uint256 expected = ((32 ether - amount) * 1e18) / (1e18 - (uint256(0.1 ether) * 1e18) / 32.1 ether);
    assertEq(minter.remainingSpaceInEpoch(), expected);
  }

  function test_redeemFalseTransferRevertsAndPreservesAccounting() public {
    MockERC20 underlying = new MockERC20("Underlying");
    FalseTransferToken output = new FalseTransferToken();
    Rollover rollover = new Rollover(address(underlying), address(output), 1.5 ether);
    underlying.mint(user, 2 ether);
    output.mint(address(rollover), 3 ether);
    vm.startPrank(user);
    underlying.approve(address(rollover), 2 ether);
    rollover.deposit(2 ether);
    vm.expectRevert("SafeERC20: ERC20 operation did not succeed");
    rollover.redeem();
    vm.stopPrank();
    assertEq(rollover.userEntries(user), 2 ether);
    assertEq(rollover.totalOut(), 0);
    assertEq(output.balanceOf(user), 0);
  }

  function test_redeemTransfersAndClearsEntry() public {
    MockERC20 underlying = new MockERC20("Underlying");
    MockERC20 output = new MockERC20("Output");
    Rollover rollover = new Rollover(address(underlying), address(output), 1.5 ether);
    underlying.mint(user, 2 ether);
    output.mint(address(rollover), 3 ether);
    vm.startPrank(user);
    underlying.approve(address(rollover), 2 ether);
    rollover.deposit(2 ether);
    rollover.redeem();
    vm.stopPrank();
    assertEq(output.balanceOf(user), 3 ether);
    assertEq(rollover.userEntries(user), 0);
    assertEq(rollover.totalOut(), 3 ether);
  }
}
