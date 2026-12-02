// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {Errors} from "../../contracts/v2/lib/Errors.sol";
import {FIFOQueue} from "../../contracts/v2/lib/FIFOQueue.sol";
import {GranularPause} from "../../contracts/v2/lib/GranularPause.sol";
import {OperatorSettable} from "../../contracts/v2/lib/OperatorSettable.sol";

contract FIFOQueueHarness is FIFOQueue {
  constructor(uint256 length) FIFOQueue(length) {}

  function stake(address user, uint256 amount) external {
    _stakeForWithdrawal(user, amount);
  }

  function withdraw(address user, uint256 amount) external {
    _withdraw(user, amount);
  }

  function setEpochLength(uint256 length) external {
    _setEpochLength(length);
  }
}

contract GranularPauseHarness is GranularPause {
  function pause(uint16 id) external {
    _pause(id);
  }

  function unpause(uint16 id) external {
    _unpause(id);
  }

  function requireActive(uint16 id) external view whenNotPaused(id) returns (bool) {
    return true;
  }

  function requirePaused(uint16 id) external view whenPaused(id) returns (bool) {
    return true;
  }
}

contract OperatorSettableHarness is OperatorSettable {
  function requireAccess(address owner) external view onlyOwnerOrOperator(owner) returns (bool) {
    return true;
  }
}

