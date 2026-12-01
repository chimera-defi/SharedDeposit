// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack} from "./utils/Stack.sol";
import {Zap} from "../../contracts/v2/periphery/Zap.sol";
import {UserDepositHelper} from "../../contracts/v2/periphery/UserDepositHelper.sol";
import {IERC20MintableBurnable} from "../../contracts/interfaces/IERC20MintableBurnable.sol";
import {IWSGEth} from "../../contracts/interfaces/IWSGEth.sol";
import {ISharedDeposit} from "../../contracts/interfaces/ISharedDeposit.sol";
import {Errors} from "../../contracts/v2/lib/Errors.sol";
import {stdError} from "forge-std/StdError.sol";

contract PeripheryTest is Stack {
  Zap zap;
  UserDepositHelper helper;

  function setUp() public {
    _deployStack(address(0), 10);
    zap = new Zap(IERC20MintableBurnable(address(sgETH)), IWSGEth(address(wsg)), ISharedDeposit(address(minter)));
    helper = new UserDepositHelper(address(sgETH), address(minter));
  }

  function _user(address u) internal view returns (address) {
    u = address(uint160(bound(uint160(u), 0x10000, type(uint160).max)));
    vm.assume(u != address(minter) && u != address(wsg) && u != address(zap) && u != address(helper));
    vm.assume(u != address(sgETH) && u != address(this) && u != gov && u != depositContract);
    vm.assume(u.code.length == 0);
    return u;
  }

  function _assertNothingStuck(address c) internal view {
    assertEq(c.balance, 0, "eth stuck");
    assertEq(sgETH.balanceOf(c), 0, "sgETH stuck");
    assertEq(wsg.balanceOf(c), 0, "wsgETH stuck");
  }

  // ---------- Zap ----------

  function test_prop_zapDepositAndStake(address u, uint256 amt) public {
    u = _user(u);
    amt = bound(amt, 1, 100 ether);
    vm.deal(u, amt);
    vm.prank(u);
    zap.depositAndStake{value: amt}();
    assertEq(wsg.balanceOf(u), amt, "user shares");
    assertEq(wsg.convertToAssets(wsg.balanceOf(u)), amt);
    assertEq(u.balance, 0);
    assertEq(address(minter).balance, amt);
    assertEq(minter.curValidatorShares(), amt);
    assertEq(sgETH.totalSupply(), amt);
    assertEq(sgETH.balanceOf(address(wsg)), amt);
    _assertNothingStuck(address(zap));
  }

  /// @dev a caller can only unstake shares they own; they cannot pull a victim's even if the victim approved the zap.
  function test_prop_zapCannotUnstakeOthersShares(address victim, address attacker, uint256 amt, uint256 take) public {
    victim = _user(victim);
    attacker = _user(attacker);
    vm.assume(victim != attacker);
    amt = bound(amt, 1, 100 ether);
    take = bound(take, 1, amt);
    vm.deal(victim, amt);
    vm.startPrank(victim);
    zap.depositAndStake{value: amt}();
    wsg.approve(address(zap), type(uint256).max);
    vm.stopPrank();
    vm.prank(attacker);
    vm.expectRevert(stdError.arithmeticError); // no allowance from attacker to the zap
    zap.unstakeAndWithdraw(take);
    assertEq(wsg.balanceOf(victim), amt);
    assertEq(attacker.balance, 0);
    assertEq(address(minter).balance, amt);
  }

  function test_prop_zapUnstakeNeedsAllowance(address u, uint256 amt) public {
    u = _user(u);
    amt = bound(amt, 1, 100 ether);
    vm.deal(u, amt);
    vm.startPrank(u);
    zap.depositAndStake{value: amt}();
    vm.expectRevert(stdError.arithmeticError); // no allowance to the zap
    zap.unstakeAndWithdraw(amt);
    vm.stopPrank();
    assertEq(wsg.balanceOf(u), amt);
  }

  /// @dev unstaking through the zap pays the caller ETH for the redeemed shares and leaves nothing in the zap.
  function test_prop_zapUnstakeReturnsEth(address u, uint256 amt, uint256 out) public {
    u = _user(u);
    amt = bound(amt, 1, 100 ether);
    out = bound(out, 1, amt);
    vm.deal(u, amt);
    vm.startPrank(u);
    zap.depositAndStake{value: amt}();
    wsg.approve(address(zap), out);
    zap.unstakeAndWithdraw(out);
    vm.stopPrank();
    assertEq(u.balance, out, "eth paid to caller");
    assertEq(wsg.balanceOf(u), amt - out);
    assertEq(sgETH.totalSupply(), amt - out);
    assertEq(minter.curValidatorShares(), amt - out);
    _assertNothingStuck(address(zap));
  }

  function test_prop_zapDepositOverCapReverts(uint256 over) public {
    // cap = 32*numValidators + buffer = 330 ether
    over = bound(over, 1, 1000 ether);
    uint256 cap = minter.maxValidatorShares() + minter.buffer();
    uint256 amt = cap + over;
    address u = makeAddr("u");
    vm.deal(u, amt);
    vm.prank(u);
    vm.expectRevert(abi.encodeWithSelector(SharedDepositMinterV2_AmountTooHigh.selector()));
    zap.depositAndStake{value: amt}();
    assertEq(u.balance, amt);
    assertEq(minter.curValidatorShares(), 0);
  }

  // ---------- UserDepositHelper ----------

  function test_prop_helperDepositWithEvents(address u, uint256 amt, address ref, address fe, bytes32 data) public {
    u = _user(u);
    amt = bound(amt, 1, 100 ether);
    vm.deal(u, amt);
    vm.prank(u);
    helper.depositWithEvents{value: amt}(ref, fe, data);
    assertEq(wsg.balanceOf(u), amt, "user shares");
    assertEq(address(minter).balance, amt);
    assertEq(minter.curValidatorShares(), amt);
    assertEq(sgETH.totalSupply(), amt);
    _assertNothingStuck(address(helper));
  }

  function test_prop_helperDepositMultipleExact(uint256 seed, uint8 nRaw) public {
    uint256 n = bound(nRaw, 1, 6);
    address[] memory addrs = new address[](n);
    uint256[] memory amts = new uint256[](n);
    bytes32[] memory data = new bytes32[](n);
    uint256 total;
    for (uint256 i; i < n; i++) {
      addrs[i] = address(uint160(0x30000 + i));
      amts[i] = (uint256(keccak256(abi.encode(seed, i))) % 40 ether) + 1;
      total += amts[i];
    }
    address sender = makeAddr("sender");
    vm.deal(sender, total);
    vm.prank(sender);
    helper.depositMultipleWithReferral{value: total}(addrs, amts, address(0xBEEF), address(0xF00D), data);
    for (uint256 i; i < n; i++) assertEq(wsg.balanceOf(addrs[i]), amts[i]);
    assertEq(sender.balance, 0);
    assertEq(address(minter).balance, total);
    assertEq(minter.curValidatorShares(), total);
    _assertNothingStuck(address(helper));
  }

  /// @dev an underfunded batch reverts: nothing is minted without the ETH for it.
  function test_prop_helperUnderfundedBatchReverts(uint256 amt, uint256 shortBy) public {
    amt = bound(amt, 2, 100 ether);
    shortBy = bound(shortBy, 1, amt);
    address[] memory addrs = new address[](1);
    uint256[] memory amts = new uint256[](1);
    bytes32[] memory data = new bytes32[](1);
    addrs[0] = makeAddr("r");
    amts[0] = amt;
    address sender = makeAddr("sender");
    vm.deal(sender, amt);
    vm.prank(sender);
    vm.expectRevert(Errors.InvalidAmount.selector);
    helper.depositMultipleWithReferral{value: amt - shortBy}(addrs, amts, address(0), address(0), data);
    assertEq(minter.curValidatorShares(), 0);
  }

  function _one(
    address a,
    uint256 amt
  ) internal pure returns (address[] memory addrs, uint256[] memory amts, bytes32[] memory data) {
    addrs = new address[](1);
    amts = new uint256[](1);
    data = new bytes32[](1);
    addrs[0] = a;
    amts[0] = amt;
  }

  /// @dev a batch must be funded exactly: sending more than the sum of amounts reverts and the sender keeps the ETH.
  function test_prop_helperOverfundedBatchReverts(uint256 amt, uint256 extra) public {
    amt = bound(amt, 1, 50 ether);
    extra = bound(extra, 1, 50 ether);
    address sender = makeAddr("sender");
    vm.deal(sender, amt + extra);
    (address[] memory a, uint256[] memory m, bytes32[] memory d) = _one(makeAddr("r"), amt);
    vm.prank(sender);
    vm.expectRevert(Errors.InvalidAmount.selector);
    helper.depositMultipleWithReferral{value: amt + extra}(a, m, address(0), address(0), d);
    assertEq(sender.balance, amt + extra);
    _assertNothingStuck(address(helper));
  }

  /// @dev mismatched array lengths revert; nothing is minted or paid out.
  function test_prop_helperLengthMismatchReverts(uint256 amt, uint8 which) public {
    amt = bound(amt, 1, 50 ether);
    address[] memory a = new address[](1);
    uint256[] memory m = new uint256[](which % 2 == 0 ? 2 : 1);
    bytes32[] memory d = new bytes32[](which % 2 == 0 ? 1 : 2);
    a[0] = makeAddr("r");
    m[0] = amt;
    address sender = makeAddr("sender");
    vm.deal(sender, amt);
    vm.prank(sender);
    vm.expectRevert(Errors.InvalidAmount.selector);
    helper.depositMultipleWithReferral{value: amt}(a, m, address(0), address(0), d);
    assertEq(sender.balance, amt);
    assertEq(minter.curValidatorShares(), 0);
  }

  /// @dev ETH that reaches the helper outside a call (e.g. forced in) cannot fund anyone's deposit.
  function test_prop_helperCannotSpendEthItWasNotSent(address caller, uint256 held, uint256 sent) public {
    caller = _user(caller);
    held = bound(held, 1, 50 ether);
    sent = bound(sent, 0, 50 ether);
    vm.deal(address(helper), held);
    vm.deal(caller, sent);
    (address[] memory a, uint256[] memory m, bytes32[] memory d) = _one(caller, sent + held);
    vm.prank(caller);
    vm.expectRevert(Errors.InvalidAmount.selector);
    helper.depositMultipleWithReferral{value: sent}(a, m, address(0), address(0), d);
    assertEq(wsg.balanceOf(caller), 0);
    assertEq(address(helper).balance, held);
  }

  /// @dev the helper's sgETH approval goes only to the minter, and a deposit leaves the helper holding nothing.
  function test_prop_helperApprovesOnlyMinterAndKeepsNothing(address caller, address other, uint256 amt) public {
    caller = _user(caller);
    other = _user(other);
    vm.assume(other != caller);
    amt = bound(amt, 1, 50 ether);
    vm.deal(caller, amt);
    vm.prank(caller);
    helper.depositWithEvents{value: amt}(address(0), address(0), bytes32(0));
    assertEq(sgETH.allowance(address(helper), address(minter)), type(uint256).max);
    assertEq(sgETH.allowance(address(helper), other), 0);
    assertEq(wsg.balanceOf(caller), amt);
    _assertNothingStuck(address(helper));
  }

  /// @dev amounts whose sum overflows revert; nothing is minted.
  function test_prop_helperSumOverflowReverts(uint256 a0) public {
    a0 = bound(a0, 1, type(uint256).max);
    address[] memory addrs = new address[](2);
    uint256[] memory amts = new uint256[](2);
    bytes32[] memory data = new bytes32[](2);
    addrs[0] = makeAddr("r0");
    addrs[1] = makeAddr("r1");
    amts[0] = a0;
    amts[1] = type(uint256).max - a0 + 1;
    vm.expectRevert(stdError.arithmeticError);
    helper.depositMultipleWithReferral(addrs, amts, address(0), address(0), data);
    assertEq(minter.curValidatorShares(), 0);
  }
}

/// @dev selector holder for the minter's custom error
library SharedDepositMinterV2_AmountTooHigh {
  function selector() internal pure returns (bytes4) {
    return bytes4(keccak256("AmountTooHigh()"));
  }
}
