// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20 as SolmateERC20} from "solmate/src/tokens/ERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/interfaces/IERC20.sol";
import {WithdrawalQueue} from "../../contracts/v2/core/WithdrawalQueue.sol";
import {SgETH} from "../../contracts/v2/core/SgETH.sol";
import {WSGETH} from "../../contracts/v2/core/WSGEth.sol";
import {SharedDepositMinterV2} from "../../contracts/v2/core/SharedDepositMinterV2.sol";

/// @dev Test-only subclass exposing internal accounting.
contract QueueHarness is WithdrawalQueue {
  constructor(address m, address u, uint256 e, uint256 p) WithdrawalQueue(m, u, e, p) {}

  function pendingTotal() external view returns (uint256) {
    return totalPendingRequest;
  }
}

contract MockToken is ERC20 {
  constructor() ERC20("Mock", "MCK") {}

  function mint(address to, uint256 a) external {
    _mint(to, a);
  }
}

/// @dev Shared deployment + helpers. Functions are public so handlers can call them on the test contract.
abstract contract QueueBase is Test {
  uint256 internal constant EPOCH = 10;
  uint32 internal constant CYCLE = 1 days;

  SgETH internal sgEth;
  WSGETH internal wsg;
  SharedDepositMinterV2 internal minter;
  QueueHarness internal q;
  MockToken internal mock;
  address internal gov = makeAddr("gov");
  bool internal fixedMode;

  function _deployERC4626() internal {
    vm.warp(1_000_000);
    vm.roll(100);
    sgEth = new SgETH();
    wsg = new WSGETH(SolmateERC20(address(sgEth)), CYCLE);
    address[] memory a = new address[](5);
    a[0] = address(0);
    a[1] = address(sgEth);
    a[2] = address(wsg);
    a[3] = gov;
    a[4] = makeAddr("depositContract");
    minter = new SharedDepositMinterV2(1000, 1e18, a);
    sgEth.addMinter(address(minter));
    sgEth.addMinter(address(this)); // test-only: lets us simulate reward inflow
    q = new QueueHarness(address(minter), address(wsg), EPOCH, 0);
    vm.deal(address(q), 10_000 ether);
  }

  function _deployFixed(uint256 price) internal {
    vm.warp(1_000_000);
    vm.roll(100);
    fixedMode = true;
    mock = new MockToken();
    q = new QueueHarness(address(0), address(mock), EPOCH, price);
    vm.deal(address(q), 10_000 ether);
  }

  function token() public view returns (IERC20) {
    return IERC20(q.UNDERLYING());
  }

  /// @return shares actually received by `a`; approves the queue.
  function fund(address a, uint256 amt) public returns (uint256 shares) {
    if (fixedMode) {
      mock.mint(a, amt);
      shares = amt;
    } else {
      vm.deal(a, amt);
      uint256 b = wsg.balanceOf(a);
      vm.prank(a);
      minter.depositAndStake{value: amt}();
      shares = wsg.balanceOf(a) - b;
    }
    IERC20 t = token();
    vm.prank(a);
    t.approve(address(q), type(uint256).max);
  }

  /// @dev Adds `amt` sgETH of rewards to the vault (with matching minter ETH/accounting) and fully unlocks them.
  function accrue(uint256 amt) public {
    uint256 cycleEnd = wsg.rewardsCycleEnd();
    if (block.timestamp < cycleEnd) vm.warp(cycleEnd);
    sgEth.mint(address(wsg), amt);
    uint256 cur = minter.curValidatorShares();
    vm.prank(gov);
    minter.migrateShares(cur + amt);
    vm.deal(address(minter), address(minter).balance + amt);
    wsg.syncRewards();
    vm.warp(wsg.rewardsCycleEnd());
  }

  function fixedModeFlag() public view returns (bool) {
    return fixedMode;
  }

  function wsgTotalAssets() public view returns (uint256) {
    return fixedMode ? 0 : wsg.totalAssets();
  }

  function preview(uint256 shares) public view returns (uint256) {
    return fixedMode ? (shares * q.VIRTUAL_PRICE()) / 1e18 : wsg.previewRedeem(shares);
  }

  function queue() public view returns (QueueHarness) {
    return q;
  }

  function request(address who, uint256 shares) internal returns (uint256) {
    vm.prank(who);
    return q.requestRedeem(shares, who, who);
  }

  function roll(uint256 n) internal {
    vm.roll(block.number + n);
  }
}
