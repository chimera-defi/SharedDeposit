// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {QueueBase} from "./QueueBase.sol";
import {Errors} from "../../contracts/v2/lib/Errors.sol";
import {GranularPause} from "../../contracts/v2/lib/GranularPause.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @dev Properties that must hold in both modes (ERC4626 and fixed price).
abstract contract WQProps is QueueBase {
  address internal alice = makeAddr("alice");
  address internal bob = makeAddr("bob");
  address internal carol = makeAddr("carol");
  address internal op = makeAddr("operator");
  address internal sink = makeAddr("sink");

  function _a(uint256 i) internal pure returns (address) {
    return address(uint160(0xC000 + i));
  }

  function _amt(uint256 seed, uint256 i) internal pure returns (uint256) {
    return bound(uint256(keccak256(abi.encode(seed, i))), 1e9, 50 ether);
  }

  function _sumPending(uint256 n) internal view returns (uint256 s) {
    for (uint256 i = 0; i < n; i++) s += q.redeemRequests(_a(i));
  }

  // P1: totalPendingRequest == sum(redeemRequests) after any mix of request / redeem / cancel
  function testFuzz_prop_P1_totalPendingEqualsSum(uint8 nRaw, uint256 seed) public {
    uint256 n = bound(nRaw, 1, 6);
    uint256[] memory sh = new uint256[](n);
    for (uint256 i = 0; i < n; i++) {
      sh[i] = fund(_a(i), _amt(seed, i));
      request(_a(i), sh[i]);
      assertEq(q.pendingTotal(), _sumPending(n));
    }
    roll(EPOCH);
    for (uint256 i = 0; i < n; i++) {
      address a = _a(i);
      if (uint256(keccak256(abi.encode(seed, i, "x"))) % 3 == 0) {
        vm.prank(a);
        q.cancelRedeem(a, a);
      } else if (uint256(keccak256(abi.encode(seed, i, "x"))) % 3 == 1) {
        uint256 part = sh[i] / 2 == 0 ? sh[i] : sh[i] / 2;
        vm.prank(a);
        q.redeem(part, sink, a);
      }
      assertEq(q.pendingTotal(), _sumPending(n));
    }
  }

  // P2: queue share balance covers every actor's (in - redeemed - returned)
  function testFuzz_prop_P2_shareSolvency(uint8 nRaw, uint256 seed) public {
    uint256 n = bound(nRaw, 1, 6);
    uint256[] memory sh = new uint256[](n);
    uint256 owed;
    for (uint256 i = 0; i < n; i++) {
      sh[i] = fund(_a(i), _amt(seed, i));
      request(_a(i), sh[i]);
      owed += sh[i];
    }
    assertGe(token().balanceOf(address(q)), owed);
    roll(EPOCH);
    for (uint256 i = 0; i < n; i++) {
      address a = _a(i);
      if (i % 2 == 0) {
        vm.prank(a);
        q.redeem(sh[i], sink, a);
        owed -= sh[i];
      } else {
        uint256 bal = token().balanceOf(a);
        vm.prank(a);
        q.cancelRedeem(a, a);
        owed -= (token().balanceOf(a) - bal);
      }
      assertGe(token().balanceOf(address(q)), owed);
    }
  }

  // P3: nobody gets more ETH than previewRedeem of own shares (+1 wei); nobody touches another actor's shares
  function testFuzz_prop_P3_noOverpayNoCrossUse(uint256 sA, uint256 sB, uint256 extra) public {
    sA = bound(sA, 1e9, 50 ether);
    sB = bound(sB, 1e9, 50 ether);
    extra = bound(extra, 1, 50 ether);
    uint256 shA = fund(alice, sA);
    uint256 shB = fund(bob, sB);
    uint256 prevA = preview(shA);
    request(alice, shA);
    request(bob, shB);
    roll(EPOCH);

    // alice cannot redeem more than she put in, even though the queue holds bob's shares
    vm.prank(alice);
    vm.expectRevert(Errors.InvalidAmount.selector);
    q.redeem(shA + extra, alice, alice);

    // carol (no request) can neither redeem nor cancel
    vm.prank(carol);
    vm.expectRevert(Errors.InvalidAmount.selector);
    q.redeem(1, carol, carol);
    vm.prank(carol);
    vm.expectRevert(Errors.InvalidAmount.selector);
    q.cancelRedeem(carol, carol);

    uint256 ethBefore = sink.balance;
    vm.prank(alice);
    q.redeem(shA, sink, alice);
    assertLe(sink.balance - ethBefore, prevA + 1);

    // alice has nothing left: second redeem / cancel must revert and not touch bob's shares
    vm.prank(alice);
    vm.expectRevert(Errors.InvalidAmount.selector);
    q.redeem(1, sink, alice);
    vm.prank(alice);
    vm.expectRevert(Errors.InvalidAmount.selector);
    q.cancelRedeem(alice, alice);

    // bob exits in full
    uint256 bBefore = token().balanceOf(bob);
    vm.prank(bob);
    q.cancelRedeem(bob, bob);
    assertApproxEqAbs(token().balanceOf(bob) - bBefore, shB, 1);
  }

  // P4: redeem / cancel revert until epochLength blocks after the actor's last request
  function testFuzz_prop_P4_epochEnforced(uint256 amt, uint256 gap) public {
    amt = bound(amt, 1e9, 50 ether);
    gap = bound(gap, 0, EPOCH - 1);
    uint256 sh = fund(alice, amt);
    request(alice, sh);
    roll(gap);
    vm.prank(alice);
    vm.expectRevert(Errors.TooEarly.selector);
    q.redeem(sh, alice, alice);
    vm.prank(alice);
    vm.expectRevert(Errors.TooEarly.selector);
    q.cancelRedeem(alice, alice);

    // a second request resets the clock even though the first would be old enough
    roll(EPOCH - gap);
    uint256 sh2 = fund(alice, amt);
    request(alice, sh2);
    roll(EPOCH - 1);
    vm.prank(alice);
    vm.expectRevert(Errors.TooEarly.selector);
    q.redeem(sh, alice, alice);
    vm.prank(alice);
    vm.expectRevert(Errors.TooEarly.selector);
    q.cancelRedeem(alice, alice);

    roll(1); // exactly epochLength after last request
    vm.prank(alice);
    q.redeem(sh, sink, alice);
  }

  // P5: constant rate, every requester can exit 100% (redeem or cancel)
  function testFuzz_prop_P5_livenessConstantRate(uint8 nRaw, uint256 seed) public {
    uint256 n = bound(nRaw, 1, 8);
    uint256[] memory sh = new uint256[](n);
    uint256 totalIn;
    for (uint256 i = 0; i < n; i++) {
      sh[i] = fund(_a(i), _amt(seed, i));
      request(_a(i), sh[i]);
      totalIn += sh[i];
    }
    roll(EPOCH + (uint256(keccak256(abi.encode(seed))) % 20));
    uint256 redeemedShares;
    for (uint256 i = 0; i < n; i++) {
      address a = _a(i);
      if (uint256(keccak256(abi.encode(seed, i, "mode"))) % 2 == 0) {
        uint256 eth = sink.balance;
        vm.prank(a);
        q.redeem(sh[i], sink, a);
        assertApproxEqAbs(sink.balance - eth, preview(sh[i]), 1);
        redeemedShares += sh[i];
      } else {
        uint256 b = token().balanceOf(a);
        vm.prank(a);
        q.cancelRedeem(a, a);
        assertApproxEqAbs(token().balanceOf(a) - b, sh[i], 1);
      }
      assertEq(q.redeemRequests(a), 0);
    }
    assertEq(q.pendingTotal(), 0);
    // ERC4626 mode burns redeemed shares; fixed-price mode keeps them (they are the payment for the ETH)
    uint256 held = token().balanceOf(address(q));
    uint256 expectedHeld = fixedMode ? redeemedShares : 0;
    assertGe(held, expectedHeld);
    assertLe(held - expectedHeld, n); // at most 1 wei dust per actor
  }

  // P6: access control and operators
  function testFuzz_prop_P6_access(uint256 amt) public {
    amt = bound(amt, 1e9, 50 ether);
    uint256 sh = fund(alice, amt);
    // stranger cannot pull alice's shares
    vm.prank(bob);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.requestRedeem(sh, bob, alice);
    vm.prank(bob);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.requestRedeem(sh, alice, alice);

    request(alice, sh);
    roll(EPOCH);
    vm.prank(bob);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.redeem(sh, bob, alice);
    vm.prank(bob);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.cancelRedeem(bob, alice);

    // operator approval is per-owner and revocable
    vm.prank(alice);
    q.setOperator(op, true);
    vm.prank(op);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.redeem(sh, op, bob); // not bob's operator
    vm.prank(alice);
    q.setOperator(op, false);
    vm.prank(op);
    vm.expectRevert(Errors.PermissionDenied.selector);
    q.cancelRedeem(op, alice);

    vm.prank(alice);
    q.setOperator(op, true);
    vm.prank(op);
    q.redeem(sh, sink, alice);
    assertEq(q.redeemRequests(alice), 0);

    // operator can also request from owner's balance
    uint256 sh2 = fund(alice, amt);
    vm.prank(op);
    q.requestRedeem(sh2, alice, alice);
    assertGt(q.redeemRequests(alice), 0);
    roll(EPOCH);
    vm.prank(op);
    q.cancelRedeem(alice, alice);
    assertEq(q.redeemRequests(alice), 0);
  }

  // P7: ids 1,2,3 gate exactly requestRedeem, redeem, cancelRedeem; only GOV toggles
  function testFuzz_prop_P7_granularPause(uint8 idRaw) public {
    uint16 id = uint16(bound(idRaw, 1, 3));
    uint256 sh = fund(alice, 5 ether);
    uint256 sh2 = fund(bob, 5 ether);
    uint256 sh3 = fund(carol, 5 ether);
    request(alice, sh);
    request(carol, sh3);
    roll(EPOCH);

    bytes memory notGov = bytes(
      string.concat(
        "AccessControl: account ",
        Strings.toHexString(bob),
        " is missing role ",
        Strings.toHexString(uint256(q.GOV()), 32)
      )
    );
    vm.prank(bob);
    vm.expectRevert(notGov);
    q.togglePause(id);
    q.togglePause(id); // test contract is GOV
    assertTrue(q.paused(id));

    bytes4 isPaused = GranularPause.IsPaused.selector;
    // function 1: requestRedeem
    vm.prank(bob);
    if (id == 1) {
      vm.expectRevert(isPaused);
      q.requestRedeem(sh2, bob, bob);
    } else {
      q.requestRedeem(sh2, bob, bob);
    }
    // function 2: redeem
    vm.prank(alice);
    if (id == 2) {
      vm.expectRevert(isPaused);
      q.redeem(sh, sink, alice);
    } else {
      q.redeem(sh, sink, alice);
    }
    // function 3: cancelRedeem
    vm.prank(carol);
    if (id == 3) {
      vm.expectRevert(isPaused);
      q.cancelRedeem(carol, carol);
    } else {
      q.cancelRedeem(carol, carol);
    }

    q.togglePause(id);
    assertFalse(q.paused(id));
  }
}

