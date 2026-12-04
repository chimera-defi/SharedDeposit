// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {QueueBase} from "./QueueBase.sol";
import {QueueHandler} from "./handlers/QueueHandler.sol";

/// @dev Handler-driven invariants. Handler actions: request, redeem (arbitrary share amount), cancel, roll blocks,
/// accrue rewards (ERC4626 mode only).
abstract contract QueueInvariants is StdInvariant, QueueBase {
  QueueHandler internal h;

  function _initHandler() internal {
    h = new QueueHandler(this, 4);
    targetContract(address(h));
  }

  // P1: totalPendingRequest == sum(redeemRequests)
  function invariant_P1_totalPendingEqualsSum() public view {
    uint256 s;
    for (uint256 i = 0; i < h.actorsLength(); i++) s += q.redeemRequests(h.actors(i));
    assertEq(q.pendingTotal(), s);
  }

  // P2: queue holds at least the shares every actor has put in and not taken out
  function invariant_P2_shareSolvency() public view {
    uint256 owed;
    for (uint256 i = 0; i < h.actorsLength(); i++) {
      address a = h.actors(i);
      owed += h.sharesIn(a) - h.sharesRedeemed(a) - h.sharesReturned(a);
    }
    assertGe(token().balanceOf(address(q)), owed);
  }

  // P3: nobody receives more ETH than previewRedeem of the redeemed shares at redeem time (+1 wei per op),
  // nor more shares back than they put in
  function invariant_P3_noOverpayNoCrossUse() public view {
    for (uint256 i = 0; i < h.actorsLength(); i++) {
      address a = h.actors(i);
      assertLe(h.sink(a).balance, h.assetsAtRedeem(a) + h.ops(a), "ETH over share value");
      assertLe(h.sharesRedeemed(a) + h.sharesReturned(a), h.sharesIn(a), "used another actor's shares");
    }
  }

  // P4: no successful redeem or cancel happened inside the epoch of the actor's last request
  function invariant_P4_epochRespected() public view {
    assertFalse(h.epochViolation());
  }
}

/// @dev Guards against a vacuous handler: each action must be able to succeed (a prank consumed by a nested
/// external call once made every handler action revert silently).
abstract contract HandlerSanity is QueueBase {
  function _sanity() internal {
    QueueHandler hs = new QueueHandler(this, 2);
    hs.request(0, 5 ether);
    hs.request(1, 5 ether);
    hs.roll(25);
    hs.redeem(0, 1);
    hs.cancel(1);
    assertEq(hs.okRequests(), 2, "request");
    assertEq(hs.okRedeems(), 1, "redeem");
    assertEq(hs.okCancels(), 1, "cancel");
  }
}

contract HandlerSanityERC4626 is HandlerSanity {
  function setUp() public {
    _deployERC4626();
  }

  function test_handlerActionsSucceed() public {
    _sanity();
  }
}

contract HandlerSanityFixed is HandlerSanity {
  function setUp() public {
    _deployFixed(1.25e18);
  }

  function test_handlerActionsSucceed() public {
    _sanity();
  }
}

contract WithdrawalQueueInvariantERC4626 is QueueInvariants {
  function setUp() public {
    _deployERC4626();
    _initHandler();
  }
}

contract WithdrawalQueueInvariantFixed is QueueInvariants {
  function setUp() public {
    _deployFixed(1.25e18);
    _initHandler();
  }
}