contract WQLibsTest is Test {
  uint256 constant START_BLOCK = 100;
  uint256 constant EPOCH = 10;
  uint256 constant MAX_AMOUNT = 1e30;

  FIFOQueueHarness queue;
  GranularPauseHarness gate;
  OperatorSettableHarness operators;

  event Paused(address account, uint16 item);
  event Unpaused(address account, uint16 item);
  event OperatorSet(address indexed owner, address indexed operator, bool value);

  function setUp() public {
    queue = new FIFOQueueHarness(EPOCH);
    gate = new GranularPauseHarness();
    operators = new OperatorSettableHarness();
    vm.roll(START_BLOCK);
  }

  function _assertEntry(address user, uint256 amount, uint256 blocknum) internal view {
    (uint256 storedAmount, uint256 storedBlock) = queue.userEntries(user);
    assertEq(storedAmount, amount);
    assertEq(storedBlock, blocknum);
  }

  /// @dev Each stake adds to the entry and records the block of that stake.
  function testFuzz_prop_stakeAccumulates(uint256 first, uint256 second, uint256 gap) public {
    first = bound(first, 1, MAX_AMOUNT - 1);
    second = bound(second, 1, MAX_AMOUNT - first);
    queue.stake(address(this), first);
    _assertEntry(address(this), first, START_BLOCK);
    uint256 nextBlock = START_BLOCK + bound(gap, 1, EPOCH - 1);
    vm.roll(nextBlock);
    queue.stake(address(this), second);
    uint256 total = first + second;
    _assertEntry(address(this), total, nextBlock);
    vm.roll(nextBlock + EPOCH - 1);
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(address(this), total, total);
    vm.roll(nextBlock + EPOCH);
    assertTrue(queue._checkWithdraw(address(this), total, total));
  }

  /// @dev The eligibility predicate matches whether the withdrawal check succeeds.
  function testFuzz_prop_withdrawalChecksAgree(uint256 stake, uint256 balance, uint256 amount, uint256 offset) public {
    stake = bound(stake, 0, MAX_AMOUNT);
    balance = bound(balance, 0, MAX_AMOUNT);
    amount = bound(amount, 0, MAX_AMOUNT);
    queue.stake(address(this), stake);
    vm.roll(START_BLOCK + bound(offset, 0, 2 * EPOCH));
    bool allowed = queue._isWithdrawalAllowed(address(this), balance, amount);
    try queue._checkWithdraw(address(this), balance, amount) returns (bool checked) {
      assertTrue(checked);
      assertTrue(allowed);
    } catch (bytes memory err) {
      assertFalse(allowed);
      assertTrue(bytes4(err) == Errors.InvalidAmount.selector || bytes4(err) == Errors.TooEarly.selector);
    }
  }

  /// @dev A withdrawal requires a mature stake and an amount covered by both the stake and the balance.
  function test_prop_withdrawalChecksCases() public {
    address user = address(this);
    queue.stake(user, 2);
    assertFalse(queue._isWithdrawalAllowed(user, 2, 2));
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(user, 2, 2);

    vm.roll(START_BLOCK + EPOCH);
    assertTrue(queue._isWithdrawalAllowed(user, 2, 2));
    assertTrue(queue._checkWithdraw(user, 2, 2));

    assertFalse(queue._isWithdrawalAllowed(user, 1, 2));
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue._checkWithdraw(user, 1, 2);

    assertFalse(queue._isWithdrawalAllowed(user, 3, 3));
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue._checkWithdraw(user, 3, 3);
  }

  /// @dev A funded withdrawal becomes eligible at the first block of maturity.
  function testFuzz_prop_epochBoundary(uint256 length, uint256 offset) public {
    length = bound(length, 1, 1e6);
    queue.setEpochLength(length);
    queue.stake(address(this), 1);
    vm.roll(START_BLOCK + bound(offset, 0, length - 1));
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(address(this), 1, 1);
    vm.roll(START_BLOCK + length - 1);
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(address(this), 1, 1);
    vm.roll(START_BLOCK + length);
    assertTrue(queue._checkWithdraw(address(this), 1, 1));
  }

  /// @dev Both the available balance and the staked amount limit a withdrawal.
  function testFuzz_prop_amountLimits(uint256 amount) public {
    amount = bound(amount, 1, MAX_AMOUNT - 1);
    queue.stake(address(this), amount);
    vm.roll(START_BLOCK + EPOCH);
    assertTrue(queue._checkWithdraw(address(this), amount, amount));
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue._checkWithdraw(address(this), amount - 1, amount);
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue._checkWithdraw(address(this), amount + 1, amount + 1);
  }

  /// @dev Withdrawing the full stake clears both entry fields.
  function testFuzz_prop_fullWithdrawalClearsEntry(uint256 amount) public {
    amount = bound(amount, 1, MAX_AMOUNT);
    queue.stake(address(this), amount);
    vm.roll(START_BLOCK + EPOCH);
    queue.withdraw(address(this), amount);
    _assertEntry(address(this), 0, 0);
  }

  /// @dev A partial withdrawal starts a new epoch for the remaining amount.
  function testFuzz_prop_partialWithdrawalRestartsEpoch(uint256 stake, uint256 amount) public {
    stake = bound(stake, 2, MAX_AMOUNT);
    amount = bound(amount, 1, stake - 1);
    queue.stake(address(this), stake);
    uint256 w = START_BLOCK + EPOCH;
    vm.roll(w);
    queue.withdraw(address(this), amount);
    uint256 remaining = stake - amount;
    _assertEntry(address(this), remaining, w);
    vm.roll(w + EPOCH - 1);
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(address(this), remaining, remaining);
    vm.roll(w + EPOCH);
    assertTrue(queue._checkWithdraw(address(this), remaining, remaining));
  }

  /// @dev Withdrawing more than the stake reverts with InvalidAmount.
  function testFuzz_prop_withdrawAboveStake(uint256 stake) public {
    stake = bound(stake, 1, MAX_AMOUNT - 1);
    queue.stake(address(this), stake);
    vm.roll(START_BLOCK + EPOCH);
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue.withdraw(address(this), stake + 1);
  }

  /// @dev Positive epoch lengths are stored and zero is rejected.
  function testFuzz_prop_setEpochLength(uint256 length) public {
    length = bound(length, 1, 1e6);
    queue.setEpochLength(length);
    assertEq(queue.epochLength(), length);
    vm.expectRevert(Errors.InvalidAmount.selector);
    queue.setEpochLength(0);
    assertEq(queue.epochLength(), length);
  }

  /// @dev Each user's stake and withdrawal update only that user's entry.
  function testFuzz_prop_queueUsersIndependent(address alice, address bob, uint256 amount) public {
    vm.assume(alice != bob);
    amount = bound(amount, 1, MAX_AMOUNT);
    queue.stake(alice, amount);
    _assertEntry(bob, 0, 0);
    vm.roll(START_BLOCK + 1);
    queue.stake(bob, 1);
    _assertEntry(alice, amount, START_BLOCK);
    vm.roll(START_BLOCK + EPOCH);
    assertTrue(queue._checkWithdraw(alice, amount, amount));
    vm.expectRevert(Errors.TooEarly.selector);
    queue._checkWithdraw(bob, 1, 1);
    queue.withdraw(alice, amount);
    _assertEntry(bob, 1, START_BLOCK + 1);
    vm.roll(START_BLOCK + 1 + EPOCH);
    assertTrue(queue._checkWithdraw(bob, 1, 1));
  }

  /// @dev Pausing or unpausing one ID preserves the other ID's state.
  function testFuzz_prop_pauseIdsIndependent(uint16 id, uint16 other) public {
    vm.assume(id != other);
    gate.pause(id);
    assertTrue(gate.paused(id));
    assertFalse(gate.paused(other));
    gate.pause(other);
    assertTrue(gate.paused(id));
    gate.unpause(id);
    assertFalse(gate.paused(id));
    assertTrue(gate.paused(other));
  }

  /// @dev Both modifiers follow the state of the ID passed to the guarded call.
  function testFuzz_prop_pauseModifiers(uint16 id, uint16 other) public {
    vm.assume(id != other);
    gate.pause(id);
    assertTrue(gate.requirePaused(id));
    vm.expectRevert(GranularPause.IsPaused.selector);
    gate.requireActive(id);
    assertTrue(gate.requireActive(other));
    vm.expectRevert(GranularPause.IsNotPaused.selector);
    gate.requirePaused(other);
    gate.unpause(id);
    assertTrue(gate.requireActive(id));
    vm.expectRevert(GranularPause.IsNotPaused.selector);
    gate.requirePaused(id);
  }

  /// @dev Each pause event records the caller and the affected ID.
  function testFuzz_prop_pauseEvents(address caller, uint16 id) public {
    vm.startPrank(caller);
    vm.expectEmit(false, false, false, true, address(gate));
    emit Paused(caller, id);
    gate.pause(id);
    vm.expectEmit(false, false, false, true, address(gate));
    emit Unpaused(caller, id);
    gate.unpause(id);
    vm.stopPrank();
  }

  /// @dev Repeating a pause or unpause leaves the ID in the requested state.
  function testFuzz_prop_pauseIdempotent(uint16 id) public {
    gate.pause(id);
    gate.pause(id);
    assertTrue(gate.paused(id));
    gate.unpause(id);
    gate.unpause(id);
    assertFalse(gate.paused(id));
  }

  /// @dev Owners retain access for either value of their self-approval.
  function testFuzz_prop_ownerAccess(address owner, bool approved) public {
    vm.startPrank(owner);
    assertTrue(operators.requireAccess(owner));
    operators.setOperator(owner, approved);
    assertTrue(operators.requireAccess(owner));
    vm.stopPrank();
  }

  /// @dev Granting and revoking approval changes the operator's guarded access.
  function testFuzz_prop_operatorGrantAndRevoke(address owner, address operator) public {
    vm.assume(owner != operator);
    vm.prank(operator);
    vm.expectRevert(Errors.PermissionDenied.selector);
    operators.requireAccess(owner);
    vm.prank(owner);
    assertTrue(operators.setOperator(operator, true));
    vm.prank(operator);
    assertTrue(operators.requireAccess(owner));
    vm.prank(owner);
    assertTrue(operators.setOperator(operator, false));
    vm.prank(operator);
    vm.expectRevert(Errors.PermissionDenied.selector);
    operators.requireAccess(owner);
  }

  /// @dev An approval applies only to its owner and operator pair.
  function testFuzz_prop_operatorPairIsolation(address owner, address operator, address other) public {
    vm.assume(owner != operator && other != owner && other != operator);
    vm.prank(owner);
    operators.setOperator(operator, true);
    assertTrue(operators.isOperator(owner, operator));
    assertFalse(operators.isOperator(operator, owner));
    assertFalse(operators.isOperator(other, operator));
    assertFalse(operators.isOperator(owner, other));
    vm.prank(owner);
    vm.expectRevert(Errors.PermissionDenied.selector);
    operators.requireAccess(operator);
    vm.prank(operator);
    vm.expectRevert(Errors.PermissionDenied.selector);
    operators.requireAccess(other);
    vm.prank(other);
    vm.expectRevert(Errors.PermissionDenied.selector);
    operators.requireAccess(owner);
  }

  /// @dev Setting approval emits the owner, operator and approval value.
  function testFuzz_prop_operatorSetEvent(address owner, address operator, bool approved) public {
    vm.expectEmit(true, true, false, true, address(operators));
    emit OperatorSet(owner, operator, approved);
    vm.prank(owner);
    assertTrue(operators.setOperator(operator, approved));
  }
}
