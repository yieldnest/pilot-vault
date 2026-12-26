// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626, IERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ShareMath} from "vault-math/ShareMath.sol";
import {RateProviderMiddleware} from "rate-provider/RateProviderMiddleware.sol";

/// @notice Yearn-inspired allocator for trusted, fee-free ERC-4626 vaults sharing one asset.
/// @dev NAV is live. Debt checkpoints attribute P&L without delaying its effect on share prices.
contract MultiStrategyVault is ERC4626, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Position {
        bool active;
        uint256 maxDebt;
        uint256 currentDebt;
        uint256 lastReport;
    }
    uint256 public constant MAX_STRATEGIES = 10;
    RateProviderMiddleware public immutable rates;
    mapping(IERC4626 => Position) public strategies;
    IERC4626[] private queue;
    address public manager;
    uint256 public minimumIdle;
    uint256 public totalDebt;
    bool public shutdown;

    error InvalidStrategy();
    error InvalidQueue();
    error Unauthorized();
    error LimitExceeded();
    error SettlementMismatch();
    event StrategyConfigured(IERC4626 indexed strategy, uint256 cap, bool active);
    event Report(IERC4626 indexed strategy, uint256 gain, uint256 loss, uint256 debt);
    event DebtUpdated(IERC4626 indexed strategy, uint256 oldDebt, uint256 newDebt);
    event QueueUpdated(IERC4626[] order);
    event ManagerUpdated(address manager);
    event MinimumIdleUpdated(uint256 amount);
    event Shutdown();

    constructor(IERC20 base, RateProviderMiddleware router, address allocator)
        ERC20("Pilot Multi Strategy", "mPILOT")
        ERC4626(base)
        Ownable(msg.sender)
    {
        rates = router;
        setManager(allocator);
    }

    function setManager(address allocator) public onlyOwner {
        manager = allocator;
        emit ManagerUpdated(allocator);
    }

    function setMinimumIdle(uint256 amount) external onlyOwner {
        minimumIdle = amount;
        emit MinimumIdleUpdated(amount);
    }

    function stopDeposits() external onlyOwner {
        shutdown = true;
        emit Shutdown();
    }

    function addStrategy(IERC4626 child, uint256 cap) external onlyOwner {
        if (
            queue.length >= MAX_STRATEGIES || address(child) == address(this) || strategies[child].active
                || child.asset() != asset() || rates.getRate(address(child)) == 0
        ) revert InvalidStrategy();
        strategies[child] = Position(true, cap, 0, block.timestamp);
        queue.push(child);
        emit StrategyConfigured(child, cap, true);
    }

    function setMaxDebt(IERC4626 child, uint256 cap) external onlyOwner {
        if (!strategies[child].active) revert InvalidStrategy();
        strategies[child].maxDebt = cap;
        emit StrategyConfigured(child, cap, true);
    }

    function removeStrategy(IERC4626 child) external onlyOwner {
        Position memory p = strategies[child];
        if (!p.active || p.currentDebt != 0 || child.balanceOf(address(this)) != 0) revert InvalidStrategy();
        uint256 i;
        while (queue[i] != child) ++i;
        for (; i + 1 < queue.length; ++i) queue[i] = queue[i + 1];
        queue.pop();
        delete strategies[child];
        emit StrategyConfigured(child, 0, false);
    }

    function withdrawalQueue() external view returns (IERC4626[] memory) {
        return queue;
    }

    function setWithdrawalQueue(IERC4626[] calldata order) external onlyOwner {
        if (order.length != queue.length) revert InvalidQueue();
        for (uint256 i; i < order.length; ++i) {
            if (!strategies[order[i]].active) revert InvalidQueue();
            for (uint256 j; j < i; ++j) if (order[i] == order[j]) revert InvalidQueue();
        }
        queue = order;
        emit QueueUpdated(order);
    }

    function idle() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    function positionValue(IERC4626 child) public view returns (uint256) {
        uint256 shares = child.balanceOf(address(this));
        if (shares == 0) return 0;
        // Check the bounded unit price, then quote all shares at once to avoid unit truncation.
        if (rates.getRate(address(child)) == 0) revert InvalidStrategy();
        return child.convertToAssets(shares);
    }

    function totalAssets() public view override returns (uint256 nav) {
        nav = idle();
        for (uint256 i; i < queue.length; ++i) nav += positionValue(queue[i]);
    }

    function _convertToShares(uint256 assets, Math.Rounding rounding) internal view override returns (uint256) {
        return ShareMath.toShares(assets, totalAssets(), totalSupply(), rounding);
    }

    function _convertToAssets(uint256 shares, Math.Rounding rounding) internal view override returns (uint256) {
        return ShareMath.toAssets(shares, totalAssets(), totalSupply(), rounding);
    }

    function processReport(IERC4626 child) external nonReentrant returns (uint256 gain, uint256 loss) {
        if (!strategies[child].active) revert InvalidStrategy();
        return _checkpoint(child, strategies[child].currentDebt);
    }

    function _checkpoint(IERC4626 child, uint256 expected) private returns (uint256 gain, uint256 loss) {
        Position storage p = strategies[child];
        uint256 value = positionValue(child);
        if (value >= expected) gain = value - expected;
        else loss = expected - value;
        totalDebt = totalDebt - p.currentDebt + value;
        p.currentDebt = value;
        p.lastReport = block.timestamp;
        emit Report(child, gain, loss, value);
    }

    /// @dev Absolute targets in underlying units. A zero target redeems even sub-unit share dust.
    function updateDebt(IERC4626 child, uint256 target) external nonReentrant {
        if (msg.sender != manager && msg.sender != owner()) revert Unauthorized();
        Position storage p = strategies[child];
        if (!p.active) revert InvalidStrategy();
        uint256 value = positionValue(child);
        if (target > value) {
            uint256 amount = target - value;
            if (
                shutdown || target > p.maxDebt || amount > idle() || idle() - amount < minimumIdle
                    || amount > child.maxDeposit(address(this))
            ) revert LimitExceeded();
            IERC20 token = IERC20(asset());
            uint256 beforeBalance = idle();
            token.forceApprove(address(child), amount);
            uint256 shares = child.deposit(amount, address(this));
            token.forceApprove(address(child), 0);
            if (shares == 0 || beforeBalance - idle() != amount || positionValue(child) + 1 < target) {
                revert SettlementMismatch();
            }
            _checkpoint(child, p.currentDebt + amount);
            emit DebtUpdated(child, value, p.currentDebt);
        } else if (target < value || (target == 0 && child.balanceOf(address(this)) > 0)) {
            _pull(child, value - target, value);
        } else {
            _checkpoint(child, p.currentDebt);
        }
    }

    /// @notice After shutdown, recover an entire frozen position to the vault without using the oracle.
    function emergencyExit(IERC4626 child, uint256 minimumAssets) external onlyOwner nonReentrant {
        if (!shutdown || !strategies[child].active || minimumAssets == 0) revert LimitExceeded();
        uint256 beforeBalance = idle();
        uint256 debt = strategies[child].currentDebt;
        child.redeem(child.balanceOf(address(this)), address(this), address(this));
        uint256 received = idle() - beforeBalance;
        if (received < minimumAssets || child.balanceOf(address(this)) != 0) revert SettlementMismatch();
        totalDebt -= debt;
        strategies[child].currentDebt = 0;
        strategies[child].lastReport = block.timestamp;
        emit Report(child, received > debt ? received - debt : 0, received < debt ? debt - received : 0, 0);
        emit DebtUpdated(child, debt, 0);
    }

    function _pull(IERC4626 child, uint256 amount, uint256 value) private {
        if (amount > child.maxWithdraw(address(this))) revert LimitExceeded();
        uint256 beforeBalance = idle();
        _checkpoint(child, strategies[child].currentDebt);
        if (amount == value && child.maxRedeem(address(this)) >= child.balanceOf(address(this))) {
            child.redeem(child.balanceOf(address(this)), address(this), address(this));
        } else {
            child.withdraw(amount, address(this), address(this));
        }
        if (idle() - beforeBalance != amount) revert SettlementMismatch();
        _checkpoint(child, value - amount);
        uint256 remaining = strategies[child].currentDebt;
        if (remaining + 1 < value - amount) revert SettlementMismatch();
        emit DebtUpdated(child, value, remaining);
    }

    function liquidAssets() public view returns (uint256 liquid) {
        liquid = idle();
        for (uint256 i; i < queue.length; ++i) {
            IERC4626 child = queue[i];
            uint256 value = positionValue(child);
            if (value > 0) liquid += Math.min(value, child.maxWithdraw(address(this)));
        }
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (shutdown) return 0;
        try this.totalAssets() returns (uint256) {
            return type(uint256).max;
        } catch {
            return 0;
        }
    }

    function maxMint(address account) public view override returns (uint256) {
        return maxDeposit(account);
    }

    function maxWithdraw(address account) public view override returns (uint256) {
        try this.liquidAssets() returns (uint256 liquid) {
            return Math.min(convertToAssets(balanceOf(account)), liquid);
        } catch {
            return 0;
        }
    }

    function maxRedeem(address account) public view override returns (uint256) {
        try this.liquidAssets() returns (uint256 liquid) {
            uint256 shares = balanceOf(account);
            return convertToAssets(shares) <= liquid ? shares : convertToShares(liquid);
        } catch {
            return 0;
        }
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        if (shares == 0) revert SettlementMismatch();
        super._deposit(caller, receiver, assets, shares);
    }

    function _withdraw(address caller, address receiver, address account, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        uint256 cash = idle();
        for (uint256 i; i < queue.length && cash < assets; ++i) {
            IERC4626 child = queue[i];
            uint256 value = positionValue(child);
            if (value == 0) continue;
            uint256 take = Math.min(assets - cash, Math.min(value, child.maxWithdraw(address(this))));
            if (take > 0) _pull(child, take, value);
            cash += take;
        }
        if (cash < assets) revert LimitExceeded();
        super._withdraw(caller, receiver, account, assets, shares);
    }
}
