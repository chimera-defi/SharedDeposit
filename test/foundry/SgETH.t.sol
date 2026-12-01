// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {SgETH} from "../../contracts/v2/core/SgETH.sol";
import {Errors} from "../../contracts/v2/lib/Errors.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

contract SgETHHandler is Test {
  SgETH public sg;
  address[] public actors;
  uint256 public minted;
  uint256 public burned;

  constructor(SgETH _sg) {
    sg = _sg;
    for (uint256 i; i < 4; i++) actors.push(makeAddr(string(abi.encodePacked("a", i))));
  }

  function mint(uint256 who, uint256 amt) external {
    amt = bound(amt, 0, 1e30);
    sg.mint(actors[who % 4], amt);
    minted += amt;
  }

  function burn(uint256 who, uint256 amt) external {
    address a = actors[who % 4];
    amt = bound(amt, 0, sg.balanceOf(a));
    sg.burn(a, amt);
    burned += amt;
  }

  function transfer(uint256 from, uint256 to, uint256 amt) external {
    address f = actors[from % 4];
    amt = bound(amt, 0, sg.balanceOf(f));
    vm.prank(f);
    sg.transfer(actors[to % 4], amt);
  }

  function selfBurn(uint256 who, uint256 amt) external {
    address a = actors[who % 4];
    amt = bound(amt, 0, sg.balanceOf(a));
    vm.prank(a);
    sg.burn(amt);
    burned += amt;
  }

  function sum() external view returns (uint256 s) {
    for (uint256 i; i < 4; i++) s += sg.balanceOf(actors[i]);
  }
}

contract SgETHTest is Test {
  SgETH sg;
  SgETHHandler h;

  function setUp() public {
    sg = new SgETH();
    h = new SgETHHandler(sg);
    sg.addMinter(address(h));
    targetContract(address(h));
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

  function test_prop_onlyMinterMintsAndBurns(address caller, address to, uint256 amt) public {
    vm.assume(caller != address(h) && caller != address(this) && caller != address(0));
    amt = bound(amt, 1, 1e30);
    to = address(uint160(bound(uint160(to), 1, type(uint160).max)));
    // fund `to` first so a burn could only fail on the role check, not on balance
    vm.prank(address(h));
    sg.mint(to, amt);
    vm.prank(to);
    sg.approve(caller, amt);
    bytes32 minterRole = sg.MINTER();
    vm.startPrank(caller);
    vm.expectRevert(_missing(caller, minterRole));
    sg.mint(to, amt);
    vm.expectRevert(_missing(caller, minterRole));
    sg.burn(to, amt);
    vm.expectRevert(_missing(caller, minterRole));
    sg.burnFrom(to, amt);
    vm.stopPrank();
    // admin is not a minter either
    vm.expectRevert(_missing(address(this), minterRole));
    sg.mint(to, amt);
    // minter can
    vm.startPrank(address(h));
    sg.burn(to, amt);
    sg.mint(to, amt);
    vm.stopPrank();
    vm.prank(to);
    sg.approve(address(h), amt);
    vm.prank(address(h));
    sg.burnFrom(to, amt);
    assertEq(sg.totalSupply(), 0);
  }

  function test_prop_removedMinterLosesRights(uint256 amt) public {
    sg.removeMinter(address(h));
    bytes memory err = _missing(address(h), sg.MINTER());
    vm.prank(address(h));
    vm.expectRevert(err);
    sg.mint(address(1), amt);
  }

  function test_prop_nonAdminCannotManageMinters(address caller, address m) public {
    vm.assume(caller != address(this));
    bytes memory err = _missing(caller, sg.DEFAULT_ADMIN_ROLE());
    vm.startPrank(caller);
    vm.expectRevert(err);
    sg.addMinter(m);
    vm.expectRevert(err);
    sg.removeMinter(address(h));
    vm.expectRevert(err);
    sg.transferOwnership(caller);
    vm.stopPrank();
  }

  function test_prop_adminHandover(address newAdmin) public {
    vm.assume(newAdmin != address(this) && newAdmin != address(0));
    sg.transferOwnership(newAdmin);
    bytes32 adm = sg.DEFAULT_ADMIN_ROLE();
    assertTrue(sg.hasRole(adm, newAdmin));
    assertFalse(sg.hasRole(adm, address(this)));
    // old admin locked out
    vm.expectRevert(_missing(address(this), adm));
    sg.addMinter(address(5));
    // new admin works
    vm.prank(newAdmin);
    sg.addMinter(address(5));
    assertTrue(sg.hasRole(sg.MINTER(), address(5)));
  }

  function test_prop_addMinterZeroReverts() public {
    vm.expectRevert(Errors.ZeroAddress.selector);
    sg.addMinter(address(0));
  }

  function invariant_totalSupplyEqualsSumOfBalances() public {
    assertEq(sg.totalSupply(), h.sum());
    assertEq(sg.totalSupply(), h.minted() - h.burned());
  }
}
