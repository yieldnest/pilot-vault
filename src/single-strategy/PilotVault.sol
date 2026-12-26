// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626, IERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AssetMath} from "vault-math/AssetMath.sol";
import {ShareMath} from "vault-math/ShareMath.sol";
import {FeeMath} from "vault-math/FeeMath.sol";
import {RateProviderMiddleware} from "rate-provider/RateProviderMiddleware.sol";

/// @notice Experimental vault with one ERC-4626 position. Only idle base funds immediate exits.
/// @dev Assumes standard, exact-transfer tokens and a trusted, liquidatable strategy.
contract PilotVault is ERC4626, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC4626 public immutable strategy;
    RateProviderMiddleware public immutable rates;
    uint8 public immutable positionDecimals;
    uint256 public immutable exitFee;
    address public immutable treasury;

    error InvalidConfiguration();
    error InsufficientOutput();
    error InvalidAsset();

    event PositionDeposited(address indexed caller, address indexed receiver, uint256 units, uint256 shares);
    event AllocationChanged(bool indexed investing, uint256 assets, uint256 units);
    event ExitFeePaid(uint256 assets);

    constructor(IERC4626 position, RateProviderMiddleware provider, address manager, address recipient, uint256 fee)
        ERC20("Pilot Vault", "PILOT")
        ERC4626(IERC20(position.asset()))
        Ownable(manager)
    {
        if (provider.baseAsset() != asset() || recipient == address(0) || fee > 1e8 || position.decimals() > 77) {
            revert InvalidConfiguration();
        }
        strategy = position;
        positionDecimals = position.decimals();
        rates = provider;
        treasury = recipient;
        exitFee = fee;
    }

    function idle() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    function _value(uint256 units) internal view returns (uint256) {
        return AssetMath.toBase(units, rates.getRate(address(strategy)), positionDecimals, Math.Rounding.Floor);
    }

    function totalAssets() public view override returns (uint256) {
        uint256 units = strategy.balanceOf(address(this));
        return idle() + (units == 0 ? 0 : _value(units));
    }

    function _convertToShares(uint256 assets, Math.Rounding rounding) internal view override returns (uint256) {
        return ShareMath.toShares(assets, totalAssets(), totalSupply(), rounding);
    }

    function _convertToAssets(uint256 shares, Math.Rounding rounding) internal view override returns (uint256) {
        return ShareMath.toAssets(shares, totalAssets(), totalSupply(), rounding);
    }

    function previewDepositPosition(uint256 units) public view returns (uint256) {
        return previewDeposit(_value(units));
    }

    function depositPosition(uint256 units, address receiver, uint256 minShares)
        external
        nonReentrant
        returns (uint256 shares)
    {
        shares = previewDepositPosition(units);
        if (shares == 0 || shares < minShares) revert InsufficientOutput();
        IERC20(address(strategy)).safeTransferFrom(msg.sender, address(this), units);
        _mint(receiver, shares);
        emit PositionDeposited(msg.sender, receiver, units, shares);
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        if (shares == 0) revert InsufficientOutput();
        super._deposit(caller, receiver, assets, shares);
    }

    /// @dev The manager has no arbitrary call or destination parameter.
    function allocate(uint256 assets, uint256 minUnits) external nonReentrant onlyOwner returns (uint256 units) {
        IERC20 base = IERC20(asset());
        base.forceApprove(address(strategy), assets);
        units = strategy.deposit(assets, address(this));
        base.forceApprove(address(strategy), 0);
        if (units == 0 || units < minUnits || _value(units) == 0) revert InsufficientOutput();
        emit AllocationChanged(true, assets, units);
    }

    /// @dev A full unwind remains possible even during an oracle breach.
    function unwind(uint256 units, uint256 minAssets) external nonReentrant onlyOwner returns (uint256 assets) {
        assets = strategy.redeem(units, address(this), address(this));
        if (assets == 0 || assets < minAssets) revert InsufficientOutput();
        emit AllocationChanged(false, assets, units);
    }

    function previewWithdraw(uint256 assets) public view override returns (uint256) {
        return super.previewWithdraw(assets + FeeMath.feeOnRaw(assets, exitFee));
    }

    function _net(uint256 gross) internal view returns (uint256) {
        return gross - FeeMath.feeOnTotal(gross, exitFee);
    }

    function previewRedeem(uint256 shares) public view override returns (uint256) {
        return _net(super.previewRedeem(shares));
    }

    function maxWithdraw(address account) public view override returns (uint256) {
        return _net(Math.min(idle(), convertToAssets(balanceOf(account))));
    }

    function maxRedeem(address account) public view override returns (uint256) {
        uint256 shares = balanceOf(account);
        if (convertToAssets(shares) > idle()) shares = convertToShares(idle());
        return previewRedeem(shares) == 0 ? 0 : shares;
    }

    function _withdraw(address caller, address receiver, address account, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (assets == 0) revert InsufficientOutput();
        // Fee on the actual net payment. Any inverse-rounding dust remains in the vault.
        uint256 fee = FeeMath.feeOnRaw(assets, exitFee);
        super._withdraw(caller, receiver, account, assets, shares);
        if (fee != 0) {
            IERC20(asset()).safeTransfer(treasury, fee);
            emit ExitFeePaid(fee);
        }
    }

    /// @notice Compatibility entry point for IWithdrawerVault. Uses the caller's ordinary allowance.
    function withdrawAsset(address token, uint256 assets, address receiver, address account)
        external
        returns (uint256)
    {
        if (token != asset()) revert InvalidAsset();
        return withdraw(assets, receiver, account);
    }
}
