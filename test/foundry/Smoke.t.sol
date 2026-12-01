// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;
import {Test} from "forge-std/Test.sol";
import {WithdrawalQueue} from "../../contracts/v2/core/WithdrawalQueue.sol";

contract SmokeTest is Test {
  function test_compiles() public pure {
    assertTrue(true);
  }
}
