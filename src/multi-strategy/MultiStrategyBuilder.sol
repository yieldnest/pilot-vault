// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {
    StackBuilder,
    IERC4626,
    IBoundedRateOracle,
    RateProviderMiddleware,
    BoundedRateOracle,
    WithdrawalRequest
} from "../shared/StackBuilder.sol";
import {MultiStrategyVault, IERC20} from "./MultiStrategyVault.sol";

/// @dev Keep vault creation bytecode out of the builder's deployed runtime.
contract MultiVaultDeployer {
    function deploy(IERC20 base, RateProviderMiddleware rates, address manager)
        external
        returns (MultiStrategyVault vault)
    {
        vault = new MultiStrategyVault(base, rates, manager);
        vault.transferOwnership(msg.sender);
    }
}

contract MultiStrategyBuilder is StackBuilder {
    MultiVaultDeployer private immutable deployer = new MultiVaultDeployer();

    struct Allocation {
        IERC4626 strategy;
        uint256 cap;
        IBoundedRateOracle.Config band;
    }

    struct Market {
        IERC20 base;
        address admin;
        address manager;
        address resolver;
        uint256 minimumIdle;
        uint256 minRequest;
        Allocation[] allocations;
    }

    struct Stack {
        MultiStrategyVault vault;
        RateProviderMiddleware rates;
        BoundedRateOracle[] oracles;
        WithdrawalRequest queue;
    }
    event Built(address indexed vault, address queue, address rates);
    constructor(Templates memory t) StackBuilder(t) {}

    function build(Market calldata m) external returns (Stack memory s) {
        s.rates = _newRates(address(m.base));
        s.vault = deployer.deploy(m.base, s.rates, m.manager);
        s.vault.setMinimumIdle(m.minimumIdle);
        s.oracles = new BoundedRateOracle[](m.allocations.length);
        for (uint256 i; i < m.allocations.length; ++i) {
            Allocation calldata a = m.allocations[i];
            s.oracles[i] = _route(s.rates, a.strategy, m.admin, a.band);
            s.vault.addStrategy(a.strategy, a.cap);
        }
        _handoff(s.rates, m.admin);
        s.vault.transferOwnership(m.admin);
        s.queue = _queue(s.vault, m.admin, m.resolver, m.minRequest);
        emit Built(address(s.vault), address(s.queue), address(s.rates));
    }
}
