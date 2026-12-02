// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {PaymentSplitter} from "../../contracts/v2/lib/PaymentSplitter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./utils/Stack.sol";

/// @dev Drives deposits and releases in arbitrary order and tracks what was received.
contract SplitterHandler is Test {
  PaymentSplitter public ps;
  MockERC20 public tok;
  address[] public payees;
  uint256 public ethIn;
  uint256 public tokIn;

  constructor(PaymentSplitter _ps, MockERC20 _tok, address[] memory _payees) {
    ps = _ps;
    tok = _tok;
    payees = _payees;
    vm.deal(address(this), type(uint128).max);
  }

  function depositEth(uint256 amt) external {
    amt = bound(amt, 0, 1000 ether);
    (bool ok, ) = address(ps).call{value: amt}("");
    require(ok);
    ethIn += amt;
  }

  function depositTok(uint256 amt) external {
    amt = bound(amt, 0, 1000 ether);
    tok.mint(address(ps), amt);
    tokIn += amt;
  }

  function releaseEth(uint256 i) external {
    address p = payees[i % payees.length];
    if (ps.releasable(p) == 0) return;
    ps.release(payable(p));
  }

  function releaseTok(uint256 i) external {
    address p = payees[i % payees.length];
    if (ps.releasable(IERC20(address(tok)), p) == 0) return;
    ps.release(IERC20(address(tok)), p);
  }

  function payeeCount() external view returns (uint256) {
    return payees.length;
  }
}

