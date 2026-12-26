// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Bag} from "withdrawals/Bag.sol";
import {
    MultiRecipe,
    MultiStrategyVault,
    DemoUSD,
    DemoStrategy,
    IERC4626
} from "../../script/multi-strategy/MultiDemo.s.sol";

contract MultiStrategyTest is Test, MultiRecipe {
    address constant MANAGER = address(0xF00);
    address constant RESOLVER = address(0xB0B);

    function setUp() public {
        setupMarket(address(this), MANAGER, RESOLVER);
        fundAndAllocate(address(this));
    }

    function testSetup() public view {
        assertEq(vault.owner(), address(this));
        assertEq(vault.manager(), MANAGER);
        assertTrue(stack.rates.hasRole(stack.rates.DEFAULT_ADMIN_ROLE(), address(this)));
        assertEq(stack.oracles.length, 3);
        assertEq(vault.totalDebt(), 900e6);
        assertEq(vault.totalAssets(), 1000e6);
        assertEq(vault.idle(), 100e6);
        assertEq(base.allowance(address(vault), address(first)), 0);
        assertEq(first.balanceOf(address(vault)), 500e18);
    }

    function testCapsAndRoles() public {
        vm.expectRevert(MultiStrategyVault.Unauthorized.selector);
        vm.prank(address(0xBAD));
        vault.updateDebt(first, 0);
        vm.startPrank(MANAGER);
        vm.expectRevert(MultiStrategyVault.LimitExceeded.selector);
        vault.updateDebt(second, 301e6);
        vault.updateDebt(first, 200e6);
        vm.expectRevert(MultiStrategyVault.LimitExceeded.selector);
        vault.updateDebt(second, 501e6);
        vault.updateDebt(second, 500e6);
        vm.expectRevert();
        vault.setMaxDebt(second, 600e6);
        vm.stopPrank();
        vault.setMaxDebt(second, 0);
        vault.updateDebt(second, 400e6);
        assertEq(vault.idle(), 300e6);
    }

    function testRegistry() public {
        DemoStrategy wrong = new DemoStrategy(new DemoUSD());
        vm.expectRevert(MultiStrategyVault.InvalidStrategy.selector);
        vault.addStrategy(wrong, 10);
        vm.expectRevert(MultiStrategyVault.InvalidStrategy.selector);
        vault.addStrategy(first, 0);
        vm.expectRevert(MultiStrategyVault.InvalidStrategy.selector);
        vault.removeStrategy(second);
        vault.updateDebt(second, 0);
        vault.removeStrategy(second);
        assertEq(address(vault.withdrawalQueue()[1]), address(third));
        vm.expectRevert(MultiStrategyVault.InvalidStrategy.selector);
        vault.updateDebt(second, 1);
        vault.addStrategy(second, 100e6);
        vault.updateDebt(second, 100e6);
        assertEq(vault.totalDebt(), 700e6);
    }

    function testQueueMustBePermutation() public {
        IERC4626[] memory order = vault.withdrawalQueue();
        order[0] = third;
        vm.expectRevert(MultiStrategyVault.InvalidQueue.selector);
        vault.setWithdrawalQueue(order);
        order[2] = first;
        vault.setWithdrawalQueue(order);
        vault.withdraw(150e6, address(this), address(this));
        assertEq(vault.positionValue(third), 50e6);
        assertEq(vault.positionValue(first), 500e6);
    }

    function testLimitedLiquidityAndAtomicExit() public {
        first.setLimit(250e6);
        assertEq(vault.maxWithdraw(address(this)), 750e6);
        assertEq(vault.maxRedeem(address(this)), 750e6);
        vm.expectRevert();
        vault.withdraw(751e6, address(this), address(this));
        assertEq(vault.idle(), 100e6);
        vault.withdraw(700e6, address(this), address(this));
        assertEq(vault.positionValue(first), 250e6);
        assertEq(vault.positionValue(second), 0);
        assertEq(vault.positionValue(third), 50e6);
        assertEq(vault.totalDebt(), 300e6);
    }

    function testLiveNAVAndReports() public {
        base.mint(address(first), 10e6);
        base.lose(address(second), 3e6);
        uint256 nav = vault.totalAssets();
        assertApproxEqAbs(nav, 1007e6, 1);
        assertEq(vault.totalDebt(), 900e6);
        (uint256 gain, uint256 loss) = vault.processReport(first);
        assertApproxEqAbs(gain, 10e6, 1);
        assertEq(loss, 0);
        (gain, loss) = vault.processReport(second);
        assertEq(gain, 0);
        assertEq(loss, 3e6);
        assertEq(vault.totalDebt() + vault.idle(), nav);
        vault.updateDebt(first, 0);
        assertEq(first.balanceOf(address(vault)), 0);
        assertEq(vault.totalAssets(), nav);
    }

    function testOracleBreach() public {
        base.mint(address(second), 60e6);
        vm.expectRevert();
        vault.totalAssets();
        vm.expectRevert();
        vault.redeem(1e6, address(this), address(this));
        base.lose(address(second), 60e6);
        assertEq(vault.totalAssets(), 1000e6);
    }

    function testEmergencyExitBoundedByOwnerMinimum() public {
        base.lose(address(first), 50e6);
        assertEq(vault.maxDeposit(address(this)), 0);
        assertEq(vault.maxWithdraw(address(this)), 0);
        vm.expectRevert(MultiStrategyVault.LimitExceeded.selector);
        vault.emergencyExit(first, 450e6);
        vault.stopDeposits();
        vm.expectRevert(MultiStrategyVault.SettlementMismatch.selector);
        vault.emergencyExit(first, 451e6);
        assertEq(first.balanceOf(address(vault)), 500e18);
        vault.emergencyExit(first, 450e6);
        assertEq(vault.totalDebt(), 400e6);
        assertEq(vault.totalAssets(), 950e6);
        assertEq(vault.maxWithdraw(address(this)), 950e6);
        assertEq(vault.maxDeposit(address(this)), 0);
    }

    function testShutdownAllowsExit() public {
        vault.stopDeposits();
        assertEq(vault.maxDeposit(address(this)), 0);
        assertEq(vault.maxMint(address(this)), 0);
        vault.updateDebt(first, 0);
        vm.expectRevert(MultiStrategyVault.LimitExceeded.selector);
        vault.updateDebt(first, 100e6);
        vault.redeem(1000e6, address(this), address(this));
        assertEq(vault.totalDebt(), 0);
        assertEq(base.balanceOf(address(this)), 1000e6);
    }

    function testNFTResolutionWhenLiquidityReturns() public {
        first.setLimit(0);
        vault.approve(address(stack.queue), 700e6);
        uint256 id = stack.queue.requestWithdrawal(700e6, address(this));
        vm.startPrank(RESOLVER);
        vm.expectRevert();
        stack.queue.resolveWithdrawalRequest(id, address(base), 700e6);
        first.setLimit(500e6);
        stack.queue.resolveWithdrawalRequest(id, address(base), 700e6);
        vm.stopPrank();
        address[] memory tokens = new address[](1);
        tokens[0] = address(base);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 700e6;
        Bag(payable(stack.queue.requests(id).bag)).claim(tokens, payable(address(this)), amounts);
        stack.queue.burn(id);
        assertEq(base.balanceOf(address(this)), 700e6);
        assertEq(vault.totalAssets(), 300e6);
    }

    function testFuzzConservation(uint256 limit, uint256 assets) public {
        limit = bound(limit, 0, 500e6);
        first.setLimit(limit);
        assets = bound(assets, 1, 500e6 + limit);
        vault.withdraw(assets, address(this), address(this));
        assertEq(vault.idle() + vault.totalDebt(), 1000e6 - assets);
        assertEq(vault.totalAssets() + base.balanceOf(address(this)), 1000e6);
    }
}
