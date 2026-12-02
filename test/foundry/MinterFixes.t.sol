// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack, MockERC20} from "./utils/Stack.sol";
import {FeeCalc} from "../../contracts/v2/periphery/FeeCalc.sol";
import {SharedDepositMinterV2} from "../../contracts/v2/core/SharedDepositMinterV2.sol";
import {RedemptionsBase} from "../../contracts/v2/lib/RedemptionsBase.sol";

contract MockValidatorDeposit {
  function deposit(bytes calldata, bytes calldata, bytes calldata, bytes32) external payable {}
}

contract MinterFixesTest is Stack {
  address internal user = makeAddr("user");

  function _setupFee(uint256 adminFee, uint256 exitFee, bool refund, bool depositFee, bool exitCharge) internal {
    FeeCalc calc = new FeeCalc(FeeCalc.Settings(adminFee, exitFee, refund, depositFee, exitCharge));
    _deployStack(address(calc), 10);
  }

  function _deposit(uint256 amount) internal {
    vm.deal(user, amount);
    vm.prank(user);
    minter.deposit{value: amount}();
  }

  function testDepositFeeDisabledMintsFullValue() public {
    _setupFee(100, 0, false, false, false);
    _deposit(10 ether);
    assertEq(sgETH.balanceOf(user), 10 ether);
  }

  function testExitFeeSharesTrackSupplyAfterPartialWithdrawals() public {
    _setupFee(0, 100, false, true, true);
    _deposit(10 ether);
    vm.startPrank(user);
    minter.withdraw(2 ether);
    minter.withdraw(3 ether);
    vm.stopPrank();
    assertEq(minter.curValidatorShares(), sgETH.totalSupply());
    assertEq(sgETH.totalSupply(), 5 ether);
  }

  function testRefundAfterAdminWithdrawalIsCappedAtFeesHeld() public {
    _setupFee(1000, 0, true, true, false);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    vm.prank(gov);
    minter.withdrawAdminFee(0.5 ether);
    uint256 burned = sgETH.balanceOf(user);
    uint256 feesHeld = minter.adminFeeTotal();
    uint256 balanceBefore = user.balance;
    vm.prank(user);
    minter.withdraw(burned);
    assertEq(user.balance - balanceBefore, burned + feesHeld);
    assertEq(minter.adminFeeTotal(), 0);
    assertEq(sgETH.totalSupply(), 0);
  }

  function testRefundTinyWithdrawalRoundsFeeToZero() public {
    _setupFee(1000, 0, true, true, false);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    uint256 feesBefore = minter.adminFeeTotal();
    uint256 balanceBefore = user.balance;
    vm.prank(user);
    minter.withdraw(1);
    assertEq(user.balance - balanceBefore, 1);
    assertEq(minter.adminFeeTotal(), feesBefore);
  }

  function testRefundWithNoAdminFeesPaysBurned() public {
    _setupFee(1000, 0, true, true, false);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    vm.prank(gov);
    minter.withdrawAdminFee(0);
    assertEq(minter.adminFeeTotal(), 0);
    uint256 burned = 1 ether;
    uint256 balanceBefore = user.balance;
    vm.prank(user);
    minter.withdraw(burned);
    assertEq(user.balance - balanceBefore, burned);
    assertEq(minter.adminFeeTotal(), 0);
  }

  function testRefundWithNoFeeCalcPaysBurned() public {
    _deployStack(address(0), 10);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    uint256 burned = 1 ether;
    uint256 balanceBefore = user.balance;
    vm.prank(user);
    minter.withdraw(burned);
    assertEq(user.balance - balanceBefore, burned);
    assertEq(minter.adminFeeTotal(), 0);
  }

  function testRefundWithEnoughAdminFeesPaysFee() public {
    _setupFee(1000, 0, true, true, false);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    uint256 burned = 1 ether;
    uint256 fee = 0.1 ether;
    uint256 feesBefore = minter.adminFeeTotal();
    assertGe(feesBefore, fee);
    uint256 balanceBefore = user.balance;
    vm.prank(user);
    minter.withdraw(burned);
    assertEq(user.balance - balanceBefore, burned + fee);
    assertEq(minter.adminFeeTotal(), feesBefore - fee);
  }

  function testBatchCannotSpendAdminFees() public {
    depositContract = address(new MockValidatorDeposit());
    _setupFee(1000, 0, false, true, false);
    _deposit(32 ether);
    minter.setWithdrawalCredential(abi.encodePacked(bytes1(0x01), bytes11(0), address(1)));
    bytes[] memory pubkeys = new bytes[](1);
    bytes[] memory signatures = new bytes[](1);
    bytes32[] memory roots = new bytes32[](1);
    pubkeys[0] = new bytes(48);
    signatures[0] = new bytes(96);
    vm.expectRevert(SharedDepositMinterV2.AmountTooHigh.selector);
    minter.batchDepositToEth2(pubkeys, signatures, roots);
  }

  function testWithdrawalsReturnsUnderlyingAndClearsEntry() public {
    MockERC20 token = new MockERC20("Underlying");
    RedemptionsBase withdrawals = new RedemptionsBase(address(token), 1 ether);
    token.mint(user, 10 ether);
    vm.startPrank(user);
    token.approve(address(withdrawals), 10 ether);
    withdrawals.deposit(10 ether);
    assertEq(withdrawals.userEntries(user), 10 ether);
    withdrawals.withdraw();
    vm.stopPrank();
    assertEq(token.balanceOf(user), 10 ether);
    assertEq(token.balanceOf(address(withdrawals)), 0);
    assertEq(withdrawals.userEntries(user), 0);
  }

  function testRefundModeRejectsExitFee() public {
    _setupFee(0, 100, false, true, true);
    vm.prank(gov);
    minter.toggleWithdrawRefund();
    _deposit(10 ether);
    vm.prank(user);
    vm.expectRevert(SharedDepositMinterV2.InconsistentFeeMode.selector);
    minter.withdraw(5 ether);
    assertEq(sgETH.balanceOf(user), 10 ether);
  }
}
