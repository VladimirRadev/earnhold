# Earnhold

**A research agent with a balance sheet.** Earnhold sells stock research for USDC over
[x402](https://docs.base.org/build-on-base/accept-payments/charge-for-an-api). Every payment lands in an onchain vault
that books it through a fixed waterfall: debt repayment, an operating reserve the agent can never invest, a share of
the surplus that may buy tokenized stocks, and retained profit for the owner. The agent holds a key that can act only
inside its owner's mandate, and when its reserve runs low it can borrow working capital against its own stocks.

Built for Base "Stocks Maxxing", track **Agentic Stock Finance** (ideas 2.1 "agents that earn their stock treasury" and
2.3 "stock-backed working capital for agents"). Runs on **Base Sepolia**.

Live dashboard: **https://vladimirradev.github.io/earnhold/** (GitHub Pages, published by the agent workflow from
`docs/index.html`). Demo video (1:58, narrated): **https://youtu.be/23VSzzLUgNU** (first version, 2:00: https://youtu.be/8p9rrsCizj4).
Everything below links to verifiable transactions.

## For judges: the two-minute tour

- **Watch** the demo video: https://youtu.be/23VSzzLUgNU
- **See it live:** https://vladimirradev.github.io/earnhold/ shows the track record, the balance sheet read from the
  vault, every agent decision, and every transaction with its Basescan link.
- **Track record on 9 Dec 2026, 19:58 UTC:** 19 research notes sold over x402 (4.75 test USDC settled into
  the vault), 20 agent cycles, 4 purchases refused by the vault and resized, 108 onchain transactions logged. The buyer is
  our own disclosed test key. The dashboard counts the same numbers live from the agent's log.
