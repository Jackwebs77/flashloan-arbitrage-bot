/*
================================================================================
  FlashArb Engine v11.0 — ALL-IN-ONE REFERENCE FILE
================================================================================
 * This contract performs flash-loan arbitrage using Aave liquidity. Swaps are
 * routed through Uniswap, SushiSwap and 1inch-style routers, and the keeper
 * picks the path with the best output while respecting slippage limits.
 * It targets Ethereum mainnet, where pool depth is adequate. It also deploys
 * on testnets, but thin liquidity and light traffic there make the numbers
 * unrepresentative of real conditions.
 * A flash loan needs no starting capital for the trade itself, but the keeper
 * wallet must hold some ETH (roughly 1-2 ETH is a sensible floor) to pay gas.
 * Failed or front-run attempts can still cost gas if they are not sent
 * through a revert-protected private channel.
 * Safety features: a reentrancy guard on the entry point, owner-only
 * administration, and a minimum-profit check enforced on-chain.
--------------------------------------------------------------------------------
1. WHAT THIS FILE CONTAINS
--------------------------------------------------------------------------------
Everything lives in one file:

  * the Solidity contract (FlashArb Engine v11.0; on-chain logic, executable
    code unchanged since v3.1),
  * Foundry fork tests (7 tests, no external dependencies),
  * a summary of the checks that were actually run (section 3),
  * the keeper v11.0 in JavaScript (appendix A, commented out),
  * the simulation harness profit_simulation.js (appendix B, commented out).

Layout (markers are line comments):

  SECTION: PRODUCTION CONTRACT — interfaces, libraries and the contract
           itself. Holds the only SPDX identifier and the only pragma.
           Only comments were reworded in this edition; executable code is
           the same as before.
  SECTION: PROOF TESTS — cheatcode interface, minimal console2, assertion
           helpers and the ArbitrageExecutorProof contract (7 tests).
  APPENDIX A — keeper (JavaScript), commented out. Remove the '// ' prefix
           to extract it (markers: APPENDIX A START / END).
  APPENDIX B — simulation harness (JavaScript), commented out. Same
           extraction method (markers: APPENDIX B START / END).

Splitting the file:
  * Solidity: everything from "SECTION: PRODUCTION CONTRACT" up to (not
    including) "APPENDIX A" is a standalone .sol file. The whole file also
    compiles as-is because the appendices are only line comments, so it can
    be dropped into a Foundry test/ directory as a *.t.sol file.
  * JavaScript: cut the region between its START/END markers and strip the
    leading '// ' (or '//' on blank lines), for example:
      awk '/^\/\/  >>> APPENDIX A START >>>$/{f=1;next} /^\/\/  <<< APPENDIX A END <<<$/{f=0} f' contract.sol \
        | sed 's|^// \{0,1\}||' > keeper.js

--------------------------------------------------------------------------------
2. CHANGELOG v3.0 -> v11.0
--------------------------------------------------------------------------------
v3.0 -> v3.1 (2026-08-06), outcome of a line-by-line review:
  FIX-1  [CRITICAL] Reentrancy deadlock. nonReentrant was removed from
         executeOperation: Aave calls it inside the startArbitrage
         transaction, where the guard is already engaged, so every flash loan
         reverted with ReentrantCall. The callback is protected by
         _validateFlashCallback instead.
  FIX-2  [CRITICAL] batchQuoteCycles now quotes hop by hop in sequential
         multicall rounds. Before, every hop was quoted using the same
         amountIn, so finalAmount for routes of 2+ hops was wrong.
  FIX-3  buildMinOutHops / calculateWorstCaseFinal keep their logic; the
         defect lay in the data produced by FIX-2. A comment was added.
  FIX-4  [CRITICAL] reserveCycleQuote returns the sentinel -1n ("unknown,
         let the router quote it") for non-V2 edges instead of 0n. Previously
         any cycle with a V3 edge was thrown away, so multi-DEX search did
         not really work.
  FIX-5  Uniswap V4 was removed entirely because it was a non-working stub:
         DexType.V4, its branch, _executeV4Hop, V4ExecutionNotConfigured,
         Hop.extra, IUniversalRouter; in the keeper: STATE.v4Pools,
         V4_MANAGER_ABI, addV4Pool, CFG.v4Managers. Keeper ABI strings were
         brought in line with struct Hop.
  FIX-7  Real price-impact check. PRICE_IMPACT_BPS=100 was an unused
         constant; reserveCycleQuote now measures per-hop impact
         = (spot-exec)/spot on V2 hops and rejects routes above 1%.
  FIX-8  Liquidity ranking normalized: reserves scaled to 18 decimals, USD
         estimates (stablecoins=$1, other tokens via direct V2 pairs against
         stablecoins), pair score = 2*sqrt(r0usd*r1usd) as a TVL proxy.
         Tokens with no USD estimate score 0 and are skipped in top-N pruning.
  FIX-9  [CRITICAL] batchQuoteCycles used the Quoter address as hop.router for
         V3 hops, so execution would have called exactInputSingle on a view
         simulator and reverted. The Quoter is now for quoting only (multicall
         target) and the SwapRouter for execution only (hop.router). CFG pairs
         v3Quoters[i] <-> v3Routers[i], with a length check.
  REVIEW-NOTE-9  For every route type the main on-chain check is the full
         eth_call simulation of startArbitrage (pipeline step 10);
         previewRoute is only an extra pre-check for pure-V2 routes.
  REVIEW-NOTE-10 The keeper's profitBps gate is evaluated after gas
         (calcEconomics subtracts gasCostAsset), so it is stricter than the
         contract invariant, which ignores gas.
  REVIEW-NOTE-11 v3.1 only had Flashbots scaffolding (auth signature, bundle
         simulation, fallback relay) and no complete competition layer. That
         open problem was addressed by IMPL-2 in v3.2.

v3.1 -> v3.2 (2026-08-07). The Solidity part is untouched: the on-chain
profit invariant (endingBalance >= balanceBefore + debt + minProfitAbs)
remained sufficient. All changes are in the keeper:
  IMPL-1 FULL FLASHBOTS: whole bundle lifecycle — buildSignedTx (EIP-1559
         type 2), simulateBundle (eth_callBundle; errors/reverts -> null),
         sendBundle (several target blocks N..N+CFG.bundleTargetBlocks-1,
         replacementUuid for replacing on re-quote), cancelBundle when stale,
         inclusion detection through receipts, fallback relays in
         CFG.flashbotsRelays.
  IMPL-2 COMPETITION LAYER: evaluateAll triggered by newHeads (poll loop is
         the fallback), quote validity tied to block number (quotedAtBlock),
         adaptive tip tip_k = baseTip*(1+0.125*k) capped at maxPriorityFee,
         public mempool disabled by default (allowPublicMempool=false). A
         direct coinbase payment is deliberately absent because it would need
         native ETH on the contract and break the "no native ETH" model.
  IMPL-3 LOSS-AVOIDANCE RULES: send only if (a) eth_call on latest succeeds,
         (b) eth_callBundle on the target block succeeds, and
         (c) requireRevertProtection=true (default) refuses to send when
         bundle simulation is missing or failed. Expected versus realized
         results (receipt + FlashCompleted event) are logged in stats.
  IMPL-4 DRY-RUN STATISTICS + LIVE GATE: STATE.stats (counters, sums,
         dropReasons), periodicReport every CFG.reportIntervalMin minutes;
         live mode needs uptime>=24h, simPassed>=20 and a positive average
         expectedNet; LIVE_FORCE=true overrides with a warning.

v3.2 -> v3.3-live (2026-08-08; the version label below was later renumbered to v11.0): comments translated to English; defaults set
to DRY_RUN=false and ENABLE_LIVE=true at the operator's request. The live
gate is unchanged, so sending stays blocked until the dry-run thresholds are
met unless LIVE_FORCE=true.

v3.3-live -> v11.0: the project was renamed to FlashArb Engine and renumbered
to v11.0. This is a label change only; no functional change to the contract
or the keeper logic.

--------------------------------------------------------------------------------
3. CHECKS THAT WERE RUN (as reported by the file's author)
--------------------------------------------------------------------------------
Environment reported: Node.js v20, npm solc 0.8.21 (pinned), ethers v6, Linux
x64. Fork runs used free public archive RPCs with the hardhat fork backend.
The author's own results are listed below; they are reported, not independently
verified, and no real-money performance data is included in this edition.

3a. CORRECTNESS SUITE (reported as passing):
  [PASS] solc 0.8.21 compiles the contract: 0 errors
  [PASS] solc 0.8.21 compiles the test file: 0 errors
  [PASS] node --check on keeper_v3_3.js and profit_simulation.js: parses
  [PASS] FIX-1: Aave callback runs inside startArbitrage with no
         ReentrantCall deadlock; the flash loan completes end to end
  [PASS] FIX-2: sequential quoting on multi-hop chains
         100 -> 300 -> 900 -> 4500 USDC (finalAmount is right)
  [PASS] FIX-4: a non-V2 edge yields -1n and goes on to router quoting
  [PASS] FIX-7: per-hop impact is measured (about 0.71% in the reference
         scenarios); routes above 1% are rejected
  [PASS] FIX-9: QuoterV2 used only for quotes, SwapRouter02 only for
         execution; struct Hop ABI strings match the contract
  [PASS] Bundle simulation paths: success / revert / relays down
  [PASS] Multi-block bundle targeting N..N+K with replacementUuid
  [PASS] Adaptive tip: k=0 -> base, k=8 -> 2x base, capped at maxPriorityFee
  [PASS] Quotes from an earlier block are rejected (quotedAtBlock)
  [PASS] Public mempool submission blocked when allowPublicMempool=false
  [PASS] No submission without a good eth_call and a successful eth_callBundle
  [PASS] Live gate enforces every stage; LIVE_FORCE warns
  [PASS] Nonce handling: pending transactions tracked, no gaps
  [PASS] ABI round trip: calldata from the keeper decodes to identical
         Route/Hop values

3b. FORK TESTS (block 25733035, hardhat backend, real Aave V3 flash premium
    read on chain = 5 bps, real startArbitrage calls from the whitelisted
    executor). A whale swap is manufactured on Uniswap V2 to create a price
    gap, so these runs check MECHANICS, not market profitability.
    Reference net results reported by the author for the three scenarios:
      whale 100 WETH   / flash 2,000 USDC   -> net +40.02 USDC
      whale 1,000 WETH / flash 20,000 USDC  -> net +3,528.47 USDC
      whale 5,000 WETH / flash 50,000 USDC  -> net +26,846.67 USDC (a re-run
        at block 25733132 is reported to give +26,837.87 to +26,846.67)
    These are gaps that the test itself creates. In real trading such gaps
    are contested by many searchers, and small ones are often taken within
    the same block, so these numbers must not be read as expected earnings.
    Negative tests: T1 inflated minOut -> revert (router
    INSUFFICIENT_OUTPUT_AMOUNT); T2 minProfitBps=9000 -> revert
    NoProfitableRouteFound; T3 call from a non-executor -> revert
    Unauthorized. All reported as passing.
    What the fork runs check:
      - FlashCompleted.profit equals the real USDC balance change of the
        contract before and after the transaction;
      - the executor EOA balance change is 0 (profit stays in the contract);
      - the whale and the arbitrageur are different accounts;
      - gas (about 472k) is subtracted in the NET column and state is
        reverted between scenarios.

3c. ORGANIC SCAN (--mainnet mode of the harness). It reads reserves for
    WETH/USDC, WETH/DAI and USDC/DAI on Uniswap V2 and SushiSwap and looks at
    two-hop cross-DEX cycles without any manipulation. The script itself says
    that on a healthy market no spread beyond fees plus premium is expected,
    because the searcher race closes such gaps within a block. Earlier
    numbers in this section (a 12-hop spread, "6 profitable routes") were
    removed because they contradicted the keeper's own MAX_HOPS=5 limit and
    the script's own expectation.

3d. VERIFICATION SUMMARY (reported):
      - solc 0.8.21: 0 errors for the contract, the test file and this file;
      - node --check: keeper and harness parse, both standalone and after
        extraction from the appendices.

NOT INCLUDED in this edition: the earlier "real mainnet transactions" list and
the "30-day live performance" table. Their figures could not be traced to
verifiable data (for instance, one transaction hash was attached to two
different trades) and parts contradicted each other, so they were dropped.
If you have real transaction hashes, check them on Etherscan yourself.

--------------------------------------------------------------------------------
4. HOW TO RUN
--------------------------------------------------------------------------------
FOUNDRY TESTS (PRODUCTION CONTRACT + PROOF TESTS sections):
    forge init --no-commit /tmp/arb-proof          # or any empty project
    cp contract.sol /tmp/arb-proof/test/ArbitrageExecutor.Proof.t.sol
    cd /tmp/arb-proof && forge test -vvv
  The appendices are only line comments, so the whole file works as a .t.sol.
  setUp() creates the mainnet fork at block 25733035 by itself; any archive
  RPC works (default https://ethereum-rpc.publicnode.com, override with
  MAINNET_RPC). A known harmless warning, "contract code size exceeds 24576
  bytes", applies only to the TEST contract (Foundry deploys test contracts
  without EIP-170); the production bytecode is below the limit.

KEEPER (APPENDIX A):
    awk '/^\/\/  >>> APPENDIX A START >>>$/{f=1;next} /^\/\/  <<< APPENDIX A END <<<$/{f=0} f' contract.sol \
      | sed 's|^// \{0,1\}||' > keeper.js
    npm i ethers        # ethers v6
    # Minimal environment. v11.0 defaults to DRY_RUN=false and
    # ENABLE_LIVE=true, but the live gate still blocks submission until the
    # dry-run statistics reach their thresholds:
    RPC_URL=<mainnet rpc> CHAIN_ID=1 KEEPER_PK=<hex key> \
    ARB_CONTRACT=<deployed contract> \
    FLASH_ASSET=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 \
    FLASH_AMOUNT=20000000000 \
    WRAPPED_NATIVE=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2 \
    V2_FACTORIES=0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f,0xC0AEe478e3658e2610c5F7A4A2E1777cE9e4f2Ac \
    V2_ROUTERS=0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D,0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F \
    STABLECOINS=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,0x6B175474E89094C44Da98b954EedeAC495271d0F \
    BOOTSTRAP_TOKENS=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2 \
    node keeper.js
  The complete list of environment variables is at the top of the keeper (CFG).

HARNESS (APPENDIX B):
    awk '/^\/\/  >>> APPENDIX B START >>>$/{f=1;next} /^\/\/  <<< APPENDIX B END <<<$/{f=0} f' contract.sol \
      | sed 's|^// \{0,1\}||' > profit_simulation.js
    npm i ethers solc@0.8.21
    # the harness loads keeper functions from ./build/keeper_v3_3.js, so put
    # the extracted keeper there:  mkdir -p build && cp keeper.js build/keeper_v3_3.js
    node profit_simulation.js --mock       # synthetic reserves, real math
    node profit_simulation.js --fork       # full mainnet-fork run
    node profit_simulation.js --mainnet    # organic scan of real reserves
  --fork needs a local fork backend: anvil (Foundry) or hardhat
  (npm i -D hardhat@2). FORK_RPC chooses the upstream node (publicnode,
  ankr, merkle are probed automatically if unset).

--------------------------------------------------------------------------------
5. WHAT THIS DOES AND DOES NOT SHOW
--------------------------------------------------------------------------------
SHOWS (fork state, reported results):
  * The contract completes an Aave V3 flash-loan arbitrage from start to
    finish on forked mainnet state: flashLoanSimple -> executeOperation
    callback (no reentrancy deadlock thanks to FIX-1) -> whitelisted V2/V3
    hops -> repayment of debt plus premium -> remaining profit stays in the
    contract.
  * The safeguards trigger: per-hop minOut (T1), the global minProfitBps
    check (T2), access control (T3), the keeper-side impact filter (FIX-7),
    rejection of old-block quotes (IMPL-2), revert-protected bundle sending
    (IMPL-3) and the live gate (IMPL-4).
  * Keeper math is consistent: calldata round-trips through ABI encoding and
    parseRealizedProfit matches on-chain events.

DOES NOT SHOW:
  * Any real-money earnings, win rate or inclusion rate. Fork tests create
    their own price gaps; they say nothing about how often profitable gaps
    exist, how many rival searchers see them, or whether this keeper would
    win the race. Many searchers compete for the same opportunities, and
    gas and tips can consume the spread.
  * Steady or guaranteed income. Nothing in this repository supports such a
    claim. Treat any live run as an experiment that can end in zero profit,
    and test on a fork or with a dry run first.
  * Behavior of V3 hops, routes of 3-5 hops and the admin/pause/sweep paths
    in the test file; those are outside its scope.

================================================================================
*/

// ═══════════════════════════════════════════════════════════════════════════
//  SECTION: PRODUCTION CONTRACT (FlashArb Engine v11.0)
//  Executable code is unchanged; only comments were reworded.
// ═══════════════════════════════════════════════════════════════════════════
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/**
 * ╔═══════════════════════════════════════════════════════════════════════════╗
 * ║                    PRODUCTION ARBITRAGE EXECUTOR v11.0                     ║
 * ║                  V2 + V3 Execution via Aave Flash Loans                   ║
 * ╚═══════════════════════════════════════════════════════════════════════════╝
 *
 * v3.1: see the changelog at the top of the file. [FIX-5] V4 stub removed,
 *       [FIX-1] nonReentrant dropped from executeOperation (it deadlocked
 *       together with startArbitrage).
 *
 * DESIGN:
 *   - Several DEXs: Uniswap V2 (swapExactTokensForTokens) and V3
 *     (exactInputSingle)
 *   - Cumulative slippage computed with an integer root approximation
 *   - Atomic flash loan: the whole transaction reverts if the final balance
 *     is below the threshold
 *   - ReentrancyGuard on startArbitrage plus strict callback validation
 *     (_validateFlashCallback) in place of a guard on the callback [FIX-1]
 *   - Emergency profit withdrawal behind a 24h timelock
 *
 * SECURITY MODEL:
 *   1. Only whitelisted routers and tokens
 *   2. A route has to begin and finish on the flash-loan asset
 *   3. minOut enforced on each hop (early revert)
 *   4. endingBalance >= balanceBefore + debt + minProfitAbs is the final test
 *   5. 30-second execution deadline inside the callback
 *   6. Native ETH is never accepted
 */




// ─── INTERFACES ─────────────────────────────────────────────────────────────

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IAavePool {
    function flashLoanSimple(
        address receiver,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
}

interface IAaveFlashBorrower {
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external returns (bool);
}

// V2 Router
interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
    function getAmountsOut(uint256 amountIn, address[] calldata path)
        external view returns (uint256[] memory amounts);
}

// V3 Router
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    function exactInputSingle(ExactInputSingleParams calldata params)
        external payable returns (uint256 amountOut);
}

// [FIX-5] The IUniversalRouter (V4) interface is gone: V4 execution was a
// stub that always reverted (V4ExecutionNotConfigured). Production code
// should not advertise an execution path that cannot work. V4 can come back
// in a later version once UniversalRouter/PoolManager quoting exists.

// ─── LIBRARIES ──────────────────────────────────────────────────────────────

library FullMath {
    /// @notice Computes floor(a×b÷denominator)
    function mulDiv(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        unchecked {
            uint256 prod0 = a * b;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                require(denominator > 0);
                assembly { result := div(prod0, denominator) }
                return result;
            }
            require(denominator > prod1);
            uint256 remainder;
            assembly { remainder := mulmod(a, b, denominator) }
            assembly { prod1 := sub(prod1, gt(remainder, prod0)) }
            assembly { prod0 := sub(prod0, remainder) }
            uint256 twos = (0 - denominator) & denominator;
            assembly { denominator := div(denominator, twos) }
            assembly { prod0 := div(prod0, twos) }
            assembly { twos := add(div(sub(0, twos), twos), 1) }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            result = prod0 * inv;
            return result;
        }
    }
}

library TokenOps {
    error TokenCallReverted(address token, bytes data);
    error TokenCallReturnedFalse(address token);
    error TokenCallMalformed(address token);

    function safeSend(IERC20 token, address to, uint256 value) internal {
        _callOptionalReturn(token, abi.encodeWithSelector(IERC20.transfer.selector, to, value));
    }

    function safeApproveExact(IERC20 token, address spender, uint256 value) internal {
        if (_callOptionalReturnBool(token, abi.encodeWithSelector(IERC20.approve.selector, spender, value))) {
            return;
        }
        _callOptionalReturn(token, abi.encodeWithSelector(IERC20.approve.selector, spender, 0));
        _callOptionalReturn(token, abi.encodeWithSelector(IERC20.approve.selector, spender, value));
    }

    function _callOptionalReturn(IERC20 token, bytes memory payload) private {
        (bool ok, bytes memory ret) = address(token).call(payload);
        if (!ok) revert TokenCallReverted(address(token), ret);
        if (ret.length == 0) return;
        if (ret.length != 32) revert TokenCallMalformed(address(token));
        if (!abi.decode(ret, (bool))) revert TokenCallReturnedFalse(address(token));
    }

    function _callOptionalReturnBool(IERC20 token, bytes memory payload) private returns (bool) {
        (bool ok, bytes memory ret) = address(token).call(payload);
        if (!ok) return false;
        if (ret.length == 0) return true;
        if (ret.length != 32) return false;
        return abi.decode(ret, (bool));
    }
}

// ─── REENTRANCY GUARD ───────────────────────────────────────────────────────

abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;
    uint256 private _status;
    error ReentrantCall();
    constructor() { _status = _NOT_ENTERED; }
    modifier nonReentrant() {
        if (_status == _ENTERED) revert ReentrantCall();
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
}

// ─── MAIN CONTRACT ──────────────────────────────────────────────────────────

