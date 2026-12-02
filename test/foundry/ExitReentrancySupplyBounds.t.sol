// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {stdError} from "forge-std/StdError.sol";
import {Stack} from "./utils/Stack.sol";
import {SgETH} from "../../contracts/v2/core/SgETH.sol";
import {WSGETH} from "../../contracts/v2/core/WSGEth.sol";
import {SharedDepositMinterV2} from "../../contracts/v2/core/SharedDepositMinterV2.sol";

/// @dev ETH recipient that attempts nested deposit/withdraw/unstake calls from its receive() hook and catches failures.
contract ReentrantEthRecipient {
  SharedDepositMinterV2 public immutable minter;
  SgETH public immutable sgETH;
  WSGETH public immutable wsg;

  bool public armed;
  uint256 public nestedDepositAmt;
  uint256 public nestedWithdrawAmt;
  uint256 public nestedUnstakeAmt;

  uint256 public callbackCount;
  uint256 public lastCallbackValue;

  bool public depositOk;
  bytes public depositErr;
  bool public withdrawOk;
  bytes public withdrawErr;
  bool public unstakeOk;
  bytes public unstakeErr;

  constructor(SharedDepositMinterV2 _minter, SgETH _sgETH, WSGETH _wsg) {
    minter = _minter;
    sgETH = _sgETH;
    wsg = _wsg;
    wsg.approve(address(minter), type(uint256).max);
  }

  function arm(uint256 depAmt, uint256 wdAmt, uint256 unstakeAmt) external {
    armed = true;
    nestedDepositAmt = depAmt;
    nestedWithdrawAmt = wdAmt;
    nestedUnstakeAmt = unstakeAmt;
    depositOk = true;
    withdrawOk = true;
    unstakeOk = true;
    delete depositErr;
    delete withdrawErr;
    delete unstakeErr;
  }

  function doDeposit() external payable {
    minter.deposit{value: msg.value}();
  }

  function doDepositAndStake() external payable {
    minter.depositAndStake{value: msg.value}();
  }

  function doWithdraw(uint256 amount) external {
    minter.withdraw(amount);
  }

  function doUnstakeAndWithdraw(uint256 shares) external {
    minter.unstakeAndWithdraw(shares, address(this));
  }

  receive() external payable {
    callbackCount += 1;
    lastCallbackValue = msg.value;
    if (!armed) return;
    armed = false;

    (depositOk, depositErr) = address(minter).call{value: nestedDepositAmt}(
      abi.encodeCall(SharedDepositMinterV2.deposit, ())
    );
    (withdrawOk, withdrawErr) = address(minter).call(
      abi.encodeCall(SharedDepositMinterV2.withdraw, (nestedWithdrawAmt))
    );
    (unstakeOk, unstakeErr) = address(minter).call(
      abi.encodeCall(SharedDepositMinterV2.unstakeAndWithdraw, (nestedUnstakeAmt, address(this)))
    );
  }
}

