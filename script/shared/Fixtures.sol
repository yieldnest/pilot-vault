// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {StdCheatsSafe} from "forge-std/StdCheats.sol";
import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {RateProviderMiddleware} from "rate-provider/RateProviderMiddleware.sol";
import {BoundedRateOracle} from "asset-rate-oracle/BoundedRateOracle.sol";
import {IBoundedRateOracle} from "asset-rate-oracle/interfaces/IBoundedRateOracle.sol";
import {ERC4626RateSource} from "asset-rate-oracle/sources/ERC4626RateSource.sol";
import {Bag} from "withdrawals/Bag.sol";
import {BeaconProxyFactory} from "withdrawals/BeaconProxyFactory.sol";
import {WithdrawalRequest} from "withdrawals/WithdrawalRequest.sol";
import {StackBuilder} from "../../src/shared/StackBuilder.sol";

/// @dev Local fixtures only. Mint and loss simulation are intentionally unrestricted.
contract DemoUSD is ERC20 {
    constructor() ERC20("Demo USD", "DUSD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function lose(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

contract DemoStrategy is ERC4626 {
    constructor(IERC20 base) ERC20("Demo Strategy", "DS") ERC4626(base) {}

    function _decimalsOffset() internal pure override returns (uint8) {
        return 12;
    }
}

/// @dev Forge loads the creation code from artifacts, keeping the example runner small.
abstract contract Fixtures is StdCheatsSafe {
    function deployTemplates() internal returns (StackBuilder.Templates memory t) {
        t = StackBuilder.Templates({
            rates: RateProviderMiddleware(deployCode("RateProviderMiddleware.sol:RateProviderMiddleware")),
            oracle: BoundedRateOracle(deployCode("BoundedRateOracle.sol:BoundedRateOracle")),
            source: ERC4626RateSource(deployCode("ERC4626RateSource.sol:ERC4626RateSource")),
            queue: WithdrawalRequest(deployCode("WithdrawalRequest.sol:WithdrawalRequest")),
            bags: BeaconProxyFactory(deployCode("BeaconProxyFactory.sol:BeaconProxyFactory")),
            bag: Bag(payable(deployCode("Bag.sol:Bag")))
        });
    }

    function demoBand() internal pure returns (IBoundedRateOracle.Config memory) {
        return IBoundedRateOracle.Config({
            upperGrowthRate: 0.1e18,
            lowerGrowthRate: -0.02e18,
            upperMargin: 0.05e18,
            lowerMargin: 0.05e18,
            rollInterval: 1 days,
            upperAction: IBoundedRateOracle.BoundAction.Revert,
            lowerAction: IBoundedRateOracle.BoundAction.Revert
        });
    }
}
