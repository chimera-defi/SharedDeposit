// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {QueueBase} from "./QueueBase.sol";
import {Errors} from "../../contracts/v2/lib/Errors.sol";

/// @dev Regression properties for share-denominated request accounting (P8-P10).
abstract contract WQRegressionProps is QueueBase {
  address internal alice = makeAddr("alice");
  address internal bob = makeAddr("bob");
  address internal sink = makeAddr("sink");
  address internal operator = makeAddr("operator");

  // P9: a requester other than the owner can redeem, via an operator too, and cancel, once it has consented
  function testFuzz_prop_P9_requesterNotOwnerRedeems(uint256 amt) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    _consent(bob, alice);
    vm.prank(alice);
    q.requestRedeem(sh, bob, alice);
    assertEq(q.redeemRequests(bob), sh);
    roll(EPOCH);
    uint256 expected = preview(sh);
    vm.prank(bob);
    q.redeem(sh, sink, bob);
    assertEq(sink.balance, expected);
    assertEq(q.redeemRequests(bob), 0);
  }

  function testFuzz_prop_P9_requesterOperatorRedeems(uint256 amt) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    _consent(bob, alice);
    vm.prank(alice);
    q.requestRedeem(sh, bob, alice);
    _consent(bob, operator);
    roll(EPOCH);
    uint256 expected = preview(sh);
    vm.prank(operator);
    q.redeem(sh, sink, bob);
    assertEq(sink.balance, expected);
  }

  function testFuzz_prop_P9_requesterCanCancel(uint256 amt) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    _consent(bob, alice);
    vm.prank(alice);
    q.requestRedeem(sh, bob, alice);
    roll(EPOCH);
    vm.prank(bob);
    q.cancelRedeem(bob, bob);
    assertEq(token().balanceOf(bob), sh);
    assertEq(q.pendingTotal(), 0);
  }

  // P9: without the requester's consent nobody can queue for it (queueing restarts the requester's epoch clock)
  function testFuzz_prop_P9_requesterConsentRequired(uint256 amt) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    vm.prank(alice);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.requestRedeem(sh, bob, alice);
  }

  // P8: a partial redeem keeps the original request block, so the remainder stays claimable
  function testFuzz_prop_P8_partialRedeemKeepsClock(uint256 amt, uint256 partRaw) public {
    amt = bound(amt, 1 ether, 50 ether);
    uint256 sh = fund(alice, amt);
    request(alice, sh);
    roll(EPOCH);
    uint256 part = bound(partRaw, 1, sh - 1);
    vm.prank(alice);
    q.redeem(part, sink, alice);
    vm.prank(alice);
    q.redeem(sh - part, sink, alice);
    assertEq(q.redeemRequests(alice), 0);
  }

  // claimable is 0 until the request block plus the epoch, then the current asset value of the queued shares
  function testFuzz_prop_P8_claimableOnlyAfterEpoch(uint256 amt, uint256 wait) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    request(alice, sh);
    wait = bound(wait, 0, EPOCH - 1);
    vm.roll(block.number + wait);
    assertEq(q.claimableRedeemRequest(alice), 0);
    vm.roll(block.number + (EPOCH - wait));
    assertEq(q.claimableRedeemRequest(alice), preview(sh));
  }

  function _consent(address requester, address op) internal {
    vm.prank(requester);
    q.setOperator(op, true);
  }
}

contract WithdrawalQueueRegressionERC4626 is WQRegressionProps {
  function setUp() public {
    _deployERC4626();
  }

  function _setupRise(uint256 n, uint256 seed, uint256 pct) internal returns (uint256[] memory sh, address[] memory a) {
    sh = new uint256[](n);
    a = new address[](n);
    for (uint256 i = 0; i < n; i++) {
      a[i] = address(uint160(0xC000 + i));
      sh[i] = fund(a[i], bound(uint256(keccak256(abi.encode(seed, i))), 1 ether, 50 ether));
      request(a[i], sh[i]);
    }
    accrue((wsg.totalAssets() * bound(pct, 1, 50)) / 100); // price rises between request and exit
    roll(EPOCH);
  }

  // P8: after the share price rises, every requester redeems all requested shares at the new price
  function testFuzz_prop_P8_redeemAllAfterPriceRise(uint8 nRaw, uint256 seed, uint256 pct) public {
    uint256 n = bound(nRaw, 1, 4);
    (uint256[] memory sh, address[] memory a) = _setupRise(n, seed, pct);
    for (uint256 i = 0; i < n; i++) {
      address to = address(uint160(0xD000 + i));
      uint256 expected = preview(sh[i]);
      vm.prank(a[i]);
      q.redeem(sh[i], to, a[i]);
      assertApproxEqAbs(to.balance, expected, 1);
    }
    assertEq(q.pendingTotal(), 0);
    assertLe(token().balanceOf(address(q)), n, "shares left in queue");
  }

  // P8: after the share price rises, cancel returns exactly the queued shares; nothing is left behind
  function testFuzz_prop_P8_cancelReturnsAllAfterPriceRise(uint8 nRaw, uint256 seed, uint256 pct) public {
    uint256 n = bound(nRaw, 1, 4);
    (uint256[] memory sh, address[] memory a) = _setupRise(n, seed, pct);
    for (uint256 i = 0; i < n; i++) {
      vm.prank(a[i]);
      q.cancelRedeem(a[i], a[i]);
      assertEq(token().balanceOf(a[i]), sh[i]);
    }
    assertEq(q.pendingTotal(), 0);
    assertEq(token().balanceOf(address(q)), 0);
  }

  // P10: whatever the vault's share conversion says, cancel returns only the caller's own queued shares
  function testFuzz_prop_P10_cancelUsesOwnSharesOnly(uint256 amt, uint256 factor) public {
    amt = bound(amt, 1 ether, 50 ether);
    factor = bound(factor, 101, 200);
    uint256 shA = fund(alice, amt);
    uint256 shB = fund(bob, amt);
    request(alice, shA);
    request(bob, shB);
    roll(EPOCH);
    // cancel returns the recorded shares and must not depend on the vault's share conversion (the old code
    // converted assets back to shares here); a different conversion result must not move bob's shares to alice
    vm.mockCall(address(wsg), abi.encodeWithSelector(wsg.convertToShares.selector), abi.encode((shA * factor) / 100));
    vm.prank(alice);
    q.cancelRedeem(alice, alice);
    vm.clearMockedCalls();
    assertEq(token().balanceOf(alice), shA);
    vm.prank(bob);
    q.cancelRedeem(bob, bob);
    assertEq(token().balanceOf(bob), shB);
  }
}

contract WithdrawalQueueRegressionFixed is WQRegressionProps {
  function setUp() public {
    _deployFixed(1.25e18);
  }
}