contract ExitReentrancySupplyBoundsTest is Stack {
  bytes internal constant REENTRANCY_ERR = abi.encodeWithSignature("Error(string)", "ReentrancyGuard: reentrant call");

  function setUp() public {
    _deployStack(address(0), 10);
  }

  function _assertCaughtReentrancyFailures(ReentrantEthRecipient recipient) internal view {
    assertFalse(recipient.depositOk());
    assertFalse(recipient.withdrawOk());
    assertFalse(recipient.unstakeOk());
    assertEq(recipient.depositErr(), REENTRANCY_ERR);
    assertEq(recipient.withdrawErr(), REENTRANCY_ERR);
    assertEq(recipient.unstakeErr(), REENTRANCY_ERR);
  }

  function test_ReceiveReentrancyCannotDoubleExit() public {
    ReentrantEthRecipient recipient = new ReentrantEthRecipient(minter, sgETH, wsg);
    vm.deal(address(this), 20 ether);
    vm.deal(address(recipient), 1 ether);

    recipient.doDeposit{value: 5 ether}();
    recipient.doDepositAndStake{value: 4 ether}();

    assertEq(address(minter).balance, 9 ether);
    assertEq(minter.curValidatorShares(), 9 ether);
    assertEq(sgETH.balanceOf(address(recipient)), 5 ether);
    assertEq(wsg.balanceOf(address(recipient)), 4 ether);

    // Phase 1: outer withdraw triggers sendValue -> receive() catches nested deposit/withdraw/unstake failures.
    recipient.arm(1 ether, 2 ether, 2 ether);
    uint256 ethBefore = address(recipient).balance;
    recipient.doWithdraw(2 ether);

    assertEq(recipient.callbackCount(), 1);
    assertEq(recipient.lastCallbackValue(), 2 ether);
    _assertCaughtReentrancyFailures(recipient);

    assertEq(address(recipient).balance - ethBefore, 2 ether);
    assertEq(address(minter).balance, 7 ether);
    assertEq(minter.curValidatorShares(), 7 ether);
    assertEq(sgETH.balanceOf(address(recipient)), 3 ether);
    assertEq(wsg.balanceOf(address(recipient)), 4 ether);
    assertEq(sgETH.totalSupply(), 7 ether);

    // Phase 2: outer unstakeAndWithdraw also blocks nested deposit/withdraw/unstake via sendValue.
    recipient.arm(1 ether, 1 ether, 1 ether);
    ethBefore = address(recipient).balance;
    recipient.doUnstakeAndWithdraw(2 ether);

    assertEq(recipient.callbackCount(), 2);
    assertEq(recipient.lastCallbackValue(), 2 ether);
    _assertCaughtReentrancyFailures(recipient);

    assertEq(address(recipient).balance - ethBefore, 2 ether);
    assertEq(address(minter).balance, 5 ether);
    assertEq(minter.curValidatorShares(), 5 ether);
    assertEq(sgETH.balanceOf(address(recipient)), 3 ether);
    assertEq(wsg.balanceOf(address(recipient)), 2 ether);
    assertEq(sgETH.totalSupply(), 5 ether);

    // Phase 3: ReentrancyGuard resets after exit; subsequent disarmed withdraw succeeds, over-withdraw reverts.
    ethBefore = address(recipient).balance;
    recipient.doWithdraw(1 ether);
    assertEq(address(recipient).balance - ethBefore, 1 ether);
    assertEq(sgETH.balanceOf(address(recipient)), 2 ether);

    vm.expectRevert(bytes("ERC20: burn amount exceeds balance"));
    recipient.doWithdraw(2 ether + 1);
    assertEq(sgETH.balanceOf(address(recipient)), 2 ether);
    assertEq(address(minter).balance, 4 ether);
  }

  function test_MaxSupplyOverflowAtomic() public {
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    uint256 maxSupply = type(uint256).max;

    vm.startPrank(address(minter));
    sgETH.mint(alice, maxSupply - 1 ether);
    sgETH.mint(bob, 1 ether);
    vm.stopPrank();

    assertEq(sgETH.totalSupply(), maxSupply);
    assertEq(sgETH.balanceOf(alice), maxSupply - 1 ether);
    assertEq(sgETH.balanceOf(bob), 1 ether);

    // Reject another wei to any recipient without mutating supply or balances.
    vm.startPrank(address(minter));
    vm.expectRevert(stdError.arithmeticError);
    sgETH.mint(alice, 1);
    vm.expectRevert(stdError.arithmeticError);
    sgETH.mint(bob, 1);
    vm.expectRevert(stdError.arithmeticError);
    sgETH.mint(carol, 1);
    vm.stopPrank();

    assertEq(sgETH.totalSupply(), maxSupply);
    assertEq(sgETH.balanceOf(alice), maxSupply - 1 ether);
    assertEq(sgETH.balanceOf(bob), 1 ether);
    assertEq(sgETH.balanceOf(carol), 0);

    // Transfer at the boundary, including consolidating all uint256.max tokens into one account and back.
    vm.prank(bob);
    assertTrue(sgETH.transfer(alice, 1 ether));
    assertEq(sgETH.balanceOf(alice), maxSupply);
    assertEq(sgETH.balanceOf(bob), 0);
    assertEq(sgETH.totalSupply(), maxSupply);

    vm.prank(alice);
    assertTrue(sgETH.transfer(bob, 1));
    assertEq(sgETH.balanceOf(alice), maxSupply - 1);
    assertEq(sgETH.balanceOf(bob), 1);
    assertEq(sgETH.totalSupply(), maxSupply);

    // Burn at the boundary (self-burn and minter burn) frees exact headroom.
    vm.prank(bob);
    sgETH.burn(1);
    assertEq(sgETH.balanceOf(bob), 0);
    assertEq(sgETH.totalSupply(), maxSupply - 1);

    vm.prank(address(minter));
    sgETH.burn(alice, 9);
    assertEq(sgETH.balanceOf(alice), maxSupply - 10);
    assertEq(sgETH.totalSupply(), maxSupply - 10);

    // Overshooting remaining headroom reverts atomically; exact remint fills back to uint256.max.
    vm.startPrank(address(minter));
    vm.expectRevert(stdError.arithmeticError);
    sgETH.mint(bob, 11);
    assertEq(sgETH.totalSupply(), maxSupply - 10);
    assertEq(sgETH.balanceOf(bob), 0);

    sgETH.mint(bob, 10);
    assertEq(sgETH.balanceOf(bob), 10);
    assertEq(sgETH.balanceOf(alice), maxSupply - 10);
    assertEq(sgETH.totalSupply(), maxSupply);

    vm.expectRevert(stdError.arithmeticError);
    sgETH.mint(bob, 1);
    vm.stopPrank();

    assertEq(sgETH.totalSupply(), maxSupply);
    assertEq(sgETH.balanceOf(bob), 10);
  }
}
