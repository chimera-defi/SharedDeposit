// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack, MockERC20} from "./utils/Stack.sol";
import {Withdrawals} from "../../contracts/v2/core/Withdrawals.sol";
import {RedemptionsBase} from "../../contracts/v2/lib/RedemptionsBase.sol";

/// wsgETH reward unlock curve, deposit/redeem round trips down to 0 and 1 wei, and Withdrawals redemption accounting
contract RewardCurveRedemptionsTest is Stack {
  function testFuzz_RewardCurveAndDustRoundTrip(uint256 rewardSeed, uint256 amountSeed, uint256 timeSeed) public {
    _deployStack(address(0), 1000);
    address alice = makeAddr("alice");
    address donor = makeAddr("donor");
    address bob = makeAddr("bob");
    uint256 r = bound(rewardSeed, 0, 100 ether);
    uint256 a = bound(amountSeed, 0, 100 ether);
    vm.deal(alice, 100 ether);
    vm.prank(alice);
    minter.depositAndStake{value: 100 ether}();
    vm.deal(donor, r);
    vm.prank(donor);
    minter.depositFor{value: r}(address(wsg));
    vm.warp(wsg.rewardsCycleEnd());
    wsg.syncRewards();
    uint256 t0 = wsg.lastSync();
    uint256 end = wsg.rewardsCycleEnd();
    uint256 supply = wsg.totalSupply();
    uint256[4] memory times = [t0, bound(timeSeed, t0, end - 1), end - 1, end];
    uint256 prev;
    for (uint256 i; i < 4; ++i) {
      vm.warp(times[i]);
      assertEq(wsg.totalAssets(), 100 ether + (r * (times[i] - t0)) / (end - t0));
      uint256 price = wsg.pricePerShare();
      assertGe(price, prev);
      prev = price;
      assertEq(wsg.totalSupply(), supply);
      assertLe(wsg.totalAssets(), sgETH.balanceOf(address(wsg)));
    }
    uint256 assets = wsg.totalAssets();
    wsg.syncRewards();
    assertEq(wsg.totalAssets(), assets);
    assertEq(wsg.pricePerShare(), prev);
    _roundTrip(bob, a);
  }

  function _roundTrip(address bob, uint256 a) internal {
    vm.deal(bob, a);
    vm.prank(bob);
    minter.depositFor{value: a}(bob);
    vm.prank(bob);
    sgETH.approve(address(wsg), type(uint256).max);
    uint256 preview = wsg.previewDeposit(a);
    uint256 assets = wsg.totalAssets();
    uint256 supply = wsg.totalSupply();
    uint256 backing = sgETH.balanceOf(address(wsg));
    if (preview == 0) {
      vm.expectRevert(bytes("ZERO_SHARES"));
      vm.prank(bob);
      wsg.deposit(a, bob);
      assertEq(sgETH.balanceOf(bob), a);
      assertEq(wsg.balanceOf(bob), 0);
      assertEq(wsg.totalAssets(), assets);
      assertEq(wsg.totalSupply(), supply);
      assertEq(sgETH.balanceOf(address(wsg)), backing);
    } else {
      vm.prank(bob);
      uint256 shares = wsg.deposit(a, bob);
      assertEq(shares, preview);
      uint256 expected = wsg.previewRedeem(shares);
      vm.prank(bob);
      uint256 returned = wsg.redeem(shares, bob, bob);
      assertEq(returned, expected);
      assertLe(returned, a);
    }
  }

  function test_DustZeroAndOne() public {
    _deployStack(address(0), 1000);
    address alice = makeAddr("alice");
    vm.deal(alice, 100 ether);
    vm.prank(alice);
    minter.depositAndStake{value: 100 ether}();
    _roundTrip(makeAddr("zero"), 0);
    _roundTrip(makeAddr("one"), 1);
  }

  function testFuzz_RedemptionAccountingAndRollback(uint256 priceSeed, uint256[6] memory seeds) public {
    uint256 p = bound(priceSeed, 1, 2e18);
    MockERC20 token = new MockERC20("underlying");
    Withdrawals w = new Withdrawals(address(token), p);
    address[3] memory users = [makeAddr("u1"), makeAddr("u2"), makeAddr("u3")];
    uint256[3] memory amounts;
    uint256[3] memory payouts;
    uint256 total;
    uint256 funding;
    for (uint256 i; i < 3; ++i) {
      uint256 x = bound(seeds[2 * i], 0, 1e24);
      uint256 y = bound(seeds[2 * i + 1], 0, 1e24);
      amounts[i] = x + y;
      payouts[i] = (amounts[i] * p) / 1e18;
      total += amounts[i];
      funding += payouts[i];
      token.mint(users[i], amounts[i]);
      vm.startPrank(users[i]);
      token.approve(address(w), type(uint256).max);
      w.deposit(x);
      w.deposit(y);
      vm.stopPrank();
      assertEq(w.userEntries(users[i]), amounts[i]);
    }
    assertEq(token.balanceOf(address(w)), total);
    for (uint256 i; i < 3; ++i)
      if (payouts[i] > 0) {
        vm.deal(address(w), payouts[i] - 1);
        uint256 beforeBalance = users[i].balance;
        vm.expectRevert(RedemptionsBase.ContractBalanceTooLow.selector);
        vm.prank(users[i]);
        w.redeem();
        assertEq(w.userEntries(users[i]), amounts[i]);
        assertEq(w.totalOut(), 0);
        assertEq(address(w).balance, payouts[i] - 1);
        assertEq(users[i].balance, beforeBalance);
        assertEq(token.balanceOf(address(w)), total);
        assertEq(token.balanceOf(users[i]), 0);
      }
    vm.deal(address(w), funding);
    uint256 out;
    for (uint256 i; i < 3; ++i) {
      uint256 beforeBalance = users[i].balance;
      if (payouts[i] == 0) {
        vm.expectRevert(RedemptionsBase.UserAmountIsZero.selector);
        vm.prank(users[i]);
        w.redeem();
        assertEq(w.userEntries(users[i]), amounts[i]);
      } else {
        vm.prank(users[i]);
        w.redeem();
        out += payouts[i];
        assertEq(users[i].balance, beforeBalance + payouts[i]);
        assertEq(w.userEntries(users[i]), 0);
        vm.expectRevert(RedemptionsBase.UserAmountIsZero.selector);
        vm.prank(users[i]);
        w.redeem();
      }
      assertEq(w.totalOut(), out);
      assertEq(address(w).balance + w.totalOut(), funding);
      assertEq(token.balanceOf(address(w)), total);
    }
  }
}