- **Each mechanism once on Basescan:** [x402 sale](https://sepolia.basescan.org/tx/0x9d84a392eab363a36ea069e8212dfaf0cf13afab80075a68b8a7dc54cb913496),
  [waterfall split](https://sepolia.basescan.org/tx/0x4c179099badfeb8a0439a924f1a87e996672689d4791b1b2655bd4404076f190),
  [purchase after a `WEIGHT_CAP` refusal](https://sepolia.basescan.org/tx/0x247a4f0d83d2e11418085a256bab76d260cda188c212aab24609498f6d3a0713),
  [borrow against stocks](https://sepolia.basescan.org/tx/0x5a2f381d47a0620d4daf3e8fccab15d675e1bd5fcb6984883f13840b0dedf6f4),
  [deleverage after a disclosed −40 % shock](https://sepolia.basescan.org/tx/0xe9f66ce4fb3526df5cd7890024e1cc5b66182f51e5413647895e58c3d1a302f1).
- **Track fit (Agentic Stock Finance):** idea 2.1, an agent that earns its stock treasury over x402, and idea 2.3,
  stock-backed working capital for an agent.
- **What is simulated:** the customer, the stock desk and the lender (see the table below). Testnet only.

## The loop

1. **Useful work.** A customer calls `GET /research/NVDA`. In this demo the customer is our own scripted buyer key
   (see "What is real and what is simulated"). The server answers `402 Payment Required` with a
   price of 0.25 USDC payable to the vault contract. The customer signs a USDC transfer authorization (EIP-3009); the
   x402 facilitator settles it onchain, and the note is returned.
2. **Revenue is booked.** Anyone can call `sync()`. New USDC is split in a fixed order:
   1. a share (30 %) repays debt, if there is any;
   2. the **operating reserve** is filled up to its target (1 USDC);
   3. half of what is left becomes **investable**;
   4. the rest is **retained** profit the owner may withdraw.
3. **Costs come first.** The agent pays its compute bills with `payExpense`, only from the reserve, only to an
   allowlisted payee, at most 1.00 USDC per UTC day.
4. **Surplus buys stocks inside the mandate.** The agent ranks stocks by its research score and calls `invest`. The
   vault checks every rule below and reverts with a named reason when one is broken. The agent first asks for a
   full-size trade, records the refusal, and then sizes the trade down to what the rules allow.
5. **Working capital on credit.** When the reserve falls below its floor (0.6 USDC), the agent borrows test USDC
   against its stock holdings, at most up to the reserve target and 30 % loan-to-value (LTV). Borrowed money goes into
   the reserve, never into stocks.
6. **Reaction to a price drop.** Above 45 % LTV new purchases are refused and the agent sells just enough of its largest
   holding to get back under the level; sale proceeds repay debt first. Above 60 % anyone may force such a sale.

## Vault rules (enforced by `src/EarnholdVault.sol`)

| Action | Rule (revert reason) |
|---|---|
| `invest` | owner attested non-US eligibility (`NOT_ATTESTED`); stock allowlisted (`NOT_ALLOWED`); at most `maxTradeUsdc` (`TRADE_CAP`); only from the investable bucket, so the reserve can never be invested (`RESERVE_PROTECTED`); price no older than 26 h, i.e. market open and feed not frozen (`STALE_PRICE`); the token issuer's B20 policies allow the vault to receive it (`POLICY`); not while LTV is above the deleverage level (`LTV_HIGH`); the stock stays at or under 40 % of the investment portfolio (`WEIGHT_CAP`); venue price within 1 % of NAV (`SLIPPAGE`) |
| `payExpense` | allowlisted payee (`PAYEE`); only from the reserve (`RESERVE_EXCEEDED`); daily cap (`DAILY_CAP`) |
| `borrow` | credit pool set (`NO_CREDIT`); reserve below its floor (`RESERVE_NOT_LOW`); not above the reserve target (`ABOVE_RESERVE_TARGET`); every held stock has a fresh price (`STALE_PRICE`); debt after the draw at most 30 % of stock value (`LTV`) |
| `divest` | fresh price; within 1 % of NAV; proceeds repay debt first |
| `repay` | only from the investable bucket (`INVESTABLE_EXCEEDED`) |
| `forceDeleverage` (anyone) | LTV above 60 % (`NOT_LIQUIDATABLE`); every held stock has a fresh price, never against a frozen feed (`STALE_PRICE`); at most the debt's worth of stock (`FORCE_TOO_LARGE`) |

`checkInvest(stock, amount)` returns the first rule a trade would break. The agent calls it before every purchase and
writes each refusal, with its rule, into `docs/activity.json`; the dashboard shows those recorded refusals (it does not
call `checkInvest` itself). Accounting invariant: `booked` equals the vault's USDC balance. The Foundry tests assert it
after booking revenue, paying an expense, buying, selling, withdrawing retained profit, borrowing, repaying and a forced
sale (10 tests), and `test_unsyncedRevenue_isNotAbsorbedByATrade` shows that unsynced revenue is never absorbed by a
trade. It is not re-checked onchain after every action.

## How x402 is used

- Seller (`agent/lib/seller.mjs`): `@x402/express` middleware, scheme `exact`, network `eip155:84532`, asset Base
  Sepolia USDC `0x036CbD53842c5426634e7929541eC2318f3dCF7e`, `payTo` = the vault contract. The seller runs the x402
  facilitator in-process (`x402Facilitator` + `registerExactEvmScheme` from the official packages): it verifies the
  buyer's signed EIP-3009 authorization and submits it onchain, and the agent key pays the gas. A public facilitator
  can be used with `FACILITATOR=https://x402.org/facilitator`, but on 3 Dec 2026 that one could not settle on Base
  Sepolia because its own account had no test ETH ("The total cost (gas * gas fee + value) of executing this
  transaction exceeds the balance of the account"; first live cycle of 3 Dec in `docs/activity.json`). A failed
  research request (4xx/5xx) is not settled.
- Buyer (`agent/lib/buyer.mjs`): `@x402/fetch` with spend rules applied before anything is signed: only this network and
  asset, only the vault as payee, at most 0.50 USDC per payment and 1.00 USDC per session.
- Fork tests use the same in-process facilitator, so the same code path settles on a local fork.

## What is real and what is simulated

| Part | Status |
|---|---|
| Prices | **Real.** The keeper copies each round (id, answer, `updatedAt`) of Coinbase's Chainlink NAV feeds on Base mainnet to a mirror oracle on Sepolia, unchanged, so prices freeze at night, on weekends and during corporate actions exactly as on mainnet. |
| Stock tokens | **Base's own standard.** Five B20 Asset tokens (tNVDAc, tTSLAc, tAAPLc, tMSFTc, tGOOGLc, 8 decimals) created through the B20 factory precompile. They have no value, are not issued by Coinbase, and give no shareholder rights. Coinbase tokenized stocks exist only on Base mainnet. |
| Research data | **Real.** Coinbase Tokenized Stocks API, mainnet NAV history, DexScreener pools. |
| Payments | **Real x402** on Base Sepolia with Circle test USDC, settled onchain straight into the vault by the seller's in-process x402 facilitator (the agent key pays the gas). |
| Customer | **Our own scripted buyer.** Every paying customer so far is one buyer key we control ([`0x56255f1c…`](https://sepolia.basescan.org/address/0x56255f1cc1504CEA92adfDe83c7eec50EF218C74)), run inside each cycle by `agent/lib/buyer.mjs` with 20 test USDC from the Circle faucet. The revenue is real x402 settlement, but not from an outside customer. |
| Compute bills | **Demo cost.** The 0.02 USDC bill per note and the allowlisted "compute vendor" that receives it are ours: the vendor address is our own key, not a real supplier. The bills show the expense rules (reserve only, allowlisted payee, daily cap) at work. |
| Research API | **Not public.** The seller (`agent/lib/seller.mjs`) listens on `127.0.0.1` only while a cycle runs; there is no public endpoint to call. |
| Trading venue | **Disclosed simulation.** `MockStockDesk` mints and burns mirror units at NAV ± 0.30 % and refuses to trade on a stale price. It accepts `buy` and `sell` only from the vault. Its owner (our deployer key) can still move the desk's USDC out with `withdraw`; that has never been used. A mainnet adapter would implement the same `IStockVenue` interface against a DEX. |
| Lender | **Disclosed simulation.** `CreditPool`, 10 % a year simple interest, credit limit 5 USDC for the vault. Its only money is 2 test USDC that we moved from our own buyer key on 3 Dec ([tx](https://sepolia.basescan.org/tx/0xc695f90b0750aeafb32bc2f73ebd131710aaba9c3eb182820a667e59463c8588)); it is not an outside lender. |
| Price shocks | **Disclosed demo stress.** `pushSimulated` on a mirror oracle (owner only) emits `Simulated`. Every cycle the agent reads these events (and `SimulationCleared`) from the chain logs into `activity.json`, so the dashboard labels them "demo shock" even though the owner, not the agent, sent them. `scripts/shock.sh` targets the local fork by default and refuses the live testnet without `LIVE=1`; given a command it clears the shock when the command ends, otherwise it prints a loud warning with the clear command. |

## No US users

The rules exclude projects that enable trading for US users, and Coinbase tokenized stocks are offered only outside
the US. Earnhold:

- offers **no trading to anyone**: customers buy research text; the only buyer of stock tokens is the agent's own vault.
  The stock desk accepts `buy` and `sell` only from the vault (`onlyVault`, reverts `NotVault()` for anyone else, the
  owner included). The first desk had no such check; on 3 Dec it was replaced
  ([new desk](https://sepolia.basescan.org/tx/0x9d18245b975d4f137121a35d326772fb51e0181bb6fd507ba8576e387d8d2524),
  [vault points to it](https://sepolia.basescan.org/tx/0x0a21d3084a69d907a532948cbc20a770d90660eaa575c3cff1ad259d00cbb987)) and lost its mint
  and burn roles on all five tokens (e.g. [tAAPLc mint](https://sepolia.basescan.org/tx/0xbffabdfde3812b1bf706265aaf879b194098b9248a04df7a3b3c972491b5dd87),
  [tAAPLc burn](https://sepolia.basescan.org/tx/0xb92d155ad9756cb03ae7cb93aed8919aa0809a4844bc0e7b0d25c573ea812bb8)), so it cannot trade at all;
- has a **read-only** web page with no wallet connection;
- refuses every purchase until the owner calls `attestEligibleNonUS()` (shown on the dashboard);
- checks the token issuer's B20 `MINT_RECEIVER_POLICY` and `TRANSFER_RECEIVER_POLICY` through the PolicyRegistry
  before every purchase, so issuer allowlists and blocklists apply;
- labels every note "Educational research, not investment advice. Not for US persons." and launches no token.

## Research (no LLM)

`agent/lib/research.mjs` builds each note by fixed rules from free sources and separates facts (each with its source),
assumptions and opinion. Score: NAV momentum ±2 % over the last 24 feed updates (±1), DEX price ±1 % away from NAV
(∓1), a 50,000 USD liquidity guardrail, and a frozen-feed flag after 26 h. The note is hashed over its canonical JSON,
so the same inputs give the same hash and a buyer can audit what was paid for.

## Run it

Requirements: Foundry ≥ 1.9 (Base precompiles; `hardfork = "base:Denim"`), Node 24.

```bash
forge test                                   # 76 tests on a Base Sepolia fork (B20 needs the live ActivationRegistry)
(cd agent && npm ci --ignore-scripts && npm test)
STRESS=1 NOTES_PER_CYCLE=3 scripts/fork-e2e.sh 3   # local fork: upgrade, 3 paid cycles (0.75 USDC each, under the 1.00 cap), invoice -> borrow, shock -> deleverage
node agent/run.mjs                           # one live cycle on Base Sepolia (keys: AGENT_KEY, BUYER_KEY, KEEPER_KEY or ~/.config files)
python3 -m http.server -d docs               # dashboard
```

`.github/workflows/agent.yml` runs one cycle every 6 hours (one note each) and publishes the dashboard with its history to
GitHub Pages, also when a step failed (the failure is recorded, nothing already sent is lost).

## Live proof on Base Sepolia (3 Dec 2026, 20:46 to 20:50 UTC)

Six cycles run by hand with `node agent/run.mjs`, every transaction recorded in `docs/activity.json`. Demo settings
are named in the table, in each decision they caused and on the dashboard.

| Cycle | Settings | What the chain shows |
|---|---|---|
| 1 | `NOTES_PER_CYCLE=3`, public facilitator | 4 NAV rounds copied by the keeper key. The 3 sales failed: x402.org had no gas (recorded as "customer stopped"). |
| 2 | `NOTES_PER_CYCLE=3` | 3 paid notes: GOOGL [tx](https://sepolia.basescan.org/tx/0x78a1bea86519239264397e637158d725c0dbd9bb45b91d0c57dc145e95b6ec48), NVDA [tx](https://sepolia.basescan.org/tx/0x9d84a392eab363a36ea069e8212dfaf0cf13afab80075a68b8a7dc54cb913496), TSLA [tx](https://sepolia.basescan.org/tx/0xad71a9eabdf886161863a6da30b7ed982b86800b18cc341cb2eed18661ce174d). Booked 0.75 USDC, all into the reserve [tx](https://sepolia.basescan.org/tx/0x8b42c06cb816416f75f98656c583f7131f811f87da895cb11672d09be0c75555); compute bill 0.06 USDC [tx](https://sepolia.basescan.org/tx/0x92182f09f8ae9aff7082ce90c633c4e4eb3898a38bee1df631396a0ef00f947f). |
| 3 | `NOTES_PER_CYCLE=3`, **demo `MIN_SCORE=0`** (no stock scored +1 that evening) | 3 paid notes: AAPL [tx](https://sepolia.basescan.org/tx/0x5feb426a6580131273c4e9aedff2d5c1a29b1e1820dbc463bac095fcdd9e2894), MSFT [tx](https://sepolia.basescan.org/tx/0x3d9ec7e26e8f5ea20fba7ff4fd23e0ff4a81a4449b7dee1134a1b7b6f12eb6c5), GOOGL [tx](https://sepolia.basescan.org/tx/0xfee0e7d6c679d5e8b733586382996b5136cd0a261ca078a69dc16f0edc10f4d7). Split of 0.75 USDC: 0.31 reserve, 0.22 investable, 0.22 retained [tx](https://sepolia.basescan.org/tx/0x4c179099badfeb8a0439a924f1a87e996672689d4791b1b2655bd4404076f190); bill [tx](https://sepolia.basescan.org/tx/0x86e7575d23e4792827f0b9b1ee140594f66bdc5b94e98f9b0691eb27b78a81e7). The vault refused 0.22 USDC of NVDA (`WEIGHT_CAP`); the agent sized down and bought 0.08712 USDC of tNVDAc [tx](https://sepolia.basescan.org/tx/0x247a4f0d83d2e11418085a256bab76d260cda188c212aab24609498f6d3a0713), then the same for TSLA, 0.087016 USDC of tTSLAc [tx](https://sepolia.basescan.org/tx/0x8b74bc3874459abab9837eb63fc6daec3b7bf940c6563e3e5e8026097f6c9508). |
| 4 | `NOTES_PER_CYCLE=0`, **demo `INVOICE_USDC=0.45`** | A 0.45 USDC invoice paid from the reserve [tx](https://sepolia.basescan.org/tx/0x61c8b64b3981deab259bbba9a0c997138ef3e53a1342bfcf46af9a13974c1a8c) left 0.49 USDC, under the 0.6 floor, so the agent borrowed 0.051562 USDC against its stocks, LTV 29.69 % [tx](https://sepolia.basescan.org/tx/0x5a2f381d47a0620d4daf3e8fccab15d675e1bd5fcb6984883f13840b0dedf6f4). |
| 5 | **demo shock −40 %** on NVDA and TSLA ([Simulated](https://sepolia.basescan.org/tx/0xc88012e9b4bed660d1254f8b9a2aa106ace198039a4c6cc5a99abca51fc61115), [Simulated](https://sepolia.basescan.org/tx/0x6cb38e8c80dd8944658d915fc4ab2323a51463a8d9bb4fe278b2f7487318a1b8)) | LTV 49.49 %, above the 45 % level: the agent sold 0.016492 USDC of tNVDAc and the proceeds repaid debt first [tx](https://sepolia.basescan.org/tx/0xe9f66ce4fb3526df5cd7890024e1cc5b66182f51e5413647895e58c3d1a302f1). `scripts/shock.sh` cleared the shock when the cycle ended ([cleared](https://sepolia.basescan.org/tx/0x095931247246a6aeb8e31bd9eebd7ca5ca409757daee7de6dbff9a94e579fd92), [cleared](https://sepolia.basescan.org/tx/0xe9baf04297c986fe8359bafa43beccf6bdc0a2047a0ccd1cd57500f73f6f9a20)). |
| 6 | `NOTES_PER_CYCLE=1`, the scheduled setting | 1 paid note, AAPL [tx](https://sepolia.basescan.org/tx/0x990f4ea11bde8654c6c7220a652a5188965b263a1889b53a1133b79ef0d06b99); 30 % of it repaid the remaining debt, 0.03507 USDC [tx](https://sepolia.basescan.org/tx/0x23ea08eb468b01a33feefafb55a8c48fd89cd9e3d316b0b8ca43881f53a2977e); bill [tx](https://sepolia.basescan.org/tx/0x844911ae488a13f534a2b34b971aa74c53f67fd8e98bcfcad199b6e03efab118). |

After cycle 6 the vault holds 1.002356 USDC (reserve 0.736492 + investable 0.045864 + retained 0.22), stocks worth
0.146 USDC at NAV, and no debt. Balances of the keys then: buyer 16.25 USDC (65 more one-note cycles, about 16 days at
four a day, so until about 20 Dec), agent 0.00135 ETH, keeper 0.0008 ETH, owner 0.00036 ETH; the credit pool is back
at 2 USDC.

## Budget: running until judging

**Weekends.** The Coinbase NAV feeds stop moving when the market is closed, and the vault treats a price older than
26 hours as a closed market. Each stock therefore goes stale 26 hours after its last Friday round (some time between
Saturday evening and Sunday morning, Sofia time) and stays stale until its feed moves again on Monday (by the US open,
16:30 Sofia). In that window the agent cannot buy, borrow or sell stock. Customers can still buy notes, and revenue is still booked and split.

Submissions close on 13 Dec 2026 at 01:59 Sofia time (12 Dec, 23:59 UTC); the agent should keep running past that.

- **Test USDC.** The buyer key received 20 test USDC from the Circle faucet and moved 2 of them into the credit pool. One note costs 0.25 USDC and each scheduled
  cycle buys one, four cycles a day: 1.00 USDC a day. What is left after the pool seed and the live proof (see "Live
  proof") covers every cycle until after the deadline.
- **Test ETH.** No faucet worked without an account, a CAPTCHA or a mainnet balance (checked 3 Dec), so the keys were
  topped up from our own earlier testnet wallet, the Reactive hackathon throwaway `0x471297eA…`: 0.0009 ETH to the agent
  ([tx](https://sepolia.basescan.org/tx/0x7d0bbe2f1fcb19b2fab2858fbb3e991eb0a05ab212e96c47cab485788c813388)), 0.0008 ETH to the keeper
  ([tx](https://sepolia.basescan.org/tx/0xdc80d289e2074b1a0951357c7e2b472dd2f0aff95fc0110ed5f0e16ecc3c70df)) and 0.00003 ETH to the buyer for its
  one pool-seed transfer ([tx](https://sepolia.basescan.org/tx/0xcfb26e43362de5a335d905c0869b26058ce526146995e4ac2a175dec16315f03)). A transaction
  costs 0.000001 to 0.0000035 ETH, mostly the L1 data fee. Per cycle the agent sends 3 to 5 (settle the sale, book
  revenue, pay the bill, up to two purchases) and the keeper up to 5 on market days, so 40 cycles until the deadline
  need at most about 0.0007 ETH each. x402 payments cost the buyer no gas: the agent's in-process facilitator submits
  the buyer's signed EIP-3009 authorization.

## Contracts on Base Sepolia (chain 84532)

| Contract | Address |
|---|---|
| EarnholdVault (agent treasury) | [`0xEe0E5c199455F01c67F80F658a5C17eF9c0acB8A`](https://sepolia.basescan.org/address/0xEe0E5c199455F01c67F80F658a5C17eF9c0acB8A) |
| CreditPool (test lender, disclosed simulation) | [`0xF5EE05f9e44004BE3D7567b7C4aA8335dFd415e8`](https://sepolia.basescan.org/address/0xF5EE05f9e44004BE3D7567b7C4aA8335dFd415e8) |
| MockStockDesk (venue, disclosed simulation; trades only with the vault) | [`0x163e7b57c75bf15b760378CB013b3E123996E9fe`](https://sepolia.basescan.org/address/0x163e7b57c75bf15b760378CB013b3E123996E9fe) |
| USDC (Circle, Base Sepolia) | [`0x036CbD53842c5426634e7929541eC2318f3dCF7e`](https://sepolia.basescan.org/address/0x036CbD53842c5426634e7929541eC2318f3dCF7e) |
| Agent key (treasurer: books revenue, pays bills, invests, borrows, sells) | [`0x1C051e9dA63f25AFB604db454B97B68B8F400732`](https://sepolia.basescan.org/address/0x1C051e9dA63f25AFB604db454B97B68B8F400732) |
| Keeper key (copies prices only; cannot move money) | [`0x7c1471eb6e3B0bF8Af70345A138D2632aF4aaf59`](https://sepolia.basescan.org/address/0x7c1471eb6e3B0bF8Af70345A138D2632aF4aaf59) |
| Owner | [`0xc853578fA3c79fe989Fa1d3bF111bB5D3d91D031`](https://sepolia.basescan.org/address/0xc853578fA3c79fe989Fa1d3bF111bB5D3d91D031) |
| Compute vendor (allowlisted payee; our own key) | [`0xe32Aa460A49D3634AC918D416DdCF95315082d25`](https://sepolia.basescan.org/address/0xe32Aa460A49D3634AC918D416DdCF95315082d25) |
| Replaced desk (no mint or burn role left: cannot trade) | [`0x63433cfaE28427653EA21754Fa1eA8FB5AA0D1e3`](https://sepolia.basescan.org/address/0x63433cfaE28427653EA21754Fa1eA8FB5AA0D1e3) |
| Replaced vault (unused: empty, no credit line) | [`0x5E6Cb14c169686EFab7F6B982925dFef6650D2fD`](https://sepolia.basescan.org/address/0x5E6Cb14c169686EFab7F6B982925dFef6650D2fD) |

**The live vault is `0xEe0E5c199455F01c67F80F658a5C17eF9c0acB8A`.** It replaced the first vault `0x5E6Cb14c…` on
3 Dec 2026, when the credit line was added. The contracts have no upgrade mechanism (no proxy): `upgradeVault()` in
`script/Deploy.s.sol` deploys a new vault and a new credit pool and keeps the desk, oracles and tokens. The replaced
vault holds no USDC and no stocks, has no credit line, and nothing uses it any more. The first recorded cycle in
`docs/activity.json` (2 Dec, 23:07 UTC) ran against the replaced vault and is marked with its address.

**Separate keeper key.** The price oracles accept rounds only from the keeper key `0x7c1471eb…`, which holds no
role in the vault; the agent key moves money and cannot push prices. Switched on 3 Dec with `setKeeper` ([AAPL](https://sepolia.basescan.org/tx/0xb8b6a07d478db5e2b4c5c2d793a2de16902754a2df68d1dde7976bfaf5e67751), [GOOGL](https://sepolia.basescan.org/tx/0x14b542a4b5c26f3f52b9b11639e69c4ebe3214de5732bbd625206815f461d3ae), [MSFT](https://sepolia.basescan.org/tx/0xd3a8d7a08e5c671199bd6c6b3a782d4580cd7983fee92840b176db95de5345ea), [NVDA](https://sepolia.basescan.org/tx/0xfdf4cb36ed0731802a06e71d75b876113233fd27b200bbf5c6d4ef7ce05b44ff), [TSLA](https://sepolia.basescan.org/tx/0x8ebb9ea9a6176379fc4c21bb10f49dac68f28dc6221e604f0ef4d656535b2925)).
In GitHub Actions each key is its own secret: `AGENT_KEY`, `KEEPER_KEY`, `BUYER_KEY`.

| Stock | B20 mirror token | NAV mirror oracle | Coinbase mainnet token | Coinbase NAV feed (mainnet) |
|---|---|---|---|---|
| AAPL | [`tAAPLc`](https://sepolia.basescan.org/address/0xb2000000000000000000008b867af009CcA6843A) | [`0xcf6CF742…`](https://sepolia.basescan.org/address/0xcf6CF74224b9e970e655bBD55e4551e6Db76B333) | [`AAPLc`](https://basescan.org/address/0xb200000000000000000000C2e324d24d7eEcd1fb) | [`0x787f13dE…`](https://basescan.org/address/0x787f13dEa48Db0897CbCDD985de77809D837F988) |
| GOOGL | [`tGOOGLc`](https://sepolia.basescan.org/address/0xb200000000000000000000E2fFbFEC0CA51049ce) | [`0x7D01D6B7…`](https://sepolia.basescan.org/address/0x7D01D6B71b35A5C9a354799c89d05d7B6774301d) | [`GOOGLc`](https://basescan.org/address/0xb2000000000000000000002D0BA3164cc74f58B7) | [`0x5bF49E0f…`](https://basescan.org/address/0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2) |
| MSFT | [`tMSFTc`](https://sepolia.basescan.org/address/0xB200000000000000000000cF9e8BdE95905378DB) | [`0x89C1cE48…`](https://sepolia.basescan.org/address/0x89C1cE4891217bFfa69f40B49Ac80a34401217a3) | [`MSFTc`](https://basescan.org/address/0xB200000000000000000000Ab99cFa739E253872B) | [`0xeB10A6c9…`](https://basescan.org/address/0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c) |
| NVDA | [`tNVDAc`](https://sepolia.basescan.org/address/0xB200000000000000000000d42281C9112FAe15B5) | [`0xE9b8FaF0…`](https://sepolia.basescan.org/address/0xE9b8FaF0905C8920dd4111E110d16A5c73D51D3a) | [`NVDAc`](https://basescan.org/address/0xb20000000000000000000078ee7ce2fE4908108C) | [`0x04689a41…`](https://basescan.org/address/0x04689a41629776563E6822F76f2e57D148d28513) |
| TSLA | [`tTSLAc`](https://sepolia.basescan.org/address/0xb2000000000000000000005140976c5ae9998f71) | [`0xFF9b8D26…`](https://sepolia.basescan.org/address/0xFF9b8D2655179359949d42183e1D6E7F47E4c436) | [`TSLAc`](https://basescan.org/address/0xb2000000000000000000001e800a7f5189430cD0) | [`0xFaf86918…`](https://basescan.org/address/0xFaf869185383a24F8cb00e27BdA6b63B9905DCb4) |

## Builder Code

Every agent transaction carries the Base Builder Code **`bc_nysnamt2`** (ERC-8021 data suffix, registered for the agent
address through `api.base.dev`), e.g. ending `…62635f6e79736e616d74320b0080218021802180218021802180218021`.

## Layout

```
src/        EarnholdVault, CreditPool, MockStockDesk, NavMirrorOracle, Interfaces
test/       Foundry tests (fork of Base Sepolia)
script/     Deploy.s.sol: run() full deployment, upgradeVault() new vault + credit pool
agent/      research, x402 seller and buyer, keeper, treasurer, run.mjs (one cycle)
docs/       dashboard (GitHub Pages) and activity.json (agent history)
scripts/    fork-e2e.sh, shock.sh
```

Not financial advice. Testnet only; the test tokens have no value.
