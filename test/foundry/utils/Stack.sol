// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20 as OZERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20 as SolmateERC20} from "solmate/src/tokens/ERC20.sol";
import {SgETH} from "../../../contracts/v2/core/SgETH.sol";
import {WSGETH} from "../../../contracts/v2/core/WSGEth.sol";
import {SharedDepositMinterV2} from "../../../contracts/v2/core/SharedDepositMinterV2.sol";

contract MockERC20 is OZERC20 {
  constructor(string memory n) OZERC20(n, n) {}

  function mint(address to, uint256 amt) external {
    _mint(to, amt);
  }
}

/// @dev Local deployment of the v2 stack. The test contract is deployer: sgETH admin and NOR.
abstract contract Stack is Test {
  SgETH internal sgETH;
  WSGETH internal wsg;
  SharedDepositMinterV2 internal minter;

  address internal gov = makeAddr("gov");
  address internal depositContract = makeAddr("depositContract");
  uint32 internal constant CYCLE = 7 days;

  function _deployStack(address feeCalc, uint256 numValidators) internal {
    vm.warp(1_700_000_000);
    sgETH = new SgETH();
    wsg = new WSGETH(SolmateERC20(address(sgETH)), CYCLE);
    address[] memory a = new address[](5);
    a[0] = feeCalc;
    a[1] = address(sgETH);
    a[2] = address(wsg);
    a[3] = gov;
    a[4] = depositContract;
    minter = new SharedDepositMinterV2(numValidators, 0.1 ether, a);
    sgETH.addMinter(address(minter));
  }
}
