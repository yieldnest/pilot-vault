# YieldNest Pilot Vault · v0.1.0 prototype

Two ERC-4626 prototypes share [rate and queue setup](src/shared/StackBuilder.sol), [NFT settlement](src/shared/QueueWithdrawer.sol) and YieldNest share math. Neither imports the legacy vault.

| Prototype | Deposits | Immediate exits | Code |
|---|---|---|---|
| Single strategy | Base or strategy shares | Idle base only | [Vault](src/single-strategy/PilotVault.sol) · [Builder](src/single-strategy/PilotBuilder.sol) · [Tests](test/single-strategy/Pilot.t.sol) |
| [Multi-strategy guide](src/multi-strategy/README.md) | Base only | Idle base, then up to ten child vaults in order | [Vault](src/multi-strategy/MultiStrategyVault.sol) · [Builder](src/multi-strategy/MultiStrategyBuilder.sol) · [Tests](test/multi-strategy/MultiStrategy.t.sol) |

Both offer a separate resolver-operated NFT withdrawal queue. See [what the builder still had to write](BUILDER-GAPS.md).

This is a local integration experiment. No production deployment, audit or mainnet fork. The demo tokens permit arbitrary minting and simulated losses. Never use them for real funds.

## Run locally

Requires Foundry (tested with Forge 1.11.0), Solidity 0.8.24 and GitHub read access to the YieldNest submodules. From the repository root, initialise **only the top-level submodules**. The withdrawal repository has its own legacy vault submodule which this build does not use.

```sh
git submodule update --init
forge test
forge script script/single-strategy/LocalDemo.s.sol:LocalDemo
forge script script/multi-strategy/MultiDemo.s.sol:MultiDemo
forge build --sizes
```

The [multi-strategy demo](script/multi-strategy/MultiDemo.s.sol) allocates 900 of 1,000 across three child vaults. It pays 700 using 100 idle, 250 from a liquidity-limited vault, 300 from the second vault and 50 from the third.

## Single-strategy walkthrough

The [demo](script/single-strategy/LocalDemo.s.sol) runs entirely in memory. It deploys the implementations, configures a market and exercises the real withdrawal contracts. Once solc is cached, both the tests and script also work with `--offline`. No keys, RPC URL or broadcast required.

| Step | Result in demo USD |
|---|---:|
| Deposit 1,000 and allocate 900 into an ERC-4626 strategy | 100 idle |
| Simulate 18 of strategy yield | 1,017.999100 quoted NAV |
| Queue 500 shares, unwind the full strategy position | 1,017.999999 realised NAV before fees |
| Resolve into the request bag, claim and burn the NFT | 503.960395 claimed |
| Pay treasury a 1% fee on the net payment | 5.039604 paid |

### Builder experience

Deploy a shared `PilotBuilder` with six trusted implementation addresses once. The two rate components are the oracle and middleware. The queue components are the request contract, bag factory and bag. The sixth template is a stateless ERC-4626 rate source. The [shared fixture](script/shared/Fixtures.sol) shows how to obtain each one from Foundry artifacts.

A downstream Solidity client then supplies the following configuration. The strategy determines the underlying base token. The amounts below assume six base decimals.

```solidity
PilotBuilder.Stack memory stack = builder.build(PilotBuilder.Market({
    strategy: strategy,
    admin: governance,
    manager: allocator,
    resolver: settlementOperator,
    treasury: feeRecipient,
    exitFee: 1e6,    // 1% of the net payment, scale 1e8
    minRequest: 1e6, // one PILOT, raw share units
    band: band      // IBoundedRateOracle.Config, growth and margins scaled by 1e18
}));
```

One transaction clones and initialises the bounded oracle, middleware, queue and bag factory, deploys the vault, adapter and policy, wires their permissions and emits `Built`. A reverted setup leaves no partially configured market. The shared templates are trusted inputs. The builder checks for deployed bytecode, not contract identity.

```text
base token ──────────────┐
                         ├── PilotVault ── PILOT shares ── WithdrawalRequest ── NFT
strategy receipt ────────┘       │                              │
                                 │                       QueueWithdrawer
                    manager allocates/unwinds                   │
                                 │                     per-request Bag
                          ERC-4626 strategy                     │
                                                       current NFT owner

NAV reads → RateProviderMiddleware → StaticCallRateProvider
          → BoundedRateOracle → ERC4626RateSource → strategy.convertToAssets
```

### Deposit and value

- Use standard ERC-4626 deposit/mint with the base token, or approve strategy receipts and call `depositPosition(units, receiver, minShares)`. The two inputs mint the same ERC-20 share. There is one fixed strategy.
- NAV counts idle base plus the position converted by `AssetMath`. The provider returns raw base units per **whole** strategy share. The fixture has 18 receipt decimals and six base/share decimals. `ShareMath` uses one virtual unit on each side.
- The manager calls `allocate` or `unwind` with a minimum output. The manager cannot choose an arbitrary target or recipient. Both operations require a trusted exact-transfer asset and strategy.

### Withdraw

1. A direct withdrawal or redemption consumes idle base only. Check `maxWithdraw` or `maxRedeem`. The vault never silently converts a synchronous exit into an NFT.
2. For a queued exit, approve the queue to spend PILOT, then call `requestWithdrawal(shares, receiver)`. The queue holds the shares in supply and mints a transferable request NFT. Each request gets a distinct bag.
3. The manager unwinds positions if needed. The resolver can fill part of the order in net base units or settle the full remaining balance using `vault.previewRedeem(queue.requests(id).amountLocked)`. The adapter uses live prices. The recorded request rate is informational. A stale partial quote may leave a balance.
4. The resolver can also return PILOT shares to the bag, including during an oracle breach. This requires resolver cooperation. The NFT owner calls `Bag.claim` and then `queue.burn(id)` after all locked shares and redeemed assets have cleared.

### Operational boundaries

The demo rejects both upper and lower oracle breaches. A nonzero position with a bad rate can make NAV, previews, new requests and base exits revert. A manager can still unwind at an independently reviewed minimum. The oracle admin must explicitly grant the guardian role before a reviewed rate can be accepted. Anyone can call `updateSnapshot` when eligible. No keeper runs automatically.

The admin controls rate routing, withdrawal configuration, pause permissions and bag upgrades. The builder relinquishes its temporary middleware roles. The queue pause stops new requests and permits settlement. It does not pause the vault. Separate production governance, a complete liquidity policy and independent review remain necessary.