contract PaymentSplitterTest is Test {
  MockERC20 tok;

  function setUp() public {
    tok = new MockERC20("t");
  }

  function _payees(uint256 n) internal pure returns (address[] memory a) {
    a = new address[](n);
    for (uint256 i; i < n; i++) a[i] = address(uint160(0x10000 + i));
  }

  function _shares(uint256 n, uint256 seed) internal pure returns (uint256[] memory s) {
    s = new uint256[](n);
    for (uint256 i; i < n; i++) s[i] = (uint256(keccak256(abi.encode(seed, i))) % 1e6) + 1;
  }

  function _make(
    uint256 n,
    uint256 seed
  ) internal returns (PaymentSplitter ps, address[] memory p, uint256[] memory s) {
    p = _payees(n);
    s = _shares(n, seed);
    ps = new PaymentSplitter(p, s);
  }

  // ---- construction ----

  function test_prop_constructorRegistersShares(uint8 nRaw, uint256 seed) public {
    uint256 n = bound(nRaw, 1, 8);
    (PaymentSplitter ps, address[] memory p, uint256[] memory s) = _make(n, seed);
    uint256 tot;
    for (uint256 i; i < n; i++) {
      assertEq(ps.shares(p[i]), s[i]);
      assertEq(ps.payee(i), p[i]);
      tot += s[i];
    }
    assertEq(ps.totalShares(), tot);
  }

  function test_prop_rejectsZeroShare(uint8 nRaw, uint8 idx) public {
    uint256 n = bound(nRaw, 1, 8);
    address[] memory p = _payees(n);
    uint256[] memory s = _shares(n, 1);
    s[idx % n] = 0;
    vm.expectRevert(bytes("PaymentSplitter: shares are 0"));
    new PaymentSplitter(p, s);
  }

  function test_prop_rejectsDuplicatePayee(uint8 nRaw, uint8 i, uint8 j) public {
    uint256 n = bound(nRaw, 2, 8);
    uint256 a = i % n;
    uint256 b = j % n;
    vm.assume(a != b);
    address[] memory p = _payees(n);
    p[b] = p[a];
    vm.expectRevert(bytes("PaymentSplitter: account already has shares"));
    new PaymentSplitter(p, _shares(n, 2));
  }

  function test_prop_rejectsZeroAddress(uint8 nRaw, uint8 idx) public {
    uint256 n = bound(nRaw, 1, 8);
    address[] memory p = _payees(n);
    p[idx % n] = address(0);
    vm.expectRevert(bytes("PaymentSplitter: account is the zero address"));
    new PaymentSplitter(p, _shares(n, 3));
  }

  function test_prop_rejectsLengthMismatch(uint8 nRaw) public {
    uint256 n = bound(nRaw, 1, 8);
    vm.expectRevert(bytes("PaymentSplitter: payees and shares length mismatch"));
    new PaymentSplitter(_payees(n), _shares(n + 1, 4));
  }

  // ---- ETH accounting ----

  function _releaseAllEth(
    PaymentSplitter ps,
    address[] memory p,
    uint256[] memory s,
    uint256 amt,
    uint256 start
  ) internal returns (uint256 paid) {
    uint256 n = p.length;
    for (uint256 k; k < n; k++) {
      uint256 idx = (start + k) % n;
      if (ps.releasable(p[idx]) > 0) ps.release(payable(p[idx]));
      assertEq(p[idx].balance, (amt * s[idx]) / ps.totalShares(), "exact share");
      paid += p[idx].balance;
    }
  }

  /// @dev single deposit: every payee gets exactly floor(R*s/T) regardless of release order.
  function test_prop_ethShareExactAnyOrder(uint8 nRaw, uint256 seed, uint256 amt, uint256 orderSeed) public {
    uint256 n = bound(nRaw, 1, 8);
    amt = bound(amt, 0, 1e24);
    (PaymentSplitter ps, address[] memory p, uint256[] memory s) = _make(n, seed);
    vm.deal(address(this), amt);
    (bool ok, ) = address(ps).call{value: amt}("");
    assertTrue(ok);
    uint256 paid = _releaseAllEth(ps, p, s, amt, orderSeed % n);
    assertLe(paid, amt);
    assertLt(amt - paid, n, "dust < n wei");
    assertEq(address(ps).balance, amt - paid);
    assertEq(ps.totalReleased(), paid);
  }

  /// @dev interleaved deposits and releases: final per-payee payout is floor(totalReceived*s/T) (within 1 wei), sum never exceeds received.
  function test_prop_ethInterleavedDeposits(
    uint8 nRaw,
    uint256 seed,
    uint256[4] memory deps,
    uint256 orderSeed
  ) public {
    uint256 n = bound(nRaw, 1, 6);
    (PaymentSplitter ps, address[] memory p, uint256[] memory s) = _make(n, seed);
    uint256 T = ps.totalShares();
    uint256 received;
    for (uint256 r; r < deps.length; r++) {
      uint256 d = bound(deps[r], 0, 1e22);
      vm.deal(address(this), d);
      (bool ok, ) = address(ps).call{value: d}("");
      assertTrue(ok);
      received += d;
      // release a pseudo-random subset mid-stream
      for (uint256 k; k < n; k++) {
        if ((uint256(keccak256(abi.encode(orderSeed, r, k))) & 1) == 1) {
          address who = p[(k + r) % n];
          if (ps.releasable(who) > 0) ps.release(payable(who));
        }
      }
      uint256 sumReleased;
      for (uint256 k; k < n; k++) sumReleased += ps.released(p[k]);
      assertLe(sumReleased, received, "released <= received");
      assertEq(sumReleased, ps.totalReleased());
    }
    for (uint256 k; k < n; k++) {
      if (ps.releasable(p[k]) > 0) ps.release(payable(p[k]));
      assertEq(p[k].balance, (received * s[k]) / T, "final exact share");
      assertLe(p[k].balance, (received * s[k]) / T + 1);
    }
  }

  /// @dev a non-payee cannot release anything and releasing for someone else only pays that someone.
  function test_prop_onlyPayeeIsPaid(address caller, uint8 nRaw, uint256 seed, uint256 amt, uint8 whoRaw) public {
    uint256 who = whoRaw;
    uint256 n = bound(nRaw, 2, 6);
    amt = bound(amt, 1 ether, 1e22);
    (PaymentSplitter ps, address[] memory p, ) = _make(n, seed);
    vm.assume(caller != address(ps) && caller.code.length == 0 && uint160(caller) > 0xffff);
    for (uint256 i; i < n; i++) vm.assume(caller != p[i]);
    vm.deal(address(ps), amt);
    uint256 callerBefore = caller.balance;
    vm.prank(caller);
    vm.expectRevert(bytes("PaymentSplitter: account has no shares"));
    ps.release(payable(caller));
    address target = p[who % n];
    uint256 otherBefore = p[(who + 1) % n].balance;
    vm.prank(caller);
    ps.release(payable(target));
    assertEq(caller.balance, callerBefore);
    assertEq(p[(who + 1) % n].balance, otherBefore);
    assertEq(target.balance, ps.released(target));
  }

  function test_prop_releaseTwiceReverts(uint256 amt) public {
    amt = bound(amt, 1 ether, 1e22);
    (PaymentSplitter ps, address[] memory p, ) = _make(3, 9);
    vm.deal(address(ps), amt);
    ps.release(payable(p[0]));
    vm.expectRevert(bytes("PaymentSplitter: account is not due payment"));
    ps.release(payable(p[0]));
  }

  // ---- ERC20 accounting ----

  function test_prop_erc20ShareExactAnyOrder(uint8 nRaw, uint256 seed, uint256 amt, uint256 orderSeed) public {
    uint256 n = bound(nRaw, 1, 8);
    amt = bound(amt, 0, 1e30);
    (PaymentSplitter ps, address[] memory p, uint256[] memory s) = _make(n, seed);
    tok.mint(address(ps), amt);
    uint256 T = ps.totalShares();
    uint256 start = orderSeed % n;
    uint256 paid;
    IERC20 t = IERC20(address(tok));
    for (uint256 k; k < n; k++) {
      uint256 idx = (start + k) % n;
      if (ps.releasable(t, p[idx]) > 0) ps.release(t, p[idx]);
      assertEq(tok.balanceOf(p[idx]), (amt * s[idx]) / T);
      paid += tok.balanceOf(p[idx]);
    }
    assertLt(amt - paid, n);
    assertEq(tok.balanceOf(address(ps)), amt - paid);
    assertEq(ps.totalReleased(t), paid);
  }

  function test_prop_erc20InterleavedAndIndependentOfEth(
    uint8 nRaw,
    uint256 seed,
    uint256[3] memory deps,
    uint256 ethAmt
  ) public {
    uint256 n = bound(nRaw, 1, 6);
    (PaymentSplitter ps, address[] memory p, uint256[] memory s) = _make(n, seed);
    IERC20 t = IERC20(address(tok));
    vm.deal(address(ps), bound(ethAmt, 0, 1e22));
    uint256 received;
    for (uint256 r; r < deps.length; r++) {
      uint256 d = bound(deps[r], 0, 1e27);
      tok.mint(address(ps), d);
      received += d;
      address who = p[r % n];
      if (ps.releasable(t, who) > 0) ps.release(t, who);
      assertLe(ps.totalReleased(t), received);
    }
    for (uint256 k; k < n; k++) {
      if (ps.releasable(t, p[k]) > 0) ps.release(t, p[k]);
      assertEq(tok.balanceOf(p[k]), (received * s[k]) / ps.totalShares());
    }
    assertEq(ps.totalReleased(), 0, "eth ledger untouched by erc20 releases");
  }
}

