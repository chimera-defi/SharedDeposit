// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Stack} from "./utils/Stack.sol";
import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {SgETH} from "../../contracts/v2/core/SgETH.sol";
import {WSGETH} from "../../contracts/v2/core/WSGEth.sol";
import {SharedDepositMinterV2} from "../../contracts/v2/core/SharedDepositMinterV2.sol";

contract ConservationHandler is Test {
  SgETH public token;
  WSGETH public vault;
  SharedDepositMinterV2 public minter;
  address[4] public actors;
  uint256 public deposited;
  uint256 public paid;
  uint256 public successes;

  constructor(SgETH t, WSGETH v, SharedDepositMinterV2 m) {
    token = t;
    vault = v;
    minter = m;
    for (uint256 i; i < 4; ++i) {
      actors[i] = address(uint160(0x1000 + i));
      vm.deal(actors[i], 10000 ether);
      vm.prank(actors[i]);
      v.approve(address(m), type(uint256).max);
    }
  }

  function _amount(uint256 a) internal view returns (uint256) {
    return bound(a, 0, _min(50 ether, 1000 ether - (deposited - paid)));
  }

  function _min(uint256 a, uint256 b) internal pure returns (uint256) {
    return a < b ? a : b;
  }

  function deposit(uint256 who, uint256 a) external {
    address actor = actors[who % 4];
    SharedDepositMinterV2 m = minter;
    a = _amount(a);
    vm.prank(actor);
    m.deposit{value: a}();
    deposited += a;
    ++successes;
    check();
  }

  function depositFor(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    SharedDepositMinterV2 m = minter;
    a = _amount(a);
    vm.prank(actor);
    m.depositFor{value: a}(dest);
    deposited += a;
    ++successes;
    check();
  }

  function stake(uint256 who, uint256 a) external {
    address actor = actors[who % 4];
    SharedDepositMinterV2 m = minter;
    a = _amount(a);
    if (a == 0) {
      vm.expectRevert(bytes("ZERO_SHARES"));
      vm.prank(actor);
      m.depositAndStake{value: 0}();
      check();
      return;
    }
    vm.prank(actor);
    m.depositAndStake{value: a}();
    deposited += a;
    ++successes;
    check();
  }

  function stakeFor(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    SharedDepositMinterV2 m = minter;
    a = _amount(a);
    if (a == 0) {
      vm.expectRevert(bytes("ZERO_SHARES"));
      vm.prank(actor);
      m.depositAndStakeFor{value: 0}(dest);
      check();
      return;
    }
    vm.prank(actor);
    m.depositAndStakeFor{value: a}(dest);
    deposited += a;
    ++successes;
    check();
  }

  function transferToken(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    SgETH t = token;
    a = bound(a, 0, t.balanceOf(actor));
    vm.prank(actor);
    t.transfer(dest, a);
    ++successes;
    check();
  }

  function transferShares(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    WSGETH v = vault;
    a = bound(a, 0, v.balanceOf(actor));
    vm.prank(actor);
    v.transfer(dest, a);
    ++successes;
    check();
  }

  function withdraw(uint256 who, uint256 a) external {
    address actor = actors[who % 4];
    SgETH t = token;
    SharedDepositMinterV2 m = minter;
    a = bound(a, 0, t.balanceOf(actor));
    vm.prank(actor);
    m.withdraw(a);
    paid += a;
    ++successes;
    check();
  }

  function withdrawTo(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    SgETH t = token;
    SharedDepositMinterV2 m = minter;
    a = bound(a, 0, t.balanceOf(actor));
    vm.prank(actor);
    m.withdrawTo(a, dest);
    paid += a;
    ++successes;
    check();
  }

  function unstake(uint256 who, uint256 to, uint256 a) external {
    address actor = actors[who % 4];
    address dest = actors[to % 4];
    WSGETH v = vault;
    SharedDepositMinterV2 m = minter;
    a = bound(a, 0, v.balanceOf(actor));
    if (a == 0) {
      vm.expectRevert(bytes("ZERO_ASSETS"));
      vm.prank(actor);
      m.unstakeAndWithdraw(0, dest);
      check();
      return;
    }
    vm.prank(actor);
    m.unstakeAndWithdraw(a, dest);
    paid += a;
    ++successes;
    check();
  }

  function check() public view {
    uint256 supply = token.totalSupply();
    assertEq(supply, minter.curValidatorShares());
    assertEq(supply, address(minter).balance);
    assertEq(supply, deposited - paid);
    assertEq(minter.adminFeeTotal(), 0);
    assertEq(vault.totalAssets(), vault.totalSupply());
    assertEq(vault.totalAssets(), token.balanceOf(address(vault)));
    uint256 tokens = token.balanceOf(address(vault));
    uint256 shares;
    for (uint256 i; i < 4; ++i) {
      tokens += token.balanceOf(actors[i]);
      shares += vault.balanceOf(actors[i]);
    }
    assertEq(tokens, supply);
    assertEq(shares, vault.totalSupply());
  }
}

/// forge-config: default.invariant.fail-on-revert = true
contract StackConservationInvariant is Stack {
  ConservationHandler internal handler;

  function setUp() public {
    _deployStack(address(0), 1000);
    handler = new ConservationHandler(sgETH, wsg, minter);
    bytes4[] memory selectors = new bytes4[](9);
    selectors[0] = handler.deposit.selector;
    selectors[1] = handler.depositFor.selector;
    selectors[2] = handler.stake.selector;
    selectors[3] = handler.stakeFor.selector;
    selectors[4] = handler.transferToken.selector;
    selectors[5] = handler.transferShares.selector;
    selectors[6] = handler.withdraw.selector;
    selectors[7] = handler.withdrawTo.selector;
    selectors[8] = handler.unstake.selector;
    targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    targetContract(address(handler));
  }

  function invariant_StackConservation() public view {
    handler.check();
  }

  function test_NonVacuity() public {
    handler.deposit(0, 10 ether);
    handler.stake(1, 5 ether);
    handler.withdraw(0, 4 ether);
    handler.unstake(1, 2, 2 ether);
    assertEq(handler.successes(), 4);
    assertEq(handler.deposited(), 15 ether);
    assertEq(handler.paid(), 6 ether);
    handler.check();
  }
}
