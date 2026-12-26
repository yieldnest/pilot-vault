// SPDX-License-Identifier: BSD-3-Clause
pragma solidity 0.8.24;

import {StackBuilder} from "../../src/shared/StackBuilder.sol";
import {Test} from "forge-std/Test.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IBoundedRateOracle} from "asset-rate-oracle/interfaces/IBoundedRateOracle.sol";
import {IProvider} from "rate-provider/IProvider.sol";
import {IBag} from "withdrawals/interface/IBag.sol";
import {Bag} from "withdrawals/Bag.sol";
import {WithdrawalRequest} from "withdrawals/WithdrawalRequest.sol";
import {IWithdrawalRequest} from "withdrawals/interface/IWithdrawalRequest.sol";
import {MinAmountRequestPolicy} from "withdrawals/policies/MinAmountRequestPolicy.sol";
import {PilotVault} from "../../src/single-strategy/PilotVault.sol";
import {PilotBuilder} from "../../src/single-strategy/PilotBuilder.sol";
import {QueueWithdrawer} from "../../src/shared/QueueWithdrawer.sol";
import {DemoUSD, DemoStrategy, PilotRecipe} from "../../script/single-strategy/LocalDemo.s.sol";

contract PilotTest is Test, PilotRecipe {
    DemoUSD base;
    DemoStrategy position;
    PilotBuilder builder;
    PilotBuilder.Stack s;
    PilotVault v;
    WithdrawalRequest q;
    address constant RESOLVER = address(0xB0B);
    address constant TREASURY = address(0xFEE);
    address constant ALICE = address(0xA11CE);

    function market() internal view returns (PilotBuilder.Market memory) {
        return PilotBuilder.Market({
            strategy: position,
            admin: address(this),
            manager: address(this),
            resolver: RESOLVER,
            treasury: TREASURY,
            exitFee: 1e6,
            minRequest: 1e6,
            band: demoBand()
        });
    }

    function setUp() public {
        base = new DemoUSD();
        position = new DemoStrategy(base);
        builder = deployBuilder();
        s = builder.build(market());
        v = s.vault;
        q = s.queue;
        base.mint(address(this), 2000e6);
        base.approve(address(v), type(uint256).max);
        v.deposit(1000e6, address(this));
    }

    function request(uint256 shares) internal returns (uint256) {
        v.approve(address(q), shares);
        return q.requestWithdrawal(shares, address(this));
    }

    function resolve(uint256 id, address asset, uint256 amount) internal returns (uint256) {
        vm.prank(RESOLVER);
        return q.resolveWithdrawalRequest(id, asset, amount);
    }

    function claim(Bag bag, address owner, address token, uint256 amount) internal {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        vm.prank(owner);
        bag.claim(tokens, payable(owner), amounts);
    }

    function testRecipeIsolatedRolesAndRoutes() public {
        assertEq(v.decimals(), 6);
        assertEq(position.decimals(), 18);
        assertEq(s.rates.getRate(address(base)), 1e6);
        assertEq(s.rates.getRate(address(position)), 1e6);
        assertFalse(s.rates.hasRole(0, address(builder)));
        assertFalse(s.rates.hasRole(s.rates.ROUTE_MANAGER_ROLE(), address(builder)));
        assertTrue(s.rates.hasRole(s.rates.ROUTE_MANAGER_ROLE(), address(this)));
        assertTrue(q.hasRole(q.RESOLVER_ROLE(), RESOLVER));
        assertFalse(q.hasRole(q.RESOLVER_ROLE(), address(this)));
        assertEq(address(q.token()), address(v));
        PilotBuilder.Stack memory other = builder.build(market());
        assertNotEq(address(other.queue), address(q));
        assertNotEq(address(other.rates), address(s.rates));
        assertEq(other.vault.totalAssets(), 0);
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, ALICE));
        s.rates.getRate(ALICE);
    }

    function testDepositPositionAndMint() public {
        base.approve(address(position), 100e6);
        position.deposit(100e6, address(this));
        position.approve(address(v), 100e18);
        assertEq(v.previewDepositPosition(100e18), 100e6);
        vm.expectRevert(PilotVault.InsufficientOutput.selector);
        v.depositPosition(100e18, ALICE, 100e6 + 1);
        assertEq(v.depositPosition(100e18, ALICE, 100e6), 100e6);
        assertEq(v.totalAssets(), 1100e6);
        assertEq(v.balanceOf(ALICE), 100e6);
        assertEq(v.mint(10e6, ALICE), 10e6);
        assertEq(v.totalAssets(), 1110e6);
    }

    function testGainsRoundingAndUnwind() public {
        uint256 units = v.allocate(900e6, 900e18);
        assertEq(base.allowance(address(v), address(position)), 0);
        assertEq(v.totalAssets(), 1000e6);
        assertEq(v.idle(), 100e6);
        base.mint(address(position), 18e6);
        // Price of one whole position share is rounded down before the portfolio is valued.
        assertEq(s.rates.getRate(address(position)), 1_019_999);
        assertEq(v.totalAssets(), 1_017_999_100);
        assertEq(v.unwind(units, 918e6 - 1), 918e6 - 1);
        assertEq(v.totalAssets(), 1_017_999_999);
    }

    function testUpperBreachFreezesPricingUntilExplicitAcceptance() public {
        v.allocate(500e6, 500e18);
        base.mint(address(position), 100e6);
        vm.expectPartialRevert(IBoundedRateOracle.RateAboveUpperBound.selector);
        v.deposit(1e6, address(this));
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        s.oracle.acceptRate(1199999, 1200000);
        s.oracle.grantRole(s.oracle.GUARDIAN_ROLE(), ALICE);
        vm.startPrank(ALICE);
        vm.expectPartialRevert(IBoundedRateOracle.RateOutsideAcceptedRange.selector);
        s.oracle.acceptRate(1e6, 1100000);
        s.oracle.acceptRate(1199999, 1200000);
        vm.stopPrank();
        assertGt(v.totalAssets(), 1099e6);
    }

    function testLossBlocksPricingButNotFullUnwind() public {
        uint256 units = v.allocate(500e6, 500e18);
        base.lose(address(position), 100e6);
        vm.expectPartialRevert(IBoundedRateOracle.RateBelowLowerBound.selector);
        v.previewRedeem(100e6);
        v.unwind(units, 400e6);
        assertEq(v.totalAssets(), 900e6);
        assertLt(v.convertToAssets(100e6), 100e6);
    }

    function testManagerAndSlippage() public {
        vm.prank(ALICE);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        v.allocate(100e6, 0);
        vm.expectRevert(PilotVault.InsufficientOutput.selector);
        v.allocate(100e6, 101e18);
        assertEq(v.idle(), 1000e6);
        v.allocate(100e6, 100e18);
        vm.expectRevert(PilotVault.InsufficientOutput.selector);
        v.unwind(100e18, 101e6);
        assertEq(position.balanceOf(address(v)), 100e18);
    }

    function testWithdrawalApprovalAndFee() public {
        vm.expectRevert(PilotVault.InvalidAsset.selector);
        v.withdrawAsset(address(position), 1, ALICE, address(this));
        vm.prank(ALICE);
        vm.expectRevert();
        v.withdrawAsset(address(base), 100e6, ALICE, address(this));
        v.approve(ALICE, 101e6);
        vm.prank(ALICE);
        assertEq(v.withdrawAsset(address(base), 100e6, ALICE, address(this)), 101e6);
        assertEq(v.allowance(address(this), ALICE), 0);
        assertEq(base.balanceOf(TREASURY), 1e6);
        assertEq(base.balanceOf(ALICE), 100e6);
        assertEq(v.totalSupply(), 899e6);
    }

    function testQueuePartialTransferFinalClaim() public {
        v.allocate(900e6, 900e18);
        uint256 id = request(500e6);
        assertEq(q.requests(id).rateAtRequest, 1e6);
        assertEq(v.totalSupply(), 1000e6);
        assertEq(v.maxWithdraw(address(q)), 99_009_900);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        q.resolveWithdrawalRequest(id, address(base), 1e6);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxWithdraw.selector);
        resolve(id, address(base), 100e6);
        assertEq(resolve(id, address(base), 50e6), 50_500_000);
        assertEq(q.requests(id).amountLocked, 449_500_000);
        assertEq(v.allowance(address(q), address(q.withdrawer())), 0);
        q.transferFrom(address(this), ALICE, id);
        v.unwind(900e18, 900e6);
        uint256 remaining = q.requests(id).amountLocked;
        uint256 amount = q.withdrawer().convertToAssets(id, address(base), remaining);
        assertEq(resolve(id, address(base), amount), remaining);
        assertEq(q.requests(id).amountLocked, 0);
        vm.prank(ALICE);
        vm.expectPartialRevert(IWithdrawalRequest.RequestNotBurnable.selector);
        q.burn(id);
        Bag bag = Bag(payable(q.requests(id).bag));
        vm.expectPartialRevert(IBag.NotRequestOwner.selector);
        claim(bag, address(this), address(base), 1);
        claim(bag, ALICE, address(base), 50e6 + amount);
        assertEq(base.balanceOf(ALICE), 50e6 + amount);
        vm.prank(ALICE);
        q.burn(id);
        assertFalse(q.requestExists(id));
    }

    function testEscrowsCannotSpendEachOther() public {
        uint256 first = request(100e6);
        uint256 second = request(300e6);
        vm.expectRevert();
        resolve(first, address(base), 200e6);
        assertEq(q.requests(first).amountLocked, 100e6);
        assertEq(q.requests(second).amountLocked, 300e6);
        assertEq(v.balanceOf(address(q)), 400e6);
        assertEq(v.allowance(address(q), address(q.withdrawer())), 0);
    }

    function testPauseStopsNewRequestsButAllowsShareReturnDuringAnomaly() public {
        uint256 id = request(100e6);
        q.pause();
        vm.expectRevert();
        q.requestWithdrawal(1e6, address(this));
        v.allocate(500e6, 500e18);
        base.lose(address(position), 100e6);
        assertEq(resolve(id, address(v), 100e6), 100e6);
        claim(Bag(payable(q.requests(id).bag)), address(this), address(v), 100e6);
        q.burn(id);
        assertEq(v.balanceOf(address(this)), 1000e6);
    }

    function testQueueConstraints() public {
        vm.expectPartialRevert(MinAmountRequestPolicy.AmountBelowMinimum.selector);
        q.requestWithdrawal(1, address(this));
        uint256 id = request(10e6);
        vm.expectRevert(QueueWithdrawer.InvalidAsset.selector);
        resolve(id, address(position), 1);
        QueueWithdrawer adapter = QueueWithdrawer(address(q.withdrawer()));
        vm.expectRevert(QueueWithdrawer.InvalidCaller.selector);
        adapter.withdrawAsset(id, address(base), 1, ALICE, address(q));
    }

    function testFuzzExitAccounting(uint256 raw) public {
        uint256 amount = bound(raw, 1, v.maxWithdraw(address(this)));
        uint256 shares = v.previewWithdraw(amount);
        assertEq(v.withdraw(amount, ALICE, address(this)), shares);
        assertEq(base.balanceOf(ALICE), amount);
        assertEq(base.balanceOf(TREASURY), (amount + 99) / 100);
        assertEq(v.totalAssets(), v.totalSupply());
    }

    function testOracleGrowthAndSnapshot() public {
        uint256 beforeRoll = s.oracle.referenceTimestamp();
        v.allocate(500e6, 500e18);
        base.mint(address(position), 10e6);
        s.oracle.updateSnapshot();
        assertEq(s.oracle.referenceTimestamp(), beforeRoll);
        vm.warp(beforeRoll + 365 days);
        (uint256 low, uint256 high) = s.oracle.bounds();
        assertEq(low, 931000);
        assertEq(high, 1155000);
        s.oracle.updateSnapshot();
        assertEq(s.oracle.referenceRate(), 1_019_999);
        assertEq(s.oracle.referenceTimestamp(), block.timestamp);
    }

    function testFinalFillUsesAllSharesDespiteFeeRounding() public {
        uint256 shares = 101e6 + 1;
        uint256 id = request(shares);
        uint256 net = v.previewRedeem(shares);
        assertLt(v.previewWithdraw(net), shares);
        assertEq(resolve(id, address(base), net), shares);
        assertEq(q.requests(id).amountLocked, 0);
        assertEq(v.balanceOf(address(q)), 0);
        assertEq(base.balanceOf(q.requests(id).bag), net);
    }

    function testMixedSettlementAndShareReturn() public {
        uint256 id = request(201e6);
        address[] memory tokens = new address[](2);
        tokens[0] = address(base);
        tokens[1] = address(v);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100e6;
        amounts[1] = 100e6;
        vm.prank(RESOLVER);
        uint256[] memory consumed = q.resolveWithdrawalRequest(id, tokens, amounts);
        assertEq(consumed[0], 101e6);
        assertEq(consumed[1], 100e6);
        assertEq(q.requests(id).amountLocked, 0);
        Bag(payable(q.requests(id).bag)).claim(tokens, payable(ALICE), amounts);
        q.burn(id);
        assertEq(base.balanceOf(ALICE), 100e6);
        assertEq(v.balanceOf(ALICE), 100e6);
    }

    function testBuilderRequiresRevertingBounds() public {
        PilotBuilder.Market memory m = market();
        m.band.lowerAction = IBoundedRateOracle.BoundAction.Cap;
        vm.expectRevert(StackBuilder.UnsafeBand.selector);
        builder.build(m);
    }

    function testFuzzIdleLimits(uint256 investment, uint256 gain) public {
        investment = bound(investment, 1e6, 1000e6);
        gain = bound(gain, 0, investment / 25);
        v.allocate(investment, investment * 1e12);
        base.mint(address(position), gain);
        uint256 liquid = v.idle();
        uint256 shares = v.maxRedeem(address(this));
        if (shares == 0) return;
        uint256 expected = v.previewRedeem(shares);
        assertEq(v.redeem(shares, ALICE, address(this)), expected);
        assertEq(base.balanceOf(ALICE), expected);
        assertEq(v.idle() + base.balanceOf(ALICE) + base.balanceOf(TREASURY), liquid);
        assertEq(position.balanceOf(address(v)), investment * 1e12);
    }

    function testRequestParticipatesInYieldUntilSettlement() public {
        uint256 id = request(100e6);
        uint256 quoteBefore = v.previewRedeem(100e6);
        v.allocate(500e6, 500e18);
        base.mint(address(position), 10e6);
        uint256 quoteAfter = v.previewRedeem(100e6);
        assertGt(quoteAfter, quoteBefore);
        assertEq(q.requests(id).rateAtRequest, 1e6);
        assertEq(resolve(id, address(base), quoteAfter), 100e6);
        assertEq(base.balanceOf(q.requests(id).bag), quoteAfter);
    }

    function testFuzzTwoFillsConserveSharesAndCash(uint256 requested, uint256 first) public {
        requested = bound(requested, 1e6, 1000e6);
        uint256 id = request(requested);
        first = bound(first, 1, v.previewRedeem(requested) / 2);
        uint256 used = resolve(id, address(base), first);
        uint256 left = q.requests(id).amountLocked;
        assertEq(used + left, requested);
        uint256 last = v.previewRedeem(left);
        assertEq(resolve(id, address(base), last), left);
        assertEq(v.balanceOf(address(q)), 0);
        assertEq(v.totalSupply(), 1000e6 - requested);
        address bag = q.requests(id).bag;
        assertEq(base.balanceOf(bag), first + last);
        assertEq(base.balanceOf(bag) + base.balanceOf(TREASURY) + v.idle(), 1000e6);
        assertEq(v.allowance(address(q), address(q.withdrawer())), 0);
    }
}
