// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateProviderMiddleware} from "rate-provider/RateProviderMiddleware.sol";
import {StaticCallRateProvider} from "rate-provider/provider/StaticCallRateProvider.sol";
import {BoundedRateOracle} from "asset-rate-oracle/BoundedRateOracle.sol";
import {IBoundedRateOracle} from "asset-rate-oracle/interfaces/IBoundedRateOracle.sol";
import {ERC4626RateSource} from "asset-rate-oracle/sources/ERC4626RateSource.sol";
import {WithdrawalRequest} from "withdrawals/WithdrawalRequest.sol";
import {IWithdrawalRequest} from "withdrawals/interface/IWithdrawalRequest.sol";
import {MinAmountRequestPolicy} from "withdrawals/policies/MinAmountRequestPolicy.sol";
import {BeaconProxyFactory} from "withdrawals/BeaconProxyFactory.sol";
import {Bag} from "withdrawals/Bag.sol";
import {PilotVault} from "./PilotVault.sol";
import {QueueWithdrawer} from "./QueueWithdrawer.sol";

/// @notice Atomic example recipe. Deploy the shared implementations once, then call build for each market.
contract PilotBuilder {
    struct Templates {
        RateProviderMiddleware rates;
        BoundedRateOracle oracle;
        WithdrawalRequest queue;
        BeaconProxyFactory bags;
        Bag bag;
        ERC4626RateSource source;
    }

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

    Templates public templates;
    error InvalidTemplate();
    error UnsafeBand();
    event Built(address indexed vault, address indexed strategy, address queue, address oracle, address rates);

    constructor(Templates memory t) {
        if (
            address(t.rates).code.length == 0 || address(t.oracle).code.length == 0 || address(t.queue).code.length == 0
                || address(t.bags).code.length == 0 || address(t.bag).code.length == 0
                || address(t.source).code.length == 0
        ) revert InvalidTemplate();
        templates = t;
    }

    function build(Market calldata m) external returns (Stack memory s) {
        if (
            m.band.lowerAction != IBoundedRateOracle.BoundAction.Revert
                || m.band.upperAction != IBoundedRateOracle.BoundAction.Revert
        ) revert UnsafeBand();

        s.oracle = BoundedRateOracle(Clones.clone(address(templates.oracle)));
        s.oracle.initialize(address(m.strategy), address(templates.source), m.admin, m.band);
        s.rates = _route(m, s.oracle);
        s.vault = new PilotVault(m.strategy, s.rates, m.manager, m.treasury, m.exitFee);
        s.queue = _queue(m, s.vault);
        emit Built(address(s.vault), address(m.strategy), address(s.queue), address(s.oracle), address(s.rates));
    }

    function _route(Market calldata m, BoundedRateOracle oracle) private returns (RateProviderMiddleware rates) {
        address base = m.strategy.asset();
        uint8 decimals = IERC20Metadata(base).decimals();
        address position = address(m.strategy);
        // ERC4626RateSource already returns raw underlying units per whole strategy share.
        StaticCallRateProvider adapter = new StaticCallRateProvider(
            position, address(oracle), abi.encodeCall(oracle.getPrice, (position)), decimals, decimals
        );
        rates = RateProviderMiddleware(Clones.clone(address(templates.rates)));
        rates.initialize(base, address(this));
        rates.setProvider(position, adapter, position);
        bytes32 manager = rates.ROUTE_MANAGER_ROLE();
        bytes32 admin = rates.DEFAULT_ADMIN_ROLE();
        rates.grantRole(manager, m.admin);
        rates.grantRole(admin, m.admin);
        rates.renounceRole(manager, address(this));
        rates.renounceRole(admin, address(this));
    }

    function _queue(Market calldata m, PilotVault vault) private returns (WithdrawalRequest queue) {
        queue = WithdrawalRequest(Clones.clone(address(templates.queue)));
        BeaconProxyFactory bags = BeaconProxyFactory(Clones.clone(address(templates.bags)));
        bags.initialize(address(templates.bag), m.admin, address(queue), m.admin);
        queue.initialize(
            IWithdrawalRequest.InitializeParams({
                token: address(vault),
                name: "Pilot Withdrawal",
                symbol: "pwNFT",
                defaultAdmin: m.admin,
                resolver: m.resolver,
                configurationManager: m.admin,
                pauser: m.admin,
                bagFactory: address(bags),
                withdrawer: address(new QueueWithdrawer(vault, address(queue))),
                requestPolicy: address(new MinAmountRequestPolicy(m.minRequest)),
                maxDataLength: 0
            })
        );
    }
}
