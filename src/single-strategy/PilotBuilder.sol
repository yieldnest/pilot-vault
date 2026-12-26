// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {RateProviderMiddleware} from "rate-provider/RateProviderMiddleware.sol";
import {BoundedRateOracle} from "asset-rate-oracle/BoundedRateOracle.sol";
import {IBoundedRateOracle} from "asset-rate-oracle/interfaces/IBoundedRateOracle.sol";
import {WithdrawalRequest} from "withdrawals/WithdrawalRequest.sol";
import {PilotVault} from "./PilotVault.sol";
import {StackBuilder} from "../shared/StackBuilder.sol";

contract PilotBuilder is StackBuilder {
    struct Market {
        IERC4626 strategy;
        address admin;
        address manager;
        address resolver;
        address treasury;
        uint256 exitFee; // 1e8 = 100%
        uint256 minRequest; // raw PILOT shares
        IBoundedRateOracle.Config band;
    }

    struct Stack {
        PilotVault vault;
        RateProviderMiddleware rates;
        BoundedRateOracle oracle;
        WithdrawalRequest queue;
    }

    event Built(address indexed vault, address indexed strategy, address queue, address oracle, address rates);

    constructor(Templates memory t) StackBuilder(t) {}

    function build(Market calldata m) external returns (Stack memory s) {
        s.rates = _newRates(m.strategy.asset());
        s.oracle = _route(s.rates, m.strategy, m.admin, m.band);
        _handoff(s.rates, m.admin);
        s.vault = new PilotVault(m.strategy, s.rates, m.manager, m.treasury, m.exitFee);
        s.queue = _queue(s.vault, m.admin, m.resolver, m.minRequest);
        emit Built(address(s.vault), address(m.strategy), address(s.queue), address(s.oracle), address(s.rates));
    }
}
