// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack} from "./utils/Stack.sol";
import {RewardsReceiver} from "../../contracts/v2/core/RewardsReceiver.sol";
import {Withdrawals} from "../../contracts/v2/core/Withdrawals.sol";
import {MockERC20} from "./utils/Stack.sol";

contract RewardsReceiverTest is Stack {
  RewardsReceiver rr;
  Withdrawals wd;
  address splitter = makeAddr("splitter");
  address caller = makeAddr("caller");

  function setUp() public {
    _deployStack(address(0), 10);
    wd = new Withdrawals(address(new MockERC20("v")), 1e18);
    address[] memory a = new address[](4);
    a[0] = address(sgETH);
    a[1] = address(wsg);
    a[2] = splitter;
    a[3] = address(minter);
    rr = new RewardsReceiver(address(wd), a);
    vm.deal(caller, 1_000_000 ether);
  }

  function test_prop_depositsStateSplits40_60AndLeavesNoEth(uint256 amt, uint256 preload) public {
    amt = bound(amt, 1, 150 ether);
    preload = bound(preload, 0, 100 ether);
    vm.deal(address(rr), preload);
    uint256 vaultBefore = sgETH.balanceOf(address(wsg));
    vm.prank(caller);
    rr.work{value: amt}();
    uint256 total = amt + preload;
    uint256 part1 = (total * 40) / 100;
    assertEq(sgETH.balanceOf(splitter), part1);
    assertEq(sgETH.balanceOf(address(wsg)) - vaultBefore, total - part1);
    assertEq(address(rr).balance, 0);
    assertEq(sgETH.balanceOf(address(rr)), 0);
    assertEq(sgETH.totalSupply(), total);
  }

  function test_prop_withdrawalsStateForwardsAllEth(uint256 amt, uint256 preload) public {
    amt = bound(amt, 0, 1e24);
    preload = bound(preload, 0, 1e24);
    rr.flipState();
    vm.deal(address(rr), preload);
    vm.prank(caller);
    rr.work{value: amt}();
    assertEq(address(rr).balance, 0);
    assertEq(address(wd).balance, amt + preload);
    assertEq(sgETH.totalSupply(), 0);
  }

  function test_prop_onlyOwnerFlipsState(address who) public {
    vm.assume(who != address(this));
    vm.prank(who);
    vm.expectRevert(bytes("Ownable: caller is not the owner"));
    rr.flipState();
    assertEq(uint256(rr.state()), 0);
    rr.flipState();
    assertEq(uint256(rr.state()), 1);
    rr.flipState();
    assertEq(uint256(rr.state()), 0);
  }

  function test_prop_onlyOwnerSetsFeeSplitter(address who) public {
    vm.assume(who != address(this));
    vm.prank(who);
    vm.expectRevert(bytes("Ownable: caller is not the owner"));
    rr.setDAOFeeSplitter(who);
  }
}