contract PaymentSplitterInvariantTest is Test {
  SplitterHandler h;
  PaymentSplitter ps;
  MockERC20 tok;
  address[] p;
  uint256[] s;

  function setUp() public {
    tok = new MockERC20("t");
    uint256[5] memory sh = [uint256(1), 3, 7, 100, 12345];
    address[] memory pay = new address[](5);
    uint256[] memory shr = new uint256[](5);
    for (uint256 i; i < 5; i++) {
      pay[i] = address(uint160(0x20000 + i));
      shr[i] = sh[i];
      p.push(pay[i]);
      s.push(sh[i]);
    }
    ps = new PaymentSplitter(pay, shr);
    h = new SplitterHandler(ps, tok, pay);
    targetContract(address(h));
  }

  function invariant_ethNeverOverReleased() public view {
    uint256 sum;
    uint256 T = ps.totalShares();
    for (uint256 i; i < p.length; i++) {
      sum += ps.released(p[i]);
      assertLe(ps.released(p[i]), (h.ethIn() * s[i]) / T, "payee over share");
      assertEq(p[i].balance, ps.released(p[i]));
    }
    assertEq(sum, ps.totalReleased());
    assertLe(sum, h.ethIn());
    assertEq(address(ps).balance + sum, h.ethIn(), "conservation");
  }

  function invariant_erc20NeverOverReleased() public view {
    IERC20 t = IERC20(address(tok));
    uint256 sum;
    uint256 T = ps.totalShares();
    for (uint256 i; i < p.length; i++) {
      sum += ps.released(t, p[i]);
      assertLe(ps.released(t, p[i]), (h.tokIn() * s[i]) / T, "payee over share");
      assertEq(tok.balanceOf(p[i]), ps.released(t, p[i]));
    }
    assertEq(sum, ps.totalReleased(t));
    assertEq(tok.balanceOf(address(ps)) + sum, h.tokIn(), "conservation");
  }
}
