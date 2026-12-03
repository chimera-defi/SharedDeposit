// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/interfaces/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {FIFOQueue} from "../lib/FIFOQueue.sol";
import {Errors} from "../lib/Errors.sol";
import {OperatorSettable} from "../lib/OperatorSettable.sol";
import {GranularPause} from "../lib/GranularPause.sol";
import {SharedDepositMinterV2} from "./SharedDepositMinterV2.sol";

/**
 * @title WithdrawalQueue
 * @notice ERC-7540 inspired withdrawal contract with FIFO queue and epoch delay
 * @author @ChimeraDefi - chimera_defi@protonmail.com | sharedstake.org
 * @dev -
 * ERC-7540 inspired withdrawal contract
 * Supports two modes based on deployment parameters:
 * - ERC4626 mode (virtualPrice = 0): For WSGETH tokens using dynamic exchange rates via IERC4626
 * - Fixed price mode (virtualPrice > 0): For VETH2 tokens using fixed virtual price
 * This contract is designed to be used with SharedDepositMinterV2 contract (ERC4626 mode)
 * or as standalone for VETH2 (fixed price mode)
 * As a module extension that adds 7540 methods requestRedeem and redeem
 * Example flow ->
 * user calls requestRedeem(userShares, user, user)  // (shares, requester, owner)
 * user calls setOperator(admin OR protocol provided keeper, true)
 * admin can now call redeem on the users behalf if needed after epoch
 * user calls redeem(userShares, user, user) after waiting for epoch  // (shares, receiver, requester)
 * Accounting:
 * Requests are tracked in underlying shares per requester. Assets are computed from shares at
 * redeem time, so a requester keeps the vault's yield (or loss) on queued shares until they exit,
 * and can always cancel back exactly the shares they queued.
 * Caveats:
 * If the requester queues another redemption before fulfillment,
 * this resets the epoch length clock for all of their queued shares.
 * Only the requester or its operator can add to its queue, so others cannot reset that clock.
 * Basic upgrade path:
 * 1. Call togglePause(1), this disables the requestRedeem fn so no new requests
 * 2. Deploy new contract, direct users to it
 * 3. Fulfill any remaining redeemRequests i.e. totalPendingRequest,
 * for all RedeemRequest events from requestsFulfilled to requestsCreated
 */