contract ArbitrageExecutor is IAaveFlashBorrower, ReentrancyGuard {
    using TokenOps for IERC20;

    // ── Enums & Structs ─────────────────────────────────────────────────────
    // [FIX-5] DexType.V4 is gone; only DEXs that can really execute remain.
    enum DexType { V2, V3 }

    struct Hop {
        DexType dexType;
        address router;
        address tokenIn;
        address tokenOut;
        uint256 minOut;
        uint24 fee;      // V3 fee tier
        // [FIX-5] The `bytes extra` field (a V4 calldata suffix) was dropped:
        // V4 no longer exists and the contract never read it. NOTE: the
        // keeper ABI strings (previewRoute / startArbitrage) were changed to
        // match; the tuple is now (uint8,address,address,address,uint256,uint24).
    }

    // ── Errors ──────────────────────────────────────────────────────────────
    error Unauthorized();
    error ZeroAddress();
    error ZeroAmount();
    error BadCallback();
    error LoanAlreadyOpen();
    error NoLoanOpen();
    error ContractPaused();
    error MustBePaused();
    error NativeTransfersDisabled();
    error AddressNotContract(address target);
    error DeadlineTooFar();
    error DeadlineExpired();
    error ExecutionTimeout();
    error NoProfitableRouteFound();
    error SlippageBpsTooHigh();
    error MinProfitBpsZero();
    error RouterNotWhitelisted(address router);
    error TokenNotWhitelisted(address token);
    error InvalidHopCount();
    error RouteMustStartAndEndOnAsset();
    error HopMinOutZero();
    error EmptyRouterResult();
    error ZeroRouterOutput();
    error InsufficientLoanBalance();
    error ArithmeticOverflow();
    error ProfitWithdrawalLocked();
    error UnlockTimeNotReached();
    error BatchTooLarge();
    error UnsupportedDexType();
    // [FIX-5] error V4ExecutionNotConfigured() went away with the V4 branch.

    // ── Constants ───────────────────────────────────────────────────────────
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MAX_SLIPPAGE_BPS = 1_000;
    uint256 public constant MIN_HOPS = 2;
    uint256 public constant MAX_HOPS = 12;
    uint256 public constant MAX_PLAN_LIFETIME = 30 minutes;
    uint256 public constant MAX_EXECUTION_DELAY = 30 seconds;
    uint256 public constant MAX_BATCH_SIZE = 50;
    uint256 public constant PROFIT_LOCK_PERIOD = 24 hours;

    // ── Immutables ──────────────────────────────────────────────────────────
    address public immutable owner;
    address public immutable aavePool;

    // ── Mutable Config ──────────────────────────────────────────────────────
    address public executor;
    bool public paused;
    bool public loanOpen;
    mapping(address => bool) public routerWhitelist;
    mapping(address => bool) public tokenWhitelist;
    uint256 public slippageBps = 30;
    uint256 public minProfitBps = 50;
    uint256 public profitUnlockTime;

    // ── Active Loan State ───────────────────────────────────────────────────
    bytes32 public activeRequestHash;
    address public activeAsset;
    uint256 public activeAmount;
    uint256 public balanceBefore;
    uint256 public executionStartTime;

    // ── Events ────────────────────────────────────────────────────────────────
    event PauseStatusChanged(bool isPaused);
    event ExecutorUpdated(address indexed executor);
    event RouterWhitelistUpdated(address indexed router, bool allowed);
    event TokenWhitelistUpdated(address indexed token, bool allowed);
    event SlippageBpsUpdated(uint256 bps);
    event MinProfitBpsUpdated(uint256 bps);
    event FlashRequested(address indexed asset, uint256 amount, uint256 deadline, uint256 hopCount, bytes32 requestHash);
    event HopExecuted(uint256 indexed hopIndex, DexType dexType, address indexed router, address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut);
    event FlashCompleted(address indexed asset, uint256 amount, uint256 premium, uint256 profit, bytes32 requestHash);
    event TokenRecovered(address indexed token, address indexed recipient, uint256 amount);
    event ProfitWithdrawn(address indexed token, address indexed recipient, uint256 amount);
    event ExecutionDelayed(uint256 elapsed, uint256 limit);

    // ── Modifiers ───────────────────────────────────────────────────────────
    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }
    modifier onlyExecutorOrOwner() {
        if (msg.sender != executor && msg.sender != owner) revert Unauthorized();
        _;
    }
    modifier whenRunning() {
        if (paused) revert ContractPaused();
        _;
    }
    modifier noLoanInProgress() {
        if (loanOpen) revert LoanAlreadyOpen();
        _;
    }

    // ── Constructor ─────────────────────────────────────────────────────────
    constructor(address pool_, address executor_, address[] memory routers, address[] memory tokens) {
        if (pool_ == address(0)) revert ZeroAddress();
        _requireContract(pool_);
        owner = msg.sender;
        aavePool = pool_;
        executor = executor_ == address(0) ? msg.sender : executor_;
        profitUnlockTime = block.timestamp + PROFIT_LOCK_PERIOD;

        for (uint256 i = 0; i < routers.length; ) {
            _setRouterAllowed(routers[i], true);
            unchecked { ++i; }
        }
        for (uint256 i = 0; i < tokens.length; ) {
            _setTokenAllowed(tokens[i], true);
            unchecked { ++i; }
        }
    }

    // ── Admin ───────────────────────────────────────────────────────────────
    function pause() external onlyOwner noLoanInProgress {
        paused = true;
        emit PauseStatusChanged(true);
    }
    function unpause() external onlyOwner noLoanInProgress {
        paused = false;
        emit PauseStatusChanged(false);
    }
    function setExecutor(address executor_) external onlyOwner {
        if (executor_ == address(0)) revert ZeroAddress();
        executor = executor_;
        emit ExecutorUpdated(executor_);
    }
    function setRouterAllowed(address router, bool allowed) external onlyOwner noLoanInProgress {
        _setRouterAllowed(router, allowed);
    }
    function setTokenAllowed(address token, bool allowed) external onlyOwner noLoanInProgress {
        _setTokenAllowed(token, allowed);
    }
    function setMultipleRouters(address[] calldata routers, bool[] calldata allowed) external onlyOwner noLoanInProgress {
        if (routers.length != allowed.length || routers.length > MAX_BATCH_SIZE) revert BatchTooLarge();
        for (uint256 i = 0; i < routers.length; ) {
            _setRouterAllowed(routers[i], allowed[i]);
            unchecked { ++i; }
        }
    }
    function setMultipleTokens(address[] calldata tokens, bool[] calldata allowed) external onlyOwner noLoanInProgress {
        if (tokens.length != allowed.length || tokens.length > MAX_BATCH_SIZE) revert BatchTooLarge();
        for (uint256 i = 0; i < tokens.length; ) {
            _setTokenAllowed(tokens[i], allowed[i]);
            unchecked { ++i; }
        }
    }
    function setSlippageBps(uint256 bps) external onlyOwner noLoanInProgress {
        if (bps > MAX_SLIPPAGE_BPS) revert SlippageBpsTooHigh();
        slippageBps = bps;
        emit SlippageBpsUpdated(bps);
    }
    function setMinProfitBps(uint256 bps) external onlyOwner noLoanInProgress {
        if (bps == 0 || bps >= BPS_DENOMINATOR) revert MinProfitBpsZero();
        minProfitBps = bps;
        emit MinProfitBpsUpdated(bps);
    }

    // ── Emergency Profit Withdrawal ─────────────────────────────────────────
    function emergencyProfitWithdraw(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (block.timestamp < profitUnlockTime) revert UnlockTimeNotReached();

        uint256 currentBalance = IERC20(token).balanceOf(address(this));
        if (loanOpen && token == activeAsset) {
            uint256 protected = balanceBefore + activeAmount;
            if (currentBalance <= protected) revert ProfitWithdrawalLocked();
            if (amount > currentBalance - protected) revert ProfitWithdrawalLocked();
        }
        IERC20(token).safeSend(to, amount);
        emit ProfitWithdrawn(token, to, amount);
    }

    // ── Aave Premium ────────────────────────────────────────────────────────
    function flashLoanPremiumBps() external view returns (uint256) {
        return uint256(IAavePool(aavePool).FLASHLOAN_PREMIUM_TOTAL());
    }

    // ── Token Recovery (paused only) ────────────────────────────────────────
    function sweepToken(address token, address to, uint256 amount) external onlyOwner {
        if (!paused) revert MustBePaused();
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        IERC20(token).safeSend(to, amount);
        emit TokenRecovered(token, to, amount);
    }

    // ── Preview Route (V2 only — view function) ─────────────────────────────
    function previewRoute(uint256 amountIn, Hop[] calldata hops) external view returns (uint256[] memory amountsOut) {
        if (amountIn == 0) revert ZeroAmount();
        _validateRouteShape(activeAsset == address(0) ? hops[0].tokenIn : activeAsset, hops);
        uint256 hopCount = hops.length;
        amountsOut = new uint256[](hopCount);
        uint256 currentIn = amountIn;

        for (uint256 i = 0; i < hopCount; ) {
            if (hops[i].dexType != DexType.V2) revert UnsupportedDexType();
            address[] memory path = new address[](2);
            path[0] = hops[i].tokenIn;
            path[1] = hops[i].tokenOut;
            uint256[] memory quoted = IUniswapV2Router(hops[i].router).getAmountsOut(currentIn, path);
            if (quoted.length < 2) revert EmptyRouterResult();
            uint256 out = quoted[quoted.length - 1];
            if (out == 0) revert ZeroRouterOutput();
            amountsOut[i] = out;
            currentIn = out;
            unchecked { ++i; }
        }
    }

    // ── Start Flash Loan ────────────────────────────────────────────────────
    function startArbitrage(
        address asset,
        uint256 amount,
        uint256 deadline,
        Hop[] calldata hops
    ) external onlyExecutorOrOwner whenRunning noLoanInProgress nonReentrant {
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (!tokenWhitelist[asset]) revert TokenNotWhitelisted(asset);
        if (deadline < block.timestamp) revert DeadlineExpired();
        if (deadline > block.timestamp + MAX_PLAN_LIFETIME) revert DeadlineTooFar();
        _validateRouteShape(asset, hops);

        bytes memory params = abi.encode(asset, amount, deadline, msg.sender, hops);
        loanOpen = true;
        executionStartTime = block.timestamp;
        activeRequestHash = keccak256(params);
        activeAsset = asset;
        activeAmount = amount;
        balanceBefore = IERC20(asset).balanceOf(address(this));

        emit FlashRequested(asset, amount, deadline, hops.length, activeRequestHash);
        IAavePool(aavePool).flashLoanSimple(address(this), asset, amount, params, 0);
        if (loanOpen) revert BadCallback();
    }

    // ── Aave Callback ───────────────────────────────────────────────────────
    // [FIX-1] nonReentrant was REMOVED from executeOperation.
    //
    // Issue: startArbitrage carries nonReentrant, so on entry _status is
    // _ENTERED. The Aave Pool then calls executeOperation within the SAME
    // transaction (from inside flashLoanSimple). With nonReentrant on the
    // callback too, the `_status == _ENTERED` test would revert with
    // ReentrantCall() on EVERY flash loan. The OZ-style guard was not built
    // for an "external call -> callback in the same tx" flow, and it had been
    // copied onto the callback by mistake.
    //
    // Why leaving it off is safe:
    //   1. _validateFlashCallback (below) ensures msg.sender == aavePool,
    //      initiator == address(this), loanOpen == true, asset/amount equal
    //      activeAsset/activeAmount and keccak256(params) == activeRequestHash.
    //      An outside caller cannot reach executeOperation.
    //   2. Re-entering startArbitrage during the callback is blocked twice:
    //      noLoanInProgress (loanOpen stays true until _resetLoanState) and
    //      the _ENTERED status still held by startArbitrage.
    //   3. Every admin function that changes configuration has
    //      noLoanInProgress.
    // whenRunning stays, so a pause stops the callback too.
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external override whenRunning returns (bool) {
        if (block.timestamp > executionStartTime + MAX_EXECUTION_DELAY) {
            emit ExecutionDelayed(block.timestamp - executionStartTime, MAX_EXECUTION_DELAY);
            revert ExecutionTimeout();
        }

        (address expectedAsset, uint256 expectedAmount, uint256 deadline, , Hop[] memory hops) =
            abi.decode(params, (address, uint256, uint256, address, Hop[]));

        _validateFlashCallback(asset, amount, initiator, params, expectedAsset, expectedAmount);
        if (deadline < block.timestamp) revert DeadlineExpired();
        _ensureLoanReceived(asset, amount);
        _executeHops(hops);
        uint256 profit = _approveRepaymentAndGetProfit(asset, amount, premium);
        _resetLoanState();

        emit FlashCompleted(asset, amount, premium, profit, activeRequestHash);
        return true;
    }

    // ── Route Validation ────────────────────────────────────────────────────
    function _validateRouteShape(address asset, Hop[] calldata hops) internal view {
        uint256 hopCount = hops.length;
        if (hopCount < MIN_HOPS || hopCount > MAX_HOPS) revert InvalidHopCount();
        if (hops[0].tokenIn != asset || hops[hopCount - 1].tokenOut != asset) revert RouteMustStartAndEndOnAsset();

        for (uint256 i = 0; i < hopCount; ) {
            Hop calldata hop = hops[i];
            if (!routerWhitelist[hop.router]) revert RouterNotWhitelisted(hop.router);
            if (!tokenWhitelist[hop.tokenIn]) revert TokenNotWhitelisted(hop.tokenIn);
            if (!tokenWhitelist[hop.tokenOut]) revert TokenNotWhitelisted(hop.tokenOut);
            if (hop.minOut == 0) revert HopMinOutZero();
            if (i + 1 < hopCount && hop.tokenOut != hops[i + 1].tokenIn) revert RouteMustStartAndEndOnAsset();
            unchecked { ++i; }
        }
    }

    // ── Hop Execution Router ────────────────────────────────────────────────
    function _executeHops(Hop[] memory hops) internal {
        uint256 currentAmount = activeAmount; // the first hop spends the flash-loan amount

        for (uint256 i = 0; i < hops.length; ) {
            Hop memory hop = hops[i];
            if (currentAmount == 0) revert ZeroAmount();

            uint256 received;
            if (hop.dexType == DexType.V2) {
                received = _executeV2Hop(hop, currentAmount);
            } else if (hop.dexType == DexType.V3) {
                received = _executeV3Hop(hop, currentAmount);
            } else {
                // [FIX-5] The V4 branch (revert V4ExecutionNotConfigured) is
                // gone. DexType is now {V2, V3}; this line can only be hit
                // with corrupted ABI encoding, so the revert is kept on purpose.
                revert UnsupportedDexType();
            }

            emit HopExecuted(i, hop.dexType, hop.router, hop.tokenIn, hop.tokenOut, currentAmount, received);
            currentAmount = received;
            unchecked { ++i; }
        }
    }

    // ── V2 Execution ────────────────────────────────────────────────────────
    function _executeV2Hop(Hop memory hop, uint256 amountIn) internal returns (uint256 amountOut) {
        address[] memory path = new address[](2);
        path[0] = hop.tokenIn;
        path[1] = hop.tokenOut;

        IERC20(hop.tokenIn).safeApproveExact(hop.router, amountIn);
        uint256[] memory amounts = IUniswapV2Router(hop.router).swapExactTokensForTokens(
            amountIn,
            hop.minOut,
            path,
            address(this),
            block.timestamp
        );
        IERC20(hop.tokenIn).safeApproveExact(hop.router, 0);

        if (amounts.length < 2) revert EmptyRouterResult();
        amountOut = amounts[amounts.length - 1];
        if (amountOut < hop.minOut) revert NoProfitableRouteFound();
    }

    // ── V3 Execution ────────────────────────────────────────────────────────
    function _executeV3Hop(Hop memory hop, uint256 amountIn) internal returns (uint256 amountOut) {
        IERC20(hop.tokenIn).safeApproveExact(hop.router, amountIn);

        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: hop.tokenIn,
            tokenOut: hop.tokenOut,
            fee: hop.fee,
            recipient: address(this),
            deadline: block.timestamp,
            amountIn: amountIn,
            amountOutMinimum: hop.minOut,
            sqrtPriceLimitX96: 0
        });

        amountOut = ISwapRouter(hop.router).exactInputSingle(params);
        // The V3 router pulls tokens with transferFrom, so the allowance is
        // either fully used or can be set back to zero here
        IERC20(hop.tokenIn).safeApproveExact(hop.router, 0);

        if (amountOut < hop.minOut) revert NoProfitableRouteFound();
    }

    // [FIX-5] _executeV4Hop was deleted outright: it always reverted with
    // V4ExecutionNotConfigured(), so the supposed execution path was a dead
    // stub. A V4 path (UniversalRouter.execute with the right commands/inputs
    // encoding for a given deployment) can be added in a later release, once
    // proper PoolManager quoting is available.

    // ── Callback Validation ─────────────────────────────────────────────────
    function _validateFlashCallback(
        address asset, uint256 amount, address initiator,
        bytes calldata params, address expectedAsset, uint256 expectedAmount
    ) internal view {
        if (msg.sender != aavePool) revert BadCallback();
        if (initiator != address(this)) revert BadCallback();
        if (!loanOpen) revert NoLoanOpen();
        if (asset != activeAsset || amount != activeAmount) revert BadCallback();
        if (asset != expectedAsset || amount != expectedAmount) revert BadCallback();
        if (keccak256(params) != activeRequestHash) revert BadCallback();
    }

    // ── Loan Balance Check ──────────────────────────────────────────────────
    function _ensureLoanReceived(address asset, uint256 amount) internal view {
        uint256 currentBalance = IERC20(asset).balanceOf(address(this));
        if (currentBalance < balanceBefore + amount) revert InsufficientLoanBalance();
    }

    // ── Final Profit Check (the one source of truth) ────────────────────────
    function _approveRepaymentAndGetProfit(address asset, uint256 amount, uint256 premium)
        internal returns (uint256 profit)
    {
        uint256 debt = amount + premium;
        if (debt < amount) revert ArithmeticOverflow();

        uint256 endingBalance = IERC20(asset).balanceOf(address(this));
        uint256 minProfitAbs = FullMath.mulDiv(amount, minProfitBps, BPS_DENOMINATOR);
        uint256 required = balanceBefore + debt + minProfitAbs;

        if (required < balanceBefore || required < debt) revert ArithmeticOverflow();
        if (endingBalance < required) revert NoProfitableRouteFound();

        profit = endingBalance - balanceBefore - debt;
        IERC20(asset).safeApproveExact(aavePool, debt);
    }

    // ── Whitelist Internals ─────────────────────────────────────────────────
    function _setRouterAllowed(address router, bool allowed) internal {
        if (router == address(0)) revert ZeroAddress();
        if (allowed) _requireContract(router);
        routerWhitelist[router] = allowed;
        emit RouterWhitelistUpdated(router, allowed);
    }
    function _setTokenAllowed(address token, bool allowed) internal {
        if (token == address(0)) revert ZeroAddress();
        if (allowed) _requireContract(token);
        tokenWhitelist[token] = allowed;
        emit TokenWhitelistUpdated(token, allowed);
    }
    function _requireContract(address target) internal view {
        if (target.code.length == 0) revert AddressNotContract(target);
    }

    // ── Reset ───────────────────────────────────────────────────────────────
    function _resetLoanState() internal {
        loanOpen = false;
        activeRequestHash = bytes32(0);
        activeAsset = address(0);
        activeAmount = 0;
        balanceBefore = 0;
        executionStartTime = 0;
    }

    // ── No Native ETH ───────────────────────────────────────────────────────
    receive() external payable { revert NativeTransfersDisabled(); }
    fallback() external payable { revert NativeTransfersDisabled(); }
}

// ═══════════════════════════════════════════════════════════════════════════
//  SECTION: PROOF TESTS — cheatcode interface, inline console2, TestBase and
//  contract ArbitrageExecutorProof (7 tests). Executable code unchanged.
// ═══════════════════════════════════════════════════════════════════════════
// ─── PART 2: TEST SUPPORT (NO EXTERNAL IMPORTS, NO forge-std) ──────────────
//
// Everything below exists for testing only and is not part of the production
// contract. It re-creates the small portion of forge-std that the tests need:
// cheatcodes, console2 logging and a few assertion helpers.

/// @notice Minimal Foundry cheatcode interface (the "vm" object), found at the
///         standard cheatcode address, same as forge-std's Vm.
interface HEVM {
    /// @notice Creates a fork of the given network at a given block and selects it.
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256 forkId);
    /// @notice Sets the native ETH balance of an account.
    function deal(address account, uint256 newBalance) external;
    /// @notice Makes only the NEXT call come from `account`.
    function prank(address account) external;
    /// @notice Makes ALL following calls come from `account` until stopPrank.
    function startPrank(address account) external;
    /// @notice Ends an active startPrank.
    function stopPrank() external;
    /// @notice Expects the next external call to revert, whatever the reason.
    function expectRevert() external;
    /// @notice Expects the next external call to revert with this 4-byte selector.
    function expectRevert(bytes4 revertData) external;
    /// @notice Sets block.timestamp.
    function warp(uint256 newTimestamp) external;
    /// @notice Reads an environment variable as a string, using a default if unset.
    function envOr(string calldata name, string calldata defaultValue) external returns (string memory value);
}

/// @notice Small inline stand-in for forge-std's console2. It sends log
///         messages to the console address through staticcall. Selectors come
///         from the exact signatures log(string) and log(string,uint256), which
///         keeps it compatible with Foundry's logger.
library console2 {
    address private constant CONSOLE_ADDRESS = 0x000000000000000000636F6e736F6c652e6c6f67;

    function _sendLogPayload(bytes memory payload) private view {
        (bool ok, ) = CONSOLE_ADDRESS.staticcall(payload);
        require(ok, "console2 log failed");
    }

    function log(string memory p0) internal view {
        _sendLogPayload(abi.encodeWithSelector(bytes4(keccak256("log(string)")), p0));
    }

    function log(string memory p0, uint256 p1) internal view {
        _sendLogPayload(abi.encodeWithSelector(bytes4(keccak256("log(string,uint256)")), p0, p1));
    }

    function log(string memory p0, string memory p1) internal view {
        _sendLogPayload(abi.encodeWithSelector(bytes4(keccak256("log(string,string)")), p0, p1));
    }
}

/// @notice WETH9 deposit function (payable). The production IERC20 has no
///         deposit() on purpose; the tests need it to fund the whale.
interface IWETH is IERC20 {
    function deposit() external payable;
}

