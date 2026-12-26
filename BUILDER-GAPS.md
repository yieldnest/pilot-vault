# What a library-only vault builder still needs

## Result

The [single-strategy recipe](src/single-strategy/PilotBuilder.sol) and [multi-strategy recipe](src/multi-strategy/MultiStrategyBuilder.sol) use the same six templates. A builder can change the number, order, bands and caps of compatible child vaults through configuration. Changing from idle-only exits to automatic unwinding required a new vault implementation.

| Code | What the builder had to implement |
|---|---|
| [PilotVault](src/single-strategy/PilotVault.sol) | Two deposit paths, fee policy, idle liquidity and manual strategy moves. |
| [MultiStrategyVault](src/multi-strategy/MultiStrategyVault.sol) | Strategy registry, debt targets, live NAV, reporting, ordered liquidity sourcing and shutdown. |
| [StackBuilder](src/shared/StackBuilder.sol) | Initialise implementations, adapt rate units, hand off roles and connect the NFT queue and escrow. |
| [QueueWithdrawer](src/shared/QueueWithdrawer.sol) | Handle partial fills, exact-share completion and return locked shares. |

The most useful next extraction is a reusable ERC-4626 portfolio module. It should expose live and recorded position values, cash limits, ordered withdrawal quotes and execution with a configurable loss budget. The multi-strategy prototype assumes fee-free exits and allows a single raw unit of rounding per move. Real child vaults with fees or delayed exits need a different policy.

## Single-strategy findings

### What worked without modifying the libraries

| Package | Used here | Boundary |
|---|---|---|
| [vault-math](https://github.com/yieldnest/vault-math/tree/2839c95f2e5bfbb81a8e02d27e91623920d4409d) | AssetMath, ShareMath and FeeMath | Pure calculations. The caller chooses when to measure NAV, which balances count, which direction to round and who collects fees. |
| [asset-rate-oracle](https://github.com/yieldnest/asset-rate-oracle/tree/ee2a4994e605905e10d65d889fcf6901f69931d8) | ERC4626RateSource, BoundedRateOracle, StaticCallRateProvider, RateProviderMiddleware | The merged repository includes the rate-provider implementation. The four provider files matched the standalone checkout at 4d3fcca byte for byte. Both import prefixes point to the merged commit. |
| [yieldnest-vault-withdrawals](https://github.com/yieldnest/yieldnest-vault-withdrawals/tree/16e62fe2ed2710cdfaef482a9e2595e7bc4faa2d) | WithdrawalRequest, MinAmountRequestPolicy, BeaconProxyFactory, Bag and interfaces | Escrow, transferable NFT, minimum size, resolver permissions, partial fills and ownership checks work independently. Liquidity sourcing is external. |
| OpenZeppelin | ERC-20, ERC-4626, Ownable, SafeERC20, ReentrancyGuard, Clones and access controls in dependencies | Provides the base token machinery. The pilot uses a single pinned OpenZeppelin pair across packages. |

The withdrawal package's stock BaseWithdrawer and its older VaultMath import the excluded vault. The Flex strategy at 80ecc9f imports BaseStrategy and VaultLib from it as well. This pilot uses neither path. The ERC-4626 fixture exercises the interface a standalone strategy would need. Existing restaking components were outside the single-strategy experiment.

## Recommended extraction order

### 1. Ship a vault core with a position accounting module

Start with the contents of PilotVault. Encapsulate supported positions, typed units, asset conversion, transaction previews, liquidity limits and consistent pre-operation snapshots. Give every position a mark, an executable exit quote and an immediately withdrawable balance. Define explicit behaviour for stale or invalid routes. Keep ownership of share issuance and the accounting invariant in one place.

**Evidence.** In the demo, the rate source returns 1,019,999 raw units per position share. Multiplying that rounded value by 900 gives 917,999,100. Redeeming all 900 shares produces 917,999,999. The 899-unit discrepancy grows with position size. A position-level quote or higher precision rate can reduce it. A useful test compares marked value with actual proceeds across decimals, exit fees and sizes. See `testGainsRoundingAndUnwind`.

A separate gap is price availability. The pilot skips a broken route only after the position is empty. With exposure, reverting reads can violate ERC-4626 expectations for non-reverting views and maximums. Define a safe public reporting policy independently from whether value-moving operations are allowed. Never silently value an impaired position at zero to keep deposits open.

### 2. Add a standalone withdrawal adapter and a resolver policy

Move the ERC-4626 adapter into the withdrawals package behind a minimal interface. Make the final-fill instruction explicit in shares. Today the adapter infers the remaining shares from a temporary allowance and detects the last fill by equality with a live net quote. A change to approval behaviour or a rate move can change that interpretation.

**Evidence.** With the demo fee, redeeming 101,000,001 raw shares quotes 100,000,000 raw base units. Withdrawing exactly that amount requires only 101,000,000 shares. A naive final fill leaves one share locked, too small to pay a positive amount. The adapter redeems all remaining shares for the final fill. See `testFinalFillUsesAllSharesDespiteFeeRounding`.

The resolver needs an explicit order, reserve target, sources to unwind, a per-period budget, expiry and a user-defined minimum payout. Pending requests participate in yield and losses, have no dedicated reserve and can be overtaken by direct exits. The manager and resolver currently act separately. There is no FIFO guarantee, automatic keeper, unilateral cancellation or ERC-7540 interface.

### 3. Package strategy execution with allocation limits

Expose a standalone strategy interface independent of the legacy vault. Couple it to allocation bands, a minimum idle balance, move limits over time and controlled emergency unwind. The current manager can allocate every idle unit to the fixed destination. The regular vault also accepts receipt deposits, so limits must apply to that route too. Test both paths against the same portfolio invariant. Add a Guard or Safe integration only if arbitrary external calls become necessary.

### 4. Separate fee arithmetic from fee accounting

The pilot uses FeeMath for a net-based exit fee, with possible inverse-rounding dust retained by the vault. Resolve dust policy explicitly and test repeated partial fills. Withdrawal fees use 1e8, performance fees use 1e18. Encode units in the configuration interface. DilutionMath can calculate issuance, but performance fees also need eligible yield, principal flow tracking, loss carryforward, crystallisation and a high-water mark. No performance fee is charged here.

### 5. Turn the recipe into a supported deployment package

Provide versioned, independently installable contracts with package-relative imports, shared dependency pins and a standard deployment manifest. The pilot needs a context-specific remapping for withdrawal imports and a non-recursive submodule checkout. It clones the middleware and oracle with fixed implementations, while the bag beacon remains upgradeable. Make these choices, template verification, metadata, role handoff and emergency controls explicit configuration. Reject configuration that silently skips a required guardian or leaves a privileged factory role.

## Prototype limits and next acceptance test

The fixture uses exact-transfer tokens and an honest strategy. A strategy can misreport its assets or return value, and a bounded rate derived from the strategy itself is not independent verification. Standard base deposits have no explicit minimum-shares parameter. The runner uses local fixtures and trusted roles, with no external market, MEV or operational liveness simulation. Forge lint highlights external-call ordering in allocation and setup. The vault guards state-changing asset flows, but this experiment does not establish safety with adversarial tokens or strategy callbacks.

**Next acceptance test:** give a second team a 6-decimal lending vault and an 18-decimal staking vault. They should be able to deploy both by changing only market configuration, without writing a token contract, adapter, settlement callback or custom price conversion. Require exact-share exit completion, loss handling, liquidity limits and role handoff in both builds.
