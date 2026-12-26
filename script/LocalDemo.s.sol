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
import {PilotBuilder} from "../src/PilotBuilder.sol";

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
abstract contract PilotRecipe is StdCheatsSafe {
    function deployBuilder() internal returns (PilotBuilder) {
        PilotBuilder.Templates memory t = PilotBuilder.Templates({
            rates: RateProviderMiddleware(deployCode("RateProviderMiddleware.sol:RateProviderMiddleware")),
            oracle: BoundedRateOracle(deployCode("BoundedRateOracle.sol:BoundedRateOracle")),
            source: ERC4626RateSource(deployCode("ERC4626RateSource.sol:ERC4626RateSource")),
            queue: WithdrawalRequest(deployCode("WithdrawalRequest.sol:WithdrawalRequest")),
            bags: BeaconProxyFactory(deployCode("BeaconProxyFactory.sol:BeaconProxyFactory")),
            bag: Bag(payable(deployCode("Bag.sol:Bag")))
        });
        return PilotBuilder(deployCode("PilotBuilder.sol:PilotBuilder", abi.encode(t)));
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

/// @notice In-memory demonstration. No RPC, keys or broadcast required.
contract LocalDemo is Script, PilotRecipe {
    function run() external {
        address operator = address(0xBEEF);
        DemoUSD base = new DemoUSD();
        DemoStrategy strategy = new DemoStrategy(base);
        PilotBuilder builder = deployBuilder();
        vm.startPrank(operator);
        PilotBuilder.Stack memory s = builder.build(
            PilotBuilder.Market({
                strategy: strategy,
                admin: operator,
                manager: operator,
                resolver: operator,
                treasury: address(0xFEE),
                exitFee: 1e6,
                minRequest: 1e6,
                band: demoBand()
            })
        );
        base.mint(operator, 1000e6);
        base.approve(address(s.vault), 1000e6);
        s.vault.deposit(1000e6, operator);
        uint256 units = s.vault.allocate(900e6, 900e18);
        base.mint(address(strategy), 18e6);
        console2.log("NAV after yield (raw)", s.vault.totalAssets());
        console2.log("Idle (raw)", s.vault.idle());
        s.vault.approve(address(s.queue), 500e6);
        uint256 id = s.queue.requestWithdrawal(500e6, operator);
        s.vault.unwind(units, 918e6 - 1);
        uint256 payout = s.vault.previewRedeem(500e6);
        s.queue.resolveWithdrawalRequest(id, address(base), payout);
        address[] memory tokens = new address[](1);
        tokens[0] = address(base);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = payout;
        Bag(payable(s.queue.requests(id).bag)).claim(tokens, payable(operator), amounts);
        s.queue.burn(id);
        require(base.balanceOf(operator) == payout && !s.queue.requestExists(id), "incomplete exit");
        console2.log("Claimed (raw)", payout);
        console2.log("Treasury (raw)", base.balanceOf(address(0xFEE)));
        vm.stopPrank();
    }
}
