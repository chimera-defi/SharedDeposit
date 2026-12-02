// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Stack, MockERC20} from "./utils/Stack.sol";
import {IFeeCalc} from "../../contracts/v2/interfaces/IFeeCalc.sol";
import {SharedDepositMinterV2} from "../../contracts/v2/core/SharedDepositMinterV2.sol";
import {RewardsReceiver} from "../../contracts/v2/core/RewardsReceiver.sol";
import {Withdrawals} from "../../contracts/v2/core/Withdrawals.sol";

contract MockFeeCalc is IFeeCalc {
  uint256 public immutable bps;

  constructor(uint256 _bps) {
    bps = _bps;
  }

  function processDeposit(uint256 amt, address) external view returns (uint256 net, uint256 fee) {
    fee = (amt * bps) / 10_000;
    net = amt - fee;
  }

  function processWithdraw(uint256 amt, address) external pure returns (uint256, uint256) {
    return (amt, 0);
  }
}

contract MockDepositContract {
  function deposit(bytes calldata, bytes calldata, bytes calldata, bytes32) external payable {}
}

contract PauseRolesRewardsReceiverTest is Stack {
  RewardsReceiver internal rr;
  Withdrawals internal wd;

  address internal splitter = makeAddr("splitter");
  address internal user = makeAddr("user");
  address internal dest = makeAddr("dest");
  address internal caller = makeAddr("caller");

  function setUp() public {
    _deployStack(address(0), 10);
    vm.etch(depositContract, address(new MockDepositContract()).code);

    wd = new Withdrawals(address(new MockERC20("v")), 1e18);
    address[] memory a = new address[](4);
    a[0] = address(sgETH);
    a[1] = address(wsg);
    a[2] = splitter;
    a[3] = address(minter);
    rr = new RewardsReceiver(address(wd), a);
  }

  function _missing(address who, bytes32 role) internal pure returns (bytes memory) {
    return
      bytes(
        string.concat(
          "AccessControl: account ",
          Strings.toHexString(who),
          " is missing role ",
          Strings.toHexString(uint256(role), 32)
        )
      );
  }

  function _assertUserRoutesBlockedAtomically(uint256 amt, uint256 wAmt) internal {
    uint256 userEthBefore = user.balance;
    uint256 userSgBefore = sgETH.balanceOf(user);
    uint256 userWsgBefore = wsg.balanceOf(user);
    uint256 destEthBefore = dest.balance;
    uint256 destSgBefore = sgETH.balanceOf(dest);
    uint256 destWsgBefore = wsg.balanceOf(dest);
    uint256 minterEthBefore = address(minter).balance;
    uint256 curSharesBefore = minter.curValidatorShares();
    uint256 feeTotalBefore = minter.adminFeeTotal();
    uint256 supplyBefore = sgETH.totalSupply();

    bytes memory pausedErr = bytes("Pausable: paused");

    vm.startPrank(user);
    vm.expectRevert(pausedErr);
    minter.deposit{value: amt}();

    vm.expectRevert(pausedErr);
    minter.depositFor{value: amt}(dest);

    vm.expectRevert(pausedErr);
    minter.depositAndStake{value: amt}();

    vm.expectRevert(pausedErr);
    minter.depositAndStakeFor{value: amt}(dest);

    vm.expectRevert(pausedErr);
    minter.withdraw(wAmt);

    vm.expectRevert(pausedErr);
    minter.withdrawTo(wAmt, dest);

    vm.expectRevert(pausedErr);
    minter.unstakeAndWithdraw(wAmt, dest);
    vm.stopPrank();

    assertEq(user.balance, userEthBefore);
    assertEq(sgETH.balanceOf(user), userSgBefore);
    assertEq(wsg.balanceOf(user), userWsgBefore);
    assertEq(dest.balance, destEthBefore);
    assertEq(sgETH.balanceOf(dest), destSgBefore);
    assertEq(wsg.balanceOf(dest), destWsgBefore);
    assertEq(address(minter).balance, minterEthBefore);
    assertEq(minter.curValidatorShares(), curSharesBefore);
    assertEq(minter.adminFeeTotal(), feeTotalBefore);
    assertEq(sgETH.totalSupply(), supplyBefore);
  }

  function test_PauseAndMissingRoleMatrix(address stranger, uint256 amt) public {
    vm.assume(stranger != address(this) && stranger != gov);
    amt = bound(amt, 1 ether, 10 ether);
    uint256 wAmt = 0.2 ether;

    // Authorized GOV configures feeCalc and user funds all positions (including >32 ETH for validator batch).
    MockFeeCalc fc = new MockFeeCalc(100);
    vm.prank(gov);
    minter.setFeeCalc(address(fc));

    vm.deal(user, 3 * amt + 34 ether);
    vm.startPrank(user);
    minter.deposit{value: amt}();
    minter.depositAndStake{value: amt}();
    minter.depositFor{value: 34 ether}(dest);
    wsg.approve(address(minter), type(uint256).max);
    vm.stopPrank();

    uint256 expectedFee = 2 * ((amt * 100) / 10_000) + ((34 ether * 100) / 10_000);
    assertEq(minter.adminFeeTotal(), expectedFee);
    assertGt(sgETH.balanceOf(user), wAmt);
    assertGt(wsg.balanceOf(user), wAmt);

    // Non-GOV callers cannot toggle pause.
    bytes32 govRole = minter.GOV();
    bytes32 norRole = minter.NOR();

    vm.prank(stranger);
    vm.expectRevert(_missing(stranger, govRole));
    minter.togglePause();

    vm.expectRevert(_missing(address(this), govRole));
    minter.togglePause();
    assertFalse(minter.paused());

    // Pause blocks all seven user routes atomically.
    vm.prank(gov);
    minter.togglePause();
    assertTrue(minter.paused());

    _assertUserRoutesBlockedAtomically(amt, wAmt);

    // Unpause restores user withdrawal routes.
    vm.prank(gov);
    minter.togglePause();
    assertFalse(minter.paused());

    uint256 destEthBefore = dest.balance;
    vm.startPrank(user);
    minter.withdrawTo(wAmt, dest);
    minter.unstakeAndWithdraw(wAmt, dest);
    vm.stopPrank();
    assertEq(dest.balance, destEthBefore + 2 * wAmt);

    // Unauthorized setFeeCalc & withdrawAdminFee revert (stranger and NOR).
    vm.prank(stranger);
    vm.expectRevert(_missing(stranger, govRole));
    minter.setFeeCalc(address(0));

    vm.expectRevert(_missing(address(this), govRole));
    minter.setFeeCalc(address(0));

    vm.prank(stranger);
    vm.expectRevert(_missing(stranger, govRole));
    minter.withdrawAdminFee(0);

    vm.expectRevert(_missing(address(this), govRole));
    minter.withdrawAdminFee(0);

    assertEq(minter.adminFeeTotal(), expectedFee);

    // Authorized GOV withdraws accrued admin fees and clears feeCalc.
    uint256 govEthBefore = gov.balance;
    vm.startPrank(gov);
    minter.withdrawAdminFee(0);
    minter.setFeeCalc(address(0));
    vm.stopPrank();

    assertEq(minter.adminFeeTotal(), 0);
    assertEq(gov.balance, govEthBefore + expectedFee);

    // Unauthorized validator batches & credential changes revert (stranger and GOV).
    bytes[] memory pks = new bytes[](1);
    pks[0] = hex"aa";
    bytes[] memory sigs = new bytes[](1);
    sigs[0] = hex"bb";
    bytes32[] memory roots = new bytes32[](1);
    roots[0] = bytes32(uint256(1));

    vm.prank(stranger);
    vm.expectRevert(_missing(stranger, norRole));
    minter.setWithdrawalCredential(hex"01");

    vm.prank(gov);
    vm.expectRevert(_missing(gov, norRole));
    minter.setWithdrawalCredential(hex"01");

    vm.prank(stranger);
    vm.expectRevert(_missing(stranger, norRole));
    minter.batchDepositToEth2(pks, sigs, roots);

    vm.prank(gov);
    vm.expectRevert(_missing(gov, norRole));
    minter.batchDepositToEth2(pks, sigs, roots);

    assertEq(minter.validatorsCreated(), 0);
    assertEq(depositContract.balance, 0);

    // Authorized NOR sets credentials and submits a real validator batch.
    minter.setWithdrawalCredential(hex"01");
    minter.batchDepositToEth2(pks, sigs, roots);
    assertEq(minter.validatorsCreated(), 1);
    assertEq(depositContract.balance, 32 ether);
  }

  function test_WorkReplayAndDownstreamFailure(uint256 amt, uint256 preload) public {
    amt = bound(amt, 1e15, 50 ether);
    preload = bound(preload, 1e15, 50 ether);

    // Initial successful distribution in Deposits state.
    vm.deal(caller, amt + 10 ether);
    vm.prank(caller);
    rr.work{value: amt}();

    uint256 splitterExpected = (amt * 40) / 100;
    uint256 wsgExpected = amt - splitterExpected;
    assertEq(sgETH.balanceOf(splitter), splitterExpected);
    assertEq(sgETH.balanceOf(address(wsg)), wsgExpected);
    assertEq(sgETH.totalSupply(), amt);
    assertEq(address(rr).balance, 0);
    assertEq(sgETH.balanceOf(address(rr)), 0);

    // Repeated empty calls cannot duplicate distributions.
    for (uint256 i = 0; i < 3; i++) {
      vm.prank(caller);
      rr.work{value: 0}();
      assertEq(sgETH.balanceOf(splitter), splitterExpected);
      assertEq(sgETH.balanceOf(address(wsg)), wsgExpected);
      assertEq(sgETH.totalSupply(), amt);
      assertEq(address(rr).balance, 0);
      assertEq(sgETH.balanceOf(address(rr)), 0);
      assertEq(address(minter).balance, amt);
    }

    // Paused minter failure preserves prefunded ETH, caller ETH, and token balances.
    vm.deal(address(rr), preload);
    vm.prank(gov);
    minter.togglePause();

    uint256 callerEthBefore = caller.balance;
    vm.prank(caller);
    vm.expectRevert(bytes("Pausable: paused"));
    rr.work();

    vm.prank(caller);
    vm.expectRevert(bytes("Pausable: paused"));
    rr.work{value: 1 ether}();

    assertEq(caller.balance, callerEthBefore);
    assertEq(address(rr).balance, preload);
    assertEq(sgETH.balanceOf(splitter), splitterExpected);
    assertEq(sgETH.balanceOf(address(wsg)), wsgExpected);
    assertEq(sgETH.balanceOf(address(rr)), 0);
    assertEq(sgETH.totalSupply(), amt);
    assertEq(address(minter).balance, amt);

    // Unpausing lets work() distribute the preserved prefunded ETH.
    vm.prank(gov);
    minter.togglePause();
    vm.prank(caller);
    rr.work();

    uint256 p1 = (preload * 40) / 100;
    splitterExpected += p1;
    wsgExpected += preload - p1;
    assertEq(address(rr).balance, 0);
    assertEq(sgETH.balanceOf(splitter), splitterExpected);
    assertEq(sgETH.balanceOf(address(wsg)), wsgExpected);
    assertEq(sgETH.totalSupply(), amt + preload);

    // Repeated empty calls in Withdrawals state also cannot duplicate ETH transfers.
    rr.flipState();
    vm.deal(address(rr), preload);
    rr.work();
    assertEq(address(wd).balance, preload);
    assertEq(address(rr).balance, 0);

    for (uint256 i = 0; i < 2; i++) {
      rr.work{value: 0}();
      assertEq(address(wd).balance, preload);
      assertEq(address(rr).balance, 0);
    }
  }
}
