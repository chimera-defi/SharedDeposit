// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {QueueBase, QueueHarness} from "../QueueBase.sol";

/// @dev Bounded random actions with ghost variables. Receivers are per-actor sinks so ETH received is measurable.
contract QueueHandler is Test {
  QueueBase public env;
  address[] public actors;
  mapping(address => address) public sink;

  mapping(address => uint256) public sharesIn; // shares moved into the queue by requestRedeem
  mapping(address => uint256) public sharesRedeemed; // shares passed to successful redeem()
  mapping(address => uint256) public sharesReturned; // shares received back from cancelRedeem
  mapping(address => uint256) public assetsAtRedeem; // previewRedeem(shares) just before each successful redeem
  mapping(address => uint256) public ops;
  mapping(address => uint256) public lastRequestBlock;
  bool public epochViolation;
  uint256 public okRequests;
  uint256 public okRedeems;
  uint256 public okCancels;
  uint256 public okAccrues;

  constructor(QueueBase _env, uint256 n) {
    env = _env;
    for (uint256 i = 0; i < n; i++) {
      address a = address(uint160(0xA000 + i));
      actors.push(a);
      sink[a] = address(uint160(0xB000 + i));
    }
  }

  function actorsLength() external view returns (uint256) {
    return actors.length;
  }

  function _actor(uint256 seed) internal view returns (address) {
    return actors[seed % actors.length];
  }

  function request(uint256 seed, uint256 amt) external {
    address a = _actor(seed);
    amt = bound(amt, 1e9, 100 ether);
    uint256 shares = env.fund(a, amt);
    if (shares == 0) return;
    QueueHarness q = env.queue(); // resolve before prank: prank applies to the next external call only
    vm.prank(a);
    try q.requestRedeem(shares, a, a) {
      sharesIn[a] += shares;
      ops[a]++;
      lastRequestBlock[a] = block.number;
      okRequests++;
    } catch {}
  }

  function redeem(uint256 seed, uint256 amt) external {
    address a = _actor(seed);
    uint256 pending = env.queue().redeemRequests(a);
    if (pending == 0) return;
    // shares to redeem: arbitrary, may exceed what is claimable
    uint256 shares = bound(amt, 1, sharesIn[a] - sharesRedeemed[a] - sharesReturned[a] + 1);
    QueueHarness q = env.queue();
    address to = sink[a];
    uint256 expected = _preview(shares);
    vm.prank(a);
    try q.redeem(shares, to, a) {
      sharesRedeemed[a] += shares;
      assetsAtRedeem[a] += expected;
      okRedeems++;
      ops[a]++;
      if (block.number < lastRequestBlock[a] + env.queue().epochLength()) epochViolation = true;
    } catch {}
  }

  function cancel(uint256 seed) external {
    address a = _actor(seed);
    uint256 b = env.token().balanceOf(a);
    QueueHarness q = env.queue();
    vm.prank(a);
    try q.cancelRedeem(a, a) {
      sharesReturned[a] += env.token().balanceOf(a) - b;
      okCancels++;
      ops[a]++;
      if (block.number < lastRequestBlock[a] + env.queue().epochLength()) epochViolation = true;
    } catch {}
  }

  function roll(uint256 n) external {
    vm.roll(block.number + bound(n, 1, 25));
  }

  function accrue(uint256 amt) external {
    if (env.fixedModeFlag()) return;
    uint256 ta = env.wsgTotalAssets();
    if (ta == 0) return;
    env.accrue(bound(amt, 1, ta / 10 + 1));
    okAccrues++;
  }

  function _preview(uint256 shares) internal view returns (uint256) {
    return env.preview(shares);
  }
}