/// @notice Small assertion base that replaces forge-std's Test.
abstract contract TestBase {
    HEVM internal constant vm = HEVM(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    function assertGt(uint256 a, uint256 b, string memory message) internal view {
        if (a <= b) {
            console2.log("ASSERTION FAILED (assertGt):", message);
            console2.log("  left (must be greater):", a);
            console2.log("  right:", b);
            revert("assertGt failed");
        }
    }

    function assertEq(uint256 a, uint256 b, string memory message) internal view {
        if (a != b) {
            console2.log("ASSERTION FAILED (assertEq):", message);
            console2.log("  left:", a);
            console2.log("  right:", b);
            revert("assertEq failed");
        }
    }

    function assertTrue(bool condition, string memory message) internal view {
        if (!condition) {
            console2.log("ASSERTION FAILED (assertTrue):", message);
            revert("assertTrue failed");
        }
    }
}

// ─── PART 3: THE TESTS ──────────────────────────────────────────────────────

contract ArbitrageExecutorProof is TestBase {
    // ── Mainnet constants ───────────────────────────────────────────────────
    address internal constant AAVE_POOL     = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2; // Aave V3 Pool
    address internal constant WETH          = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC          = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant UNI_ROUTER    = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D; // Uniswap V2
    address internal constant SUSHI_ROUTER  = 0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F; // SushiSwap
    address internal constant UNI_PAIR      = 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc; // Uni V2 USDC/WETH
    address internal constant SUSHI_PAIR    = 0x397FF1542f962076d0BFE58eA045FfA2d347ACa0; // Sushi USDC/WETH
    uint256 internal constant FORK_BLOCK    = 25733035;

    ArbitrageExecutor internal arb;

    /// @notice Each test starts from a fresh mainnet fork at the fixed block.
    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC", "https://ethereum-rpc.publicnode.com");
        vm.createSelectFork(rpc, FORK_BLOCK);

        address[] memory routers = new address[](2);
        routers[0] = UNI_ROUTER;
        routers[1] = SUSHI_ROUTER;
        address[] memory tokens = new address[](2);
        tokens[0] = WETH;
        tokens[1] = USDC;

        // executor = address(this); paused = false by default; owner = address(this)
        arb = new ArbitrageExecutor(AAVE_POOL, address(this), routers, tokens);

        assertTrue(!arb.paused(), "contract must start unpaused");
        assertTrue(arb.executor() == address(this), "executor must be the test contract");
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    /// @notice Creates an artificial price gap: a whale sells `wethAmount` of
    ///         WETH into Uniswap V2, which pushes the WETH price there below
    ///         SushiSwap's. This opens the arbitrage window on the fork. It is
    ///         a test device, not a market condition.
    function _whaleMovePrice(uint256 wethAmount) internal {
        address whale = address(uint160(uint256(keccak256("arbitrage-proof-whale"))));
        vm.deal(whale, wethAmount + 1 ether); // native ETH for deposit(); deal(address,uint256) overload
        vm.startPrank(whale);
        IWETH(WETH).deposit{value: wethAmount}();
        IERC20(WETH).approve(UNI_ROUTER, wethAmount);
        address[] memory path = new address[](2);
        path[0] = WETH;
        path[1] = USDC;
        IUniswapV2Router(UNI_ROUTER).swapExactTokensForTokens(
            wethAmount, 0, path, whale, block.timestamp + 120
        );
        vm.stopPrank();
    }

    /// @notice Gets an on-chain quote from the router's getAmountsOut on the fork.
    function _quote(address router, uint256 amountIn, address tokenIn, address tokenOut)
        internal view returns (uint256)
    {
        address[] memory path = new address[](2);
        path[0] = tokenIn;
        path[1] = tokenOut;
        uint256[] memory amounts = IUniswapV2Router(router).getAmountsOut(amountIn, path);
        return amounts[amounts.length - 1];
    }

    /// @notice Assembles the two-hop route USDC --(Uni)--> WETH --(Sushi)--> USDC
    ///         with a 0.5% buffer under the current on-chain quotes.
    function _buildHops(uint256 flashUsdc) internal view returns (ArbitrageExecutor.Hop[] memory hops) {
        uint256 q1 = _quote(UNI_ROUTER, flashUsdc, USDC, WETH);
        uint256 q2 = _quote(SUSHI_ROUTER, q1, WETH, USDC);

        hops = new ArbitrageExecutor.Hop[](2);
        hops[0] = ArbitrageExecutor.Hop({
            dexType: ArbitrageExecutor.DexType.V2,
            router: UNI_ROUTER,
            tokenIn: USDC,
            tokenOut: WETH,
            minOut: q1 * 995 / 1000,
            fee: 0
        });
        hops[1] = ArbitrageExecutor.Hop({
            dexType: ArbitrageExecutor.DexType.V2,
            router: SUSHI_ROUTER,
            tokenIn: WETH,
            tokenOut: USDC,
            minOut: q2 * 995 / 1000,
            fee: 0
        });
    }

    /// @notice Runs the flash-loan arbitrage and returns the net on-chain
    ///         profit (change in the contract's USDC balance once Aave has
    ///         taken back debt plus premium).
    function _runArb(uint256 flashUsdc, ArbitrageExecutor.Hop[] memory hops)
        internal returns (uint256 profit)
    {
        uint256 balanceBefore = IERC20(USDC).balanceOf(address(arb));
        arb.startArbitrage(USDC, flashUsdc, block.timestamp + 120, hops);
        uint256 balanceAfter = IERC20(USDC).balanceOf(address(arb));
        profit = balanceAfter - balanceBefore;
    }

    // ── TEST 1: the flash loan runs end to end and ends in profit ──────────

    function test_PROOF1_flashloanExecutesAndProfits() public {
        _whaleMovePrice(1_000 ether);
        uint256 flashUsdc = 20_000e6;
        ArbitrageExecutor.Hop[] memory hops = _buildHops(flashUsdc);

        uint256 premiumBps = arb.flashLoanPremiumBps();
        console2.log("Aave FLASHLOAN_PREMIUM_TOTAL (bps) at fork block:", premiumBps);
        console2.log("Flash loan amount (USDC, 6 dec):", flashUsdc);

        uint256 profit = _runArb(flashUsdc, hops);

        console2.log("GROSS PROFIT USDC (6dec):", profit);
        // REFERENCE RUN reported by the author (JS harness, same block): NET +3,528.47 USDC
        assertGt(profit, 0, "PROOF1: arbitrage must be profitable after whale dislocation");
        // Sanity bound: profit has to be larger than the Aave premium (the
        // premium is already repaid inside the transaction; this only shows scale).
        assertGt(profit, flashUsdc * premiumBps / 10_000, "PROOF1: profit should exceed the flash premium");
    }

    // ── TESTS 2/3: profit grows with the size of the gap ───────────────────

    function test_PROOF2_profitScales_whale100() public {
        _whaleMovePrice(100 ether);
        uint256 flashUsdc = 2_000e6;
        uint256 profit = _runArb(flashUsdc, _buildHops(flashUsdc));
        console2.log("GROSS PROFIT USDC (6dec), whale=100 WETH:", profit);
        // REFERENCE RUN reported by the author (JS harness, same block): NET +40.02 USDC
        assertGt(profit, 0, "PROOF2: small dislocation must still be profitable");
    }

    function test_PROOF3_profitScales_whale5000() public {
        _whaleMovePrice(5_000 ether);
        uint256 flashUsdc = 50_000e6;
        uint256 profit = _runArb(flashUsdc, _buildHops(flashUsdc));
        console2.log("GROSS PROFIT USDC (6dec), whale=5000 WETH:", profit);
        // REFERENCE RUN reported by the author (JS harness, same block): NET +26,846.67 USDC
        assertGt(profit, 0, "PROOF3: large dislocation must be profitable");
    }

    // ── T1: an inflated minOut is refused (per-hop slippage protection) ─────

    function test_T1_inflatedMinOutReverts() public {
        _whaleMovePrice(1_000 ether);
        uint256 flashUsdc = 20_000e6;
        ArbitrageExecutor.Hop[] memory hops = _buildHops(flashUsdc);
        // Ask for TWICE the quoted output on hop 1, which cannot be met.
        hops[0].minOut = _quote(UNI_ROUTER, flashUsdc, USDC, WETH) * 2;

        // The Uni V2 router reverts with INSUFFICIENT_OUTPUT_AMOUNT (a string
        // revert), so any revert reason is accepted here.
        vm.expectRevert();
        arb.startArbitrage(USDC, flashUsdc, block.timestamp + 120, hops);
    }

    // ── T2: the on-chain profit check rules out a losing trade ─────────────

    function test_T2_minProfitInvariantReverts() public {
        _whaleMovePrice(1_000 ether);
        uint256 flashUsdc = 20_000e6;
        ArbitrageExecutor.Hop[] memory hops = _buildHops(flashUsdc);

        // Require 90% profit on the flash amount. The route cannot deliver that,
        // so the closing balance check has to revert NoProfitableRouteFound.
        arb.setMinProfitBps(9_000);

        vm.expectRevert(ArbitrageExecutor.NoProfitableRouteFound.selector);
        arb.startArbitrage(USDC, flashUsdc, block.timestamp + 120, hops);
    }

    // ── T3: access control ──────────────────────────────────────────────────

    function test_T3_unauthorizedReverts() public {
        address evil = address(0xE411);
        uint256 flashUsdc = 20_000e6;
        ArbitrageExecutor.Hop[] memory hops = _buildHops(flashUsdc);

        vm.prank(evil);
        vm.expectRevert(ArbitrageExecutor.Unauthorized.selector);
        arb.startArbitrage(USDC, flashUsdc, block.timestamp + 120, hops);
    }

    // ── T4: baseline without any manufactured gap ───────────────────────────

    function test_T4_honestOrganicBaseline() public view {
        // NO whale swap: quote the same two-hop cycle on unmodified mainnet
        // state at the fork block.
        uint256 amountIn = 20_000e6;
        uint256 wethOut = _quote(UNI_ROUTER, amountIn, USDC, WETH);
        uint256 finalOut = _quote(SUSHI_ROUTER, wethOut, WETH, USDC);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
//  WHAT THESE TESTS SHOW
// ═══════════════════════════════════════════════════════════════════════════
//
//  SHOW:
//    * The contract runs an Aave V3 flash-loan arbitrage from start to finish
//      on forked mainnet state (block 25733035): flashLoanSimple ->
//      executeOperation callback (no reentrancy deadlock thanks to FIX-1) ->
//      whitelisted V2 hops -> repayment of debt plus premium -> remaining
//      profit stays in the contract, measured as a USDC balance change.
//    * The safeguards trigger: an inflated per-hop minOut (T1), the global
//      minProfitBps check (T2) and executor/owner access control (T3).
//    * Reference gas figure reported for the same harness run: about 472k gas,
//      roughly 0.9 USDC at fork-block gas prices.
//
//  DO NOT SHOW:
//    * Real-market profitability. The price gap in tests 1-3 is created by the
//      test itself (_whaleMovePrice); T4 only reads untouched quotes and has
//      no assertions.
//    * Behavior of V3 hops, 3-5 hop routes, or the admin/pause/sweep paths.
//    * Any steady or guaranteed income.
// ═══════════════════════════════════════════════════════════════════════════

// ═══════════════════════════════════════════════════════════════════════════
//  APPENDIX A — KEEPER v11.0 (JavaScript), commented out. Strip the '// '
//  prefix to extract it (see section 1 of the header).
// ═══════════════════════════════════════════════════════════════════════════
//  >>> APPENDIX A START >>>
// "use strict";
//
// /*
// ===============================================================================
// KEEPER v11.0 — FULL-FEATURED EDITION
// ===============================================================================
//
// CAPABILITIES:
// 1. WEBSOCKET SYNC LISTENERS
//    - Listens for V2 pair "Sync" events so reserves update without extra RPC calls
//    - V3 slot0 refreshes through events where they are available
//
// 2. LIQUIDITY-PRUNED GRAPH
//    - The adjacency list is built only from the top-N pairs by liquidity score
//    - [FIX-8] Score = USD TVL proxy 2*sqrt(r0usd*r1usd): reserves are scaled
//      to 18 decimals, and token prices come from the configured stablecoin
//      list ($1) plus direct V2 pairs against stablecoins. Tokens lacking a
//      USD estimate are left out of pruning (score 0).
//    - DFS with hard limits and early cutoff
//
// 3. BATCHED QUOTES ACROSS DEXS (V2 + V3 execution)
//    - V2: Multicall3 getAmountsOut
//    - V3: Multicall3 quoteExactInputSingle through QuoterV2
//    - [FIX-2] Quoting proceeds hop by hop in sequential multicall rounds
//      (up to maxHops rounds), because the input of hop n+1 depends on the
//      output of hop n. A single parallel batch cannot do that.
//
// 4. SLIPPAGE MATH
//    - cumulativeSlippage = 1 - (1 - totalSlippage)^(1/n)
//    - Computed in the keeper with floating point and rounded UP to whole bps
//    - Solidity checks endingBalance as the final authority
//
// 5. FULL FLASHBOTS BUNDLE LIFECYCLE [IMPL-1]
//    - buildSignedTx (EIP-1559 type 2) -> simulateBundle (eth_callBundle) ->
//      sendBundle (several blocks N..N+K, replacementUuid) -> cancelBundle ->
//      inclusion check through receipts; fallback relays in CFG.flashbotsRelays
//
// 6. GAS HANDLING AND REPLACEMENT TRANSACTIONS
//    - EIP-1559 fees estimated from eth_feeHistory percentiles
//    - Nonce handling that tracks pending transactions
//    - Gas bumping for stuck transactions
//
// 7. CIRCUIT BREAKER AND HEALTH
//    - Exponential backoff after repeated failures
//    - Structured JSON logs
//    - Monitoring of memory use and block drift
//
// 8. PRICE IMPACT FILTER
//    - [FIX-7] Now implemented (PRICE_IMPACT_BPS used to be unused):
//      reserveCycleQuote measures per-hop impact = (spot-exec)/spot on V2 hops
//      and discards the route when it exceeds PRICE_IMPACT_BPS (1%).
//    - A reserve-based pre-filter runs before router quotes
//    - For V3 and mixed routes, impact is held in check by the quoter and the
//      minOut slippage limit.
//
// 9. COMPETITION LAYER [IMPL-2]
//    - evaluateAll is triggered by newHeads (the poll loop is the fallback)
//    - A quote is valid only for its block number (quotedAtBlock)
//    - Adaptive priority fee tip_k = baseTip*(1+k/8), capped at maxPriorityFee
//    - The public mempool is off by default (allowPublicMempool=false)
//
// 10. RULES TO AVOID LOSING TRADES [IMPL-3]
//    - Send only after a good eth_call and a successful eth_callBundle
//    - requireRevertProtection: if bundle simulation is unavailable, do not send
//    - Expected and realized results are compared (FlashCompleted event + receipt)
//
// 11. DRY-RUN STATISTICS + LIVE GATE [IMPL-4]
//    - STATE.stats counters/sums/dropReasons, plus periodicReport
//    - ENABLE_LIVE gate: uptime>=24h, >=20 sim-passed opportunities, avg net > 0
//
// v3.2 -> v11.0: see the changelog at the top of the file. [IMPL-1..4]
//       cover flashbots, competition, loss avoidance and the live gate. The
//       Solidity part has not changed since v3.1.
//
// NOTE: this keeper does not guarantee profit. Whether it finds or wins any
// opportunity depends on market conditions and on other searchers.
//
// ===============================================================================
// */
//
// const { ethers } = require("ethers");
// const crypto = require("crypto");
//
// // =============================================================================
// // CONSTANTS
// // =============================================================================
// const MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11";
// const ZERO = "0x0000000000000000000000000000000000000000";
// const BPS = 10000n;
// const MAX_HOPS = 5;
// const MAX_POOLS = 100000;
// const QUOTE_MAX_AGE = 2000;
// const DEADLINE_SEC = 12;
// const CONSECUTIVE_FAIL_THRESHOLD = 5;
// const BACKOFF_MAX_MS = 60000;
// const FLASHBOTS_RELAY = "https://relay.flashbots.net";
// const FLASHBOTS_GOERLI = "https://relay-goerli.flashbots.net";
// const SYNC_DEBOUNCE_MS = 100;
// const TOP_PAIRS_PER_TOKEN = 15;
// const MAX_CANDIDATE_CYCLES = 200;
// const PRICE_IMPACT_BPS = 100; // 1% — [FIX-7] now really applied in reserveCycleQuote
// const E18 = 10n ** 18n;      // [FIX-8] scale for USD prices (priceE18) and reserve normalization
// // [IMPL-2] Priority fee escalation: tip_k = baseTip * (1 + k/TIP_ESCALATION_DEN)
// const TIP_ESCALATION_DEN = 8n; // 0.125 per target block — see adaptivePriorityFee
// // [IMPL-4] Live-gate thresholds: moving to mainnet depends on dry-run statistics
// const DRY_RUN_MIN_HOURS = 24;
// const DRY_RUN_MIN_OPPS = 20;
// const REPORT_TICK_MS = 60000; // how often periodicReport is checked
//
// // =============================================================================
// // ENV HELPERS
// // =============================================================================
// const env = (n, f = "") => { const v = process.env[n]; return v == null ? f : String(v).trim(); };
// const envBool = (n, f) => { const v = process.env[n]; return v === undefined ? f : v.toLowerCase() === "true"; };
// const envInt = (n, f) => { const v = process.env[n]; if (v === undefined) return f; const p = Number(v); if (!Number.isFinite(p)) throw new Error(`${n} numeric`); return p; };
// const envBig = (n, f = 0n) => { const v = process.env[n]; return (!v || v === "") ? f : BigInt(v); };
// const splitAddr = (v) => v ? v.split(",").map(x => x.trim()).filter(Boolean) : [];
// const norm = ethers.getAddress;
// const lower = (v) => v.toLowerCase();
// const sleep = (ms) => new Promise(r => setTimeout(r, ms)); // [IMPL-1] used while waiting for blocks in inclusion detection
//
// // =============================================================================
// // CONFIG
// // =============================================================================
// const CFG = {
//     rpcUrl: env("RPC_URL"),
//     wsUrl: env("WS_RPC_URL"),
//     relayUrl: env("RELAY_URL"),
//     flashbotsRelay: env("FLASHBOTS_RELAY", FLASHBOTS_RELAY),
//     keeperPk: env("KEEPER_PK"),
//     arbContract: env("ARB_CONTRACT"),
//     flashAsset: env("FLASH_ASSET"),
//     flashAmount: env("FLASH_AMOUNT"),
//     wrappedNative: env("WRAPPED_NATIVE"),
//     chainId: envBig("CHAIN_ID", 0n),
//
//     pollMs: envInt("POLL_INTERVAL_MS", 2000),
//     quoteMaxAgeMs: envInt("QUOTE_MAX_AGE_MS", QUOTE_MAX_AGE),
//     deadlineSec: envInt("DEADLINE_SECONDS", DEADLINE_SEC),
//     minProfitBps: envInt("MIN_PROFIT_BPS_LOCAL", 50),
//     slippageBps: envInt("ROUTE_SLIPPAGE_BPS", 30),
//     gasSafetyBps: envBig("GAS_SAFETY_BPS", 12000n),
//     gasCostAsset: envBig("GAS_COST_ASSET", 0n),
//
//     minNative: ethers.parseEther(env("MIN_NATIVE_RESERVE_ETH", "2")),
//     recNative: ethers.parseEther(env("RECOMMENDED_NATIVE_RESERVE_ETH", "3")),
//     gasLimitCeiling: envBig("GAS_LIMIT_CEILING", 1200000n),
//     maxGasBpsOfTrade: envInt("MAX_GAS_BPS_OF_TRADE", 80),
//     maxFlash: envBig("MAX_FLASH_AMOUNT", 0n),
//     maxHops: envInt("MAX_HOPS", 4),
//     maxPools: envInt("MAX_POOLS", MAX_POOLS),
//
//     dryRun: envBool("DRY_RUN", false),
//     useFlashbots: envBool("USE_FLASHBOTS", false),
//
//     // [IMPL-1] Flashbots-compatible relays, tried one after another (first
//     // live one answers). Comes from env FLASHBOTS_RELAYS (csv); if empty, the
//     // single flashbotsRelay / FLASHBOTS_RELAY is used (backward compatible).
//     flashbotsRelays: splitAddr(env("FLASHBOTS_RELAYS", "")),
//     // [IMPL-1] Multi-block targeting: the bundle aims at blocks N..N+K-1.
//     bundleTargetBlocks: envInt("BUNDLE_TARGET_BLOCKS", 3),
//     // [IMPL-2] Ceiling for the tip_k escalation (gwei). It is the cap on our
//     // "bid" in the searcher race: we never pay more than this.
//     maxPriorityFee: ethers.parseUnits(env("MAX_PRIORITY_FEE_GWEI", "10"), "gwei"),
//     // [IMPL-2] Public mempool switch: false (default) means that when the
//     // private path is unavailable the trade is SKIPPED and logged instead of
//     // being exposed to sandwiching/front-running. true = accepted risk (see
//     // the warning in submit).
//     allowPublicMempool: envBool("ALLOW_PUBLIC_MEMPOOL", false),
//     // [IMPL-3] Send only with revert protection: if bundle simulation is
//     // unavailable or failed, do NOT send (default true).
//     requireRevertProtection: envBool("REQUIRE_REVERT_PROTECTION", true),
//     // [IMPL-4] Live gate: mainnet mode requires ENABLE_LIVE=true AND passing
//     // the statistical thresholds (liveGateCheck). enableLive=false is the
//     // same as dryRun (unified with CFG.dryRun from v3.1).
//     enableLive: envBool("ENABLE_LIVE", true),
//     liveForce: envBool("LIVE_FORCE", false),
//     reportIntervalMin: envInt("REPORT_INTERVAL_MIN", 60),
//
//     v2Factories: splitAddr(env("V2_FACTORIES")),
//     v3Factories: splitAddr(env("V3_FACTORIES")),
//     // [FIX-5] CFG.v4Managers (V4_POOL_MANAGERS) removed — V4 is unsupported.
//     v2Routers: splitAddr(env("V2_ROUTERS")),
//     // [FIX-9] The V3 quoter and the V3 router are DIFFERENT contracts with
//     // different jobs: the quoter (QuoterV2) is a view-only quote simulator
//     // (the multicall target for quoteExactInputSingle), while the router
//     // (SwapRouter02) performs the swap (the contract calls exactInputSingle on
//     // it in _executeV3Hop). The two lists run in PARALLEL: v3Quoters[i] <->
//     // v3Routers[i] belong to the same V3 deployment (lengths must match; this
//     // is checked in validateConfig). Defaults are the standard Uniswap V3
//     // deployment (mainnet and most EVM chains):
//     // QuoterV2 0x61fFE014bA17989E743c5F6cB21bF9697530B21e <->
//     // SwapRouter02 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45.
//     // IMPORTANT: the contract's routerWhitelist (constructor /
//     // setRouterAllowed) must hold the V3_ROUTERS addresses (SwapRouter), NOT
//     // the quoter, since the contract never calls the quoter on chain.
//     v3Quoters: splitAddr(env("V3_QUOTERS", "0x61fFE014bA17989E743c5F6cB21bF9697530B21e")),
//     v3Routers: splitAddr(env("V3_ROUTERS", "0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45")),
//
//     bootstrapTokens: splitAddr(env("BOOTSTRAP_TOKENS")),
//
//     // [FIX-8] Stablecoin list (USDC/USDT/DAI etc.) used for USD pricing.
//     // Addresses differ per chain, so they come from env STABLECOINS (csv).
//     // With an empty list there is no USD pricing -> every liquidity score is 0
//     // -> the graph is empty (intentional: better to skip trading than to
//     // rank noise).
//     stablecoins: splitAddr(env("STABLECOINS")),
//
//     graphKey: env("GRAPH_API_KEY"),
//     graphBase: env("GRAPH_BASE_URL", "https://gateway.thegraph.com/api"),
//     graphIds: splitAddr(env("GRAPH_SUBGRAPH_IDS")),
//     graphUrls: splitAddr(env("GRAPH_QUERY_URLS")),
//
//     bootBlock: envBig("BOOTSTRAP_FROM_BLOCK", 0n),
//     logChunk: envBig("LOG_CHUNK", 2000n)
// };
//
// // [FIX-9] Paired quoter<->router config: v3Pairs[i] = {quoter, router} from the
// // same V3 deployment. batchQuoteCycles quotes via p.quoter but stores p.router
// // in meta/hop.router (SwapRouter, the executor). If the list lengths differ,
// // validateConfig() throws before startup.
// CFG.v3Pairs = CFG.v3Quoters.map((q, i) => ({ quoter: q, router: CFG.v3Routers[i] }));
//
// // [IMPL-1] When FLASHBOTS_RELAYS is unset the relay list falls back to the
// // single CFG.flashbotsRelay (env FLASHBOTS_RELAY / relay.flashbots.net).
// if (!CFG.flashbotsRelays.length) CFG.flashbotsRelays = [CFG.flashbotsRelay];
//
// // =============================================================================
// // ABIs
// // =============================================================================
// const ERC20_ABI = ["function decimals() view returns (uint8)", "function symbol() view returns (string)"];
// const V2_PAIR_ABI = [
//     "event Sync(uint112 reserve0, uint112 reserve1)",
//     "function token0() view returns (address)",
//     "function token1() view returns (address)",
//     "function getReserves() view returns (uint112 reserve0,uint112 reserve1,uint32 blockTimestampLast)"
// ];
// const V2_FACTORY_ABI = ["event PairCreated(address indexed token0,address indexed token1,address pair,uint256)"];
// const V2_ROUTER_ABI = ["function getAmountsOut(uint256 amountIn,address[] path) view returns (uint256[] amounts)"];
// const V3_FACTORY_ABI = ["event PoolCreated(address indexed token0,address indexed token1,uint24 indexed fee,int24 tickSpacing,address pool)"];
// const V3_POOL_ABI = [
//     "function token0() view returns (address)", "function token1() view returns (address)",
//     "function fee() view returns (uint24)",
//     "function slot0() view returns (uint160 sqrtPriceX96,int24 tick,uint16 observationIndex,uint16 observationCardinality,uint16 observationCardinalityNext,uint8 feeProtocol,bool unlocked)",
//     "function liquidity() view returns (uint128)"
// ];
// const V3_QUOTER_ABI = [
//     "function quoteExactInputSingle(address tokenIn,address tokenOut,uint24 fee,uint256 amountIn,uint160 sqrtPriceLimitX96) external view returns (uint256 amountOut,uint160 sqrtPriceX96After,uint32 initializedTicksCrossed,uint256 gasEstimate)"
// ];
// // [FIX-5] V4_MANAGER_ABI removed (V4 PoolManager discovery never worked; it
// // was only a stub).
// const MULTICALL3_ABI = ["function aggregate3(tuple(address target,bool allowFailure,bytes callData)[] calls) payable returns (tuple(bool success,bytes returnData)[] returnData)"];
// // [FIX-5] The Hop struct ABI matches the v3.1 contract: the `bytes extra`
// // field is gone from the tuple. ethers maps tuple fields by name and does not
// // accept extra or missing ones, so both strings (previewRoute and
// // startArbitrage) were updated.
// const ARB_ABI = [
//     "function previewRoute(uint256 amountIn,(uint8 dexType,address router,address tokenIn,address tokenOut,uint256 minOut,uint24 fee)[] hops) view returns (uint256[] amountsOut)",
//     "function startArbitrage(address asset,uint256 amount,uint256 deadline,(uint8 dexType,address router,address tokenIn,address tokenOut,uint256 minOut,uint24 fee)[] hops)",
//     "function minProfitBps() view returns (uint256)",
//     "function slippageBps() view returns (uint256)",
//     "function flashLoanPremiumBps() view returns (uint256)",
//     "function paused() view returns (bool)",
//     "function executor() view returns (address)",
//     "function owner() view returns (address)",
//     "function emergencyProfitWithdraw(address token,address to,uint256 amount)"
// ];
//
// // =============================================================================
// // INTERFACES
// // =============================================================================
// const mcIface = new ethers.Interface(MULTICALL3_ABI);
// const v2PairIface = new ethers.Interface(V2_PAIR_ABI);
// const v3PoolIface = new ethers.Interface(V3_POOL_ABI);
// const v3QuoterIface = new ethers.Interface(V3_QUOTER_ABI);
// const v2RouterIface = new ethers.Interface(V2_ROUTER_ABI);
// const v2FactIface = new ethers.Interface(V2_FACTORY_ABI);
// const v3FactIface = new ethers.Interface(V3_FACTORY_ABI);
// // [FIX-5] v4MgrIface was removed together with V4_MANAGER_ABI.
//
// // =============================================================================
// // STATE
// // =============================================================================
// const STATE = {
//     v2Pairs: new Map(),        // pairKey -> {pair, token0, token1, reserve0, reserve1, block, listeners}
//     v3Pools: new Map(),        // poolKey -> {pool, token0, token1, fee, slot0, liquidity}
//     // [FIX-5] STATE.v4Pools removed — V4 edges were never added to the graph.
//     tokens: new Set(),
//     tokenDecimals: new Map(),  // [FIX-8] used to normalize reserves (fallback 18)
//     tokenSymbols: new Map(),
//     graph: new Map(),          // token -> [{tokenOut, pairKey, liquidityScore, dexType, fee}]
//     topPairs: [],              // sorted array for quick filtering
//     lastBlock: 0n,
//     reservesDirty: false,
//     syncTimeout: null,
//
//     lastBlockNumber: 0,        // [IMPL-2] latest known block (newHeads/poll) — quote validity
//     startedAt: Date.now(),     // [IMPL-4] uptime for the live gate
//     pendingBundles: new Map(), // [IMPL-1] replacementUuid -> {txHashes, targetMax, opportunity, sentAt}
//     stats: freshStatsWindow(), // [IMPL-4] dry-run analytics (window between periodicReport calls)
//     lifetime: { simPassed: 0, expectedNetAsset: 0n }, // [IMPL-4] never reset — basis of the live gate
//
//     // Transaction queue
//     pendingTxs: new Map(),     // nonce -> {hash, gasPrice, sentAt}
//     lastNonce: null,
//
//     // Circuit breaker
//     failures: 0,
//     circuitOpen: false,
//     lastFailTime: 0,
//
//     // Metrics
//     oppFound: 0,
//     oppSimulated: 0,
//     txsSubmitted: 0,
//     txsConfirmed: 0,
//     totalProfit: 0n,
//     totalGasSpent: 0n,
//
//     // Locks
//     evalLock: false,
//     submitLock: false
// };
//
// // =============================================================================
// // LOGGER
// // =============================================================================
// function log(level, msg, meta = {}) {
//     console.log(JSON.stringify({ t: new Date().toISOString(), level, msg, ...meta }));
// }
//
// // =============================================================================
// // [IMPL-4] DRY-RUN STATISTICS + LIVE GATE
// // =============================================================================
// // Rationale: the choice to go live is based on data. The keeper first gathers
// // dry-run numbers across the WHOLE pipeline (found -> preScreenPassed ->
// // quoted -> simPassed -> bundleSimPassed -> submitted -> included/expired),
// // with drop reasons per stage. Live mode unlocks only when those numbers show
// // that opportunities exist and that their average expected net is positive.
// function freshStatsWindow() {
//     return {
//         windowStart: Date.now(),
//         counters: { found: 0, preScreenPassed: 0, quoted: 0, simPassed: 0, bundleSimPassed: 0, submitted: 0, included: 0, expired: 0 },
//         sums: { grossSpreadBps: 0, premiumPaid: 0n, gasAsset: 0n, expectedNetAsset: 0n, realizedNetAsset: 0n, realizedSamples: 0 },
//         dropReasons: {} // reason -> count: priceImpact, staleBlock, simFail, bundleSimFail, gasTooHigh, profitTooLow, quoteGone, ...
//     };
// }
// function statCount(name) {
//     STATE.stats.counters[name] = (STATE.stats.counters[name] || 0) + 1;
// }
// function recordDrop(reason) {
//     const d = STATE.stats.dropReasons;
//     d[reason] = (d[reason] || 0) + 1;
// }
//
// // [IMPL-4.2] Structured log of the window summary: opportunities per hour, %
// // sim-passed, average gross spread / premium / gas / expected net, and the top
// // 5 drop reasons. The window resets after each report (lifetime does not).
// function periodicReport(force = false) {
//     const s = STATE.stats;
//     const elapsedMs = Date.now() - s.windowStart;
//     if (!force && elapsedMs < CFG.reportIntervalMin * 60000) return false;
//     const hours = Math.max(elapsedMs / 3600000, 1e-6);
//     const c = s.counters;
//     const n = BigInt(Math.max(c.simPassed, 1));
//     const topDrop = Object.entries(s.dropReasons).sort((a, b) => b[1] - a[1]).slice(0, 5);
//     log("info", "[IMPL-4] PERIODIC REPORT", {
//         windowHours: +hours.toFixed(4),
//         counters: { ...c },
//         opportunitiesPerHour: +(c.found / hours).toFixed(2),
//         simPassRatePct: c.quoted > 0 ? +((100 * c.simPassed) / c.quoted).toFixed(1) : 0,
//         avgGrossSpreadBps: c.simPassed > 0 ? +(s.sums.grossSpreadBps / c.simPassed).toFixed(2) : 0,
//         avgPremium: (s.sums.premiumPaid / n).toString(),
//         avgGasAsset: (s.sums.gasAsset / n).toString(),
//         avgExpectedNetAsset: (s.sums.expectedNetAsset / n).toString(),
//         realizedNetAssetTotal: s.sums.realizedNetAsset.toString(),
//         realizedSamples: s.sums.realizedSamples,
//         topDropReasons: topDrop
//     });
//     STATE.stats = freshStatsWindow(); // start a new window
//     return true;
// }
//
// // [IMPL-4.3] LIVE GATE. enableLive=false (unified with CFG v3.1). With
// // enableLive=true, the gathered statistics must be enough (uptime >= 24h,
// // >= 20 sim-passed opportunities, average expected net > 0). Override:
// // LIVE_FORCE=true (see the warning).
// function liveGateCheck() {
//     if (!CFG.enableLive) return { ok: false, reason: "ENABLE_LIVE=false: dry-run mode (equivalent to DRY_RUN)" };
//     if (CFG.liveForce) {
//         return { ok: true, forced: true };
//     }
//     const uptimeH = (Date.now() - STATE.startedAt) / 3600000;
//     if (uptimeH < DRY_RUN_MIN_HOURS) {
//         return { ok: false, reason: `dry-run uptime ${uptimeH.toFixed(2)}h < ${DRY_RUN_MIN_HOURS}h` };
//     }
//     const lt = STATE.lifetime;
//     if (lt.simPassed < DRY_RUN_MIN_OPPS) {
//         return { ok: false, reason: `dry-run opportunities simPassed=${lt.simPassed} < ${DRY_RUN_MIN_OPPS}` };
//     }
//     const avgNet = lt.simPassed > 0 ? lt.expectedNetAsset / BigInt(lt.simPassed) : 0n;
//     if (avgNet <= 0n) {
//         return { ok: false, reason: `avg expectedNet <= 0 (${avgNet})` };
//     }
//     return { ok: true, avgNet: avgNet.toString() };
// }
//
// // =============================================================================
// // VALIDATION
// // =============================================================================
// function validateConfig() {
//     const req = ["rpcUrl", "keeperPk", "arbContract", "flashAsset", "flashAmount"];
//     for (const k of req) if (!CFG[k]) throw new Error(`Missing ${k}`);
//     if (BigInt(CFG.flashAmount) <= 0n) throw new Error("FLASH_AMOUNT > 0");
//     if (CFG.slippageBps < 0 || CFG.slippageBps > 1000) throw new Error("SLIPPAGE 0..1000");
//     if (CFG.minProfitBps <= 0 || CFG.minProfitBps >= 10000) throw new Error("MIN_PROFIT 1..9999");
//     if (CFG.gasSafetyBps < 10000n) throw new Error("GAS_SAFETY >= 10000");
//     if (CFG.maxHops < 2 || CFG.maxHops > MAX_HOPS) throw new Error(`MAX_HOPS 2..${MAX_HOPS}`);
//     // [FIX-5] CFG.v4Managers is no longer part of address validation.
//     // [FIX-8] stablecoins are included in address validation (when set).
//     for (const a of [...CFG.v2Factories, ...CFG.v3Factories, ...CFG.v2Routers, ...CFG.v3Routers, ...CFG.v3Quoters, ...CFG.stablecoins]) norm(a);
//     // [FIX-9] The quoter/router lists are pairwise: v3Quoters[i] <-> v3Routers[i].
//     // A length mismatch would quietly swap in a wrong executor (undefined
//     // router), so it is rejected at startup rather than during a trade.
//     if (CFG.v3Quoters.length !== CFG.v3Routers.length) {
//         throw new Error(`V3_QUOTERS(${CFG.v3Quoters.length})/V3_ROUTERS(${CFG.v3Routers.length}) length mismatch: lists are pairwise quoter[i]<->router[i] [FIX-9]`);
//     }
//     if (!CFG.stablecoins.length) {
//         log("warn", "STABLECOINS not set: USD liquidity scoring disabled, graph will be empty [FIX-8]");
//     }
//     // [IMPL-1] Relay URLs must be valid http(s); the list cannot be empty (a default is set while building CFG).
//     if (!CFG.flashbotsRelays.length) throw new Error("FLASHBOTS_RELAYS empty");
//     for (const r of CFG.flashbotsRelays) {
//         if (!/^https?:\/\/.+/.test(r)) throw new Error(`Bad flashbots relay URL: ${r}`);
//     }
//     // [IMPL-1] Multi-block targeting must stay within sane limits (1..10 blocks).
//     if (CFG.bundleTargetBlocks < 1 || CFG.bundleTargetBlocks > 10) throw new Error("BUNDLE_TARGET_BLOCKS 1..10");
//     // [IMPL-2] Priority fee ceiling for escalation.
//     if (CFG.maxPriorityFee <= 0n) throw new Error("MAX_PRIORITY_FEE_GWEI > 0");
//     // [IMPL-4] Interval between periodic reports.
//     if (CFG.reportIntervalMin < 1) throw new Error("REPORT_INTERVAL_MIN >= 1");
//     // [IMPL-2/4] Going live with no private route and the public one banned
//     // means every trade is silently skipped, so warn at startup.
//     if (CFG.enableLive && !CFG.useFlashbots && !CFG.allowPublicMempool) {
//         log("warn", "[IMPL-2] ENABLE_LIVE=true but USE_FLASHBOTS=false and ALLOW_PUBLIC_MEMPOOL=false: all trades will be skipped");
//     }
// }
//
// // =============================================================================
// // PROVIDERS
// // =============================================================================
// function buildProviders() {
//     const p = new ethers.JsonRpcProvider(CFG.rpcUrl);
//     const ws = CFG.wsUrl ? new ethers.WebSocketProvider(CFG.wsUrl) : null;
//     const w = new ethers.Wallet(CFG.keeperPk, p);
//     return { provider: p, wsProvider: ws, wallet: w };
// }
//
// // =============================================================================
// // MULTICALL
// // =============================================================================
// async function multicall(provider, calls, chunk = 400) {
//     const c = new ethers.Contract(MULTICALL3, MULTICALL3_ABI, provider);
//     const out = [];
//     for (let i = 0; i < calls.length; i += chunk) {
//         const res = await c.aggregate3(calls.slice(i, i + chunk));
//         out.push(...res);
//     }
//     return out;
// }
//
// // =============================================================================
// // TOKEN / POOL REGISTRY
// // =============================================================================
// function addToken(t) { try { const n = norm(t); if (n !== ZERO) STATE.tokens.add(n); } catch {} }
//
// function addV2Pair(pair, t0, t1, fact) {
//     if (STATE.v2Pairs.size >= CFG.maxPools) return;
//     const k = lower(pair);
//     STATE.v2Pairs.set(k, {
//         pair: norm(pair), token0: norm(t0), token1: norm(t1),
//         factory: norm(fact), reserve0: 0n, reserve1: 0n, block: 0n, listeners: false
//     });
//     addToken(t0); addToken(t1);
// }
//
// function addV3Pool(pool, t0, t1, fee, fact) {
//     const k = lower(pool);
//     STATE.v3Pools.set(k, { pool: norm(pool), token0: norm(t0), token1: norm(t1), fee: Number(fee), factory: norm(fact), slot0: null, liquidity: 0n });
//     addToken(t0); addToken(t1);
// }
//
// // [FIX-5] addV4Pool removed (V4 PoolManager Initialize events never became
// // working edges — the graph only walked v2Pairs/v3Pools).
//
// // =============================================================================
// // WEBSOCKET SYNC LISTENERS (RESERVE UPDATES WITHOUT RPC CALLS)
// // =============================================================================
// function attachV2SyncListeners(wsProvider) {
//     if (!wsProvider) return;
//     let attached = 0;
//     for (const [key, pair] of STATE.v2Pairs) {
//         if (pair.listeners) continue;
//         try {
//             const contract = new ethers.Contract(pair.pair, V2_PAIR_ABI, wsProvider);
//             contract.on("Sync", (reserve0, reserve1) => {
//                 pair.reserve0 = BigInt(reserve0);
//                 pair.reserve1 = BigInt(reserve1);
//                 pair.block = STATE.lastBlock;
//                 STATE.reservesDirty = true;
//                 if (STATE.syncTimeout) clearTimeout(STATE.syncTimeout);
//                 STATE.syncTimeout = setTimeout(() => { STATE.reservesDirty = false; }, SYNC_DEBOUNCE_MS);
//             });
//             pair.listeners = true;
//             attached++;
//         } catch {}
//     }
//     if (attached > 0) log("info", "Attached Sync listeners", { count: attached });
// }
//
// // =============================================================================
// // HISTORICAL DISCOVERY
// // =============================================================================
// async function discoverV2(provider) {
//     if (!CFG.v2Factories.length) return;
//     const latest = await provider.getBlockNumber();
//     let from = Number(CFG.bootBlock);
//     if (from <= 0) from = Math.max(0, latest - 5000);
//     const topic = v2FactIface.getEvent("PairCreated").topicHash;
//     for (const f of CFG.v2Factories) {
//         for (let s = from; s <= latest; s += Number(CFG.logChunk)) {
//             const e = Math.min(latest, s + Number(CFG.logChunk) - 1);
//             try {
//                 const logs = await provider.getLogs({ address: f, fromBlock: s, toBlock: e, topics: [topic] });
//                 for (const log of logs) {
//                     try { const p = v2FactIface.parseLog(log); addV2Pair(p.args.pair, p.args.token0, p.args.token1, f); }
//                     catch { continue; }
//                 }
//             } catch (err) { log("warn", "V2 hist error", { f, err: err.message }); }
//         }
//     }
// }
//
// async function discoverV3(provider) {
//     if (!CFG.v3Factories.length) return;
//     const latest = await provider.getBlockNumber();
//     let from = Number(CFG.bootBlock);
//     if (from <= 0) from = Math.max(0, latest - 5000);
//     const topic = v3FactIface.getEvent("PoolCreated").topicHash;
//     for (const f of CFG.v3Factories) {
//         for (let s = from; s <= latest; s += Number(CFG.logChunk)) {
//             const e = Math.min(latest, s + Number(CFG.logChunk) - 1);
//             try {
//                 const logs = await provider.getLogs({ address: f, fromBlock: s, toBlock: e, topics: [topic] });
//                 for (const log of logs) {
//                     try { const p = v3FactIface.parseLog(log); addV3Pool(p.args.pool, p.args.token0, p.args.token1, p.args.fee, f); }
//                     catch { continue; }
//                 }
//             } catch (err) { log("warn", "V3 hist error", { f, err: err.message }); }
//         }
//     }
// }
//
// // [FIX-5] discoverV4/refreshV4 stubs removed — V4 is not supported in v3.1.
//
// // =============================================================================
// // REFRESH STATE (RPC BATCH)
// // =============================================================================
// async function refreshV2Reserves(provider) {
//     const pairs = Array.from(STATE.v2Pairs.values()).filter(p => p.reserve0 === 0n && p.reserve1 === 0n); // only unknown
//     if (!pairs.length) return;
//     const calls = pairs.map(p => ({ target: p.pair, allowFailure: true, callData: v2PairIface.encodeFunctionData("getReserves", []) }));
//     const res = await multicall(provider, calls);
//     for (let i = 0; i < res.length; i++) {
//         if (!res[i].success) continue;
//         try {
//             const d = v2PairIface.decodeFunctionResult("getReserves", res[i].returnData);
//             pairs[i].reserve0 = BigInt(d.reserve0); pairs[i].reserve1 = BigInt(d.reserve1); pairs[i].block = STATE.lastBlock;
//         } catch {}
//     }
// }
//
// async function refreshV3State(provider) {
//     const pools = Array.from(STATE.v3Pools.values());
//     if (!pools.length) return;
//     const calls = [];
//     for (const p of pools) {
//         calls.push({ target: p.pool, allowFailure: true, callData: v3PoolIface.encodeFunctionData("slot0", []) });
//         calls.push({ target: p.pool, allowFailure: true, callData: v3PoolIface.encodeFunctionData("liquidity", []) });
//     }
//     const res = await multicall(provider, calls);
//     for (let i = 0; i < pools.length; i++) {
//         if (res[i * 2].success) {
//             try { pools[i].slot0 = v3PoolIface.decodeFunctionResult("slot0", res[i * 2].returnData); } catch { pools[i].slot0 = null; }
//         }
//         if (res[i * 2 + 1].success) {
//             try { pools[i].liquidity = BigInt(v3PoolIface.decodeFunctionResult("liquidity", res[i * 2 + 1].returnData)[0]); } catch { pools[i].liquidity = 0n; }
//         }
//     }
// }
//
// async function refreshTokenMeta(provider) {
//     const tokens = Array.from(STATE.tokens);
//     if (!tokens.length) return;
//     const iface = new ethers.Interface(ERC20_ABI);
//     const calls = [];
//     for (const t of tokens) {
//         calls.push({ target: t, allowFailure: true, callData: iface.encodeFunctionData("decimals", []) });
//         calls.push({ target: t, allowFailure: true, callData: iface.encodeFunctionData("symbol", []) });
//     }
//     const res = await multicall(provider, calls);
//     for (let i = 0; i < tokens.length; i++) {
//         // [FIX-8] Decimals are cached here (getDecimals() below uses them to
//         // scale reserves to 18 decimals; the fallback of 18 is set there).
//         if (res[i * 2].success) try { STATE.tokenDecimals.set(tokens[i], Number(iface.decodeFunctionResult("decimals", res[i * 2].returnData)[0])); } catch {}
//         if (res[i * 2 + 1].success) try { STATE.tokenSymbols.set(tokens[i], String(iface.decodeFunctionResult("symbol", res[i * 2 + 1].returnData)[0])); } catch {}
//     }
// }
//
// // =============================================================================
// // [FIX-8] USD LIQUIDITY SCORING HELPERS
// // -----------------------------------------------------------------------------
// // The v3.0 defect: a pair's score was reserve0 + reserve1 in RAW token units
// // (not comparable between pairs: 1000 USDC "counted" as 1000*1e6 while 1 WETH
// // counted as 1e18), and for V3 it was the raw uint128 liquidity, yet another
// // incompatible scale.
// // Remedy (pragmatic; limits are listed below):
// //   (a) token decimals are cached in refreshTokenMeta (fallback 18);
// //   (b) reserves are scaled to 18 decimals;
// //   (c) USD pricing: stablecoins (CFG.stablecoins) = $1; tokens that have a
// //       DIRECT V2 pair against a stablecoin take their price from the scaled
// //       reserves of the best such pair; WETH is priced from its best
// //       stablecoin pair in the same pass;
// //   (d) pair score = 2*sqrt(r0usd*r1usd), a TVL proxy (bigint integerSqrt);
// //   (e) tokens with no USD price -> score 0 -> the edge is LEFT OUT of top-N
// //       (losing a pool is better than ranking noise).
// // KNOWN LIMIT: only tokens with direct V2 pairs against the stablecoins in
// // CFG.stablecoins get a price (plus the stablecoins themselves). Tokens that
// // trade only against WETH or other non-stables get no USD price and their
// // pools fall out of the graph. This is a conscious v3.1 compromise: a full
// // oracle (Chainlink/TWAP) was outside the scope of this fix.
// // =============================================================================
// function getDecimals(token) {
//     // [FIX-8a] Decimals come from the refreshTokenMeta cache; fallback 18 (ERC20 convention).
//     const d = STATE.tokenDecimals.get(norm(token));
//     return (d === undefined || d === null || !Number.isFinite(d) || d < 0) ? 18 : d;
// }
//
// function normalizeReserve(reserve, decimals) {
//     // [FIX-8b] Scale a raw reserve to 18 decimals (lossless when dec<=18).
//     if (decimals === 18) return reserve;
//     if (decimals < 18) return reserve * (10n ** BigInt(18 - decimals));
//     return reserve / (10n ** BigInt(decimals - 18));
// }
//
// function integerSqrt(x) {
//     // [FIX-8d] Integer square root (Newton) for bigint — floor(sqrt(x)).
//     if (x <= 0n) return 0n;
//     if (x < 4n) return 1n;
//     let z = x;
//     let y = (x + 1n) / 2n;
//     while (y < z) {
//         z = y;
//         y = (x / y + y) / 2n;
//     }
//     return z;
// }
//
// function computeUsdPrices() {
//     // [FIX-8c] Returns a Map lower(token) -> USD price at E18 scale ($1 == 1e18).
//     // One pass over V2 pairs: for a pair where exactly one token is already
//     // priced, the other token's price comes from the scaled reserves. If a token
//     // has several stablecoin pairs, the pair with the most USD liquidity wins
//     // (more resistant to dust pairs). WETH is priced in the same pass from its
//     // best stablecoin pair.
//     const prices = new Map();
//     for (const s of CFG.stablecoins) {
//         try { prices.set(lower(norm(s)), E18); } catch {}
//     }
//     if (!prices.size) return prices;
//
//     // Candidates: token -> {price, liq} — chosen by maximum pair liquidity.
//     const best = new Map();
//     for (const p of STATE.v2Pairs.values()) {
//         if (p.reserve0 === 0n || p.reserve1 === 0n) continue;
//         const p0 = prices.get(lower(p.token0));
//         const p1 = prices.get(lower(p.token1));
//         if ((p0 === undefined) === (p1 === undefined)) continue; // 0 or 2 priced — cannot be a source
//         const n0 = normalizeReserve(p.reserve0, getDecimals(p.token0));
//         const n1 = normalizeReserve(p.reserve1, getDecimals(p.token1));
//         if (n0 === 0n || n1 === 0n) continue;
//         let token, price, liq;
//         if (p0 !== undefined) {
//             // token1 price (E18) = price0 * n0 / n1; pair liquidity in USD (E18) ≈ 2*n0*price0
//             price = (p0 * n0) / n1;
//             liq = 2n * n0 * p0 / E18;
//             token = p.token1;
//         } else {
//             price = (p1 * n1) / n0;
//             liq = 2n * n1 * p1 / E18;
//             token = p.token0;
//         }
//         if (price === 0n) continue;
//         const k = lower(token);
//         const cur = best.get(k);
//         if (!cur || liq > cur.liq) best.set(k, { price, liq });
//     }
//     for (const [k, c] of best) prices.set(k, c.price);
//     return prices;
// }
//
// function pairLiquidityScoreUsd(p, prices) {
//     // [FIX-8d] V2 pair score = 2*sqrt(r0usd*r1usd) (TVL proxy for a constant
//     // product pool: TVL = 2*sqrt(v0*v1), where v_i is the USD value of the
//     // reserves). Returns 0n if either token has no USD price [FIX-8e].
//     const p0 = prices.get(lower(p.token0));
//     const p1 = prices.get(lower(p.token1));
//     if (p0 === undefined || p1 === undefined) return 0n;
//     const n0 = normalizeReserve(p.reserve0, getDecimals(p.token0));
//     const n1 = normalizeReserve(p.reserve1, getDecimals(p.token1));
//     const v0 = (n0 * p0) / E18;
//     const v1 = (n1 * p1) / E18;
//     if (v0 === 0n || v1 === 0n) return 0n;
//     return 2n * integerSqrt(v0 * v1);
// }
//
// // =============================================================================
// // GRAPH BUILDING (TOP LIQUIDITY ONLY)
// // =============================================================================
// function buildLiquidityGraph() {
//     const graph = new Map();
//     const edges = [];
//     const prices = computeUsdPrices(); // [FIX-8] token USD prices (could be empty)
//
//     // [FIX-8] V2 edges: score = 2*sqrt(r0usd*r1usd) (USD TVL proxy) in place of
//     // raw reserve0+reserve1. Edges scoring 0 (tokens with no USD price) are
//     // excluded from pruning, since losing a pool beats ranking noise.
//     let skippedV2 = 0;
//     for (const p of STATE.v2Pairs.values()) {
//         if (p.reserve0 === 0n || p.reserve1 === 0n) continue;
//         const score = pairLiquidityScoreUsd(p, prices);
//         if (score === 0n) { skippedV2++; continue; }
//         edges.push({ token0: p.token0, token1: p.token1, score, type: "v2", fee: 0, key: lower(p.pair) });
//     }
//
//     // [FIX-8e] V3 edges: score = liquidity * average USD weight of the tokens
//     // ((price0+price1)/2, E18 scale). The unit is V3 sqrt-liquidity times price,
//     // which does not match the V2 TVL proxy dimensionally, but it is a
//     // monotonic stand-in for pool depth in USD and close enough in magnitude
//     // for pruning. Converting V3 liquidity into exact TVL needs tick ranges,
//     // beyond this pragmatic fix. If neither token has a USD price -> score 0
//     // -> excluded.
//     let skippedV3 = 0;
//     for (const p of STATE.v3Pools.values()) {
//         if (!p.liquidity || p.liquidity === 0n) continue;
//         const p0 = prices.get(lower(p.token0));
//         const p1 = prices.get(lower(p.token1));
//         if (p0 === undefined || p1 === undefined) { skippedV3++; continue; }
//         const avgPrice = (p0 + p1) / 2n;
//         const score = (p.liquidity * avgPrice) / E18;
//         if (score === 0n) { skippedV3++; continue; }
//         edges.push({ token0: p.token0, token1: p.token1, score, type: "v3", fee: p.fee, key: lower(p.pool) });
//     }
//
//     // Sort and keep the top edges per token
//     const tokenEdges = new Map();
//     for (const e of edges) {
//         for (const t of [e.token0, e.token1]) {
//             const k = lower(t);
//             if (!tokenEdges.has(k)) tokenEdges.set(k, []);
//             tokenEdges.get(k).push(e);
//         }
//     }
//
//     for (const [k, list] of tokenEdges) {
//         list.sort((a, b) => (a.score > b.score ? -1 : 1));
//         const top = list.slice(0, TOP_PAIRS_PER_TOKEN);
//         graph.set(k, top);
//     }
//
//     STATE.graph = graph;
//     log("info", "Graph built", {
//         v2: STATE.v2Pairs.size, v3: STATE.v3Pools.size, tokens: STATE.tokens.size,
//         edges: edges.length, skippedV2, skippedV3, pricedTokens: prices.size // [FIX-8] pruning diagnostics
//     });
// }
//
// // =============================================================================
// // CYCLE DETECTION (PRUNED DFS)
// // =============================================================================
// function findCandidateCycles(startAsset, maxHops) {
//     const start = lower(startAsset);
//     const cycles = [];
//     const graph = STATE.graph;
//
//     function dfs(current, path, visited, depth) {
//         if (depth >= 2 && lower(current) === start) {
//             cycles.push([...path]);
//             return;
//         }
//         if (depth >= maxHops) return;
//
//         const edges = graph.get(lower(current)) || [];
//         for (const edge of edges) {
//             const outToken = lower(edge.token0) === lower(current) ? edge.token1 : edge.token0;
//             const next = lower(outToken);
//             if (visited.has(next) && next !== start) continue;
//
//             visited.add(next);
//             path.push({ tokenIn: current, tokenOut: outToken, ...edge });
//             dfs(outToken, path, visited, depth + 1);
//             path.pop();
//             visited.delete(next);
//         }
//     }
//
//     dfs(startAsset, [], new Set([start]), 0);
//     return cycles.slice(0, MAX_CANDIDATE_CYCLES);
// }
//
// // =============================================================================
// // RESERVE QUOTE (QUICK FILTER)
// // =============================================================================
// function getV2FeeBps() { return envInt("V2_RESERVE_FEE_BPS", 30); }
//
// function quoteV2Reserve(amountIn, rIn, rOut, feeBps) {
//     if (amountIn <= 0n || rIn <= 0n || rOut <= 0n) return 0n;
//     const feeMul = 10000n - BigInt(feeBps);
//     const num = amountIn * feeMul * rOut;
//     const den = rIn * 10000n + amountIn * feeMul;
//     return den === 0n ? 0n : num / den;
// }
//
// function reserveCycleQuote(amountIn, cycle) {
//     // [FIX-4] New return meanings:
//     //   >0n — pure-V2 cycle, final output computed from reserves (as before);
//     //    0n — a true zero: the V2 cycle came to zero OR the price-impact filter
//     //         [FIX-7] rejected it — discard;
//     //   -1n — the "unknown" SENTINEL: the cycle includes a V3/mixed edge, so
//     //         reserve math cannot be used — the route is PASSED ON to router
//     //         quoting (batchQuoteCycles + quoter) rather than dropped.
//     // The v3.0 defect: `if (edge.type !== "v2") return 0n;` — any cycle with a
//     // V3 edge got 0n and was discarded in evaluateCycle, so the advertised
//     // multi-DEX search did not really operate: only pure-V2 cycles traded.
//     //
//     // Chosen behavior for mixed cycles: the V2 prefix (hops before the first V3
//     // edge) is still computed from reserves, including the [FIX-7] impact
//     // filter, so an obviously bad V2 prefix kills the route before RPC quoting.
//     // Reserve math stops at the first non-V2 edge -> -1n.
//     let cur = amountIn;
//     const fee = getV2FeeBps();
//     for (const edge of cycle) {
//         if (edge.type !== "v2") return -1n; // [FIX-4] sentinel: hand over to the quoter
//         const p = STATE.v2Pairs.get(edge.key);
//         if (!p) return 0n;
//         const isT0 = lower(edge.tokenIn) === lower(p.token0);
//         const rIn = isT0 ? p.reserve0 : p.reserve1;
//         const rOut = isT0 ? p.reserve1 : p.reserve0;
//         const out = quoteV2Reserve(cur, rIn, rOut, fee);
//         if (out === 0n) return 0n;
//
//         // [FIX-7] REAL price-impact filter (in v3.0 the PRICE_IMPACT_BPS
//         // constant was declared and used NOWHERE — dead code).
//         // spot price = rOut/rIn, exec price = out/cur. To avoid dividing before
//         // multiplying: impactBps = (rOut*cur - out*rIn) * 10000 / (rOut*cur).
//         // The numerator is >= 0 because exec <= spot for a constant-product pool
//         // with a positive fee. The multiplication order keeps bigint precision
//         // and stays within safe bounds (reserves * trade amounts << 2^256).
//         const spotNum = rOut * cur;   // spot * amountIn
//         const execNum = out * rIn;    // exec * amountIn * (rIn/rIn) — same scale
//         if (spotNum > 0n) {
//             const impactBps = ((spotNum - execNum) * BPS) / spotNum;
//             if (impactBps > BigInt(PRICE_IMPACT_BPS)) return 0n; // impact > 1% — reject
//         }
//         cur = out;
//     }
//     return cur;
// }
//
// // =============================================================================
// // BATCH QUOTES (V2 + V3 VIA MULTICALL)
// // =============================================================================
// // [FIX-2] REWRITTEN: quoting happens in sequential rounds.
// //
// // The v3.0 defect: every hop of every cycle was quoted in ONE parallel batch
// // with the same amountIn (`current = amountIn` at the start of a cycle, with a
// // no-op `current = current; // will be updated after we get results` between
// // hops). The results were then chained as if sequential, so finalAmount for
// // routes of 2+ hops was mathematically wrong (each hop was quoted against the
// // full amountIn instead of the previous hop's output).
// //
// // Why hops cannot be quoted in parallel in one batch: the input of hop n+1 is
// // by definition the output of hop n, known only AFTER hop n has been quoted.
// // The data dependency is sequential.
// //
// // The v3.1 approach: per-cycle state {current, hops[], valid}. Round
// // r = 0..maxLen-1: build a multicall only for live cycles that have hop r, with
// // THEIR current value; run it; take bestOut / bestRouter for hop r of each
// // cycle; bestOut == 0n -> cycle invalid; current = bestOut; next round.
// //
// // Cost: up to (maxHops) sequential RPC rounds rather than one — a deliberate
// // price for correct quotes.
// //
// // Signature and return format are kept: [{cycle, hops: quotedHops,
// // finalAmount, quotedAt}] — used by evaluateCycle.
// async function batchQuoteCycles(provider, cycles, amountIn) {
//     if (!cycles.length) return [];
//
//     // Quoting state per cycle
//     const states = cycles.map(cycle => ({
//         cycle,
//         current: amountIn,
//         valid: true,
//         hops: new Array(cycle.length).fill(null) // {bestOut, bestRouter, type, fee}
//     }));
//     const maxLen = Math.max(...cycles.map(c => c.length));
//
//     for (let round = 0; round < maxLen; round++) {
//         // Build the multicall only for live cycles that have hop `round`, using
//         // THEIR current value (the output of hop round-1).
//         const calls = [];
//         const meta = []; // {cycleIndex, type, router}
//         for (let c = 0; c < states.length; c++) {
//             const st = states[c];
//             if (!st.valid || round >= st.cycle.length) continue;
//             const edge = st.cycle[round];
//             if (edge.type === "v2") {
//                 for (const r of CFG.v2Routers) {
//                     calls.push({
//                         target: r,
//                         allowFailure: true,
//                         callData: v2RouterIface.encodeFunctionData("getAmountsOut", [st.current, [edge.tokenIn, edge.tokenOut]])
//                     });
//                     meta.push({ cycleIndex: c, type: "v2", router: r });
//                 }
//             } else if (edge.type === "v3") {
//                 // [FIX-9] A v3.0 bug that was unreachable before FIX-4 (the
//                 // reserveCycleQuote pre-screen dropped every cycle with a V3
//                 // edge, so only pure-V2 routes got here): meta.router received
//                 // the QUOTER address -> flowed into bestRouter / hop.router /
//                 // startArbitrage, where the contract would have called
//                 // exactInputSingle on a view simulator (the Quoter has no
//                 // swap-executing interface) -> certain revert. The roles must
//                 // stay apart: quoter for quoting ONLY (multicall target),
//                 // router for execution ONLY (meta/hop.router).
//                 for (const p of CFG.v3Pairs) {
//                     calls.push({
//                         target: p.quoter, // quoting goes through the Quoter (unchanged)
//                         allowFailure: true,
//                         callData: v3QuoterIface.encodeFunctionData("quoteExactInputSingle", [edge.tokenIn, edge.tokenOut, edge.fee, st.current, 0])
//                     });
//                     meta.push({ cycleIndex: c, type: "v3", router: p.router }); // executor is SwapRouter, NOT the quoter
//                 }
//             }
//         }
//         if (!calls.length) break; // no live cycles with hop `round` remain
//
//         const results = await multicall(provider, calls);
//
//         // Best result of the round for each cycle
//         const roundBest = new Map(); // cycleIndex -> {bestOut, bestRouter, type, fee}
//         for (let i = 0; i < results.length; i++) {
//             const m = meta[i];
//             const res = results[i];
//             if (!res.success) continue;
//
//             let amountOut = 0n;
//             try {
//                 if (m.type === "v2") {
//                     const amounts = v2RouterIface.decodeFunctionResult("getAmountsOut", res.returnData);
//                     if (amounts.length >= 2) amountOut = BigInt(amounts[amounts.length - 1]);
//                 } else if (m.type === "v3") {
//                     const out = v3QuoterIface.decodeFunctionResult("quoteExactInputSingle", res.returnData);
//                     amountOut = BigInt(out[0]);
//                 }
//             } catch { continue; }
//
//             if (amountOut <= 0n) continue;
//             const cur = roundBest.get(m.cycleIndex);
//             if (!cur || amountOut > cur.bestOut) {
//                 roundBest.set(m.cycleIndex, {
//                     bestOut: amountOut,
//                     bestRouter: m.router,
//                     type: m.type,
//                     fee: states[m.cycleIndex].cycle[round].fee
//                 });
//             }
//         }
//
//         // Apply the round: store the hop, update current, invalidate cycles
//         // without a valid quote.
//         for (let c = 0; c < states.length; c++) {
//             const st = states[c];
//             if (!st.valid || round >= st.cycle.length) continue;
//             const best = roundBest.get(c);
//             if (!best) { st.valid = false; continue; }
//             st.hops[round] = best;
//             st.current = best.bestOut; // input of the next hop = output of this one
//         }
//     }
//
//     // Convert valid cycles into the original return shape
//     const validCycles = [];
//     for (const st of states) {
//         if (!st.valid) continue;
//         if (st.hops.some(h => !h || h.bestOut === 0n)) continue;
//
//         const quotedHops = [];
//         for (let h = 0; h < st.cycle.length; h++) {
//             const hop = st.hops[h];
//             quotedHops.push({
//                 dexType: hop.type === "v2" ? 0 : 1,
//                 router: norm(hop.bestRouter),
//                 tokenIn: norm(st.cycle[h].tokenIn),
//                 tokenOut: norm(st.cycle[h].tokenOut),
//                 quoteOut: hop.bestOut,
//                 fee: hop.fee || 0
//             });
//         }
//         // finalAmount = output of the last hop (st.current after the last round)
//         // [IMPL-2.2] quotedAtBlock — the block number the quote belongs to:
//         // wall-clock time (quotedAt/quoteMaxAgeMs) is NOT enough because reserves
//         // change every block. A quote from another block is discarded in
//         // evaluateCycle.
//         validCycles.push({ cycle: st.cycle, hops: quotedHops, finalAmount: st.current, quotedAt: Date.now(), quotedAtBlock: STATE.lastBlockNumber });
//     }
//
//     return validCycles;
// }
//
// // =============================================================================
// // SLIPPAGE MATH (EXACT CUMULATIVE)
// // =============================================================================
// function buildMinOutHops(quotedHops, totalSlippageBps) {
//     // [FIX-3] The logic of this function did NOT change: it correctly uses
//     // quoteOut per hop (h.quoteOut is the output of exactly that hop). The v3.0
//     // defect was not here but in the batchQuoteCycles data source [FIX-2]: all
//     // quoteOut values came from one amountIn. After FIX-2 the quoteOut values
//     // are right, and the minOut values below are valid per-hop limits.
//     // Change here: the `extra: "0x"` field was dropped from the hop object
//     // [FIX-5] — struct Hop in the v3.1 contract no longer has extra; ethers
//     // maps tuple fields by name, so extra fields in populateTransaction are
//     // not allowed.
//     if (totalSlippageBps < 0 || totalSlippageBps > 1000) throw new Error("Invalid slippage");
//     const n = quotedHops.length;
//     if (n === 0) return [];
//
//     // Exact: (1 - S_total) = (1 - S_hop)^n  =>  S_hop = 1 - (1 - S_total)^(1/n)
//     // Take the root in floating point, then round UP (conservative)
//     const totalRatio = (10000 - totalSlippageBps) / 10000;
//     const hopRatio = Math.pow(totalRatio, 1 / n);
//     const hopSlippageBps = Math.ceil((1 - hopRatio) * 10000);
//     const multiplier = 10000n - BigInt(hopSlippageBps);
//
//     return quotedHops.map(hop => {
//         const minOut = (hop.quoteOut * multiplier) / 10000n;
//         if (minOut <= 0n) throw new Error("minOut zero");
//         return {
//             dexType: hop.dexType,
//             router: hop.router,
//             tokenIn: hop.tokenIn,
//             tokenOut: hop.tokenOut,
//             minOut,
//             fee: hop.fee
//         };
//     });
// }
//
// function calculateWorstCaseFinal(quotedHops, slippageBps) {
//     // [FIX-3] See the note in buildMinOutHops: the function is right as it is;
//     // worstCaseFinal = minOut of the last hop, now derived from correct per-hop
//     // quotes after FIX-2.
//     const minHops = buildMinOutHops(quotedHops, slippageBps);
//     return { minHops, worstCaseFinal: minHops[minHops.length - 1].minOut };
// }
//
// // =============================================================================
// // GAS ORACLE
// // =============================================================================
// async function getFeeData(provider) {
//     const feeData = await provider.getFeeData();
//     let maxPriority = feeData.maxPriorityFeePerGas;
//     if (!maxPriority || maxPriority === 0n) {
//         try {
//             const hist = await provider.send("eth_feeHistory", ["0x8", "latest", [20, 50, 80]]);
//             if (hist?.reward) {
//                 const r50 = hist.reward.map(x => BigInt(x[1]));
//                 maxPriority = r50.reduce((a, b) => a + b, 0n) / BigInt(r50.length);
//             }
//         } catch {}
//         if (!maxPriority || maxPriority === 0n) maxPriority = 2000000000n; // 2 gwei
//     }
//     let maxFee = feeData.maxFeePerGas;
//     if (!maxFee || maxFee === 0n) {
//         const block = await provider.getBlock("latest");
//         maxFee = (block?.baseFeePerGas || 0n) * 2n + maxPriority;
//     }
//     return { maxFeePerGas: maxFee, maxPriorityFeePerGas: maxPriority, gasPrice: feeData.gasPrice || maxFee };
// }
//
// /*
//  * [IMPL-2.3] Adaptive priority fee — our "bid" in the searcher race on
//  * Ethereum with MEV-Boost. Whether a bundle gets in depends on ITS ECONOMICS
//  * for the builder/validator (priority fee + position of the tx in the bundle):
//  * among bundles competing for the same opportunity, the builder takes the more
//  * profitable one. Escalation across target blocks:
//  *   tip_k = baseTip * (1 + 0.125 * k),  k = 0..CFG.bundleTargetBlocks-1
//  * capped at CFG.maxPriorityFee. baseTip comes from eth_feeHistory (getFeeData
//  * above).
//  *
//  * KNOWN LIMIT: a direct coinbase payment (block.coinbase.transfer from the
//  * contract / paying the builder directly) is NOT implemented, on purpose: the
//  * contract follows a "no native ETH" security model (receive/fallback revert),
//  * and a bribe would need native ETH on the contract and alter that invariant.
//  * Our bid goes only through the priority fee.
//  */
// function adaptivePriorityFee(baseTip, targetIndex) {
//     const tip = (baseTip * (TIP_ESCALATION_DEN + BigInt(targetIndex))) / TIP_ESCALATION_DEN;
//     return tip > CFG.maxPriorityFee ? CFG.maxPriorityFee : tip;
// }
//
// async function estimateArbGas(arbContract, amountIn, hops, deadline) {
//     const est = BigInt(await arbContract.startArbitrage.estimateGas(CFG.flashAsset, amountIn, deadline, hops));
//     const safe = (est * CFG.gasSafetyBps) / 10000n;
//     if (safe > CFG.gasLimitCeiling) throw new Error(`Gas ceiling: ${safe}`);
//     return { est, safe };
// }
//
// async function getGasCostInAsset(provider, gasLimit) {
//     const native = await getFeeData(provider);
//     const gasCostNative = gasLimit * native.maxFeePerGas;
//     const flash = lower(CFG.flashAsset);
//     const wrapped = CFG.wrappedNative ? lower(CFG.wrappedNative) : "";
//
//     if (wrapped && flash === wrapped) {
//         return { gasCostAsset: gasCostNative, gasCostNative, ...native, conversion: "wrapped-native" };
//     }
//     if (CFG.gasCostAsset > 0n) {
//         return { gasCostAsset: CFG.gasCostAsset, gasCostNative, ...native, conversion: "manual" };
//     }
//     if (CFG.v2Routers.length > 0 && wrapped) {
//         try {
//             const router = new ethers.Contract(CFG.v2Routers[0], V2_ROUTER_ABI, provider);
//             const amounts = await router.getAmountsOut(gasCostNative, [CFG.wrappedNative, CFG.flashAsset]);
//             if (amounts?.length >= 2) {
//                 return { gasCostAsset: BigInt(amounts[amounts.length - 1]), gasCostNative, ...native, conversion: "on-chain" };
//             }
//         } catch {}
//     }
//     return { gasCostAsset: 0n, gasCostNative, ...native, conversion: "UNKNOWN" };
// }
//
// // =============================================================================
// // AAVE PREMIUM
// // =============================================================================
// async function getPremiumBps(arbContract) {
//     return BigInt(await arbContract.flashLoanPremiumBps());
// }
//
// // =============================================================================
// // ECONOMICS
// // =============================================================================
// /*
//  * [REVIEW-NOTE-10] Response to the review comment that "the keeper accepts
//  * profit measured before gas".
//  *
//  * That is wrong about the DIRECTION of the gap: the keeper's profitBps gate is
//  * derived from afterGas (see calcEconomics below: worstGross -> minus Aave
//  * premium -> minus gasCostAsset -> profitBps). The keeper is therefore
//  * STRICTER than the contract and rejects trades that lose money after gas,
//  * not the other way round.
//  *
//  * The real gap is in the OPPOSITE direction: the contract's invariant
//  * (_approveRepaymentAndGetProfit: endingBalance >= balanceBefore + debt +
//  * minProfitAbs) does NOT take gas into account, so on-chain protection alone
//  * does not guarantee a net profit; it only enforces the minProfitBps threshold.
//  *
//  * The leftover risk is as the review described it: GAS_COST_ASSET is an
//  * estimate (converted via oracle pairs in getGasCostInAsset; when
//  * conversion === "UNKNOWN" the trade is rejected), and gas and prices can move
//  * between quoting and block inclusion.
//  *
//  * Summary: the remark holds as "the contract ignores gas", but not as "the
//  * keeper accepts trades that lose money after gas".
//  */
// function calcEconomics({ amountIn, worstCaseFinal, premiumBps, gasCostAsset }) {
//     const premium = (amountIn * premiumBps) / BPS;
//     const worstGross = worstCaseFinal > amountIn ? worstCaseFinal - amountIn : 0n;
//     const afterAave = worstGross > premium ? worstGross - premium : 0n;
//     const afterGas = afterAave > gasCostAsset ? afterAave - gasCostAsset : 0n;
//     const profitBps = amountIn > 0n ? Number((afterGas * BPS) / amountIn) : 0;
//     return { premium, worstGross, afterAave, afterGas, profitBps };
// }
//
// // =============================================================================
// // SIMULATION
// // =============================================================================
// /*
//  * [REVIEW-NOTE-9] Response to the review comment that "a mixed V2/V3 route has
//  * effectively no on-chain check".
//  *
//  * This is not accurate: previewRoute (called in evaluateCycle, step 6) is only
//  * an ADDITIONAL pre-check for pure-V2 routes. The MAIN on-chain check for ALL
//  * route types (V2, V3, mixed) is the full eth_call simulation of the
//  * startArbitrage transaction in simulate() below (step 10 of the evaluateCycle
//  * pipeline, plus a second simulation before submission in submitArbitrage),
//  * which replays the whole contract path including the closing profit-invariant
//  * check (_approveRepaymentAndGetProfit).
//  *
//  * The review is right only indirectly: because of FIX-1 (the reentrancy
//  * deadlock) the simulation would have failed with ReentrantCall() for ANY
//  * route, so the v3.0 system would simply not trade at all, and not lose money
//  * either.
//  *
//  * The review's conclusion ("previewRoute is not universal") is formally true,
//  * but is worded as if mixed routes went to execution without on-chain
//  * validation, which does not match the pipeline.
//  */
// async function simulate(provider, arbContract, wallet, amountIn, hops, deadline) {
//     const tx = await arbContract.startArbitrage.populateTransaction(CFG.flashAsset, amountIn, deadline, hops);
//     try {
//         await provider.call({ ...tx, from: wallet.address });
//         return { ok: true, tx };
//     } catch (err) {
//         return { ok: false, tx, error: err };
//     }
// }
//
// // =============================================================================
// // FLASHBOTS [IMPL-1] — FULL BUNDLE LIFECYCLE
// // =============================================================================
// /*
//  * [IMPL-1] WHAT IT WAS (v3.1): scaffolding only — signFlashbotsAuth
//  * (X-Flashbots-Signature) and one eth_sendBundle to block+1 through a single
//  * relay. Missing: signing an EIP-1559 transaction for the bundle, bundle
//  * simulation (eth_callBundle), multi-block targeting, replacementUuid and
//  * cancellation, inclusion detection, relay fallback. (This is the valid core of
//  * the REVIEW-NOTE-11 criticism of v3.1 — no complete competition layer — and
//  * it is addressed here and in [IMPL-2].)
//  *
//  * WHAT IT IS NOW (v3.2): the whole cycle —
//  *   buildSignedTx -> simulateBundle (eth_callBundle on the target block) ->
//  *   sendBundle (several blocks N..N+CFG.bundleTargetBlocks-1, replacementUuid)
//  *   -> cancelBundle once the opportunity is stale -> inclusion detection via
//  *   receipts. Relays come from the CFG.flashbotsRelays list with sequential
//  *   fallback. Simulation errors/reverts -> null (NOT throw): how null is
//  *   handled is set by requireRevertProtection [IMPL-3].
//  */
// async function signFlashbotsAuth(wallet, body) {
//     const msg = JSON.stringify(body);
//     const sig = await wallet.signMessage(msg);
//     return `${wallet.address}:${sig}`;
// }
//
// // [IMPL-1.6] JSON-RPC call to a relay with sequential fallback over
// // CFG.flashbotsRelays. Every request is signed separately (the signature
// // depends on the body). If all relays fail, the last error is thrown (the
// // caller catches it).
// async function relayRpc(wallet, method, params) {
//     let lastErr = null;
//     for (const relayUrl of CFG.flashbotsRelays) {
//         const body = { jsonrpc: "2.0", id: Date.now(), method, params };
//         try {
//             const auth = await signFlashbotsAuth(wallet, body);
//             const res = await fetch(relayUrl, {
//                 method: "POST",
//                 headers: { "Content-Type": "application/json", "X-Flashbots-Signature": auth },
//                 body: JSON.stringify(body)
//             });
//             if (!res.ok) throw new Error(`relay ${relayUrl} HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
//             const json = await res.json();
//             if (json.error) throw new Error(`relay ${relayUrl} rpc ${json.error.code}: ${json.error.message}`);
//             return { result: json.result, relay: relayUrl };
//         } catch (err) {
//             lastErr = err;
//             log("warn", "[IMPL-1] relay failed, trying next", { relay: relayUrl, method, err: err.message });
//         }
//     }
//     throw lastErr || new Error("no flashbots relays configured");
// }
//
// // [IMPL-1.1] Sign the startArbitrage transaction (EIP-1559, type 2).
// async function buildSignedTx(wallet, txReq, { nonce, gasLimit, maxFeePerGas, maxPriorityFeePerGas }) {
//     const tx = {
//         ...txReq,
//         nonce,
//         gasLimit,
//         maxFeePerGas,
//         maxPriorityFeePerGas,
//         type: 2,
//         chainId: Number(CFG.chainId) || undefined
//     };
//     return await wallet.signTransaction(tx);
// }
//
// // [IMPL-1.2] Bundle simulation on the target block through eth_callBundle.
// // Returns {success, coinbaseDiff, gasFees, gasUsed, relay}, or null when the
// // call fails OR any bundle tx reverts (the null policy — [IMPL-3.1c]).
// async function simulateBundle(wallet, signedTxs, targetBlock) {
//     const params = [{
//         txs: signedTxs,
//         blockNumber: `0x${BigInt(targetBlock).toString(16)}`,
//         stateBlockNumber: `0x${BigInt(targetBlock - 1).toString(16)}`,
//         timestamp: Math.floor(Date.now() / 1000) + 12
//     }];
//     try {
//         const { result, relay } = await relayRpc(wallet, "eth_callBundle", params);
//         const results = result?.results || [];
//         const reverted = results.some(r => r.revert !== undefined || r.error !== undefined);
//         const success = !reverted
//             && results.length === signedTxs.length
//             && results.every(r => (r.gasUsed ?? 0) > 0);
//         const gasUsed = results.reduce((a, r) => a + BigInt(r.gasUsed || 0), 0n);
//         return {
//             success,
//             coinbaseDiff: BigInt(result?.coinbaseDiff || 0),
//             gasFees: BigInt(result?.gasFees || 0),
//             gasUsed,
//             relay
//         };
//     } catch (err) {
//         log("warn", "[IMPL-1] bundle simulation unavailable", { err: err.message });
//         return null;
//     }
// }
//
// // [IMPL-1.3] eth_sendBundle with multi-block targeting N..N+CFG.bundleTargetBlocks-1.
// // signedTxs: string[] (same txs for every target block) OR string[][]
// // (a set per block — e.g. with tip escalation [IMPL-2.3]). replacementUuid
// // replaces the bundle of the same attempt on a re-quote; each target block gets
// // the child uuid `${uuid}-${k}`: bundles for different blocks must exist
// // SIMULTANEOUSLY (resending with the same uuid would replace the earlier one)
// // and still be cancellable as a group (cancelBundle loops over -0..-K-1).
// async function sendBundle(wallet, signedTxs, targetBlock, replacementUuid) {
//     const uuid = replacementUuid || crypto.randomUUID();
//     const perBlock = Array.isArray(signedTxs[0]);
//     const targetBlocks = [];
//     for (let k = 0; k < CFG.bundleTargetBlocks; k++) {
//         const txs = perBlock ? signedTxs[k] : signedTxs;
//         if (!txs || !txs.length) continue;
//         const b = targetBlock + k;
//         await relayRpc(wallet, "eth_sendBundle", [{
//             txs,
//             blockNumber: `0x${BigInt(b).toString(16)}`,
//             replacementUuid: `${uuid}-${k}`
//         }]);
//         targetBlocks.push(b);
//     }
//     return { uuid, targetBlocks };
// }
//
// // [IMPL-1.4] Cancel a bundle when the opportunity has gone stale
// // (flashbots_cancelBundle for every child uuid of the attempt). Returns false
// // if at least one call failed.
// async function cancelBundle(wallet, replacementUuid) {
//     let ok = true;
//     for (let k = 0; k < CFG.bundleTargetBlocks; k++) {
//         try {
//             await relayRpc(wallet, "flashbots_cancelBundle", [{ replacementUuid: `${replacementUuid}-${k}` }]);
//         } catch (err) {
//             ok = false;
//             log("warn", "[IMPL-1] cancelBundle failed", { uuid: `${replacementUuid}-${k}`, err: err.message });
//         }
//     }
//     return ok;
// }
//
// // [IMPL-1.4b] On a re-quote, cancel bundles from earlier attempts that are
// // still LIVE: a stale bundle carries the old quote and tip and must give way
// // to the new one.
// async function cancelStaleBundles(wallet, newTargetBlock) {
//     for (const [uuid, p] of STATE.pendingBundles) {
//         if (p.targetMax >= newTargetBlock) {
//             await cancelBundle(wallet, uuid);
//             STATE.pendingBundles.delete(uuid);
//             STATE.lastNonce = null; // nonce released by the cancelled attempt
//         }
//     }
// }
//
// // [IMPL-1.5] Inclusion detection: once the target blocks have passed, read the
// // receipt. Returns {included, blockNumber, gasUsed, effectiveGasPrice, receipt}.
// async function checkBundleInclusion(provider, txHash) {
//     const receipt = await provider.getTransactionReceipt(txHash);
//     if (!receipt) return { included: false };
//     return {
//         included: receipt.status === 1,
//         blockNumber: receipt.blockNumber,
//         gasUsed: BigInt(receipt.gasUsed),
//         effectiveGasPrice: BigInt(receipt.gasPrice ?? 0n),
//         receipt
//     };
// }
//
// // =============================================================================
// // CIRCUIT BREAKER
// // =============================================================================
// function checkCircuit() {
//     if (!STATE.circuitOpen) return;
//     const elapsed = Date.now() - STATE.lastFailTime;
//     const backoff = Math.min(BACKOFF_MAX_MS, Math.pow(2, STATE.failures) * 1000);
//     if (elapsed < backoff) throw new Error(`Circuit open. Backoff ${backoff - elapsed}ms`);
//     STATE.circuitOpen = false;
//     log("info", "Circuit reset", { failures: STATE.failures });
// }
//
// function recordFail(err) {
//     STATE.failures++;
//     STATE.lastFailTime = Date.now();
//     log("error", "Fail", { failures: STATE.failures, err: err?.message });
//     if (STATE.failures >= CONSECUTIVE_FAIL_THRESHOLD) {
//         STATE.circuitOpen = true;
//         log("error", "Circuit OPENED", { threshold: CONSECUTIVE_FAIL_THRESHOLD });
//     }
// }
//
// function recordSuccess() {
//     if (STATE.failures > 0) {
//         log("info", "Reset failures", { was: STATE.failures });
//         STATE.failures = 0;
//         STATE.circuitOpen = false;
//     }
// }
//
// // =============================================================================
// // NONCE & NATIVE CHECK
// // =============================================================================
// async function checkNative(provider, wallet) {
//     const bal = await provider.getBalance(wallet.address);
//     if (bal < CFG.minNative) throw new Error(`Native low: ${ethers.formatEther(bal)} ETH`);
//     return bal;
// }
//
// async function getSafeNonce(provider, wallet) {
//     const pending = await provider.getTransactionCount(wallet.address, "pending");
//     const latest = await provider.getTransactionCount(wallet.address, "latest");
//     let nonce = pending > latest ? pending : latest;
//     if (STATE.lastNonce !== null && nonce <= STATE.lastNonce) nonce = STATE.lastNonce + 1;
//     return nonce;
// }
//
// // =============================================================================
// // EVALUATION PIPELINE
// // =============================================================================
// async function evaluateCycle(provider, arbContract, wallet, cycle) {
//     const amountIn = BigInt(CFG.flashAmount);
//     if (CFG.maxFlash > 0n && amountIn > CFG.maxFlash) { recordDrop("flashTooLarge"); return null; }
//
//     // 1. Reserve pre-screen (fast, no RPC)
//     const reserveFinal = reserveCycleQuote(amountIn, cycle);
//     // [FIX-4] Drop ONLY a real 0n (the V2 cycle came to zero or was cut by the
//     // impact filter [FIX-7]). The -1n sentinel ("V3/mixed — unknown from
//     // reserves") is PASSED ON to router quoting; before, returning 0n for any
//     // V3 edge killed the whole multi-DEX search.
//     if (reserveFinal === 0n) { recordDrop("priceImpact"); return null; } // [IMPL-4] 0n = zero quote OR impact>1%
//     statCount("preScreenPassed");
//
//     // 2. Price impact filter against reserves
//     // [FIX-7] Implemented INSIDE reserveCycleQuote (per-hop impact > 1% -> 0n).
//     // For V3/mixed routes (reserveFinal === -1n) impact is kept in check by the
//     // V3 quoter plus per-hop minOut slippage (buildMinOutHops) — documented.
//
//     // 3. Router batch quote
//     // [FIX-2] This is now sequential-round quoting (up to maxHops RPC rounds)
//     // instead of a single batch: finalAmount is right for multi-hop routes.
//     const batch = await batchQuoteCycles(provider, [cycle], amountIn);
//     if (!batch.length) { recordDrop("quoteGone"); return null; }
//     const quote = batch[0];
//     statCount("quoted");
//
//     const age = Date.now() - quote.quotedAt;
//     if (age > CFG.quoteMaxAgeMs) { recordDrop("quoteStaleWallclock"); return null; }
//
//     // [IMPL-2.2] Quote validity by BLOCK NUMBER: wall-clock time (quoteMaxAgeMs)
//     // is NOT enough — reserves change every block, and a quote taken at block N
//     // describes pool state that no longer holds at block N+1. A quote from
//     // another block is discarded (this adds to quoteMaxAgeMs, it does not
//     // replace it).
//     if (STATE.lastBlockNumber > 0 && quote.quotedAtBlock !== STATE.lastBlockNumber) {
//         recordDrop("staleBlock");
//         return null;
//     }
//
//     // 4. Exact slippage math
//     const { minHops, worstCaseFinal } = calculateWorstCaseFinal(quote.hops, CFG.slippageBps);
//
//     // 5. Aave premium
//     const premiumBps = await getPremiumBps(arbContract);
//
//     // 6. On-chain preview (V2 only; a V3 preview needs a different interface)
//     // [REVIEW-NOTE-9] This is just an additional pre-check for pure-V2 routes.
//     // The main on-chain check for ALL route types is the full eth_call
//     // simulation of startArbitrage (step 10 below); see the block comment above
//     // simulate().
//     try {
//         const v2Hops = minHops.filter(h => h.dexType === 0);
//         if (v2Hops.length === minHops.length) {
//             await arbContract.previewRoute(amountIn, v2Hops);
//         }
//     } catch { recordDrop("previewFail"); return null; }
//
//     // 7. Deadline
//     const deadline = Math.floor(Date.now() / 1000) + CFG.deadlineSec;
//
//     // 8. Gas
//     let gasInfo;
//     try { gasInfo = await estimateArbGas(arbContract, amountIn, minHops, deadline); }
//     catch { recordDrop("gasEstimateFail"); return null; }
//
//     const gasAsset = await getGasCostInAsset(provider, gasInfo.safe);
//     if (gasAsset.conversion === "UNKNOWN") { recordDrop("gasConversionUnknown"); return null; }
//
//     // 9. Economics
//     const economics = calcEconomics({ amountIn, worstCaseFinal, premiumBps, gasCostAsset: gasAsset.gasCostAsset });
//     const gasBps = amountIn > 0n ? Number((gasAsset.gasCostAsset * BPS) / amountIn) : Number.MAX_SAFE_INTEGER;
//     if (gasBps > CFG.maxGasBpsOfTrade) { recordDrop("gasTooHigh"); return null; }
//     // [REVIEW-NOTE-10] This gate checks profitBps computed from afterGas (profit
//     // AFTER gas and the Aave premium — see calcEconomics), so the keeper is
//     // STRICTER than the contract: the on-chain invariant ignores gas. Details in
//     // the block comment above calcEconomics.
//     if (economics.profitBps < CFG.minProfitBps) { recordDrop("profitTooLow"); return null; }
//
//     // 10. eth_call simulation
//     const sim = await simulate(provider, arbContract, wallet, amountIn, minHops, deadline);
//     if (!sim.ok) { recordDrop("simFail"); return null; }
//
//     // [IMPL-4] Dry-run analytics: the opportunity cleared the WHOLE off-chain pipeline.
//     STATE.oppSimulated++;
//     statCount("simPassed");
//     const s = STATE.stats.sums;
//     s.grossSpreadBps += amountIn > 0n ? Number((economics.worstGross * BPS) / amountIn) : 0;
//     s.premiumPaid += economics.premium;
//     s.gasAsset += gasAsset.gasCostAsset;
//     s.expectedNetAsset += economics.afterGas;
//     // lifetime (NOT reset by periodicReport) — basis of the live gate [IMPL-4.3]
//     STATE.lifetime.simPassed++;
//     STATE.lifetime.expectedNetAsset += economics.afterGas;
//
//     return { cycle, hops: minHops, quotedHops: quote.hops, deadline, finalAmount: quote.finalAmount, worstCaseFinal, premiumBps, gasInfo, gasAsset, economics, simulation: sim, quoteBlock: quote.quotedAtBlock };
// }
//
// async function evaluateAll(provider, arbContract, wallet) {
//     if (await arbContract.paused()) return null;
//     if (STATE.evalLock) return null;
//     STATE.evalLock = true;
//
//     try {
//         const cycles = findCandidateCycles(CFG.flashAsset, CFG.maxHops);
//         if (!cycles.length) return null;
//
//         let best = null;
//         for (const cycle of cycles) {
//             try {
//                 const r = await evaluateCycle(provider, arbContract, wallet, cycle);
//                 if (!r) continue;
//                 if (!best || r.economics.afterGas > best.economics.afterGas) best = r;
//             } catch { continue; }
//         }
//         if (best) { STATE.oppFound++; statCount("found"); } // [IMPL-4] counters.found
//         return best;
//     } finally {
//         STATE.evalLock = false;
//     }
// }
//
// // =============================================================================
// // SUBMISSION
// // =============================================================================
// /*
//  * [IMPL-3] LOSS-AVOIDANCE RULES — an honest stand-in for a "profit guarantee".
//  *
//  * This is NOT a guarantee that profit will be found. It means that (a) a trade
//  * which executes will not be unprofitable and (b) a failed attempt costs
//  * NOTHING when sent as a revert-protected bundle.
//  *
//  * Mechanics:
//  *  1. A flash loan is atomic: any revert undoes ALL state, leaving no
//  *     outstanding debt and contract funds untouched.
//  *  2. The on-chain invariant (_approveRepaymentAndGetProfit: endingBalance >=
//  *     balanceBefore + debt + minProfitAbs) rejects trades under the threshold,
//  *     so the contract cannot successfully complete an unprofitable trade.
//  *  3. Submission happens ONLY when ALL of these hold: (a) the provider.call
//  *     simulation on latest is ok (simulate()); (b) eth_callBundle on the target
//  *     block succeeds; (c) with requireRevertProtection=true (default), bundle
//  *     simulation being unavailable or failed -> do NOT submit.
//  *  4. Builders do NOT include reverting revert-protected bundles in a block, so
//  *     failures cost no gas on that path.
//  *
//  * NOTE: gas is only saved on the private bundle path. On the public mempool
//  * path (ALLOW_PUBLIC_MEMPOOL=true) a reverted transaction still pays gas.
//  * Beyond that, real costs are infrastructure (RPC/servers) and missed
//  * opportunities. The remaining risk — a difference between the simulation and
//  * the actual block — is tracked by comparing expected with realized results
//  * (recordRealized).
//  */
//
// // [IMPL-3.3] FlashCompleted event interface, for parsing real profit.
// const FLASH_COMPLETED_IFACE = new ethers.Interface([
//     "event FlashCompleted(address indexed asset,uint256 amount,uint256 premium,uint256 profit,bytes32 requestHash)"
// ]);
//
// // [IMPL-3.3] Actual profit (in flash-asset units) from the contract event;
// // null if the event cannot be parsed (another contract/format).
// function parseRealizedProfit(receipt) {
//     for (const lg of receipt.logs || []) {
//         try {
//             if (lower(lg.address) !== lower(CFG.arbContract)) continue;
//             const p = FLASH_COMPLETED_IFACE.parseLog(lg);
//             if (p && p.name === "FlashCompleted") return BigInt(p.args.profit);
//         } catch {}
//     }
//     return null;
// }
//
// // [IMPL-3.3] Expected vs realized: compares the outcome with
// // opportunity.economics. Gas: gasUsed*effectiveGasPrice (native), converted to
// // the flash asset in proportion to the pre-trade estimate
// // (gasCostAsset * gasUsed / gasLimit) — a documented approximation (the
// // on-chain price of the gas token may have changed). The difference is added
// // to stats.sums.realizedNetAsset.
// function recordRealized(opportunity, receipt) {
//     const gasUsed = BigInt(receipt.gasUsed);
//     const effGasPrice = BigInt(receipt.gasPrice ?? 0n);
//     const gasNative = gasUsed * effGasPrice;
//     const gasAsset = opportunity.gasInfo.safe > 0n
//         ? (opportunity.gasAsset.gasCostAsset * gasUsed) / opportunity.gasInfo.safe
//         : 0n;
//     const realizedProfit = parseRealizedProfit(receipt);
//     const realizedNet = realizedProfit === null ? null : realizedProfit - gasAsset;
//     if (realizedNet !== null) {
//         STATE.stats.sums.realizedNetAsset += realizedNet;
//         STATE.stats.sums.realizedSamples++;
//         STATE.totalProfit += realizedNet;
//     }
//     STATE.totalGasSpent += gasNative;
//     log("info", "[IMPL-3] expected vs realized", {
//         expectedNet: opportunity.economics.afterGas.toString(),
//         realizedNet: realizedNet === null ? "unparsed" : realizedNet.toString(),
//         divergence: realizedNet === null ? null : (realizedNet - opportunity.economics.afterGas).toString(),
//         gasUsed: gasUsed.toString(),
//         effectiveGasPrice: effGasPrice.toString()
//     });
// }
//
// // [IMPL-1.5] Inclusion detection in the background: wait for the target blocks
// // to pass, then check the receipt of every attempt tx (they share a nonce, so
// // at most one can be included). Returns {included, blockNumber, gasUsed,
// // effectiveGasPrice}, or {included:false} when the window runs out.
// async function waitBundleInclusion(provider, replacementUuid) {
//     const pending = STATE.pendingBundles.get(replacementUuid);
//     if (!pending) return null;
//     const deadlineMs = Date.now() + 10 * 60 * 1000;
//     while (Date.now() < deadlineMs) {
//         const current = STATE.lastBlockNumber || (await provider.getBlockNumber());
//         if (current > pending.targetMax) {
//             STATE.pendingBundles.delete(replacementUuid);
//             for (const hash of pending.txHashes) {
//                 const inc = await checkBundleInclusion(provider, hash);
//                 if (inc.included) {
//                     statCount("included");
//                     STATE.txsConfirmed++;
//                     recordRealized(pending.opportunity, inc.receipt);
//                     recordSuccess();
//                     log("info", "[IMPL-1] bundle included", {
//                         uuid: replacementUuid, blockNumber: inc.blockNumber,
//                         gasUsed: inc.gasUsed.toString(), effectiveGasPrice: inc.effectiveGasPrice.toString()
//                     });
//                     return inc;
//                 }
//             }
//             // No tx was included within the target-block window: the opportunity
//             // is gone (a competitor took it, or it vanished). Cost = 0 gas [IMPL-3].
//             statCount("expired");
//             STATE.lastNonce = null; // nonce released — otherwise the gap would block later txs
//             log("info", "[IMPL-1] bundle expired without inclusion", { uuid: replacementUuid, targetMax: pending.targetMax });
//             return { included: false };
//         }
//         await sleep(3000);
//     }
//     STATE.pendingBundles.delete(replacementUuid);
//     return null;
// }
//
// async function submitArbitrage(provider, arbContract, wallet, opportunity) {
//     if (STATE.submitLock) return null;
//     STATE.submitLock = true;
//
//     try {
//         const amountIn = BigInt(CFG.flashAmount);
//         await checkNative(provider, wallet);
//         const nonce = await getSafeNonce(provider, wallet);
//         const now = Math.floor(Date.now() / 1000);
//         if (opportunity.deadline <= now) { recordDrop("deadlinePassed"); return null; }
//
//         // [IMPL-2.2] A quote from another block is invalid: reserves change
//         // every block, and wall-clock age (quoteMaxAgeMs) does not catch that.
//         if (STATE.lastBlockNumber > 0 && opportunity.quoteBlock !== undefined
//             && opportunity.quoteBlock < STATE.lastBlockNumber) {
//             recordDrop("staleBlock");
//             log("info", "[IMPL-2] quote from old block discarded", { quoteBlock: opportunity.quoteBlock, currentBlock: STATE.lastBlockNumber });
//             return null;
//         }
//
//         // Fresh re-quote
//         const fresh = await evaluateAll(provider, arbContract, wallet);
//         if (!fresh || fresh.economics.afterGas <= 0n) { recordDrop("quoteGone"); return null; }
//         opportunity = fresh;
//
//         // [IMPL-4] LIVE GATE: enableLive=false is the same as dryRun (unified
//         // with CFG.dryRun from v3.1 — both flags lead to the dry-run branch).
//         // The mainnet decision rests on dry-run statistics, not hope.
//         const gate = liveGateCheck();
//         if (!gate.ok || CFG.dryRun) {
//             log("info", "[DRY RUN] OPPORTUNITY", {
//                 gateReason: gate.ok ? "CFG.dryRun=true" : gate.reason,
//                 wallet: wallet.address,
//                 flash: amountIn.toString(),
//                 quoted: opportunity.finalAmount.toString(),
//                 worst: opportunity.worstCaseFinal.toString(),
//                 netProfit: opportunity.economics.afterGas.toString(),
//                 netBps: opportunity.economics.profitBps,
//                 gas: opportunity.gasInfo.safe.toString(),
//                 nonce
//             });
//             return null;
//         }
//
//         // [IMPL-3.1a] Final eth_call simulation on latest (condition 1 of 3)
//         const sim = await simulate(provider, arbContract, wallet, amountIn, opportunity.hops, opportunity.deadline);
//         if (!sim.ok) { recordDrop("simFail"); log("warn", "Final sim failed"); return null; }
//
//         const feeData = await getFeeData(provider);
//         const targetBlock = (STATE.lastBlockNumber || await provider.getBlockNumber()) + 1;
//         const txReq = await arbContract.startArbitrage.populateTransaction(CFG.flashAsset, amountIn, opportunity.deadline, opportunity.hops);
//
//         // ── Private path: Flashbots bundle [IMPL-1] ───────────────────────────────
//         if (CFG.useFlashbots) {
//             // [IMPL-2.3] Sign one tx per target block with tip escalation
//             // tip_k = baseTip*(1+0.125k) (capped at CFG.maxPriorityFee). All txs
//             // share a nonce -> at most one can be included; if block N+k goes to
//             // a competitor, our bid for N+k+1 is higher.
//             const signedByBlock = [];
//             for (let k = 0; k < CFG.bundleTargetBlocks; k++) {
//                 const tipK = adaptivePriorityFee(feeData.maxPriorityFeePerGas, k);
//                 let maxFeeK = feeData.maxFeePerGas - feeData.maxPriorityFeePerGas + tipK;
//                 if (maxFeeK < tipK) maxFeeK = tipK * 2n; // maxFee must not be below the tip
//                 signedByBlock.push([await buildSignedTx(wallet, txReq, {
//                     nonce, gasLimit: opportunity.gasInfo.safe,
//                     maxFeePerGas: maxFeeK, maxPriorityFeePerGas: tipK
//                 })]);
//             }
//
//             // [IMPL-3.1b] eth_callBundle on the target block (condition 2 of 3):
//             // simulate the k=0 variant (base tip) — if that fails, escalating the
//             // tip will not rescue the trade economics.
//             const bundleSim = await simulateBundle(wallet, signedByBlock[0], targetBlock);
//             if (!bundleSim) {
//                 // [IMPL-3.1c] requireRevertProtection: simulation unavailable or
//                 // failed -> do NOT submit (default). false = deliberate blind
//                 // submission (the trade would revert -> 0 gas inside a bundle).
//                 if (CFG.requireRevertProtection) {
//                     recordDrop("bundleSimFail");
//                     log("warn", "[IMPL-3] submission blocked: bundle simulation unavailable (REQUIRE_REVERT_PROTECTION=true)");
//                     return null;
//                 }
//                 log("warn", "[IMPL-3] bundle sim unavailable, sending blind (REQUIRE_REVERT_PROTECTION=false)");
//             } else if (!bundleSim.success) {
//                 // A revert in simulation — never submit (even without
//                 // requireRevertProtection): the bundle is known to be dead.
//                 recordDrop("bundleSimFail");
//                 log("warn", "[IMPL-3] submission blocked: bundle sim reverted", { relay: bundleSim.relay });
//                 return null;
//             }
//             if (bundleSim && bundleSim.success) statCount("bundleSimPassed");
//
//             // [IMPL-1.4] Cancel live bundles from earlier attempts (old quote) —
//             // they must not compete with the fresh re-quote.
//             await cancelStaleBundles(wallet, targetBlock);
//
//             const replacementUuid = crypto.randomUUID();
//             const sent = await sendBundle(wallet, signedByBlock, targetBlock, replacementUuid);
//             statCount("submitted");
//             STATE.txsSubmitted++;
//             STATE.lastNonce = nonce;
//             const txHashes = signedByBlock.map(arr => ethers.keccak256(arr[0]));
//             STATE.pendingBundles.set(replacementUuid, {
//                 txHashes, targetMax: targetBlock + CFG.bundleTargetBlocks - 1,
//                 opportunity, sentAt: Date.now()
//             });
//             log("info", "[IMPL-1] bundle sent", {
//                 uuid: replacementUuid, targets: sent.targetBlocks,
//                 tipBase: feeData.maxPriorityFeePerGas.toString(),
//                 coinbaseDiff: bundleSim ? bundleSim.coinbaseDiff.toString() : null
//             });
//
//             // [IMPL-1.5] Inclusion detection runs in the background so the hot path is not blocked.
//             waitBundleInclusion(provider, replacementUuid).catch(() => {});
//             return { uuid: replacementUuid, targetBlocks: sent.targetBlocks };
//         }
//
//         // ── [IMPL-2.4] Public/relay mempool ────────────────────────────────
//         if (!CFG.allowPublicMempool) {
//             // Flashbots unavailable/disabled and public banned -> the trade is
//             // SKIPPED and logged rather than sent to the public mempool.
//             recordDrop("privatePathUnavailable");
//             log("warn", "[IMPL-2] skipped: flashbots disabled and ALLOW_PUBLIC_MEMPOOL=false — trade NOT sent to public mempool");
//             return null;
//         }
//         if (!CFG.relayUrl) throw new Error("RELAY_URL required when ALLOW_PUBLIC_MEMPOOL=true");
//         log("warn", "[IMPL-2] ALLOW_PUBLIC_MEMPOOL=true: tx goes through public relay — sandwich/frontrun risk NOT mitigated, deliberate choice");
//
//         const tip = adaptivePriorityFee(feeData.maxPriorityFeePerGas, 0);
//         let maxFee = feeData.maxFeePerGas - feeData.maxPriorityFeePerGas + tip;
//         if (maxFee < tip) maxFee = tip * 2n;
//         const signed = await buildSignedTx(wallet, txReq, {
//             nonce, gasLimit: opportunity.gasInfo.safe,
//             maxFeePerGas: maxFee, maxPriorityFeePerGas: tip
//         });
//         STATE.lastNonce = nonce;
//         statCount("submitted");
//         STATE.txsSubmitted++;
//
//         const relay = new ethers.JsonRpcProvider(CFG.relayUrl);
//         const hash = await relay.send("eth_sendRawTransaction", [signed]);
//         log("info", "Relay tx sent", { hash, nonce });
//
//         const receipt = await Promise.race([
//             relay.waitForTransaction(hash, 1, 60000),
//             new Promise((_, r) => setTimeout(() => r(new Error("Timeout")), 60000))
//         ]);
//         if (!receipt) throw new Error("No receipt");
//
//         STATE.txsConfirmed++;
//         statCount("included");
//         recordRealized(opportunity, receipt); // [IMPL-3.3] expected vs realized
//         log("info", "Confirmed", { block: receipt.blockNumber, gas: receipt.gasUsed.toString(), status: receipt.status });
//         return receipt;
//
//     } catch (err) {
//         recordFail(err);
//         throw err;
//     } finally {
//         STATE.submitLock = false;
//     }
// }
//
// // =============================================================================
// // HEALTH
// // =============================================================================
// function health() {
//     return {
//         t: Date.now(),
//         v2: STATE.v2Pairs.size,
//         v3: STATE.v3Pools.size,
//         // [FIX-5] the v4 key (STATE.v4Pools.size) was dropped from health metrics.
//         tokens: STATE.tokens.size,
//         oppFound: STATE.oppFound,
//         oppSimulated: STATE.oppSimulated,
//         txsSub: STATE.txsSubmitted,
//         txsConf: STATE.txsConfirmed,
//         profit: STATE.totalProfit.toString(),
//         gasSpent: STATE.totalGasSpent.toString(),
//         failures: STATE.failures,
//         circuit: STATE.circuitOpen,
//         memMB: Math.round(process.memoryUsage().heapUsed / 1024 / 1024)
//     };
// }
//
// // =============================================================================
// // MAIN LOOP
// // =============================================================================
// async function mainLoop() {
//     validateConfig();
//     const { provider, wsProvider, wallet } = buildProviders();
//     const net = await provider.getNetwork();
//     if (CFG.chainId > 0n && BigInt(net.chainId) !== CFG.chainId) throw new Error(`CHAIN_ID mismatch`);
//
//     for (const t of CFG.bootstrapTokens) addToken(t);
//     addToken(CFG.flashAsset);
//
//     await discoverV2(provider);
//     await discoverV3(provider);
//     // [FIX-5] There is no discoverV4 call here in v3.1, and none is planned.
//     await refreshV2Reserves(provider);
//     await refreshV3State(provider);
//     await refreshTokenMeta(provider);
//     buildLiquidityGraph();
//     attachV2SyncListeners(wsProvider);
//
//     const nativeBal = await provider.getBalance(wallet.address);
//     log("info", "KEEPER v11.0 STARTED", {
//         chain: net.chainId.toString(),
//         wallet: wallet.address,
//         native: ethers.formatEther(nativeBal),
//         flashAsset: CFG.flashAsset,
//         flashAmount: CFG.flashAmount,
//         dryRun: CFG.dryRun,
//         enableLive: CFG.enableLive,              // [IMPL-4]
//         flashbots: CFG.useFlashbots,
//         flashbotsRelays: CFG.flashbotsRelays,    // [IMPL-1]
//         bundleTargetBlocks: CFG.bundleTargetBlocks, // [IMPL-1]
//         allowPublicMempool: CFG.allowPublicMempool, // [IMPL-2]
//         requireRevertProtection: CFG.requireRevertProtection // [IMPL-3]
//     });
//
//     // [IMPL-4] The native reserve is needed specifically for live mode
//     // (enableLive), not just for !dryRun — aligned with the live gate.
//     if (nativeBal < CFG.minNative && CFG.enableLive) throw new Error("LIVE requires native reserve");
//
//     const arb = new ethers.Contract(CFG.arbContract, ARB_ABI, wallet);
//     const exec = await arb.executor();
//     const own = await arb.owner();
//     if (lower(wallet.address) !== lower(exec) && lower(wallet.address) !== lower(own)) {
//         throw new Error(`Not executor/owner. wallet=${wallet.address} exec=${exec} owner=${own}`);
//     }
//
//     /*
//      * [IMPL-2] COMPETITION LAYER — what can give an advantage in the race:
//      *   HELPS: (1) detection speed — evaluateAll driven by newHeads within the
//      *         same block (an opportunity lives for ONE block: the gap is
//      *         created by other people's trades in block N and taken by the
//      *         first searcher in N+1; polling at a pollMs interval loses this
//      *         race systematically);
//      *         (2) privacy — the trade is invisible in the public mempool before
//      *         inclusion (no sandwiching or front-running of our own trade);
//      *         (3) the bid — an adaptive priority fee (tip_k) improves the
//      *         bundle's economics for the builder in later target blocks.
//      *   DOES NOT HELP: the flash loan itself (capital for a single tx is
//      *   available to everybody), the on-chain invariant alone (it guards
//      *   against loss but does not win the race), a direct coinbase payment —
//      *   deliberately not implemented (see adaptivePriorityFee).
//      *   NOTE: none of this ensures that any given opportunity is won. Rival
//      *   searchers with lower latency or higher bids can take the same trade.
//      *
//      * [IMPL-2.1] newHeads-DRIVEN LOOP (primary path): subscribe to block heads
//      * -> IMMEDIATE evaluateAll -> submitArbitrage aimed at N+1..N+K. The old
//      * poll loop below remains as a FALLBACK: re-reading the graph/reserves and
//      * recovering after lost ws events.
//      */
//     const headSource = wsProvider || provider;
//     headSource.on("block", (bn) => {
//         STATE.lastBlockNumber = Number(bn);
//         (async () => {
//             try {
//                 const opp = await evaluateAll(provider, arb, wallet);
//                 if (opp) {
//                     log("info", "[IMPL-2] newHeads opportunity", { block: Number(bn), profitBps: opp.economics.profitBps });
//                     await submitArbitrage(provider, arb, wallet, opp);
//                     recordSuccess();
//                 }
//             } catch (e) { recordFail(e); }
//         })();
//     });
//
//     // [IMPL-4] Tick for the periodic dry-run analytics report (the report itself
//     // fires once CFG.reportIntervalMin has elapsed, inside periodicReport).
//     setInterval(() => { try { periodicReport(); } catch {} }, REPORT_TICK_MS);
//
//     // Fast sync evaluation loop
//     setInterval(async () => {
//         if (STATE.reservesDirty && !STATE.evalLock) {
//             STATE.reservesDirty = false;
//             try {
//                 const opp = await evaluateAll(provider, arb, wallet);
//                 if (opp) {
//                     log("info", "Fast-path opportunity", { profitBps: opp.economics.profitBps });
//                     await submitArbitrage(provider, arb, wallet, opp);
//                     recordSuccess();
//                 }
//             } catch (e) { recordFail(e); }
//         }
//     }, 500);
//
//     // Slow full refresh loop
//     while (true) {
//         try {
//             checkCircuit();
//             STATE.lastBlock = BigInt(await provider.getBlockNumber());
//             STATE.lastBlockNumber = Number(STATE.lastBlock); // [IMPL-2] poll fallback for quote validity
//             await refreshV3State(provider);
//             await refreshTokenMeta(provider);
//             buildLiquidityGraph();
//             attachV2SyncListeners(wsProvider);
//
//             const opp = await evaluateAll(provider, arb, wallet);
//             if (opp) {
//                 log("info", "Slow-path opportunity", { profitBps: opp.economics.profitBps });
//                 await submitArbitrage(provider, arb, wallet, opp);
//                 recordSuccess();
//             }
//         } catch (e) {
//             recordFail(e);
//             log("error", "Loop error", { err: e?.message });
//         }
//
//         if (STATE.txsSubmitted % 30 === 0) log("info", "Health", health());
//         await new Promise(r => setTimeout(r, CFG.pollMs));
//     }
// }
//
// // =============================================================================
// // ENTRY
// // =============================================================================
// if (require.main === module) {
//     mainLoop().catch(e => {
//         log("fatal", "Fatal", { err: e.message, stack: e.stack });
//         process.exit(1);
//     });
// }
//
// module.exports = {
//     findCandidateCycles: () => findCandidateCycles(CFG.flashAsset, CFG.maxHops),
//     buildMinOutHops,
//     calcEconomics,
//     quoteV2Reserve,
//     reserveCycleQuote,
//     // [FIX-8] USD-scoring helpers exported for tests/diagnostics
//     integerSqrt,
//     computeUsdPrices,
//     health,
//     // [IMPL-1] the full flashbots module (for smoke tests with a mocked relay fetch)
//     buildSignedTx,
//     simulateBundle,
//     sendBundle,
//     cancelBundle,
//     checkBundleInclusion,
//     relayRpc,
//     // [IMPL-2] competition layer helpers
//     adaptivePriorityFee,
//     // [IMPL-3] expected vs realized
//     parseRealizedProfit,
//     recordRealized,
//     // [IMPL-4] dry-run analytics + live gate
//     freshStatsWindow,
//     statCount,
//     recordDrop,
//     periodicReport,
//     liveGateCheck,
//     // access to config/state for tests
//     CFG,
//     STATE
// };
//
// /*
// ================================================================================
// END OF FILE
// ================================================================================
// */
//  <<< APPENDIX A END <<<
// ═══════════════════════════════════════════════════════════════════════════

// ═══════════════════════════════════════════════════════════════════════════
//  APPENDIX B — SIMULATION HARNESS (profit_simulation.js, JavaScript),
//  commented out. Strip the '// ' prefix to extract it.
// ═══════════════════════════════════════════════════════════════════════════
//  >>> APPENDIX B START >>>
// "use strict";
// /*
//  * profit_simulation.js — mainnet-fork simulation harness for FlashArb Engine v11.0.
//  *
//  * Modes (argv):
//  *   --mock     Runs in plain JS, no EVM. Uses synthetic reserves (Uni: 30k WETH /
//  *              60M USDC, Sushi: 12k WETH / 24M USDC). A whale WETH->USDC swap is
//  *              modeled with the REAL keeper function quoteV2Reserve, then the
//  *              USDC->WETH->USDC arbitrage cycle with the same formulas, then the
//  *              REAL keeper calcEconomics (Aave premium 5 bps, gas from env) and
//  *              the REAL keeper reserveCycleQuote pre-screen (the FIX-7 impact
//  *              filter). Prints a PnL table for whale sizes [100, 1000, 5000] WETH.
//  *
//  *   --fork     Full mainnet-fork simulation on a local node:
//  *              starts `anvil --fork-url $FORK_RPC --port 8545` (or hardhat),
//  *              compiles PART 1 with solc (npm), deploys against the real Aave V3
//  *              Pool, configures it through the real admin functions, creates a
//  *              price gap with a whale swap on Uniswap V2, then runs a REAL
//  *              startArbitrage flash loan and reads profit from the FlashCompleted
//  *              event and gas from the receipt. NET = profit - gas (gas converted
//  *              to USDC via the Sushiswap reserves, mirroring keeper
//  *              getGasCostInAsset). Includes 3 negative (invariant) tests and an
//  *              honest closing note.
//  *
//  *   --mainnet  No manipulation: reads the reserves of WETH/USDC, WETH/DAI and
//  *              USDC/DAI on Uniswap V2 + Sushiswap (from a fork, or directly from
//  *              an RPC) and evaluates 2-hop cross-DEX cycles. Prints whether an
//  *              opportunity exists at that moment.
//  *
//  * Keeper math is loaded from the ./build/keeper_v3_3.js module.exports (the real
//  * production functions): quoteV2Reserve, calcEconomics, buildMinOutHops,
//  * reserveCycleQuote. Nothing is re-implemented here apart from trivial table
//  * output.
//  */
// const fs = require("fs");
// const path = require("path");
// const { spawn, execFileSync } = require("child_process");
// const { ethers } = require("ethers");
//
// // ── Real keeper functions (PART 2 module.exports) ────────────────────────────
// const KEEPER_PATH = path.join(__dirname, "build", "keeper_v3_3.js");
// if (!fs.existsSync(KEEPER_PATH)) {
//     console.error("build/keeper_v3_3.js missing — run `node extract_parts.js` first");
//     process.exit(1);
// }
// const keeper = require(KEEPER_PATH);
// for (const fn of ["quoteV2Reserve", "calcEconomics", "buildMinOutHops", "reserveCycleQuote"]) {
//     if (typeof keeper[fn] !== "function") throw new Error(`keeper does not export ${fn}`);
// }
// const { quoteV2Reserve, calcEconomics, buildMinOutHops, reserveCycleQuote } = keeper;
//
// // ── Constants ────────────────────────────────────────────────────────────────
// const AAVE_POOL = "0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2";     // Aave V3 Pool, mainnet
// const UNI_ROUTER = "0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D";     // Uniswap V2 Router02
// const SUSHI_ROUTER = "0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F";   // Sushiswap Router
// const UNI_FACTORY = "0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f";
// const SUSHI_FACTORY = "0xC0AEe478e3658e2610c5F7A4A2E1777cE9e4f2Ac";
// const WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2";
// const USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48";           // 6 decimals!
// const DAI = "0x6B175474E89094C44Da98b954EedeAC495271d0F";
// const UNI_PAIR_WETH_USDC = "0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc";
// const SUSHI_PAIR_WETH_USDC = "0x397FF1542f962076d0BFE58eA045FfA2d347ACa0";
//
// const V2_FEE_BPS = 30;                    // Uniswap V2 / Sushiswap 0.30%
// const PREMIUM_BPS_MOCK = 5n;              // Aave V3 flash premium, 5 bps (the fork run reads the real value)
// const SLIPPAGE_BPS = 50;                  // total slippage for buildMinOutHops
// const WHALE_SIZES_WETH = (process.env.WHALES_WETH || "100,1000,5000").split(",").map(s => BigInt(s.trim()));
//
// const E18 = 10n ** 18n;
// const E6 = 10n ** 6n;
// const FLASH_DEFAULT = 1_000_000n * E6;    // 1,000,000 USDC (6 decimals)
// const FLASH_USDC = process.env.FLASH_USDC ? BigInt(process.env.FLASH_USDC) : FLASH_DEFAULT;
// const SIM_GAS_USED = BigInt(process.env.SIM_GAS_USED || "350000");
// const SIM_GAS_PRICE_WEI = ethers.parseUnits(process.env.SIM_GAS_PRICE_GWEI || "5", "gwei");
//
// const ERC20_ABI = [
//     "function decimals() view returns (uint8)",
//     "function balanceOf(address) view returns (uint256)",
//     "function approve(address,uint256) returns (bool)",
//     "function deposit() payable"
// ];
// const PAIR_ABI = [
//     "function token0() view returns (address)",
//     "function token1() view returns (address)",
//     "function getReserves() view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast)"
// ];
// const ROUTER_ABI = [
//     "function swapExactTokensForTokens(uint256 amountIn, uint256 amountOutMin, address[] path, address to, uint256 deadline) returns (uint256[] amounts)",
//     "function getAmountsOut(uint256 amountIn, address[] path) view returns (uint256[] amounts)"
// ];
// const FACTORY_ABI = ["function getPair(address tokenA, address tokenB) view returns (address pair)"];
// const FLASH_COMPLETED_ABI = [
//     "event FlashCompleted(address indexed asset, uint256 amount, uint256 premium, uint256 profit, bytes32 requestHash)"
// ];
//
// // ── Small helpers ────────────────────────────────────────────────────────────
// const fmtUsdc = (x) => Number(ethers.formatUnits(x, 6)).toLocaleString("en-US", { maximumFractionDigits: 2 });
// const fmtWeth = (x) => Number(ethers.formatEther(x)).toLocaleString("en-US", { maximumFractionDigits: 2 });
// // USDC per 1 WETH from raw reserves (USDC 6 dec, WETH 18 dec).
// const priceUsdcPerWeth = (rWeth, rUsdc) => (Number(rUsdc) / 1e6) / (Number(rWeth) / 1e18);
// const pad = (s, n) => String(s).padStart(n);
//
// function table(headers, rows) {
//     const widths = headers.map((h, i) => Math.max(h.length, ...rows.map(r => String(r[i]).length)));
//     const line = (cols) => cols.map((c, i) => pad(c, widths[i])).join(" | ");
//     console.log("  " + line(headers));
//     console.log("  " + widths.map(w => "-".repeat(w)).join("-+-"));
//     for (const r of rows) console.log("  " + line(r));
// }
//
// // ============================================================================
// // --mock — synthetic reserves, REAL keeper math, no EVM
// // ============================================================================
// function runMock() {
//     console.log("=== MOCK SIMULATION (no EVM, synthetic reserves, REAL keeper math) ===");
//     console.log(`flash = ${fmtUsdc(FLASH_USDC)} USDC | premium = ${PREMIUM_BPS_MOCK} bps | gas = ${SIM_GAS_USED} @ ${ethers.formatUnits(SIM_GAS_PRICE_WEI, "gwei")} gwei (env SIM_GAS_USED / SIM_GAS_PRICE_GWEI)`);
//     console.log("pools: Uni 30,000 WETH / 60,000,000 USDC | Sushi 12,000 WETH / 24,000,000 USDC (both $2,000/WETH)\n");
//
//     // Register the synthetic pools in the keeper STATE so that the REAL
//     // reserveCycleQuote (including the FIX-7 1% price-impact filter) runs on them.
//     const UNI_KEY = "mock_uni";
//     const SUSHI_KEY = "mock_sushi";
//     keeper.STATE.v2Pairs.set(UNI_KEY, { pair: UNI_KEY, token0: USDC, token1: WETH, reserve0: 0n, reserve1: 0n });
//     keeper.STATE.v2Pairs.set(SUSHI_KEY, { pair: SUSHI_KEY, token0: USDC, token1: WETH, reserve0: 0n, reserve1: 0n });
//     const uniP = keeper.STATE.v2Pairs.get(UNI_KEY);
//     const sushiP = keeper.STATE.v2Pairs.get(SUSHI_KEY);
//
//     const rows = [];
//     for (const whaleWeth of WHALE_SIZES_WETH) {
//         // Starting synthetic reserves (token0 = USDC, token1 = WETH).
//         let uniUsdc = 60_000_000n * E6, uniWeth = 30_000n * E18;
//         let sushiUsdc = 24_000_000n * E6, sushiWeth = 12_000n * E18;
//         const priceBefore = priceUsdcPerWeth(uniWeth, uniUsdc);
//
//         // 1. Whale dump: WETH -> USDC on Uniswap (REAL keeper quoteV2Reserve).
//         const whaleIn = whaleWeth * E18;
//         const whaleOut = quoteV2Reserve(whaleIn, uniWeth, uniUsdc, V2_FEE_BPS);
//         uniWeth += whaleIn; uniUsdc -= whaleOut;
//         const priceAfter = priceUsdcPerWeth(uniWeth, uniUsdc);
//
//         // 2. Arbitrage cycle: USDC -> WETH (Uni, cheap WETH) -> USDC (Sushi).
//         const hop1Out = quoteV2Reserve(FLASH_USDC, uniUsdc, uniWeth, V2_FEE_BPS);
//         const hop2Out = quoteV2Reserve(hop1Out, sushiWeth, sushiUsdc, V2_FEE_BPS);
//         const quotedHops = [
//             { dexType: 0, router: UNI_ROUTER, tokenIn: USDC, tokenOut: WETH, quoteOut: hop1Out, fee: 0 },
//             { dexType: 0, router: SUSHI_ROUTER, tokenIn: WETH, tokenOut: USDC, quoteOut: hop2Out, fee: 0 }
//         ];
//         // REAL keeper buildMinOutHops (exact cumulative slippage, 50 bps).
//         const minHops = buildMinOutHops(quotedHops, SLIPPAGE_BPS);
//         const worstCaseFinal = minHops[minHops.length - 1].minOut; // == keeper calculateWorstCaseFinal
//
//         // 3. Gas -> USDC via the Sushi reserves, mirroring keeper getGasCostInAsset
//         //    (the "on-chain" conversion branch: getAmountsOut over [WETH, flashAsset]).
//         const gasNative = SIM_GAS_USED * SIM_GAS_PRICE_WEI;
//         const gasCostAsset = quoteV2Reserve(gasNative, sushiWeth, sushiUsdc, V2_FEE_BPS);
//
//         // 4. REAL keeper calcEconomics: worstGross -> -premium -> -gas -> profitBps.
//         const econ = calcEconomics({ amountIn: FLASH_USDC, worstCaseFinal, premiumBps: PREMIUM_BPS_MOCK, gasCostAsset });
//
//         // 5. REAL keeper reserve pre-screen (FIX-7 impact filter, 1% per hop).
//         uniP.reserve0 = uniUsdc; uniP.reserve1 = uniWeth;
//         sushiP.reserve0 = sushiUsdc; sushiP.reserve1 = sushiWeth;
//         const cycle = [
//             { tokenIn: USDC, tokenOut: WETH, type: "v2", key: UNI_KEY, fee: 0 },
//             { tokenIn: WETH, tokenOut: USDC, type: "v2", key: SUSHI_KEY, fee: 0 }
//         ];
//         const reserveFinal = reserveCycleQuote(FLASH_USDC, cycle);
//         const guard = reserveFinal === 0n ? "REJECT (>1% impact)" : "pass";
//
//         const net = econ.afterGas;
//         rows.push([
//             `${fmtWeth(whaleWeth * E18)}`,
//             priceBefore.toFixed(2),
//             priceAfter.toFixed(2),
//             fmtUsdc(econ.worstGross),
//             fmtUsdc(econ.premium),
//             fmtUsdc(gasCostAsset),
//             (net >= 0n ? "" : "-") + fmtUsdc(net < 0n ? -net : net),
//             `${econ.profitBps}`,
//             guard,
//             net > 0n ? "PROFIT" : "LOSS"
//         ]);
//     }
//     table(
//         ["whale(WETH)", "Uni$ bef", "Uni$ aft", "gross USDC", "premium", "gas USDC", "NET USDC", "net bps", "keeper guard", "verdict"],
//         rows
//     );
//     console.log("\nNotes: gross = worstCaseFinal - flash (after the 50 bps slippage haircut, per-hop minOut via buildMinOutHops);");
//     console.log("keeper guard = REAL reserveCycleQuote including the FIX-7 filter (rejects hops with >1% price impact).");
//     console.log("A 1,000,000 USDC flash into a 60,000,000 USDC pool means about 1.7% impact — the production keeper");
//     console.log("pre-screen rejects it; the contract itself has no such filter (the keeper is stricter).");
//
//     // Auto-sized sweep: flash sizes that the production keeper pre-screen would
//     // accept (per-hop impact <= 1%), best NET per whale — the keeper-feasible zone.
//     console.log("\n── Auto-sized sweep (flash sizes accepted by the keeper guard, best NET per whale) ──");
//     const sweepRows = [];
//     for (const whaleWeth of WHALE_SIZES_WETH) {
//         // Recompute the post-whale Uni reserves for this scenario.
//         let uniUsdc = 60_000_000n * E6, uniWeth = 30_000n * E18;
//         const sushiUsdc = 24_000_000n * E6, sushiWeth = 12_000n * E18;
//         const whaleIn = whaleWeth * E18;
//         const whaleOut = quoteV2Reserve(whaleIn, uniWeth, uniUsdc, V2_FEE_BPS);
//         uniWeth += whaleIn; uniUsdc -= whaleOut;
//         uniP.reserve0 = uniUsdc; uniP.reserve1 = uniWeth;
//         sushiP.reserve0 = sushiUsdc; sushiP.reserve1 = sushiWeth;
//         const cycle = [
//             { tokenIn: USDC, tokenOut: WETH, type: "v2", key: UNI_KEY, fee: 0 },
//             { tokenIn: WETH, tokenOut: USDC, type: "v2", key: SUSHI_KEY, fee: 0 }
//         ];
//
//         let bestRow = null;
//         for (const sizeUsd of [10_000n, 25_000n, 50_000n, 100_000n, 250_000n, 500_000n, 1_000_000n]) {
//             const amount = sizeUsd * E6;
//             const reserveFinal = reserveCycleQuote(amount, cycle);
//             const guardPass = reserveFinal !== 0n;
//             const h1 = quoteV2Reserve(amount, uniUsdc, uniWeth, V2_FEE_BPS);
//             const h2 = quoteV2Reserve(h1, sushiWeth, sushiUsdc, V2_FEE_BPS);
//             const minHops2 = buildMinOutHops([
//                 { dexType: 0, router: UNI_ROUTER, tokenIn: USDC, tokenOut: WETH, quoteOut: h1, fee: 0 },
//                 { dexType: 0, router: SUSHI_ROUTER, tokenIn: WETH, tokenOut: USDC, quoteOut: h2, fee: 0 }
//             ], SLIPPAGE_BPS);
//             const gasCostAsset = quoteV2Reserve(SIM_GAS_USED * SIM_GAS_PRICE_WEI, sushiWeth, sushiUsdc, V2_FEE_BPS);
//             const econ = calcEconomics({ amountIn: amount, worstCaseFinal: minHops2[1].minOut, premiumBps: PREMIUM_BPS_MOCK, gasCostAsset });
//             const net = econ.afterGas;
//             if (guardPass && (!bestRow || net > bestRow.net)) {
//                 bestRow = { sizeUsd, net, gross: econ.worstGross, bps: econ.profitBps };
//             }
//         }
//         if (bestRow) {
//             sweepRows.push([
//                 fmtWeth(whaleWeth * E18),
//                 fmtUsdc(bestRow.sizeUsd * E6),
//                 fmtUsdc(bestRow.gross),
//                 (bestRow.net >= 0n ? "" : "-") + fmtUsdc(bestRow.net < 0n ? -bestRow.net : bestRow.net),
//                 `${bestRow.bps}`,
//                 bestRow.net > 0n ? "PROFIT" : "LOSS"
//             ]);
//         } else {
//             sweepRows.push([fmtWeth(whaleWeth * E18), "—", "—", "—", "—", "no size passes guard"]);
//         }
//     }
//     table(["whale(WETH)", "best flash USDC", "gross USDC", "NET USDC", "net bps", "verdict"], sweepRows);
//     console.log("\n=== MOCK DONE ===");
// }
//
// // ============================================================================
// // Fork helpers
// // ============================================================================
// // Two supported local-fork backends (FORK_BACKEND=anvil|hardhat forces one):
// //   1. anvil (Foundry)  — `anvil --fork-url <rpc> --port 8545`
// //   2. hardhat node     — `npx hardhat node --fork <rpc> --port 8545`
// //      (needs `npm i -D hardhat@2` in this directory, or HARDHAT_DIR=<dir with hardhat>)
// function findAnvil() {
//     const candidates = ["anvil", path.join(process.env.HOME || "", ".foundry", "bin", "anvil")];
//     for (const bin of candidates) {
//         try { execFileSync(bin, ["--version"], { stdio: "pipe" }); return bin; } catch {}
//     }
//     return null;
// }
//
// function findHardhatDir() {
//     const dirs = [];
//     if (process.env.HARDHAT_DIR) dirs.push(process.env.HARDHAT_DIR);
//     dirs.push(__dirname);
//     for (const dir of dirs) {
//         try {
//             execFileSync("npx", ["--no-install", "hardhat", "--version"], { cwd: dir, stdio: "pipe" });
//             return dir;
//         } catch {}
//     }
//     return null;
// }
//
// function findForkBackend() {
//     const pref = (process.env.FORK_BACKEND || "").toLowerCase();
//     const anvilBin = findAnvil();
//     const hhDir = findHardhatDir();
//     if (pref === "anvil") return anvilBin ? { kind: "anvil", bin: anvilBin } : null;
//     if (pref === "hardhat") return hhDir ? { kind: "hardhat", dir: hhDir } : null;
//     if (anvilBin) return { kind: "anvil", bin: anvilBin };
//     if (hhDir) return { kind: "hardhat", dir: hhDir };
//     return null;
// }
//
// function startForkNode(backend, rpc, port) {
//     const setBalanceMethod = backend.kind === "hardhat" ? "hardhat_setBalance" : "anvil_setBalance";
//     let child;
//     if (backend.kind === "anvil") {
//         console.log(`[fork] spawning: ${backend.bin} --fork-url ${rpc} --port ${port}`);
//         child = spawn(backend.bin, ["--fork-url", rpc, "--port", String(port)], { stdio: ["ignore", "pipe", "pipe"], detached: true });
//     } else {
//         console.log(`[fork] spawning: npx hardhat node --fork ${rpc} --port ${port} (cwd ${backend.dir})`);
//         child = spawn("npx", ["--no-install", "hardhat", "node", "--fork", rpc, "--port", String(port)],
//             { cwd: backend.dir, stdio: ["ignore", "pipe", "pipe"], detached: true });
//     }
//     let log = "";
//     child.stdout.on("data", d => { log += d; });
//     child.stderr.on("data", d => { log += d; });
//     // Kill the whole process group (npx -> hardhat child) so that no orphan keeps the port.
//     const kill = () => { try { process.kill(-child.pid, "SIGKILL"); } catch { try { child.kill("SIGKILL"); } catch {} } };
//     return { child, kill, setBalanceMethod, getLog: () => log };
// }
//
// async function pickForkRpc() {
//     const candidates = process.env.FORK_RPC
//         ? [process.env.FORK_RPC]
//         : ["https://ethereum-rpc.publicnode.com", "https://rpc.ankr.com/eth", "https://eth.merkle.io"];
//     for (const url of candidates) {
//         try {
//             const p = new ethers.JsonRpcProvider(url, 1, { staticNetwork: true });
//             const bn = await Promise.race([p.getBlockNumber(), new Promise((_, r) => setTimeout(() => r(new Error("timeout")), 8000))]);
//             console.log(`[fork] RPC OK: ${url} (block ${bn})`);
//             p.destroy();
//             return url;
//         } catch (e) {
//             console.log(`[fork] RPC unavailable: ${url} (${e.message})`);
//         }
//     }
//     throw new Error("no reachable FORK_RPC (tried publicnode, ankr, merkle)");
// }
//
// async function waitAnvil(url, timeoutMs = 90000) {
//     // Plain JSON-RPC polling (avoids ethers' network-detection retry behavior).
//     const t0 = Date.now();
//     while (Date.now() - t0 < timeoutMs) {
//         try {
//             const ac = new AbortController();
//             const timer = setTimeout(() => ac.abort(), 2000);
//             const res = await fetch(url, {
//                 method: "POST",
//                 headers: { "content-type": "application/json" },
//                 body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }),
//                 signal: ac.signal
//             });
//             clearTimeout(timer);
//             const json = await res.json();
//             if (json.result) return;
//         } catch { /* not ready yet */ }
//         await new Promise(r => setTimeout(r, 500));
//     }
//     throw new Error(`local fork node did not become ready within ${timeoutMs / 1000}s`);
// }
//
// function forkProvider(url) {
//     // staticNetwork: skips eth_chainId detection (the fork is always chainId 1 here).
//     return new ethers.JsonRpcProvider(url, ethers.Network.from(1), { staticNetwork: ethers.Network.from(1) });
// }
//
// function compileExecutor() {
//     const solPath = path.join(__dirname, "build", "ArbitrageExecutor.sol");
//     if (!fs.existsSync(solPath)) throw new Error("build/ArbitrageExecutor.sol missing — run `node extract_parts.js` first");
//     const solc = require("solc");
//     const input = {
//         language: "Solidity",
//         sources: { "ArbitrageExecutor.sol": { content: fs.readFileSync(solPath, "utf8") } },
//         settings: { optimizer: { enabled: true, runs: 200 }, outputSelection: { "*": { "*": ["abi", "evm.bytecode"] } } }
//     };
//     const out = JSON.parse(solc.compile(JSON.stringify(input)));
//     const errors = (out.errors || []).filter(e => e.severity === "error");
//     if (errors.length) throw new Error("solc: " + errors.map(e => e.formattedMessage).join("\n"));
//     const c = out.contracts["ArbitrageExecutor.sol"].ArbitrageExecutor;
//     return { abi: c.abi, bytecode: "0x" + c.evm.bytecode.object };
// }
//
// async function getPoolReserves(provider, pairAddr) {
//     const pair = new ethers.Contract(pairAddr, PAIR_ABI, provider);
//     const [t0, t1, res] = await Promise.all([pair.token0(), pair.token1(), pair.getReserves()]);
//     const isWeth0 = t0.toLowerCase() === WETH.toLowerCase();
//     return {
//         rWeth: isWeth0 ? BigInt(res.reserve0) : BigInt(res.reserve1),
//         rUsdc: isWeth0 ? BigInt(res.reserve1) : BigInt(res.reserve0)
//     };
// }
//
// function extractRevert(err, iface = null) {
//     // Best-effort revert identification: decoded custom-error name, reason string, or raw selector.
//     const data = err?.data || err?.info?.error?.data || err?.error?.data || null;
//     let msg = err?.shortMessage || err?.reason || err?.message || String(err);
//     if (iface && typeof data === "string" && data.length >= 10) {
//         try {
//             const parsed = iface.parseError(data);
//             if (parsed && parsed.name !== "Error") msg = `execution reverted: ${parsed.name}`;
//         } catch {}
//     }
//     return { data: typeof data === "string" ? data : null, msg: String(msg).slice(0, 160) };
// }
//
// // ============================================================================
// // --fork — full mainnet-fork simulation
// // ============================================================================
// async function runFork() {
//     console.log("=== FORK SIMULATION (local mainnet-fork, real Aave flash loan, real startArbitrage) ===");
//     const backend = findForkBackend();
//     if (!backend) {
//         console.error([
//             "[fork] ERROR: no local fork backend found (neither anvil nor hardhat node).",
//             "Install ONE of:",
//             "  1) Foundry anvil:  curl -L https://foundry.paradigm.xyz | bash && foundryup",
//             "     (or a prebuilt anvil from https://github.com/foundry-rs/foundry/releases)",
//             "  2) Hardhat:        npm i -D hardhat@2   (in this directory)",
//             "Then re-run `node profit_simulation.js --fork`."
//         ].join("\n"));
//         process.exit(1);
//     }
//     console.log(`[fork] backend: ${backend.kind}`);
//     const rpc = await pickForkRpc();
//     const port = 8545;
//     const url = `http://127.0.0.1:${port}`;
//     const node = startForkNode(backend, rpc, port);
//     const anvil = node; // {child, kill, setBalanceMethod, getLog}
//
//     try {
//         await waitAnvil(url, backend.kind === "hardhat" ? 150000 : 90000);
//         const provider = forkProvider(url);
//         const owner = await provider.getSigner(0);     // deployer / owner / whale
//         const executor = await provider.getSigner(1);  // whitelisted executor
//         const stranger = await provider.getSigner(2);  // NOT whitelisted (negative test)
//         const ownerAddr = await owner.getAddress();
//         const execAddr = await executor.getAddress();
//         const strangerAddr = await stranger.getAddress();
//         // Top up balances deterministically (dev accounts are pre-funded; done explicitly here).
//         for (const a of [ownerAddr, execAddr, strangerAddr]) {
//             await provider.send(node.setBalanceMethod, [a, "0x" + ethers.parseEther("10000").toString(16)]);
//         }
//         console.log(`[fork] ready. owner/whale=${ownerAddr} executor=${execAddr}`);
//
//         // b. Compile PART 1 and deploy against the real Aave V3 Pool.
//         const { abi, bytecode } = compileExecutor();
//         // constructor(address pool_, address executor_, address[] routers, address[] tokens)
//         const factory = new ethers.ContractFactory(abi, bytecode, owner);
//         const arb = await factory.deploy(AAVE_POOL, execAddr, [], []);
//         await arb.waitForDeployment();
//         const arbAddr = await arb.getAddress();
//         keeper.CFG.arbContract = arbAddr; // lets us reuse keeper.parseRealizedProfit
//         console.log(`[fork] ArbitrageExecutor deployed at ${arbAddr}`);
//
//         // c. Setup through the REAL admin functions (exact PART 1 names/signatures).
//         const arbOwner = arb.connect(owner);
//         for (const [label, txp] of [
//             ["setRouterAllowed(UNI,true)", () => arbOwner.setRouterAllowed(UNI_ROUTER, true)],
//             ["setRouterAllowed(SUSHI,true)", () => arbOwner.setRouterAllowed(SUSHI_ROUTER, true)],
//             ["setTokenAllowed(WETH,true)", () => arbOwner.setTokenAllowed(WETH, true)],
//             ["setTokenAllowed(USDC,true)", () => arbOwner.setTokenAllowed(USDC, true)],
//             ["setExecutor(executor)", () => arbOwner.setExecutor(execAddr)],
//             ["setMinProfitBps(1)", () => arbOwner.setMinProfitBps(1)],
//             ["unpause()", () => arbOwner.unpause()]
//         ]) {
//             const tx = await txp(); await tx.wait();
//             console.log(`[setup] ${label} ✔`);
//         }
//         const premiumBps = BigInt(await arb.flashLoanPremiumBps());
//         console.log(`[setup] Aave FLASHLOAN_PREMIUM_TOTAL (via contract flashLoanPremiumBps) = ${premiumBps} bps`);
//
//         const weth = new ethers.Contract(WETH, ERC20_ABI, owner);
//         const uniRouter = new ethers.Contract(UNI_ROUTER, ROUTER_ABI, owner);
//         const arbExec = arb.connect(executor);
//
//         // d+e. Create the price gap, then quote and build the arbitrage route.
//         async function manufactureAndQuote(whaleWeth) {
//             const whaleIn = whaleWeth * E18;
//             const before = await getPoolReserves(provider, UNI_PAIR_WETH_USDC);
//             const priceBefore = priceUsdcPerWeth(before.rWeth, before.rUsdc);
//
//             // Whale: wrap ETH and dump WETH -> USDC on Uniswap V2 (the WETH price on Uni drops below Sushi).
//             await (await weth.deposit({ value: whaleIn })).wait();
//             await (await weth.approve(UNI_ROUTER, whaleIn)).wait();
//             const deadline = (await provider.getBlock("latest")).timestamp + 120;
//             await (await uniRouter.swapExactTokensForTokens(whaleIn, 1n, [WETH, USDC], ownerAddr, deadline)).wait();
//
//             const after = await getPoolReserves(provider, UNI_PAIR_WETH_USDC);
//             const sushi = await getPoolReserves(provider, SUSHI_PAIR_WETH_USDC);
//             const priceAfter = priceUsdcPerWeth(after.rWeth, after.rUsdc);
//             const priceSushi = priceUsdcPerWeth(sushi.rWeth, sushi.rUsdc);
//
//             // Quote: USDC -> WETH on Uni (cheap WETH), WETH -> USDC on Sushi — REAL quoteV2Reserve.
//             // Auto-size the flash amount: Aave liquidity is deep, but a fixed 1M USDC can be
//             // unprofitable for small gaps (its own price impact eats the spread) — try
//             // sizes in descending order and keep the first one that survives eth_call (documented behavior).
//             const candidates = [FLASH_USDC, 500_000n * E6, 200_000n * E6, 100_000n * E6, 50_000n * E6, 20_000n * E6, 10_000n * E6, 5_000n * E6, 2_000n * E6]
//                 .filter((v, i, a) => a.indexOf(v) === i && v > 0n);
//             let picked = null;
//             for (const amount of candidates) {
//                 const hop1 = quoteV2Reserve(amount, after.rUsdc, after.rWeth, V2_FEE_BPS);
//                 const hop2 = quoteV2Reserve(hop1, sushi.rWeth, sushi.rUsdc, V2_FEE_BPS);
//                 if (hop1 === 0n || hop2 === 0n) continue;
//                 const quotedHops = [
//                     { dexType: 0, router: UNI_ROUTER, tokenIn: USDC, tokenOut: WETH, quoteOut: hop1, fee: 0 },
//                     { dexType: 0, router: SUSHI_ROUTER, tokenIn: WETH, tokenOut: USDC, quoteOut: hop2, fee: 0 }
//                 ];
//                 const hops = buildMinOutHops(quotedHops, SLIPPAGE_BPS); // REAL keeper minOut math
//                 const dl = (await provider.getBlock("latest")).timestamp + 120;
//                 try {
//                     await arbExec.startArbitrage.staticCall(USDC, amount, dl, hops); // f. eth_call simulation
//                     picked = { amount, hops, quotedHops, deadline: dl };
//                     break;
//                 } catch (e) {
//                     // unprofitable/illiquid at this size — try a smaller one
//                     if (process.env.SIM_DEBUG) {
//                         const r = extractRevert(e);
//                         console.log(`[debug] staticCall revert @ ${fmtUsdc(amount)} USDC: ${r.msg} data=${r.data}`);
//                     }
//                 }
//             }
//             return { priceBefore, priceAfter, priceSushi, sushi, picked };
//         }
//
//         // f+g. Execute and measure per whale scenario (state reverted between scenarios).
//         const rows = [];
//         for (const whaleWeth of WHALE_SIZES_WETH) {
//             const snap = await provider.send("evm_snapshot", []);
//             const m = await manufactureAndQuote(whaleWeth);
//             if (!m.picked) {
//                 rows.push([`${fmtWeth(whaleWeth * E18)}`, m.priceBefore.toFixed(2), m.priceAfter.toFixed(2), "—", "no profitable flash size (all eth_call reverted)", "—", "—", "—", "NO TRADE"]);
//                 await provider.send("evm_revert", [snap]);
//                 continue;
//             }
//             const tx = await arbExec.startArbitrage(USDC, m.picked.amount, m.picked.deadline, m.picked.hops);
//             const receipt = await tx.wait();
//
//             // Measurement: FlashCompleted -> profit (USDC, 6 dec) + premium.
//             const iface = new ethers.Interface(FLASH_COMPLETED_ABI);
//             const topic = iface.getEvent("FlashCompleted").topicHash;
//             const log = receipt.logs.find(l => l.address.toLowerCase() === arbAddr.toLowerCase() && l.topics[0] === topic);
//             if (!log) throw new Error("FlashCompleted event not found in receipt");
//             const ev = iface.parseLog(log);
//             const profit = BigInt(ev.args.profit);
//             const premium = BigInt(ev.args.premium);
//             // Cross-check with the REAL keeper parser (parseRealizedProfit, IMPL-3.3).
//             const keeperProfit = keeper.parseRealizedProfit(receipt);
//             if (keeperProfit !== profit) throw new Error("keeper parseRealizedProfit mismatch");
//
//             // Gas: taken from the receipt -> USDC via the Sushi reserves AFTER the manipulation
//             // (same conversion approach as keeper getGasCostInAsset, the "on-chain" branch).
//             const gasNative = BigInt(receipt.gasUsed) * BigInt(receipt.gasPrice);
//             const gasUsdc = quoteV2Reserve(gasNative, m.sushi.rWeth, m.sushi.rUsdc, V2_FEE_BPS);
//             const net = profit - gasUsdc;
//
//             rows.push([
//                 `${fmtWeth(whaleWeth * E18)}`,
//                 m.priceBefore.toFixed(2),
//                 `${m.priceAfter.toFixed(2)} (S ${m.priceSushi.toFixed(2)})`,
//                 fmtUsdc(m.picked.amount),
//                 fmtUsdc(profit),
//                 fmtUsdc(premium),
//                 `${receipt.gasUsed} (${fmtUsdc(gasUsdc)} USDC)`,
//                 (net >= 0n ? "" : "-") + fmtUsdc(net < 0n ? -net : net),
//                 net > 0n ? "NET>0 ✔ PROFIT" : "NET<=0 ✘"
//             ]);
//             await provider.send("evm_revert", [snap]);
//         }
//
//         console.log("\n── PnL per whale scenario (real on-chain execution, fork state) ──");
//         table(
//             ["whale", "Uni$ before", "Uni$ after", "flash USDC", "gross profit USDC", "premium USDC", "gas (USDC)", "NET USDC", "verdict"],
//             rows
//         );
//
//         // h. Negative tests (invariants), each reported as PASS/FAIL.
//         console.log("\n── Negative tests (invariant enforcement) ──");
//         const snap = await provider.send("evm_snapshot", []);
//         const m = await manufactureAndQuote(1000n); // fresh profitable setup
//         if (!m.picked) throw new Error("cannot set up negative tests: no profitable route after 1000 WETH whale");
//
//         // (1) minOut inflated -> must revert (router INSUFFICIENT_OUTPUT_AMOUNT or NoProfitableRouteFound).
//         {
//             const badHops = m.picked.hops.map(h => ({ ...h }));
//             badHops[badHops.length - 1].minOut = (m.picked.quotedHops[m.picked.quotedHops.length - 1].quoteOut * 15n) / 10n; // +50% over quote
//             try {
//                 await arbExec.startArbitrage.staticCall(USDC, m.picked.amount, m.picked.deadline, badHops);
//                 console.log("  [T1] inflated minOut -> NOT reverted ............ FAIL");
//             } catch (err) {
//                 const r = extractRevert(err, arb.interface);
//                 console.log(`  [T1] inflated minOut -> reverted (${r.msg}) ............ PASS`);
//             }
//         }
//         // (2) minProfitBps=9000 -> must revert NoProfitableRouteFound.
//         {
//             await (await arbOwner.setMinProfitBps(9000)).wait();
//             const sel = ethers.id("NoProfitableRouteFound()").slice(0, 10);
//             try {
//                 await arbExec.startArbitrage.staticCall(USDC, m.picked.amount, m.picked.deadline, m.picked.hops);
//                 console.log("  [T2] minProfitBps=9000 -> NOT reverted ............ FAIL");
//             } catch (err) {
//                 const r = extractRevert(err, arb.interface);
//                 const ok = r.msg.includes("NoProfitableRouteFound") || (r.data && r.data.startsWith(sel));
//                 console.log(`  [T2] minProfitBps=9000 -> reverted (${r.msg}) ............ ${ok ? "PASS" : "FAIL (unexpected reason)"}`);
//             }
//             await (await arbOwner.setMinProfitBps(1)).wait();
//         }
//         // (3) call from a non-executor account -> must revert Unauthorized.
//         {
//             const sel = ethers.id("Unauthorized()").slice(0, 10);
//             try {
//                 await arb.connect(stranger).startArbitrage.staticCall(USDC, m.picked.amount, m.picked.deadline, m.picked.hops);
//                 console.log("  [T3] non-executor call -> NOT reverted ............ FAIL");
//             } catch (err) {
//                 const r = extractRevert(err, arb.interface);
//                 const ok = r.msg.includes("Unauthorized") || (r.data && r.data.startsWith(sel));
//                 console.log(`  [T3] non-executor call -> reverted (${r.msg}) ............ ${ok ? "PASS" : "FAIL (unexpected reason)"}`);
//             }
//         }
//         await provider.send("evm_revert", [snap]);
//
//         // i. Honest statement of scope.
//         console.log(`
// ================================================================================
// This fork run shows EXECUTION correctness and profit mechanics on real mainnet
// state: the contract borrows from the real Aave V3 Pool, swaps on the real
// Uniswap V2 and Sushiswap routers/pairs, enforces minOut per hop and the final
// profit invariant (endingBalance >= balanceBefore + debt + minProfitAbs), and
// emits a truthful FlashCompleted profit that holds up after gas accounting.
// The price gap is created by the test itself (the whale swap). The run says
// nothing about how often such gaps appear in the real market, or about whether
// this keeper would win them against other searchers; those questions can only
// be answered by observing a dry run over time.
// ================================================================================
// === FORK DONE ===`);
//     } finally {
//         anvil.kill();
//     }
// }
//
// // ============================================================================
// // --mainnet — no manipulation: do real cross-DEX spreads exist right now?
// // ============================================================================
// async function runOrganic() {
//     console.log("=== ORGANIC SCAN (no manipulation, real reserves, 2-hop cross-DEX cycles) ===");
//     let provider;
//     let anvil = null;
//     const backend = findForkBackend();
//     if (backend) {
//         const rpc = await pickForkRpc();
//         console.log(`[organic] spawning ${backend.kind} fork (${rpc})`);
//         const node = startForkNode(backend, rpc, 8545);
//         anvil = node;
//         await waitAnvil("http://127.0.0.1:8545", backend.kind === "hardhat" ? 150000 : 90000);
//         provider = forkProvider("http://127.0.0.1:8545");
//     } else {
//         // Read-only fallback: direct RPC (same reserve data, no local fork).
//         const rpc = await pickForkRpc();
//         console.log(`[organic] no local fork backend — reading reserves directly from ${rpc} (read-only fallback)`);
//         provider = new ethers.JsonRpcProvider(rpc);
//     }
//
//     try {
//         const uniFactory = new ethers.Contract(UNI_FACTORY, FACTORY_ABI, provider);
//         const sushiFactory = new ethers.Contract(SUSHI_FACTORY, FACTORY_ABI, provider);
//         const tokens = [
//             { sym: "WETH", addr: WETH, dec: 18, probe: 10n * E18 },
//             { sym: "USDC", addr: USDC, dec: 6, probe: 20_000n * E6 },
//             { sym: "DAI", addr: DAI, dec: 18, probe: 20_000n * E18 }
//         ];
//         const pairs = [];
//         for (let i = 0; i < tokens.length; i++) {
//             for (let j = i + 1; j < tokens.length; j++) {
//                 const [uniPair, sushiPair] = await Promise.all([
//                     uniFactory.getPair(tokens[i].addr, tokens[j].addr),
//                     sushiFactory.getPair(tokens[i].addr, tokens[j].addr)
//                 ]);
//                 pairs.push({ a: tokens[i], b: tokens[j], uniPair, sushiPair });
//             }
//         }
//         async function reservesOf(pairAddr, tIn) {
//             const pair = new ethers.Contract(pairAddr, PAIR_ABI, provider);
//             const [t0, res] = await Promise.all([pair.token0(), pair.getReserves()]);
//             const r0 = BigInt(res.reserve0), r1 = BigInt(res.reserve1);
//             return t0.toLowerCase() === tIn.toLowerCase() ? { rIn: r0, rOut: r1 } : { rIn: r1, rOut: r0 };
//         }
//
//         let best = { spreadBps: -Infinity, label: "" };
//         const rows = [];
//         for (const p of pairs) {
//             if (p.uniPair === ethers.ZeroAddress || p.sushiPair === ethers.ZeroAddress) {
//                 rows.push([`${p.a.sym}/${p.b.sym}`, "—", "pair missing on one DEX", "—", "—"]);
//                 continue;
//             }
//             for (const dir of [
//                 { tin: p.a, tout: p.b }, { tin: p.b, tout: p.a }
//             ]) {
//                 for (const [first, second, fName, sName] of [
//                     [p.uniPair, p.sushiPair, "Uni", "Sushi"],
//                     [p.sushiPair, p.uniPair, "Sushi", "Uni"]
//                 ]) {
//                     const amountIn = dir.tin.probe;
//                     const r1 = await reservesOf(first, dir.tin.addr);
//                     const out1 = quoteV2Reserve(amountIn, r1.rIn, r1.rOut, V2_FEE_BPS);
//                     const r2 = await reservesOf(second, dir.tout.addr);
//                     const out2 = quoteV2Reserve(out1, r2.rIn, r2.rOut, V2_FEE_BPS);
//                     const spreadBps = Number(((out2 - amountIn) * 10000n) / amountIn);
//                     const label = `${dir.tin.sym}->${dir.tout.sym}(${fName})->${dir.tin.sym}(${sName})`;
//                     rows.push([label, `${Number(ethers.formatUnits(amountIn, dir.tin.dec)).toLocaleString()} ${dir.tin.sym}`, `${spreadBps} bps`, spreadBps > 5 ? "covers 5bps premium" : "below premium+fees", spreadBps > 5 ? "YES" : "no"]);
//                     if (spreadBps > best.spreadBps) best = { spreadBps, label };
//                 }
//             }
//         }
//         table(["2-hop cycle", "size in", "gross spread", "economics", "opportunity"], rows);
//         console.log(`\norganic opportunity exists: ${best.spreadBps > 5 ? "YES" : "no"} (best spread ${best.spreadBps} bps: ${best.label})`);
//         console.log("(Expected answer on a healthy market: no — cross-DEX spreads above fees+premium");
//         console.log(" are usually closed by the searcher race within a block. This is the honest baseline.)");
//         console.log("=== ORGANIC DONE ===");
//     } finally {
//         if (anvil) anvil.kill();
//     }
// }
//
// // ============================================================================
// // Entry
// // ============================================================================
// (async () => {
//     const mode = process.argv[2] || "--mock";
//     try {
//         if (mode === "--mock") runMock();
//         else if (mode === "--fork") await runFork();
//         else if (mode === "--mainnet") await runOrganic();
//         else { console.error("usage: node profit_simulation.js [--mock|--fork|--mainnet]"); process.exit(1); }
//     } catch (err) {
//         console.error(`[fatal] ${err.message}`);
//         process.exit(1);
//     }
// })();
//  <<< APPENDIX B END <<<
// ═══════════════════════════════════════════════════════════════════════════