contract WithdrawalQueue is AccessControl, ReentrancyGuard, GranularPause, FIFOQueue, OperatorSettable {
    using Address for address payable;
    using SafeERC20 for IERC20;

    struct Request {
        address requester;
        uint256 shares;
    }
    // SharedDepositMinterV2 public immutable MINTER;
    address public immutable MINTER;
    address public immutable UNDERLYING; // WSGETH or VETH2 token address
    uint256 public immutable VIRTUAL_PRICE; // 0 = use ERC4626 mode, non-zero = use fixed price mode

    uint256 internal totalPendingRequest; // in underlying shares
    uint256 internal requestsCreated;
    uint256 internal requestsFulfilled;
    uint256 public totalAssetsOut;

    bytes32 public constant GOV = keccak256("GOV"); // Governance for settings - normally timelock controlled by multisig

    mapping(uint256 => Request) internal requests;
    mapping(address => uint256) public redeemRequests; // requester => queued underlying shares

    event RedeemRequest(
        address indexed requester,
        address indexed owner,
        uint256 indexed requestId,
        address operator,
        uint256 shares
    );
    event Redeem(address indexed requester, address indexed receiver, uint256 shares, uint256 assets);
    event CancelRedeem(address indexed requester, address indexed receiver, uint256 shares, uint256 assets);

    /// @param _minter The minter contract address (can be zero for fixed price mode)
    /// @param _underlying The underlying token address (WSGETH for ERC4626 mode, VETH2 for fixed price mode)
    /// @param _epochLength The delay period in blocks before withdrawal is allowed
    /// @param _virtualPrice The virtual price for fixed price mode (1e18 = 1:1). Set to 0 for ERC4626 mode
    constructor(
        address _minter,
        address _underlying,
        uint256 _epochLength,
        uint256 _virtualPrice
    ) FIFOQueue(_epochLength) {
        if (_underlying == address(0)) {
            revert Errors.ZeroAddress();
        }
        // For ERC4626 mode, minter must be non-zero. For fixed price mode, minter can be zero
        if (_virtualPrice == 0 && _minter == address(0)) {
            revert Errors.ZeroAddress();
        }

        MINTER = _minter;
        UNDERLYING = _underlying;
        VIRTUAL_PRICE = _virtualPrice;

        uint256 maxUint256 = 2 ** 256 - 1;

        // Only approve minter if using ERC4626 mode
        if (_virtualPrice == 0 && _minter != address(0)) {
            IERC20(UNDERLYING).approve(_minter, maxUint256);
        }

        _grantRole(GOV, msg.sender);
    }

    /// @notice Requests a redemption of vault assets.
    /// @dev This function must be called by either the owner or an operator of the vault, and is only allowed when the contract is not paused.

    /// @param shares The number of shares to redeem.
    /// @param requester The address requesting the redemption.
    /// @param owner The owner of the vault being redeemed from.
    /// @dev msg.sender must be the owner or its operator, and also the requester or its operator,
    ///      because queueing restarts the requester's epoch clock.

    /// @return requestId The unique ID assigned to this redemption request.
    function requestRedeem(
        uint256 shares,
        address requester,
        address owner
    ) external onlyOwnerOrOperator(owner) nonReentrant whenNotPaused(uint16(1)) returns (uint256 requestId) {
        if (shares == 0) {
            revert Errors.InvalidAmount();
        }
        if (requester == address(0)) {
            revert Errors.ZeroAddress();
        }
        if (requester != msg.sender && !isOperator[requester][msg.sender]) {
            revert Errors.PermissionDenied();
        }
        IERC20(UNDERLYING).safeTransferFrom(owner, address(this), shares); // asset here is the Vault underlying asset

        requestId = requestsCreated++;
        requests[requestId] = Request({requester: requester, shares: shares});

        _stakeForWithdrawal(requester, shares);
        totalPendingRequest += shares;
        redeemRequests[requester] += shares;

        emit RedeemRequest(requester, owner, requestId, msg.sender, shares);
    }

    /// @notice Allows a user to redeem their vault shares.
    /// @dev This function must be called by either the owner or an operator of the requester's vault, and is only allowed when the contract is not paused.
    /// @dev The function checks if the epoch has elapsed and if sufficient funds are available before processing the redemption.
    /// @param shares The number of shares to redeem.
    /// @param receiver The address that will receive the redeemed assets. Must not be zero address.
    /// @param requester The address requesting the redemption.
    /// @return assets The amount of assets that were successfully redeemed.
    function redeem(
        uint256 shares,
        address receiver,
        address requester
    ) external onlyOwnerOrOperator(requester) nonReentrant whenNotPaused(uint16(2)) returns (uint256 assets) {
        if (shares == 0) {
            revert Errors.InvalidAmount();
        }
        if (receiver == address(0)) {
            revert Errors.ZeroAddress();
        }

        if (shares > redeemRequests[requester]) {
            revert Errors.InvalidAmount();
        }
        _verifyEpochHasElapsed(requester);

        assets = _convertSharesToAssets(shares);
        if (totalBalance() < assets) {
            revert Errors.InsufficientBalance();
        }

        _withdraw(requester, shares);
        redeemRequests[requester] -= shares;
        totalPendingRequest -= shares;
        // Track total returned
        totalAssetsOut += assets;
        requestsFulfilled++;

        if (VIRTUAL_PRICE == 0) {
            // ERC4626 mode: use minter to unstake and withdraw
            uint256 minterBalance = MINTER.balance;
            // This feels suboptimal, but is the easiest way to always burn the token on redemptions
            if (assets > minterBalance) {
                uint256 diff = assets - minterBalance;
                // We need to use donate/transfer etc. cant deposit and mint more shares as that messes up accouting
                payable(MINTER).transfer(diff);
            }

            // Always burn redeemed tokens
            SharedDepositMinterV2(payable(MINTER)).unstakeAndWithdraw(shares, receiver);
        } else {
            // Fixed price mode: direct ETH transfer
            if (assets > address(this).balance) {
                revert Errors.InsufficientBalance();
            }
            payable(receiver).sendValue(assets);
        }

        emit Redeem(requester, receiver, shares, assets);
    }

    /// @notice Cancel a redeem request and return funds to owner. Can only be done after the epoch has expired.
    /// @dev This function allows canceling a redemption request after the epoch delay has passed.
    /// @dev Returns exactly the underlying shares the requester queued.
    /// @param receiver The address that will receive the returned shares. Must not be zero address.
    /// @param requester The address requesting the cancellation.
    /// @return assets The current asset value of the returned shares.
    function cancelRedeem(
        address receiver,
        address requester
    ) external onlyOwnerOrOperator(requester) nonReentrant whenNotPaused(uint16(3)) returns (uint256 assets) {
        uint256 shares = redeemRequests[requester];

        if (shares == 0) {
            revert Errors.InvalidAmount();
        }
        if (receiver == address(0)) {
            revert Errors.ZeroAddress();
        }

        _verifyEpochHasElapsed(requester);

        assets = _convertSharesToAssets(shares);

        redeemRequests[requester] = 0;
        totalPendingRequest -= shares;
        _withdraw(requester, shares);
        IERC20(UNDERLYING).safeTransfer(receiver, shares);

        emit CancelRedeem(requester, receiver, shares, assets);
    }

    /// @notice Toggles the pause state of a specific function.
    /// @param func The function ID to toggle pause state for (1=requestRedeem, 2=redeem, 3=cancelRedeem).
    function togglePause(uint16 func) external onlyRole(GOV) {
        bool paused = paused[func];
        if (paused) {
            _unpause(func);
        } else {
            _pause(func);
        }
    }

    /// @notice Sets the epoch length (delay period) for withdrawals.
    /// @param value The new epoch length in blocks.
    function setEpochLength(uint256 value) external onlyRole(GOV) {
        _setEpochLength(value);
    }

    /// @notice Returns the pending redemption request amount for an owner.
    /// @dev Current asset value of the requester's queued shares; `redeemRequests` holds the shares.
    /// @param owner The address to check pending requests for.
    /// @return assets The amount of assets pending redemption (not shares).
    function pendingRedeemRequest(address owner) public view returns (uint256 assets) {
        return _convertSharesToAssets(redeemRequests[owner]);
    }

    /// @notice Returns the claimable redemption request amount for an owner.
    /// @dev This returns the amount of assets that can be redeemed now (epoch elapsed and sufficient balance).
    /// @param owner The address to check claimable requests for.
    /// @return assets The amount of assets that can be redeemed now (0 if not claimable).
    function claimableRedeemRequest(address owner) public view returns (uint256 assets) {
        uint256 shares = redeemRequests[owner];
        if (shares == 0) {
            return 0;
        }
        assets = _convertSharesToAssets(shares);
        if (block.number < userEntries[owner].blocknum + epochLength || totalBalance() < assets) {
            return 0;
        }
    }

    /// @notice Returns the total balance available for redemptions.
    /// @dev This includes both the contract's balance and the minter's balance (if applicable).
    /// @return The total balance available for fulfilling redemption requests.
    function totalBalance() internal view returns (uint256) {
        if (VIRTUAL_PRICE == 0 && MINTER != address(0)) {
            return address(this).balance + MINTER.balance;
        } else {
            return address(this).balance;
        }
    }

    /// @notice Converts shares to assets based on the configured mode.
    /// @dev Uses ERC4626 previewRedeem if virtualPrice is 0, otherwise uses fixed price calculation.
    /// @param shares The number of shares to convert.
    /// @return assets The equivalent amount of assets.
    function _convertSharesToAssets(uint256 shares) internal view returns (uint256 assets) {
        if (VIRTUAL_PRICE == 0) {
            // ERC4626 mode: use dynamic exchange rate
            return IERC4626(UNDERLYING).previewRedeem(shares);
        } else {
            // Fixed price mode: use virtual price
            return (shares * VIRTUAL_PRICE) / 1e18;
        }
    }

    receive() external payable {} // solhint-disable-line

    fallback() external payable {} // solhint-disable-line
}
