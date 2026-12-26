// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Fixtures, DemoUSD, DemoStrategy} from "../shared/Fixtures.sol";
import {MultiStrategyBuilder, MultiStrategyVault, IERC4626} from "../../src/multi-strategy/MultiStrategyBuilder.sol";

contract LimitedStrategy is DemoStrategy {
    uint256 public limit = type(uint256).max;
    constructor(DemoUSD token) DemoStrategy(token) {}

    function setLimit(uint256 amount) external {
        limit = amount;
    }

    function maxWithdraw(address account) public view override returns (uint256) {
        uint256 available = super.maxWithdraw(account);
        return limit < available ? limit : available;
    }

    function maxRedeem(address account) public view override returns (uint256) {
        return super.maxWithdraw(account) > limit ? convertToShares(limit) : balanceOf(account);
    }
}

abstract contract MultiRecipe is Fixtures {
    DemoUSD internal base;
    LimitedStrategy internal first;
    DemoStrategy internal second;
    DemoStrategy internal third;
    MultiStrategyBuilder.Stack internal stack;
    MultiStrategyVault internal vault;

    function setupMarket(address admin, address manager, address resolver) internal {
        base = new DemoUSD();
        first = new LimitedStrategy(base);
        second = new DemoStrategy(base);
        third = new DemoStrategy(base);
        MultiStrategyBuilder builder = MultiStrategyBuilder(
            deployCode("MultiStrategyBuilder.sol:MultiStrategyBuilder", abi.encode(deployTemplates()))
        );
        MultiStrategyBuilder.Allocation[] memory positions = new MultiStrategyBuilder.Allocation[](3);
        positions[0] = MultiStrategyBuilder.Allocation(first, 600e6, demoBand());
        positions[1] = MultiStrategyBuilder.Allocation(second, 500e6, demoBand());
        positions[2] = MultiStrategyBuilder.Allocation(third, 300e6, demoBand());
        stack = builder.build(MultiStrategyBuilder.Market(base, admin, manager, resolver, 100e6, 1e6, positions));
        vault = stack.vault;
    }

    function fundAndAllocate(address user) internal {
        base.mint(user, 1000e6);
        base.approve(address(vault), 1000e6);
        vault.deposit(1000e6, user);
        vault.updateDebt(first, 500e6);
        vault.updateDebt(second, 300e6);
        vault.updateDebt(third, 100e6);
    }
}

contract MultiDemo is Script, MultiRecipe {
    function run() external {
        address operator = address(0xBEEF);
        setupMarket(operator, operator, operator);
        vm.startPrank(operator);
        fundAndAllocate(operator);
        console2.log("Idle before withdrawal", vault.idle() / 1e6);
        first.setLimit(250e6);
        vault.withdraw(700e6, operator, operator);
        require(vault.totalAssets() == 300e6 && base.balanceOf(operator) == 700e6, "exit failed");
        console2.log("Paid", base.balanceOf(operator) / 1e6);
        console2.log("Remaining in first", vault.positionValue(first) / 1e6);
        console2.log("Remaining in second", vault.positionValue(second) / 1e6);
        console2.log("Remaining in third", vault.positionValue(third) / 1e6);
        vm.stopPrank();
    }
}
