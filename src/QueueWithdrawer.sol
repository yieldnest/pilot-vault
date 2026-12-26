// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20, SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IWithdrawer} from "withdrawals/interface/IWithdrawer.sol";

/// @notice Exact-asset partial fills, exact-share final fills and resolver-assisted returns of locked shares.
contract QueueWithdrawer is IWithdrawer {
    using SafeERC20 for IERC20;

    IERC4626 public immutable vault;
    address public immutable queue;
    error InvalidCaller();
    error InvalidAsset();
    error SettlementMismatch();

    constructor(IERC4626 vault_, address queue_) {
        if (queue_ == address(0) || address(vault_) == address(0)) revert InvalidCaller();
        vault = vault_;
        queue = queue_;
    }

    function convertToAssets(uint256, address token, uint256 shares) public view returns (uint256) {
        if (token == address(vault)) return shares;
        if (token != vault.asset()) revert InvalidAsset();
        return vault.previewRedeem(shares);
    }

    function withdrawAsset(uint256, address token, uint256 assets, address receiver, address owner)
        external
        returns (uint256)
    {
        if (msg.sender != queue || owner != queue) revert InvalidCaller();
        if (token == address(vault)) {
            IERC20(token).safeTransferFrom(queue, receiver, assets);
            return assets;
        }
        // WithdrawalRequest temporarily approves exactly this request's remaining shares.
        uint256 locked = vault.allowance(queue, address(this));
        uint256 finalQuote = convertToAssets(0, token, locked);
        if (assets == finalQuote) {
            if (vault.redeem(locked, receiver, queue) != assets) revert SettlementMismatch();
            return locked;
        }
        return vault.withdraw(assets, receiver, queue);
    }
}