contract WithdrawalQueueERC4626Test is WQProps {
  function setUp() public {
    _deployERC4626();
  }

  function test_requestMovesAndRecordsShares() public {
    uint256 sh = fund(alice, 10 ether);
    request(alice, sh);
    assertEq(token().balanceOf(address(q)), sh);
    assertEq(q.redeemRequests(alice), sh);
    assertEq(q.pendingTotal(), sh);
    assertEq(q.pendingRedeemRequest(alice), 10 ether);
  }

  function test_redeemPaysEthAndBurnsShares() public {
    uint256 sh = fund(alice, 10 ether);
    request(alice, sh);
    roll(EPOCH);
    vm.prank(alice);
    q.redeem(sh, sink, alice);
    assertEq(sink.balance, 10 ether);
    assertEq(token().balanceOf(address(q)), 0);
  }
}

contract WithdrawalQueueFixedTest is WQProps {
  function setUp() public {
    _deployFixed(1.25e18);
  }

  function test_fixedPricePaysFromQueueBalance() public {
    uint256 sh = fund(alice, 8 ether);
    request(alice, sh);
    assertEq(q.redeemRequests(alice), sh); // requests are held in shares
    assertEq(q.pendingRedeemRequest(alice), 10 ether); // and reported in assets
    roll(EPOCH);
    vm.prank(alice);
    q.redeem(sh, sink, alice);
    assertEq(sink.balance, 10 ether);
    assertEq(address(q).balance, 10_000 ether - 10 ether);
  }
}
