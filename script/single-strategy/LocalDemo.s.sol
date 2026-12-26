// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Fixtures, DemoUSD, DemoStrategy, Bag} from "../shared/Fixtures.sol";
import {PilotBuilder} from "../../src/single-strategy/PilotBuilder.sol";

abstract contract PilotRecipe is Fixtures {
    function deployBuilder() internal returns (PilotBuilder) {
        return PilotBuilder(deployCode("PilotBuilder.sol:PilotBuilder", abi.encode(deployTemplates())));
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
