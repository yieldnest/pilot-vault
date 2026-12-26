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
import {QueueWithdrawer} from "./QueueWithdrawer.sol";

abstract contract StackBuilder {
    struct Templates {
        RateProviderMiddleware rates;
        BoundedRateOracle oracle;
        WithdrawalRequest queue;
        BeaconProxyFactory bags;
        Bag bag;
        ERC4626RateSource source;
    }

    Templates public templates;
    error InvalidTemplate();
    error UnsafeBand();

    constructor(Templates memory t) {
        if (
            address(t.rates).code.length == 0 || address(t.oracle).code.length == 0 || address(t.queue).code.length == 0
                || address(t.bags).code.length == 0 || address(t.bag).code.length == 0
                || address(t.source).code.length == 0
        ) revert InvalidTemplate();
        templates = t;
    }

    function _newRates(address base) internal returns (RateProviderMiddleware rates) {
        rates = RateProviderMiddleware(Clones.clone(address(templates.rates)));
        rates.initialize(base, address(this));
    }

    function _route(
        RateProviderMiddleware rates,
        IERC4626 strategy,
        address owner,
        IBoundedRateOracle.Config calldata band
    ) internal returns (BoundedRateOracle oracle) {
        if (
            band.lowerAction != IBoundedRateOracle.BoundAction.Revert
                || band.upperAction != IBoundedRateOracle.BoundAction.Revert
        ) revert UnsafeBand();

        oracle = BoundedRateOracle(Clones.clone(address(templates.oracle)));
        oracle.initialize(address(strategy), address(templates.source), owner, band);
        address base = strategy.asset();
        uint8 decimals = IERC20Metadata(base).decimals();
        address position = address(strategy);
        // ERC4626RateSource already returns raw underlying units per whole strategy share.
        StaticCallRateProvider adapter = new StaticCallRateProvider(
            position, address(oracle), abi.encodeCall(oracle.getPrice, (position)), decimals, decimals
        );
        rates.setProvider(position, adapter, position);
    }

    function _handoff(RateProviderMiddleware rates, address owner) internal {
        bytes32 manager = rates.ROUTE_MANAGER_ROLE();
        bytes32 admin = rates.DEFAULT_ADMIN_ROLE();
        rates.grantRole(manager, owner);
        rates.grantRole(admin, owner);
        rates.renounceRole(manager, address(this));
        rates.renounceRole(admin, address(this));
    }

    function _queue(IERC4626 vault, address owner, address resolver, uint256 minRequest)
        internal
        returns (WithdrawalRequest queue)
    {
        queue = WithdrawalRequest(Clones.clone(address(templates.queue)));
        BeaconProxyFactory bags = BeaconProxyFactory(Clones.clone(address(templates.bags)));
        bags.initialize(address(templates.bag), owner, address(queue), owner);
        queue.initialize(
            IWithdrawalRequest.InitializeParams({
                token: address(vault),
                name: "Pilot Withdrawal",
                symbol: "pwNFT",
                defaultAdmin: owner,
                resolver: resolver,
                configurationManager: owner,
                pauser: owner,
                bagFactory: address(bags),
                withdrawer: address(new QueueWithdrawer(vault, address(queue))),
                requestPolicy: address(new MinAmountRequestPolicy(minRequest)),
                maxDataLength: 0
            })
        );
    }
}
