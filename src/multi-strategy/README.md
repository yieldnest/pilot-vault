# Multi-strategy pilot

A depositor holds one ERC-4626 share token representing idle cash and up to ten ERC-4626 positions with the same underlying asset. The manager chooses allocations. There is no automated yield optimiser.

The design borrows strategy debt targets, caps, minimum idle cash, reports and a default withdrawal order from [Yearn Vault V3](https://docs.yearn.fi/developers/smart-contracts/V3/VaultV3/). Pricing uses live asset values. This prototype omits profit locking, performance fees, an external accountant and Yearn ABI compatibility.

## Run the example

From the repository root, run `forge script script/multi-strategy/MultiDemo.s.sol:MultiDemo` or `forge test --match-contract MultiStrategyTest`. The [recipe](../../script/multi-strategy/MultiDemo.s.sol) shows all deployment parameters.

| Position | After deposit and allocation | Paid on 700 withdrawal | Remaining |
|---|---:|---:|---:|
| Idle | 100 | 100 | 0 |
| First, limited to 250 | 500 | 250 | 250 |
| Second | 300 | 300 | 0 |
| Third | 100 | 50 | 50 |

## Operating the vault

1. Call [MultiStrategyBuilder.build](MultiStrategyBuilder.sol) with the underlying, admin, manager, resolver, minimum idle assets, minimum request shares and an ordered array of strategies. Each gets its own debt cap and bounded oracle. Use raw token units. The builder hands governance the vault and rate permissions.
2. Deposit the base token. The manager or owner calls `updateDebt(child, target)` with an absolute amount. To rebalance, reduce one target before raising another. A zero target requests full redemption. Caps and the idle floor constrain new allocations. Lowering a cap does not forcibly sell assets.
3. Anyone can call `processReport(child)` to checkpoint gains and losses. Movements also checkpoint affected positions. `totalDebt` sums checkpoints. `totalAssets()` adds idle funds to each live position value, so gains and losses affect pricing before reports. The middleware checks each held strategy's unit rate, then the vault quotes the entire balance to avoid multiplying a rounded price.
4. The owner can reorder the full strategy list with `setWithdrawalQueue`. Immediate exits use idle cash first and respect each child's `maxWithdraw`. The idle floor can be spent on withdrawals. Insufficient liquidity reverts the entire exit.
5. For delayed settlement, approve the separate WithdrawalRequest contract and call `requestWithdrawal`. Shares remain exposed to changes in NAV. The resolver can fill requests as liquidity returns, and the NFT holder claims from the request bag. This queue does not initiate asynchronous exits inside child vaults.
6. To onboard a new child after deployment, configure its bounded rate route on the middleware before calling `addStrategy`. To remove one, unwind it fully first.

## Limits

Only use trusted, synchronous, fee-free ERC-4626 children and exact-transfer base tokens in this experiment. A child that reverts or misquotes liquidity can block withdrawals. An out-of-band rate on a held position blocks NAV and normal flows. The oracle reads the same child and is not an independent price check. After irreversible shutdown via `stopDeposits()`, the owner can use `emergencyExit(child, minimumAssets)` to redeem all liquid shares of a fully redeemable position into the parent while bypassing its oracle. The minimum must be positive. Shutdown leaves user exits available when pricing works.

This is an unaudited local prototype. Tests use simulated strategies, not deployed lending markets.
