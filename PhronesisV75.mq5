//+------------------------------------------------------------------+
//| PhronesisV75.mq5  (Pass-3 -- small-account survival mode)         |
//| Long + Short mean-reversion EA for Deriv's "Volatility 75 Index" |
//|                                                                  |
//| ITERATIONS:                                                       |
//|   Pass-1: Long-only DIP_BUY model (original).                    |
//|   Pass-2: REGIME_REVERT_BOTH (long+short), trail7 filter,        |
//|           MFE-trail exit, auto-scale lot, pyramid, DD breaker.   |
//|           Validated: 73% WR, 1.78 PF on 2-yr backtest, but $78   |
//|           average loss too large for sub-$1000 accounts.         |
//|   Pass-3: TIGHT-STOP redesign (current). SL ~4 ATR (~-4%) and    |
//|           7-day max hold. Reduces per-trade $ loss 5-6x, makes   |
//|           strategy viable on $200+ accounts. Trade-off: smaller  |
//|           per-trade winners, modestly lower win rate.            |
//|                                                                  |
//| Empirical facts from the full ~17M-row tick CSV:                 |
//|                                                                  |
//|  1. Annualized vol ~75% (matches Deriv's claim).                 |
//|                                                                  |
//|  2. Full-sample drift is NEGATIVE (total return ~-69.9%).        |
//|     Unconditional long carry has NO edge on this dataset, so     |
//|     the "always-long" / dip / periodic / momentum models are     |
//|     retained for testing only.                                   |
//|                                                                  |
//|  3. Returns are close to i.i.d. Gaussian (Hurst ~0.5, Ljung-Box  |
//|     not significant). Classical TA does not help.                |
//|                                                                  |
//|  4. Mean reversion is the edge: when the trailing 30-day return  |
//|     <= -20%, forward N-day returns are POSITIVE on average.      |
//|     When the trailing 30-day return >= +5%, longs have NEGATIVE  |
//|     forward expectancy. This is the REGIME_REVERT model.         |
//|                                                                  |
//|     Per-trade expectancy by oversold threshold (CSV, ~13 mo):    |
//|        trail<=-20%, fwd 30d: mean +3.3%, win 58% (n=97)          |
//|        trail<=-25%, fwd 30d: mean +12.2%, win 74% (n=61)         |
//|        trail<=-30%, fwd 30d: mean +21.5%, win 94% (n=34)         |
//|     Stricter threshold = fewer trades but much stronger edge.    |
//|                                                                  |
//|     Hold-horizon curve at trail<=-20% (CSV, n=97):               |
//|        d7: +1.3%   d14: +0.8%   d21: +2.2%   d28: +3.0%          |
//|     The curve dips at d13-15 and rises through d28. Exiting at   |
//|     d14 lands at a local minimum -- d21+ is the sweet spot.       |
//|                                                                  |
//|     Drawdown profile during oversold holds (CSV, n=97):          |
//|        14d hold: median worst -11%, p75 -5.4%, p25 -17%          |
//|     A wide SL (~20 ATR / 14% drawdown tolerance) covers ~60% of  |
//|     cases; the max-hold time-stop catches the rest.              |
//|                                                                  |
//|  5. Risk: one position at a time, hard daily trade cap, fixed    |
//|     lot, multi-day hold with a hard max-hold time stop.          |
//|                                                                  |
//|  Place in MQL5/Experts/Phronesis/ and compile.                   |
//+------------------------------------------------------------------+
#property copyright "Phronesis V75"
#property version   "1.00"
#property strict
#property description "Long-only mean-reversion EA for Volatility 75 Index (Deriv)."

#include <Trade/Trade.mqh>

//==================================================================
// INPUTS
//==================================================================
enum PhrV75Mode
  {
   PHR_V75_CONSERVATIVE = 0,
   PHR_V75_BALANCED     = 1,
   PHR_V75_AGGRESSIVE   = 2,
   PHR_V75_MAXIMUM      = 3
  };

enum PhrV75CarryModel
  {
   PHR_CARRY_DIP_BUY            = 0,
   PHR_CARRY_ALWAYS_LONG        = 1,
   PHR_CARRY_PERIODIC           = 2,
   PHR_CARRY_MOMENTUM           = 3,
   PHR_CARRY_REGIME_REVERT      = 4,  // Long-only mean reversion
   PHR_CARRY_REGIME_REVERT_BOTH = 5   // Long + Short mean reversion (pass-2)
  };

// Auto-scale lot sizing mode (pass-2)
enum PhrV75SizingMode
  {
   PHR_SIZE_FIXED        = 0,  // Always InpLotSize
   PHR_SIZE_RISK_PCT     = 1,  // Lot sized so SL hit = InpRiskPctPerTradeSize% of equity
   PHR_SIZE_EQUITY_STEP  = 2   // Lot += 0.01 per InpEquityStepDollars equity above InpStartingEquity
  };

input group "=== General ==="
input long         InpMagic              = 20260422;             // EA magic number (unique per chart)
input PhrV75Mode   InpMode               = PHR_V75_BALANCED;     // Risk preset: CONSERVATIVE / BALANCED / AGGRESSIVE / MAXIMUM
input bool         InpVerbose            = true;                 // Print detailed log messages

input group "=== Position sizing (base lot) ==="
input double       InpLotSize            = 0.01;                 // Base lot per trade (used by SizingMode=FIXED and as floor for auto-scale)
input bool         InpAutoScaleLotByMode = false;                // Legacy: multiply base lot by preset's lot_factor (use InpSizingMode instead)
input double       InpMaxLotCap          = 1.00;                 // Hard ceiling on lot size after any scaling

input group "=== Timeframe ==="
input ENUM_TIMEFRAMES InpTFSignal        = PERIOD_M15;            // Signal & management timeframe (M15 recommended)

input group "=== ATR (SL/TP sizing) ==="
input int          InpATRPeriod          = 14;                   // ATR period on signal timeframe

input group "=== Core strategy (carry model) ==="
input bool         InpEnableDriftCore    = true;                                  // Master switch for entry signal
input PhrV75CarryModel InpCarryModel     = PHR_CARRY_REGIME_REVERT_BOTH;          // Entry model. REGIME_REVERT_BOTH = Pass-2 long+short mean reversion
input double       InpCoreSLAtr          = 0.0;                                   // Long SL in ATR units. 0 = use preset default
input double       InpCoreTPAtr          = 0.0;                                   // Long TP in ATR units (used when MFE-trail OFF). 0 = use preset default
input bool         InpUseTakeProfit      = true;                                  // Set broker TP. If false, exit by SL/MFE-trail/time-stop only
input bool         InpHoldUntilEOD       = false;                                 // Intraday mode: hold until EOD flatten. Forces InpAllowOvernight=false
input bool         InpAllowOvernight     = true;                                  // Hold positions across days (required for Pass-2 strategy)
input int          InpMaxHoldDays        = 7;                                     // Pass-3: long time-stop in days (was 21; tighter = smaller $ per loser, more compounding)
input int          InpPeriodicEntryDays  = 7;                                     // PERIODIC model only: days between entries
input int          InpMomentumLookbackDays = 1;                                   // MOMENTUM model only: D1 lookback for breakout
input int          InpRegimeLookbackDays = 30;                                    // Trail30 lookback (days) for regime detection
input double       InpRegimeOversoldPct  = 25.0;                                  // Long trigger: enter long when trail30 <= -this %% (CSV optimum: 25-30)
input double       InpRegimeNoLongAbovePct = 5.0;                                 // Block longs if trail30 >= this %% (avoid chasing already-recovered moves)
input int          InpRegimeReentryCooldownDays = 3;                              // Cooldown after LOSS before re-entry (days; regime might be wrong)
input int          InpRegimeReentryCooldownAfterWinDays = 1;                      // Pass-3+: cooldown after WIN before re-entry (days; regime is confirmed working)
input int          InpRegimeRecentHighDays = 0;                                   // Require entry below N-day high. 0 = disabled
// PASS-3+ ADAPTIVE TP: deeper signals get bigger TPs. CSV: trail30<=-25% reverts +12% avg,
// trail30<=-30% reverts +21% avg, trail30<=-33% reverts +25% avg. Static TP wastes deep-signal alpha.
input bool         InpUseAdaptiveTp      = true;                                  // Scale TP by signal strength (deeper trail30 = bigger TP)
input double       InpAdaptiveTpMultiplier = 0.50;                                // TP_extra_ATR = (trail30_pct - threshold) * this multiplier (0=disabled)
input double       InpAdaptiveTpMaxAtr   = 12.0;                                  // Cap adaptive TP at this many ATR (prevent unrealistic targets)

//--- Pass-2 deceleration filter (trail7) ---
input int          InpRegimeTrail7Lookback = 7;                                   // Trail7 window (days). Set 0 to disable both long & short trail7 filters
input double       InpRegimeTrail7LongMinPct = -7.0;                              // Long filter: require trail7 >= this %% (CSV: lifts WR 64->73). Disable: -100

//--- Pass-2 short side (REGIME_REVERT_BOTH only) ---
input double       InpRegimeOverboughtPct      = 10.0;                            // Short trigger: enter short when trail30 >= +this %% (CSV: 95%% WR at +5)
input double       InpRegimeNoShortBelowPct    = -5.0;                            // Block shorts if trail30 <= this %% (avoid shorting into downtrend)
input double       InpRegimeTrail7ShortMinPct  = 0.0;                             // Short filter: require trail7 >= this %% (CSV: lifts WR 72->91). Disable: -100
input int          InpMaxHoldDaysShort         = 5;                               // Pass-3: short time-stop in days (was 14; shorts run faster, exit sooner)
input double       InpShortTPAtr               = 5.5;                             // Pass-3 short TP in ATR (~+5.3%%). 0 = use core_tp_atr
input double       InpShortSLAtr               = 4.5;                             // Pass-3 short SL in ATR (~-4.3%% -- was 15.0). 0 = use core_sl_atr

input group "=== MFE-trail exit (longs) ==="
// PASS-3 FIX: previous defaults (activate at +2.5%, retrace 40%) exited winners at ~+1.5%, much
// too early. New defaults: activate later (+4.0%), retrace less aggressively (50%). Winners now
// need to reach +4% MFE before trail engages, and they exit at MFE * 0.5 -- letting big winners run.
// Set InpUseMfeTrailLong=false to disable entirely and use the fixed ATR-based TP instead.
input bool         InpUseMfeTrailLong      = false;                               // Pass-3 FIX: DEFAULT OFF -- use fixed TP from preset (more predictable)
input double       InpMfeTrailMinPct       = 4.0;                                 // Activate trail after MFE reaches this %% (when enabled)
input double       InpMfeTrailRetracePct   = 50.0;                                // Close when price retraces this %% of MFE-so-far
input double       InpMfeHardSlPct         = 5.0;                                 // Hard SL %% from entry (when trail is enabled)

input group "=== Auto-scale lot sizing (Pass-2) ==="
input PhrV75SizingMode InpSizingMode       = PHR_SIZE_FIXED;                      // Sizing: FIXED / RISK_PCT (5%% per trade) / EQUITY_STEP ($100 per 0.01 lot)
input double       InpRiskPctPerTradeSize  = 5.0;                                 // RISK_PCT mode: %% of equity risked at SL hit
input double       InpEquityStepDollars    = 100.0;                               // EQUITY_STEP mode: $ of equity per 0.01 lot increment above start
input double       InpStartingEquity       = 200.0;                               // EQUITY_STEP mode: baseline equity (scaling begins above this)
input double       InpAutoScaleMaxLot      = 0.20;                                // Hard ceiling for auto-scaled lot

input group "=== Pyramiding (longs) ==="
// PASS-3 FIX: pyramid + tight SL was a TRAP -- pyramid leg adds at -2%, then original leg hits SL
// at -4%, BOTH legs lose together = doubled $ loss per trade. With tight stops, pyramid hurts.
// DEFAULT NOW OFF. Only re-enable if you widen InpCoreSLAtr back to 6+ ATR.
input bool         InpEnablePyramidLong          = false;                         // Pass-3 FIX: default OFF -- incompatible with tight SL
input int          InpPyramidMaxAdds             = 1;                             // Max additional legs if pyramid is enabled
input double       InpPyramidAddAtPct            = -3.0;                          // Trigger spacing %% adverse from previous entry
input double       InpPyramidAggregateMaxLossPct = -7.0;                          // Aggregate kill switch %% of avg entry

input group "=== Drawdown circuit breaker (Pass-2) ==="
input bool         InpUseDdCircuitBreaker  = true;                                // Three-tier protection -- peak tracked from ACCOUNT_BALANCE (realized)
input double       InpDdTier1Pct           = 15.0;                                // Tier 1 trigger: halve lot multiplier at this DD %% from peak balance
input double       InpDdTier1ResumePct     = 8.0;                                 // Restore full lot multiplier when DD recovers below this %%
input double       InpDdTier2Pct           = 25.0;                                // Tier 2 trigger: lock out new entries for InpDdTier2HoursLockout
input int          InpDdTier2HoursLockout  = 48;                                  // Tier 2 lockout duration in hours
input double       InpDdTier3Pct           = 30.0;                                // Tier 3 trigger: lock out new entries for InpDdTier3HoursLockout
input int          InpDdTier3HoursLockout  = 168;                                 // Tier 3 lockout duration in hours (default = 7 days)

input group "=== DIP_BUY model (legacy, only when InpCarryModel=DIP_BUY) ==="
input double       InpDipAtr             = 1.50;                                  // Min dip from rolling high in ATR units. <=0 disables
input double       InpMaxDipAtr          = 2.50;                                  // Max allowed dip from rolling high in ATR. 0 = no cap
input int          InpDipLookbackDays    = 3;                                     // Rolling high lookback in days (1 = today only)
input int          InpDipWarmupBars      = 8;                                     // Min closed M15 bars since day start before dip entries allowed
input bool         InpRequireBounce      = true;                                  // Require last M15 bar to close above open AND prev close

input group "=== Volatility gating ==="
input bool         InpUseVolatilityGate  = false;                                 // Skip entries during vol regimes outside [theoretical * ratio]
input int          InpRealizedVolBars    = 60;                                    // M15 bars used to compute realized volatility
input double       InpVolSkipRatio       = 1.30;                                  // Skip entries when realized/theoretical exceeds this multiple
input double       InpTheoreticalAnnVol  = 0.75;                                  // Theoretical annualized sigma (Deriv claims 0.75 for V75)
input double       InpMaxSpreadAtrPct    = 0.0;                                   // Skip entries when spread exceeds this %% of ATR. 0 = no cap

input group "=== Risk / intraday discipline ==="
input double       InpDailyLossPct       = 5.0;   // Daily loss lockout: flat + freeze if equity drops this %% (Pass-2 default: 5%)
input double       InpMaxRiskPctPerTrade = 0.0;   // Legacy lot cap by %% equity risk per trade (0=disabled; superseded by InpRiskPctPerTradeSize)
input int          InpMaxTradesPerDay    = 2;     // Hard cap on FRESH entries per day (pyramid adds bypass this; Pass-2 default: 2)
input int          InpTradingStartHour   = 0;     // First hour entries may open (0-23, inclusive)
input int          InpTradingEndHour     = 23;    // Last hour entries may open (0-23, exclusive). 23 = stop at 22:59
input int          InpFlattenHour        = 23;    // Force-close all positions at this hour (intraday mode only)
input int          InpMinMinutesBeforeFlatten = 240; // Block new entries this many minutes before flatten (intraday)
input int          InpCooldownMinutesAfterLoss = 15; // Pause new entries this many minutes after a losing trade closes
input int          InpMaxSpreadPoints    = 3000;  // Skip entries when spread exceeds this many points

input group "=== Trade management (legacy, intraday only) ==="
input bool         InpUseBreakeven       = true;                                  // Move SL to entry+offset at +1R (disabled in overnight mode)
input double       InpBETriggerR         = 1.0;                                   // R-multiple at which BE moves the SL
input double       InpBEOffsetR          = 0.10;                                  // R-multiple offset locked at BE (positive = profit lock)
input bool         InpUseTrailing        = true;                                  // ATR-based trailing stop (disabled in overnight mode)
input double       InpTrailAtrMult       = 2.0;                                   // Trail SL distance in ATR units
input double       InpPartialCloseAtR    = 0.0;                                   // Close half when unrealized P/L >= this R. 0 = disabled (active in overnight)

input group "=== Execution ==="
input ulong        InpSlippagePoints     = 200;                                   // Max slippage in points on market order
input int          InpOrderRetries       = 2;                                     // Number of retries on REQUOTE / PRICE_CHANGED / CONNECTION
input string       InpTradeComment       = "PhronesisV75";                        // Comment string attached to orders

//==================================================================
// PROFILE TABLE
//==================================================================
struct V75Profile
  {
   string name;
   double lot_factor;   // Multiplier on InpLotSize when InpAutoScaleLotByMode
   double core_sl_atr;  // SL distance in ATR units
   double core_tp_atr;  // TP distance in ATR units
   double daily_loss_pct;
   int    max_trades_day;
   double vol_skip_ratio;
   // Pass-2 recommended settings per preset (informational; user inputs still win if set)
   double rec_trail7_long_min_pct;   // Recommended trail7 long filter
   double rec_trail7_short_min_pct;  // Recommended trail7 short filter
   PhrV75SizingMode rec_sizing_mode; // Recommended sizing mode
   double rec_risk_pct;              // Recommended risk-per-trade % (RISK_PCT mode)
   double rec_equity_step_dollars;   // Recommended equity step (EQUITY_STEP mode)
   bool   rec_pyramid_enabled;       // Recommended pyramiding state for longs
   int    rec_pyramid_max_adds;      // Recommended max pyramid adds
   double rec_oversold_pct;          // Recommended trail30 oversold threshold (long)
   double rec_overbought_pct;        // Recommended trail30 overbought threshold (short)
  };

// PASS-3 SL/TP calibration (small-account survival mode):
// Original Pass-2 used 5-8 ATR SL (=~5-8% adverse). At 0.01 lot V75 36k, that's $18-29 per-trade
// risk. On a $200 account, a single average loss of $78 (from Pass-2 backtest) = -39% of equity.
// Pass-3 tightens SL to ~4 ATR (~3.8% = ~$14 per trade), bounded TP at ~5 ATR (~4.8% = ~$17).
// This reduces per-trade $ exposure 5-6x -- the strategy now survives losing streaks on $200.
// Trade-off: slightly lower win rate (some "would-have-recovered" trades stop out early), and
// smaller per-trade winners. Net expectancy stays positive, account survives, compounding works.
//
// Conservative: SL=4.0 ATR, TP=5.0 ATR (safest, ~$14 risk per 0.01 lot)
// Balanced:     SL=4.0 ATR, TP=5.0 ATR (same risk profile, more frequent signals)
// Aggressive:   SL=4.5 ATR, TP=5.5 ATR (slightly wider for marginal winner capture)
// Maximum:      SL=5.0 ATR, TP=6.0 ATR (most aggressive -- still tighter than Pass-2)
void ResolveProfile(const PhrV75Mode m,V75Profile &p)
  {
   switch(m)
     {
      case PHR_V75_CONSERVATIVE:
         // PASS-3 CAPITAL_PRESERVATION: tightest filter, smallest per-trade $ risk, no pyramid.
         p.name="CONSERVATIVE";
         p.lot_factor=1.00;
         p.core_sl_atr=4.00;            // ~3.8% adverse = ~$14 risk on 0.01 lot V75=36k
         p.core_tp_atr=5.00;            // ~4.8% target
         p.daily_loss_pct=3.0;
         p.max_trades_day=1;
         p.vol_skip_ratio=1.15;
         p.rec_trail7_long_min_pct=-5.0;
         p.rec_trail7_short_min_pct=3.0;
         p.rec_sizing_mode=PHR_SIZE_FIXED;
         p.rec_risk_pct=3.0;
         p.rec_equity_step_dollars=200.0;
         p.rec_pyramid_enabled=false;
         p.rec_pyramid_max_adds=0;
         p.rec_oversold_pct=30.0;       // Top-decile signals only -- 93% historical WR
         p.rec_overbought_pct=15.0;
         return;
      case PHR_V75_BALANCED:
         // PASS-3 default: tight stops + filter + 1 pyramid add. Recommended for $200-$1000 accounts.
         p.name="BALANCED";
         p.lot_factor=1.00;
         p.core_sl_atr=4.00;            // Same tight SL as Conservative
         p.core_tp_atr=5.00;
         p.daily_loss_pct=4.0;
         p.max_trades_day=2;
         p.vol_skip_ratio=1.30;
         p.rec_trail7_long_min_pct=-7.0;
         p.rec_trail7_short_min_pct=0.0;
         p.rec_sizing_mode=PHR_SIZE_RISK_PCT;
         p.rec_risk_pct=5.0;
         p.rec_equity_step_dollars=150.0;
         p.rec_pyramid_enabled=true;
         p.rec_pyramid_max_adds=1;      // Only 1 add (Pass-3 tightening)
         p.rec_oversold_pct=25.0;
         p.rec_overbought_pct=10.0;
         return;
      case PHR_V75_AGGRESSIVE:
         // PASS-3 AGGRESSIVE: slightly wider stops, equity-step sizing for faster compounding.
         p.name="AGGRESSIVE";
         p.lot_factor=1.00;
         p.core_sl_atr=4.50;            // Marginally wider for higher win-rate capture
         p.core_tp_atr=5.50;
         p.daily_loss_pct=5.0;
         p.max_trades_day=2;
         p.vol_skip_ratio=1.45;
         p.rec_trail7_long_min_pct=-10.0;
         p.rec_trail7_short_min_pct=0.0;
         p.rec_sizing_mode=PHR_SIZE_EQUITY_STEP;
         p.rec_risk_pct=7.0;
         p.rec_equity_step_dollars=100.0;
         p.rec_pyramid_enabled=true;
         p.rec_pyramid_max_adds=1;
         p.rec_oversold_pct=25.0;
         p.rec_overbought_pct=10.0;
         return;
      case PHR_V75_MAXIMUM:
      default:
         // PASS-3 MAXIMUM: widest stops in tight-mode schema, most aggressive sizing + pyramid.
         p.name="MAXIMUM";
         p.lot_factor=1.00;
         p.core_sl_atr=5.00;            // Still tighter than Pass-2's 5-8 ATR
         p.core_tp_atr=6.00;
         p.daily_loss_pct=6.0;
         p.max_trades_day=3;
         p.vol_skip_ratio=1.60;
         p.rec_trail7_long_min_pct=-100.0;   // No filter -- take all signals
         p.rec_trail7_short_min_pct=-100.0;
         p.rec_sizing_mode=PHR_SIZE_EQUITY_STEP;
         p.rec_risk_pct=10.0;
         p.rec_equity_step_dollars=75.0;
         p.rec_pyramid_enabled=true;
         p.rec_pyramid_max_adds=2;
         p.rec_oversold_pct=25.0;
         p.rec_overbought_pct=10.0;
         return;
     }
  }

//==================================================================
// GLOBALS
//==================================================================
CTrade      g_trade;
V75Profile  g_prof;

// Indicator handles (only what is actually used)
int h_atr_sig=INVALID_HANDLE;

// Intraday state
datetime g_dayStart=0;
double   g_dayStartEquity=0;
double   g_dayHigh=0.0;
int      g_dayBarCount=0;
int      g_tradesToday=0;
bool     g_dailyLockout=false;
datetime g_lastLossTime=0;
datetime g_lastSignalBar=0;
datetime g_positionOpenTime=0;  // Time first position of current trade was opened
datetime g_lastEntryTime=0;     // Time any strategy entry was opened, preserved after close for periodic spacing
datetime g_lastExitTime=0;      // Time the most recent position fully closed, for REGIME_REVERT re-entry cooldown
bool     g_lastExitWasWin=false;// Pass-3+: track whether last exit was a winner (allows asymmetric cooldown)
bool     g_partialClosed=false; // Set true once partial-close has fired for the current position
int      g_positionSide=0;      // +1 = current position group is long, -1 = short, 0 = flat (Pass-2)
double   g_positionEntryPrice=0.0; // Entry price of the current (or first pyramid leg) position (Pass-2)
double   g_positionMfePct=0.0;     // Max favorable excursion of current position, in % terms (Pass-2)
double   g_groupEntries[];      // Entry prices of each leg in current pyramid group (Pass-2)
int      g_groupAddCount=0;     // How many ADDITIONAL pyramid legs are open beyond the initial entry
double   g_peakEquity=0.0;      // Rolling peak account equity for drawdown circuit breaker (Pass-2)
datetime g_ddLockoutUntil=0;    // Drawdown lockout: no new entries until this time (Pass-2)
int      g_currentDdTier=0;     // 0=normal, 1=halved sizing, 2=48h freeze, 3=7-day freeze (Pass-2)
double   g_initialPositionVolume=0.0; // Volume at original entry, used to size the partial close

// Cached REGIME_REVERT D1 result -- trailing return changes only once per day
datetime g_regimeCacheBar=0;
double   g_regimeCacheRet=EMPTY_VALUE;

// Theoretical per-M15 sigma (computed in OnInit from claimed ann vol)
double   g_theoretical_sigma_m15=0.0;

// Effective knobs (resolved from profile + optional user override)
double g_eff_core_sl, g_eff_core_tp;
double g_eff_daily_loss_pct, g_eff_vol_skip;
int    g_eff_max_trades;
double g_eff_lot;

//==================================================================
// HELPERS
//==================================================================
double Point_()    { return SymbolInfoDouble(_Symbol,SYMBOL_POINT); }
double TickSize_() { return SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE); }
long   StopsLvl_() { return SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL); }
double Bid_()      { return SymbolInfoDouble(_Symbol,SYMBOL_BID); }
double Ask_()      { return SymbolInfoDouble(_Symbol,SYMBOL_ASK); }
double SpreadPts_(){ return (Ask_()-Bid_())/Point_(); }
double VolMin_()   { return SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN); }
double VolMax_()   { return SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX); }
double VolStep_()  { return SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP); }
double TickVal_()  
  {
   double v=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(v<=0) v=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   return v;
  }

void Log(const string msg)
  {
   if(InpVerbose) Print("[PhronesisV75] ",msg);
  }

double NormalizePrice(const double p)
  {
   double ts=TickSize_(); if(ts<=0) return p;
   return MathRound(p/ts)*ts;
  }

double NormalizeLot(double lot)
  {
   double step=VolStep_(); if(step<=0) step=0.01;
   double mn=VolMin_(), mx=VolMax_();
   lot=MathFloor(lot/step+0.5)*step;
   if(lot<mn) lot=mn;
   if(lot>mx) lot=mx;
   if(lot>InpMaxLotCap) lot=InpMaxLotCap;
   return lot;
  }

//+------------------------------------------------------------------+
//| PASS-2: Auto-scale lot based on account equity                   |
//| Three modes (user-selectable via InpSizingMode):                 |
//|   FIXED:       always returns baseLot (InpLotSize)               |
//|   RISK_PCT:    lot sized so SL hit = InpRiskPctPerTradeSize % of |
//|                equity. Uses the ACTUAL SL distance of the trade  |
//|                (slDistancePrice) so the % risk is honest.        |
//|   EQUITY_STEP: lot += 0.01 per InpEquityStepDollars of equity    |
//|                above InpStartingEquity. Most aggressive.         |
//| Always normalized to broker step + clamped to InpAutoScaleMaxLot.|
//+------------------------------------------------------------------+
double ComputeAutoLot(const double baseLot, const double equity, const double price, const double slDistancePrice)
  {
   double resultLot = baseLot;

   switch(InpSizingMode)
     {
      case PHR_SIZE_FIXED:
         resultLot = baseLot;
         break;

      case PHR_SIZE_RISK_PCT:
         {
          if(equity<=0.0 || price<=0.0 || slDistancePrice<=0.0) { resultLot=baseLot; break; }
          double tickSize = TickSize_();
          double tickValue = TickVal_();
          if(tickSize<=0.0 || tickValue<=0.0) { resultLot=baseLot; break; }
          double riskBudgetUsd = equity * InpRiskPctPerTradeSize / 100.0;
          // Loss for 1.0 lot at the actual SL = (slDistancePrice / tickSize) * tickValue
          double lossPerOneLot = (slDistancePrice / tickSize) * tickValue;
          if(lossPerOneLot<=0.0) { resultLot=baseLot; break; }
          double rawLot = riskBudgetUsd / lossPerOneLot;
          resultLot = MathMax(baseLot, rawLot);
         }
         break;

      case PHR_SIZE_EQUITY_STEP:
         {
          double step = InpEquityStepDollars;
          double start = InpStartingEquity;
          if(step<=0.0 || equity<=start) { resultLot=baseLot; break; }
          double stepsAbove = MathFloor((equity - start) / step);
          if(stepsAbove<0) stepsAbove=0;
          resultLot = baseLot + 0.01 * stepsAbove;
         }
         break;

      default:
         resultLot = baseLot;
     }

   // Hard ceiling for auto-scaled lot
   if(InpAutoScaleMaxLot>0.0 && resultLot>InpAutoScaleMaxLot)
      resultLot = InpAutoScaleMaxLot;

   return NormalizeLot(resultLot);
  }

//+------------------------------------------------------------------+
//| PASS-2: Drawdown circuit breaker -- three tiers                   |
//| Tier 1 (15% DD): effective lot halved until DD recovers below 8% |
//| Tier 2 (25% DD): 48h lockout -- no new entries                    |
//| Tier 3 (30% DD): 7-day lockout -- no new entries                  |
//| Returns the sizing-adjustment multiplier (1.0 = normal, 0.5 = T1)|
//|                                                                  |
//| Uses ACCOUNT_BALANCE (realized) for peak tracking so floating    |
//| profits don't inflate the peak and floating losses don't trigger |
//| false DD tiers mid-trade. Compares peak balance to current       |
//| equity (realized + floating) so an open position's drawdown is   |
//| still visible -- but only triggers if it persists past close.     |
//+------------------------------------------------------------------+
double UpdateDdCircuitBreaker(const double equity)
  {
   if(!InpUseDdCircuitBreaker) return 1.0;
   if(equity<=0.0) return 1.0;

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   if(balance<=0.0) balance = equity;

   // Peak tracks REALIZED balance only -- open profits do not inflate the peak.
   if(balance > g_peakEquity) g_peakEquity = balance;
   if(g_peakEquity<=0.0) return 1.0;

   // DD measured against current equity (so floating losses are visible), peak is realized.
   double ddPct = (g_peakEquity - equity) / g_peakEquity * 100.0;
   if(ddPct<0.0) ddPct=0.0;   // safety: in case equity > peak (shouldn't happen but defensive)

   // Recovery: when DD drops below resume threshold, lift Tier-1 sizing penalty
   if(g_currentDdTier==1 && ddPct < InpDdTier1ResumePct)
     {
      Log(StringFormat("DD-CB: recovered, DD=%.2f%% < resume %.2f%% -- lift Tier-1",ddPct,InpDdTier1ResumePct));
      g_currentDdTier=0;
     }

   // Tier 3: 30% DD = 7-day freeze
   if(ddPct >= InpDdTier3Pct)
     {
      if(g_currentDdTier<3)
        {
         g_currentDdTier=3;
         g_ddLockoutUntil=TimeCurrent() + InpDdTier3HoursLockout*3600;
         Log(StringFormat("DD-CB Tier-3 TRIGGERED: DD=%.2f%% peak=%.2f cur=%.2f -- locked %dh",
                          ddPct,g_peakEquity,equity,InpDdTier3HoursLockout));
        }
     }
   else if(ddPct >= InpDdTier2Pct)
     {
      if(g_currentDdTier<2)
        {
         g_currentDdTier=2;
         g_ddLockoutUntil=TimeCurrent() + InpDdTier2HoursLockout*3600;
         Log(StringFormat("DD-CB Tier-2 TRIGGERED: DD=%.2f%% peak=%.2f cur=%.2f -- locked %dh",
                          ddPct,g_peakEquity,equity,InpDdTier2HoursLockout));
        }
     }
   else if(ddPct >= InpDdTier1Pct)
     {
      if(g_currentDdTier<1)
        {
         g_currentDdTier=1;
         Log(StringFormat("DD-CB Tier-1 TRIGGERED: DD=%.2f%% peak=%.2f cur=%.2f -- sizing halved",
                          ddPct,g_peakEquity,equity));
        }
     }

   // Sizing multiplier
   if(g_currentDdTier>=1) return 0.5;
   return 1.0;
  }

bool IsDdLockoutActive()
  {
   if(g_ddLockoutUntil<=0) return false;
   if(TimeCurrent() < g_ddLockoutUntil) return true;
   // Lockout expired -- RESET peak to current balance so the same DD doesn't immediately re-trigger
   // the lockout. Without this reset, peak stays at the pre-loss high and ddPct remains above the
   // Tier-2/Tier-3 threshold forever, creating an infinite-lockout loop.
   double curBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   if(curBalance > 0) g_peakEquity = curBalance;
   if(g_currentDdTier>=2)
     {
      Log(StringFormat("DD-CB lockout expired -- RESET peak to $%.2f, clearing tier %d",curBalance,g_currentDdTier));
      g_currentDdTier=0;  // Full reset -- don't perpetuate Tier 1 either
     }
   g_ddLockoutUntil=0;
   return false;
  }

datetime DayStart(datetime t)
  {
   MqlDateTime dt; TimeToStruct(t,dt);
   dt.hour=0; dt.min=0; dt.sec=0;
   return StructToTime(dt);
  }

int SignalTfSeconds()
  {
   return (int)PeriodSeconds(InpTFSignal);
  }

int ClosedBarsSinceDayStart()
  {
   int tfSec=SignalTfSeconds();
   if(tfSec<=0 || g_dayStart<=0) return 0;

   datetime currentBar=iTime(_Symbol,InpTFSignal,0);
   if(currentBar<=g_dayStart) return 0;

   return (int)((currentBar-g_dayStart)/tfSec);
  }

double SeedDayHigh()
  {
   double high=Ask_();
   if(high<=0.0) high=Bid_();

   // Use N-day rolling high for overnight mode; today-only for intraday
   int lookbackDays=MathMax(1,InpDipLookbackDays);
   datetime fromTime=g_dayStart - (datetime)((lookbackDays-1)*86400);
   int startShift=iBarShift(_Symbol,InpTFSignal,fromTime,false);
   if(startShift<0) return high;

   int count=startShift+1;
   double highs[];
   ArraySetAsSeries(highs,true);
   if(CopyHigh(_Symbol,InpTFSignal,0,count,highs)!=count) return high;

   for(int i=0;i<count;i++)
      high=MathMax(high,highs[i]);
   return high;
  }

void UpdateDayHigh()
  {
   double ask=Ask_();
   if(ask<=0.0) ask=Bid_();
   if(ask<=0.0) return;

   if(g_dayHigh<=0.0) g_dayHigh=ask;
   else g_dayHigh=MathMax(g_dayHigh,ask);
  }

bool LastClosedBarIsBullishBounce()
  {
   double barOpen=iOpen(_Symbol,InpTFSignal,1);
   double barClose=iClose(_Symbol,InpTFSignal,1);
   double prevClose=iClose(_Symbol,InpTFSignal,2);
   if(barOpen<=0.0 || barClose<=0.0 || prevClose<=0.0) return false;
   return (barClose>barOpen && barClose>prevClose);
  }

string CarryModelName()
  {
   switch(InpCarryModel)
     {
      case PHR_CARRY_ALWAYS_LONG:        return "ALWAYS_LONG";
      case PHR_CARRY_PERIODIC:           return "PERIODIC";
      case PHR_CARRY_MOMENTUM:           return "MOMENTUM";
      case PHR_CARRY_REGIME_REVERT:      return "REGIME_REVERT";
      case PHR_CARRY_REGIME_REVERT_BOTH: return "REGIME_REVERT_BOTH";
      case PHR_CARRY_DIP_BUY:
      default:                           return "DIP_BUY";
     }
  }

bool PeriodicEntryDue(string &reason)
  {
   int waitDays=(InpPeriodicEntryDays<1)?1:InpPeriodicEntryDays;
   if(g_lastEntryTime>0 && (TimeCurrent()-g_lastEntryTime)<waitDays*86400)
     {
      double daysLeft=(waitDays*86400.0-(TimeCurrent()-g_lastEntryTime))/86400.0;
      reason=StringFormat("periodic wait %.1f days",daysLeft);
      return false;
     }
   return true;
  }

bool MomentumCarrySignal(const double entry,string &reason)
  {
   int lookback=(InpMomentumLookbackDays<1)?1:InpMomentumLookbackDays;
   double prevClose=iClose(_Symbol,PERIOD_D1,1);
   double oldClose=iClose(_Symbol,PERIOD_D1,1+lookback);
   if(prevClose<=0.0 || oldClose<=0.0)
     {
      reason="momentum D1 history missing";
      return false;
     }
   if(prevClose<=oldClose)
     {
      reason=StringFormat("momentum off prevD1 %.2f <= D1[%d] %.2f",prevClose,1+lookback,oldClose);
      return false;
     }
   if(entry<=prevClose)
     {
      reason=StringFormat("momentum price %.2f <= prevD1 close %.2f",entry,prevClose);
      return false;
     }
   return true;
  }

double TrailingReturnDays(const int lookbackDays)
  {
   int lookback=(lookbackDays<1)?1:lookbackDays;
   double latestClose=iClose(_Symbol,PERIOD_D1,1);
   double pastClose=iClose(_Symbol,PERIOD_D1,1+lookback);
   if(latestClose<=0.0 || pastClose<=0.0) return EMPTY_VALUE;
   return latestClose/pastClose - 1.0;
  }

// Cached trailing return -- computed once per D1 bar, reused within the day.
// Trailing 30-day return changes only at the D1 close, so evaluating every M15 bar is wasteful.
double TrailingReturnCached(const int lookbackDays)
  {
   datetime d1bar=iTime(_Symbol,PERIOD_D1,0);
   if(d1bar!=g_regimeCacheBar || g_regimeCacheRet==EMPTY_VALUE)
     {
      double r=TrailingReturnDays(lookbackDays);
      g_regimeCacheBar=d1bar;
      g_regimeCacheRet=r;
     }
   return g_regimeCacheRet;
  }

// Highest M15 high over the last N days (excluding current bar). Used as a mild dip-confirmation
// filter for REGIME_REVERT entries -- don't enter if price has been chasing higher recently.
double RecentNDayHigh(const int days)
  {
   int n=(days<1)?1:days;
   int tfSec=SignalTfSeconds(); if(tfSec<=0) return 0.0;
   int barsPerDay=86400/tfSec;
   int count=n*barsPerDay;
   if(count<1) count=1;
   double highs[]; ArraySetAsSeries(highs,true);
   if(CopyHigh(_Symbol,InpTFSignal,1,count,highs)!=count) return 0.0;
   double hi=highs[0];
   for(int i=1;i<count;i++) if(highs[i]>hi) hi=highs[i];
   return hi;
  }

bool RegimeRevertSignal(const double entry,string &reason,double &trailRet)
  {
   // Pass-3+: Asymmetric cooldown -- shorter after wins (regime confirmed), longer after losses.
   if(g_lastExitTime>0)
     {
      int cooldownDays = g_lastExitWasWin ? InpRegimeReentryCooldownAfterWinDays : InpRegimeReentryCooldownDays;
      if(cooldownDays>0)
        {
         double secsSinceExit=(double)(TimeCurrent()-g_lastExitTime);
         double need=cooldownDays*86400.0;
         if(secsSinceExit<need)
           {
            reason=StringFormat("regime cooldown %.1f/%dd since last %s exit",
                                secsSinceExit/86400.0,cooldownDays,g_lastExitWasWin?"WIN":"LOSS");
            return false;
           }
        }
     }

   trailRet=TrailingReturnCached(InpRegimeLookbackDays);
   if(trailRet==EMPTY_VALUE)
     {
      reason="regime D1 history missing";
      return false;
     }

   double oversold=-MathAbs(InpRegimeOversoldPct)/100.0;
   double noLong= MathAbs(InpRegimeNoLongAbovePct)/100.0;

   if(trailRet>=noLong)
     {
      reason=StringFormat("regime no-long %.2f%% >= +%.2f%%",trailRet*100.0,noLong*100.0);
      return false;
     }
   if(trailRet>oversold)
     {
      reason=StringFormat("regime not oversold %.2f%% > %.2f%%",trailRet*100.0,oversold*100.0);
      return false;
     }

   // === PASS-2 FILTER: trail7 deceleration check ===
   // Losing trades historically had trail7 around -12% (still crashing). Winners had trail7 ~-7%.
   // Requiring trail7 >= InpRegimeTrail7LongMinPct filters out the "falling knife" entries.
   // Set InpRegimeTrail7LongMinPct very negative (e.g. -100) to effectively disable the filter.
   if(InpRegimeTrail7Lookback>0 && InpRegimeTrail7LongMinPct>-99.0)
     {
      double trail7=TrailingReturnDays(InpRegimeTrail7Lookback);
      if(trail7==EMPTY_VALUE)
        {
         reason=StringFormat("trail%d D1 history missing",InpRegimeTrail7Lookback);
         return false;
        }
      double minTrail7=InpRegimeTrail7LongMinPct/100.0;
      if(trail7<minTrail7)
        {
         reason=StringFormat("trail%d %.2f%% < min %.2f%% (still crashing)",
                              InpRegimeTrail7Lookback,trail7*100.0,InpRegimeTrail7LongMinPct);
         return false;
        }
     }

   // Optional: only enter if current price is below the last-N-day high (mild dip confirmation).
   if(InpRegimeRecentHighDays>0)
     {
      double hi=RecentNDayHigh(InpRegimeRecentHighDays);
      if(hi>0.0 && entry>=hi)
        {
         reason=StringFormat("regime price %.2f >= %dD high %.2f",entry,InpRegimeRecentHighDays,hi);
         return false;
        }
     }
   return true;
  }

//+------------------------------------------------------------------+
//| SHORT-SIDE REGIME REVERT SIGNAL (Pass-2)                         |
//| trail30 >= +X% (overbought, mean reversion expected)             |
//| + trail7 >= 0 filter (lifts WR 72% -> 91%, PF 2.5 -> 32)         |
//+------------------------------------------------------------------+
bool RegimeRevertShortSignal(const double entry,string &reason,double &trailRet)
  {
   // Pass-3+: Asymmetric cooldown -- shorter after wins, longer after losses.
   if(g_lastExitTime>0)
     {
      int cooldownDays = g_lastExitWasWin ? InpRegimeReentryCooldownAfterWinDays : InpRegimeReentryCooldownDays;
      if(cooldownDays>0)
        {
         double secsSinceExit=(double)(TimeCurrent()-g_lastExitTime);
         double need=cooldownDays*86400.0;
         if(secsSinceExit<need)
           {
            reason=StringFormat("short cooldown %.1f/%dd since last %s exit",
                                secsSinceExit/86400.0,cooldownDays,g_lastExitWasWin?"WIN":"LOSS");
            return false;
           }
        }
     }

   trailRet=TrailingReturnCached(InpRegimeLookbackDays);
   if(trailRet==EMPTY_VALUE)
     {
      reason="short regime D1 history missing";
      return false;
     }

   double overbought=MathAbs(InpRegimeOverboughtPct)/100.0;
   double noShortBelow=InpRegimeNoShortBelowPct/100.0;

   // Block shorts when market is significantly down-trending (avoid shorting into capitulation).
   if(trailRet<=noShortBelow)
     {
      reason=StringFormat("short no-go: trail %.2f%% <= %.2f%%",trailRet*100.0,InpRegimeNoShortBelowPct);
      return false;
     }
   if(trailRet<overbought)
     {
      reason=StringFormat("short not overbought: trail %.2f%% < +%.2f%%",trailRet*100.0,overbought*100.0);
      return false;
     }

   // Trail7 filter: losers had trail7 -3.21%, winners had trail7 +7.21%. Require positive recent momentum.
   if(InpRegimeTrail7Lookback>0 && InpRegimeTrail7ShortMinPct>-99.0)
     {
      double trail7=TrailingReturnDays(InpRegimeTrail7Lookback);
      if(trail7==EMPTY_VALUE)
        {
         reason=StringFormat("short trail%d D1 history missing",InpRegimeTrail7Lookback);
         return false;
        }
      double minTrail7=InpRegimeTrail7ShortMinPct/100.0;
      if(trail7<minTrail7)
        {
         reason=StringFormat("short trail%d %.2f%% < min %.2f%% (already reversing)",
                              InpRegimeTrail7Lookback,trail7*100.0,InpRegimeTrail7ShortMinPct);
         return false;
        }
     }
   return true;
  }

// Enforce broker-required minimum SL/TP distance
bool EnforceStops(const ENUM_ORDER_TYPE type,const double price,double &sl,double &tp)
  {
   double minDist=MathMax((double)StopsLvl_(),SpreadPts_()+1.0)*Point_();
   if(type==ORDER_TYPE_BUY)
     {
      if(sl>0 && price-sl<minDist) sl=price-minDist;
      if(tp>0 && tp-price<minDist) tp=price+minDist;
     }
   else if(type==ORDER_TYPE_SELL)
     {
      if(sl>0 && sl-price<minDist) sl=price+minDist;
      if(tp>0 && price-tp<minDist) tp=price-minDist;
     }
   return true;
  }

// Read single indicator value from a handle at bar shift (0=current, 1=last closed)
double IndVal(const int handle,const int buffer,const int shift)
  {
   double v[]; ArraySetAsSeries(v,true);
   if(CopyBuffer(handle,buffer,shift,1,v)!=1) return EMPTY_VALUE;
   return v[0];
  }

// Log return M15 series (for realized vol)
double RealizedSigmaM15(const int bars)
  {
   int n=bars+1;
   double c[]; ArraySetAsSeries(c,true);
   if(CopyClose(_Symbol,InpTFSignal,1,n,c)!=n) return 0.0;
   double s=0.0, s2=0.0; int k=0;
   for(int i=0;i<n-1;i++)
     {
      double a=c[i], b=c[i+1];
      if(a<=0||b<=0) continue;
      double r=MathLog(a/b);
      s+=r; s2+=r*r; k++;
     }
   if(k<2) return 0.0;
   double mu=s/k;
   double var=s2/k - mu*mu;
   if(var<0) var=0;
   return MathSqrt(var);
  }

double SpreadAtrPct(const double atr)
  {
   if(atr<=0) return 0.0;
   return 100.0*(Ask_()-Bid_())/atr;
  }

int MinutesUntilNextFlatten()
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   MqlDateTime flat=dt;
   flat.hour=InpFlattenHour;
   flat.min=0;
   flat.sec=0;
   datetime flatTime=StructToTime(flat);
   if(flatTime<=TimeCurrent()) flatTime+=86400;
   return (int)((flatTime-TimeCurrent())/60);
  }

bool CanOpenBeforeFlatten()
  {
   if(InpMinMinutesBeforeFlatten<=0) return true;
   return MinutesUntilNextFlatten()>=InpMinMinutesBeforeFlatten;
  }

double CapLotByRisk(const double requestedLot,const double stopDistance)
  {
   if(InpMaxRiskPctPerTrade<=0.0 || stopDistance<=0.0) return NormalizeLot(requestedLot);

   double tickSize=TickSize_();
   double tickValue=TickVal_();
   if(tickSize<=0.0 || tickValue<=0.0) return NormalizeLot(requestedLot);

   double riskBudget=AccountInfoDouble(ACCOUNT_EQUITY) * (InpMaxRiskPctPerTrade/100.0);
   if(riskBudget<=0.0) return NormalizeLot(requestedLot);

   double riskPerLot=(stopDistance/tickSize)*tickValue;
   if(riskPerLot<=0.0) return NormalizeLot(requestedLot);

   double cappedLot=riskBudget/riskPerLot;
   if(cappedLot<VolMin_()) return 0.0;

   return NormalizeLot(MathMin(requestedLot,cappedLot));
  }

//==================================================================
// DAY / SESSION MANAGEMENT
//==================================================================
void ResetDay()
  {
   g_dayStart=DayStart(TimeCurrent());
   g_dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
   g_dayHigh=SeedDayHigh();
   g_dayBarCount=ClosedBarsSinceDayStart();
   g_tradesToday=0;
   g_dailyLockout=false;
   Log(StringFormat("Day reset. StartEquity=%.2f dayHigh=%.2f bars=%d",g_dayStartEquity,g_dayHigh,g_dayBarCount));
  }

void MaybeRollDay()
  {
   datetime today=DayStart(TimeCurrent());
   if(today!=g_dayStart) ResetDay();
  }

bool InTradingWindow()
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   int h=dt.hour;
   if(InpTradingStartHour<=InpTradingEndHour)
      return (h>=InpTradingStartHour && h<InpTradingEndHour);
   // wrap midnight (not typically needed on 24/7 V75)
   return (h>=InpTradingStartHour || h<InpTradingEndHour);
  }

bool IsFlattenHour()
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   return (dt.hour==InpFlattenHour);
  }

//==================================================================
// POSITIONS
//==================================================================
int CountMyPositions()
  {
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong tk=PositionGetTicket(i);
      if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      n++;
     }
   return n;
  }

void CloseAllMyPositions(const string why)
  {
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong tk=PositionGetTicket(i);
      if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      g_trade.PositionClose(tk);
      Log(StringFormat("Closed #%I64u (%s)",tk,why));
     }
  }

//==================================================================
// EXECUTION
//==================================================================
bool OpenMarket(const int dir,const double lot,const double sl,const double tp,const string comment)
  {
   if(dir==0 || lot<=0) return false;
   ENUM_ORDER_TYPE type=(dir>0)?ORDER_TYPE_BUY:ORDER_TYPE_SELL;
   double slAdj=sl, tpAdj=tp;
   bool triedIOC=false;

   for(int attempt=0;attempt<=InpOrderRetries;attempt++)
     {
      double price=(dir>0)?Ask_():Bid_();
      EnforceStops(type,price,slAdj,tpAdj);
      double sN=NormalizePrice(slAdj), tN=NormalizePrice(tpAdj);

      bool ok=(dir>0)
              ? g_trade.Buy(lot,_Symbol,price,sN,tN,comment)
              : g_trade.Sell(lot,_Symbol,price,sN,tN,comment);
      if(ok && g_trade.ResultRetcode()==TRADE_RETCODE_DONE) return true;

      uint rc=g_trade.ResultRetcode();
      if(rc==TRADE_RETCODE_INVALID_FILL && !triedIOC)
        {
         g_trade.SetTypeFilling(ORDER_FILLING_IOC);
         triedIOC=true; continue;
        }
      if(rc==TRADE_RETCODE_REQUOTE || rc==TRADE_RETCODE_PRICE_CHANGED ||
         rc==TRADE_RETCODE_CONNECTION || rc==TRADE_RETCODE_TIMEOUT ||
         rc==TRADE_RETCODE_PRICE_OFF || rc==TRADE_RETCODE_REJECT)
        { Sleep(250); continue; }
      Log(StringFormat("Open failed rc=%u %s",rc,g_trade.ResultRetcodeDescription()));
      return false;
     }
   return false;
  }

//==================================================================
// TRADE MANAGEMENT (BE, trail)
//==================================================================
void ManageOpenPositions()
  {
   // BE/trailing intentionally disabled in overnight mode -- intraday noise kills multi-day winners.
   // Partial-close is allowed in overnight mode (locks in profit without preventing the runner).
   bool useBreakeven=(InpUseBreakeven && !InpHoldUntilEOD && !InpAllowOvernight);
   bool useTrailing =(InpUseTrailing  && !InpHoldUntilEOD && !InpAllowOvernight);
   bool usePartial  =(InpPartialCloseAtR>0.0 && !g_partialClosed);
   if(!(useBreakeven || useTrailing || usePartial)) return;
   double atr=IndVal(h_atr_sig,0,1); if(atr==EMPTY_VALUE || atr<=0) return;

   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong tk=PositionGetTicket(i);
      if(tk==0) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;

      long    type =PositionGetInteger(POSITION_TYPE);
      double  entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double  sl   =PositionGetDouble(POSITION_SL);
      double  tp   =PositionGetDouble(POSITION_TP);
      double  vol  =PositionGetDouble(POSITION_VOLUME);
      double  price=(type==POSITION_TYPE_BUY)?Bid_():Ask_();

      double R_price=MathAbs(entry-sl); if(R_price<=0) continue;
      double rNow=(type==POSITION_TYPE_BUY)
                   ? (price-entry)/R_price
                   : (entry-price)/R_price;

      // Partial close -- fires once per position when rNow crosses the threshold.
      // Sized off the recorded initial volume so the close is exactly half regardless of prior modifications.
      if(usePartial && rNow>=InpPartialCloseAtR)
        {
         double base=(g_initialPositionVolume>0.0)?g_initialPositionVolume:vol;
         double half=NormalizeLot(base*0.5);
         if(half>=VolMin_() && half<vol)
           {
            if(g_trade.PositionClosePartial(tk,half))
              {
               g_partialClosed=true;
               Log(StringFormat("Partial-close %.3f lot at rNow=%.2fR (entry=%.2f price=%.2f)",
                                half,rNow,entry,price));
              }
           }
         else
           {
            // Volume too small to split -- mark done to avoid retrying every tick.
            g_partialClosed=true;
           }
        }

      double newSL=sl;
      if(useBreakeven && rNow>=InpBETriggerR)
        {
         double beSL=(type==POSITION_TYPE_BUY)
                     ? entry+InpBEOffsetR*R_price
                     : entry-InpBEOffsetR*R_price;
         if(type==POSITION_TYPE_BUY  && (sl<=0 || beSL>sl)) newSL=beSL;
         if(type==POSITION_TYPE_SELL && (sl<=0 || beSL<sl)) newSL=beSL;
        }
      if(useTrailing)
        {
         double trailSL=(type==POSITION_TYPE_BUY)
                        ? price - InpTrailAtrMult*atr
                        : price + InpTrailAtrMult*atr;
         if(type==POSITION_TYPE_BUY  && trailSL>newSL) newSL=trailSL;
         if(type==POSITION_TYPE_SELL && (newSL<=0 || trailSL<newSL)) newSL=trailSL;
        }
      if(newSL!=sl && newSL>0)
        {
         double sN=NormalizePrice(newSL);
         double tN=NormalizePrice(tp);
         ENUM_ORDER_TYPE ot=(type==POSITION_TYPE_BUY)?ORDER_TYPE_BUY:ORDER_TYPE_SELL;
         EnforceStops(ot,price,sN,tN);
         if(sN!=sl) g_trade.PositionModify(tk,sN,tN);
        }
     }
  }

//+------------------------------------------------------------------+
//| PASS-2: Pyramiding manager (longs only)                          |
//| When a long position is already open and price has moved          |
//| InpPyramidAddAtPct against the last entry, add another 0.01-unit, |
//| provided the regime signal is still valid. Aggregate floating P/L |
//| kill switch closes the whole group at InpPyramidAggregateMaxLossPct|
//+------------------------------------------------------------------+
double GroupFloatingPnLPct()
  {
   // Compute the position-group floating P/L as a single % of average entry.
   int n=ArraySize(g_groupEntries);
   if(n<=0 || g_positionSide==0) return 0.0;
   double sumEntry=0.0;
   for(int i=0;i<n;i++) sumEntry+=g_groupEntries[i];
   double avgEntry=sumEntry/n;
   double cur = (g_positionSide>0)?Bid_():Ask_();
   if(cur<=0.0 || avgEntry<=0.0) return 0.0;
   if(g_positionSide>0) return (cur - avgEntry)/avgEntry * 100.0;
   else                 return (avgEntry - cur)/avgEntry * 100.0;
  }

void TryPyramidAdd()
  {
   if(!InpEnablePyramidLong) return;
   if(g_positionSide<=0) return;                          // longs only
   if(g_groupAddCount >= InpPyramidMaxAdds) return;       // capacity reached
   if(g_positionEntryPrice<=0.0) return;
   if(CountMyPositions()<=0) return;
   if(ArraySize(g_groupEntries)<=0) return;               // safety: group state not initialized

   // Aggregate kill switch -- closes whole group if floating P/L is too negative
   double groupPnLPct=GroupFloatingPnLPct();
   if(InpPyramidAggregateMaxLossPct<0.0 && groupPnLPct <= InpPyramidAggregateMaxLossPct)
     {
      Log(StringFormat("PYRAMID aggregate-kill: groupPnL=%.2f%% <= %.2f%%",groupPnLPct,InpPyramidAggregateMaxLossPct));
      CloseAllMyPositions(StringFormat("aggregate-kill %.2f%%",groupPnLPct));
      return;
     }

   // Trigger: price has moved InpPyramidAddAtPct adverse from last entry
   int lastIdx=ArraySize(g_groupEntries)-1;
   double lastEntry = g_groupEntries[lastIdx];
   if(lastEntry<=0.0) return;
   double ask=Ask_();
   if(ask<=0.0) return;
   double adversePct = (ask - lastEntry)/lastEntry * 100.0;   // <0 means price below last entry
   if(adversePct > InpPyramidAddAtPct) return;                // not yet far enough adverse

   // Verify regime is still valid (cheap re-check -- use trailing 30d). Don't pyramid into a regime change.
   double trailRet=TrailingReturnCached(InpRegimeLookbackDays);
   if(trailRet==EMPTY_VALUE) return;
   double oversold = -MathAbs(InpRegimeOversoldPct)/100.0;
   if(trailRet > oversold) return;   // regime is no longer oversold

   // Use the same lot size as initial entry (read from g_initialPositionVolume)
   double addLot = (g_initialPositionVolume>0.0)?g_initialPositionVolume:0.01;
   addLot = NormalizeLot(addLot);
   if(addLot<=0.0) return;

   double atr=IndVal(h_atr_sig,0,1);
   if(atr==EMPTY_VALUE || atr<=0) return;

   // New leg uses an independent SL. When MFE-trail is active (longs, overnight mode), widen the
   // broker SL so the trail's hard-SL fires first -- matches fresh-entry behavior. Otherwise use
   // the standard ATR-based SL.
   double newSl = ask - g_eff_core_sl*atr;
   double newTp = 0.0;
   bool trailActiveLong = (InpUseMfeTrailLong && InpAllowOvernight);
   if(trailActiveLong)
     {
      double trailSafetySl = ask * (1.0 - (InpMfeHardSlPct + 3.0)/100.0);
      if(trailSafetySl < newSl) newSl = trailSafetySl;
     }
   if(!trailActiveLong && InpUseTakeProfit)
      newTp = ask + g_eff_core_tp*atr;

   Log(StringFormat("PYRAMID add #%d: lastEntry=%.2f cur=%.2f adverse=%.2f%% trail30=%.2f%% lot=%.3f",
                    g_groupAddCount+1,lastEntry,ask,adversePct,trailRet*100.0,addLot));

   if(OpenMarket(+1,addLot,newSl,newTp,InpTradeComment+"-pyr"))
     {
      g_groupAddCount++;
      int oldSize=ArraySize(g_groupEntries);
      ArrayResize(g_groupEntries,oldSize+1);
      g_groupEntries[oldSize]=ask;
      Log(StringFormat("PYRAMID added: legs=%d/%d",g_groupAddCount,InpPyramidMaxAdds));
     }
  }

//+------------------------------------------------------------------+
//| PASS-2: MFE-trail manager for longs                              |
//| CSV evidence: long MFE median +16.91% but final +7.49% -- half    |
//| the move is given back. Trail-40% from MFE (after MFE>=+5%)      |
//| captures the bulk while preserving runner upside. Hard SL at     |
//| -10% closes the rare deep-dip losers.                            |
//|                                                                  |
//| Only fires for long positions (PHR_CARRY_REGIME_REVERT*).        |
//| Uses g_positionEntryPrice (set when position opened).            |
//+------------------------------------------------------------------+
void ManageMfeTrailLong()
  {
   if(!InpUseMfeTrailLong) return;
   if(g_positionSide<=0) return;             // Long only
   if(g_positionEntryPrice<=0.0) return;
   if(CountMyPositions()<=0) return;

   double bid=Bid_();
   if(bid<=0.0) return;
   // Use group average entry if pyramided (Pass-2). Falls back to first leg for single-position case.
   int n=ArraySize(g_groupEntries);
   double avgEntry=g_positionEntryPrice;
   if(n>0)
     {
      double s=0.0;
      for(int i=0;i<n;i++) s+=g_groupEntries[i];
      avgEntry=s/n;
     }
   double pnlPct=(bid - avgEntry) / avgEntry * 100.0;

   // Track MFE
   if(pnlPct > g_positionMfePct) g_positionMfePct = pnlPct;

   // Hard SL in % terms (independent of broker SL -- fires earlier on intraday spikes against position)
   if(InpMfeHardSlPct>0.0 && pnlPct <= -InpMfeHardSlPct)
     {
      Log(StringFormat("MFE-trail HARD SL: pnl=%.2f%% <= -%.2f%% mfe=%.2f%%",
                       pnlPct,InpMfeHardSlPct,g_positionMfePct));
      CloseAllMyPositions(StringFormat("mfe-hardSL %.2f%%",pnlPct));
      return;
     }

   // MFE-trail activates only after we've reached the min MFE threshold.
   if(g_positionMfePct < InpMfeTrailMinPct) return;

   double retraceTarget = g_positionMfePct * (1.0 - InpMfeTrailRetracePct/100.0);
   if(pnlPct < retraceTarget)
     {
      Log(StringFormat("MFE-trail EXIT: pnl=%.2f%% retraced past target=%.2f%% (mfe=%.2f%%, retrace=%.0f%%)",
                       pnlPct,retraceTarget,g_positionMfePct,InpMfeTrailRetracePct));
      CloseAllMyPositions(StringFormat("mfe-trail %.2f%% of %.2f%%",pnlPct,g_positionMfePct));
     }
  }

//==================================================================
// SIGNAL LOGIC
//==================================================================
// Core drift-carry signal (long-only, time-based, volatility-gated)
bool EvaluateCore(int &dir,double &entry,double &sl,double &tp,string &reason)
  {
   dir=0; reason="";
   if(!InpEnableDriftCore){ reason="core disabled"; return false; }

   double atr=IndVal(h_atr_sig,0,1);
   if(atr==EMPTY_VALUE)
     { reason="atr EMPTY"; return false; }
   if(atr<=0){ reason="atr<=0"; return false; }

   // Optional vol-skip. Research shows V75 has weak/no volatility clustering, so this is off by default.
   double realized=0.0;
   double ratio=0.0;
   if(InpUseVolatilityGate)
     {
      realized=RealizedSigmaM15(InpRealizedVolBars);
      ratio=(g_theoretical_sigma_m15>0)?realized/g_theoretical_sigma_m15:0;
      if(ratio>g_eff_vol_skip)
        { reason=StringFormat("vol regime %.2fx",ratio); return false; }
     }

   double spreadAtrPct=SpreadAtrPct(atr);
   if(InpMaxSpreadAtrPct>0.0 && spreadAtrPct>InpMaxSpreadAtrPct)
     { reason=StringFormat("spread %.2f%% ATR > %.2f%%",spreadAtrPct,InpMaxSpreadAtrPct); return false; }

   entry=Ask_();
   if(entry<=0.0)
     { reason="ask<=0"; return false; }

   double dipAtr=0.0;
  double regimeRet=EMPTY_VALUE;
  int signalSide=+1;   // +1 = long, -1 = short. Default is long for non-short-aware models.

  if(InpCarryModel==PHR_CARRY_PERIODIC && !PeriodicEntryDue(reason))
    return false;

  if(InpCarryModel==PHR_CARRY_MOMENTUM && !MomentumCarrySignal(entry,reason))
    return false;

  if(InpCarryModel==PHR_CARRY_REGIME_REVERT && !RegimeRevertSignal(entry,reason,regimeRet))
    return false;

  // PASS-2: REGIME_REVERT_BOTH dispatches long or short based on which signal fires.
  if(InpCarryModel==PHR_CARRY_REGIME_REVERT_BOTH)
    {
     string longReason="", shortReason="";
     double longRet=EMPTY_VALUE, shortRet=EMPTY_VALUE;
     // Try long first (asymmetric: longs preferred when both could be valid -- they're rare overlap).
     // Use Ask for long entry.
     if(RegimeRevertSignal(Ask_(),longReason,longRet))
       {
        signalSide=+1;
        regimeRet=longRet;
        entry=Ask_();
       }
     else if(RegimeRevertShortSignal(Bid_(),shortReason,shortRet))
       {
        signalSide=-1;
        regimeRet=shortRet;
        entry=Bid_();
       }
     else
       {
        reason=StringFormat("regime_both: L[%s] S[%s]",longReason,shortReason);
        return false;
       }
    }

  if(InpCarryModel==PHR_CARRY_DIP_BUY && InpDipAtr>0.0)
     {
      if(g_dayBarCount<InpDipWarmupBars)
        {
         reason=StringFormat("dip warmup %d/%d bars",g_dayBarCount,InpDipWarmupBars);
         return false;
        }

      if(g_dayHigh<=0.0 || g_dayHigh<entry)
         g_dayHigh=entry;

      dipAtr=(g_dayHigh-entry)/atr;
      if(dipAtr<InpDipAtr)
        {
         reason=StringFormat("dip %.2fATR < %.2fATR",dipAtr,InpDipAtr);
         return false;
        }
      if(InpMaxDipAtr>0.0 && dipAtr>InpMaxDipAtr)
        {
         reason=StringFormat("dip %.2fATR > %.2fATR",dipAtr,InpMaxDipAtr);
         return false;
        }
      if(InpRequireBounce && !LastClosedBarIsBullishBounce())
        { reason="bounce missing"; return false; }
     }

    // Side-aware SL/TP (Pass-2). Default to long behavior; flip for shorts.
    double effSlAtr=g_eff_core_sl;
    double effTpAtr=g_eff_core_tp;

    // PASS-3+ ADAPTIVE TP: scale TP by signal strength when REGIME_REVERT(_BOTH) is active.
    // Deeper regime = bigger expected reversion = bigger TP target.
    // CSV: trail30<=-25% reverts +12% avg, trail30<=-30% reverts +21% avg.
    if(InpUseAdaptiveTp && InpAdaptiveTpMultiplier>0.0 &&
       (InpCarryModel==PHR_CARRY_REGIME_REVERT || InpCarryModel==PHR_CARRY_REGIME_REVERT_BOTH) &&
       regimeRet!=EMPTY_VALUE)
      {
       double pastThresholdPct;
       if(signalSide>0)
          pastThresholdPct = MathMax(0.0, MathAbs(regimeRet*100.0) - MathAbs(InpRegimeOversoldPct));
       else
          pastThresholdPct = MathMax(0.0, regimeRet*100.0 - MathAbs(InpRegimeOverboughtPct));
       double tpBoost = pastThresholdPct * InpAdaptiveTpMultiplier;
       effTpAtr = effTpAtr + tpBoost;
       if(InpAdaptiveTpMaxAtr>0.0 && effTpAtr>InpAdaptiveTpMaxAtr) effTpAtr = InpAdaptiveTpMaxAtr;
      }

    if(signalSide<0)
      {
       // Use short-side overrides if user set them, else fall back to long defaults (symmetric).
       if(InpShortSLAtr>0.0) effSlAtr=InpShortSLAtr;
       if(InpShortTPAtr>0.0 && !InpUseAdaptiveTp) effTpAtr=InpShortTPAtr;
       else if(InpShortTPAtr>0.0 && InpUseAdaptiveTp)
         {
          // Adaptive TP already computed above. Use the larger of short-side override and adaptive.
          if(InpShortTPAtr > effTpAtr) effTpAtr = InpShortTPAtr;
         }
       sl=entry + effSlAtr*atr;  // short SL above entry
       if(!InpUseTakeProfit)        tp=0.0;
       else if(InpAllowOvernight)   tp=entry - effTpAtr*atr;  // wide TP below
       else if(InpHoldUntilEOD)     tp=0.0;
       else                         tp=entry - effTpAtr*atr;
      }
    else
      {
       sl=entry - effSlAtr*atr;
       // PASS-2: when MFE-trail is on, widen the broker SL so the trail manager's hard-SL fires
       // FIRST. Otherwise the ATR-based broker SL (typically ~6.7% for BALANCED) fires before the
       // MFE-trail hard-SL (10%), making the trail logic dead code. Broker SL becomes the
       // catastrophic-only safety net at (MfeHardSlPct + 3%) below entry.
       bool useTrail = (InpUseMfeTrailLong && InpAllowOvernight);
       if(useTrail)
         {
          double trailSafetySl = entry * (1.0 - (InpMfeHardSlPct + 3.0)/100.0);
          if(trailSafetySl < sl) sl = trailSafetySl;  // pick the wider (lower) SL
          tp = 0.0;  // disable broker TP -- MFE-trail manages the exit
         }
       else if(!InpUseTakeProfit)   tp=0.0;
       else if(InpAllowOvernight)   tp=entry + effTpAtr*atr;
       else if(InpHoldUntilEOD)     tp=0.0;
       else                         tp=entry + effTpAtr*atr;
      }
   dir=signalSide;
    if(InpCarryModel==PHR_CARRY_DIP_BUY && InpDipAtr>0.0)
      reason=StringFormat("%s dip=%.2fATR dayHigh=%.2f atr=%.2f vol=%.2fx spread=%.2f%%ATR bars=%d tp=%s",
                    CarryModelName(),dipAtr,g_dayHigh,atr,ratio,spreadAtrPct,g_dayBarCount,InpUseTakeProfit?"on":"off");
    else if(InpCarryModel==PHR_CARRY_PERIODIC)
      reason=StringFormat("%s every=%dd atr=%.2f vol=%.2fx spread=%.2f%%ATR tp=%s",
                          CarryModelName(),(InpPeriodicEntryDays<1)?1:InpPeriodicEntryDays,atr,ratio,spreadAtrPct,InpUseTakeProfit?"on":"off");
    else if(InpCarryModel==PHR_CARRY_MOMENTUM)
      reason=StringFormat("%s D1lookback=%d atr=%.2f vol=%.2fx spread=%.2f%%ATR tp=%s",
                          CarryModelName(),(InpMomentumLookbackDays<1)?1:InpMomentumLookbackDays,atr,ratio,spreadAtrPct,InpUseTakeProfit?"on":"off");
    else if(InpCarryModel==PHR_CARRY_REGIME_REVERT)
      {
       double trail7Sig=(InpRegimeTrail7Lookback>0)?TrailingReturnDays(InpRegimeTrail7Lookback):EMPTY_VALUE;
       string trail7Str=(trail7Sig==EMPTY_VALUE)?"n/a":StringFormat("%.2f%%",trail7Sig*100.0);
       string filt7Str=(InpRegimeTrail7LongMinPct<=-99.0)?"off":StringFormat(">=%.1f%%",InpRegimeTrail7LongMinPct);
       reason=StringFormat("%s lookback=%dd trail=%.2f%% trail%d=%s gate<=-%.2f%% trail%dFilt=%s atr=%.2f spread=%.2f%%ATR tp=%s",
                     CarryModelName(),(InpRegimeLookbackDays<1)?1:InpRegimeLookbackDays,
                     regimeRet*100.0,InpRegimeTrail7Lookback,trail7Str,
                     MathAbs(InpRegimeOversoldPct),InpRegimeTrail7Lookback,filt7Str,
                     atr,spreadAtrPct,InpUseTakeProfit?"on":"off");
      }
    else if(InpCarryModel==PHR_CARRY_REGIME_REVERT_BOTH)
      {
       double trail7Sig=(InpRegimeTrail7Lookback>0)?TrailingReturnDays(InpRegimeTrail7Lookback):EMPTY_VALUE;
       string trail7Str=(trail7Sig==EMPTY_VALUE)?"n/a":StringFormat("%.2f%%",trail7Sig*100.0);
       string sideStr=(signalSide>0)?"LONG":"SHORT";
       string filt7Str=(signalSide>0)
                        ?((InpRegimeTrail7LongMinPct<=-99.0)?"off":StringFormat(">=%.1f%%",InpRegimeTrail7LongMinPct))
                        :((InpRegimeTrail7ShortMinPct<=-99.0)?"off":StringFormat(">=%.1f%%",InpRegimeTrail7ShortMinPct));
       reason=StringFormat("%s side=%s lookback=%dd trail=%.2f%% trail%d=%s trail%dFilt=%s atr=%.2f spread=%.2f%%ATR tp=%s",
                     CarryModelName(),sideStr,(InpRegimeLookbackDays<1)?1:InpRegimeLookbackDays,
                     regimeRet*100.0,InpRegimeTrail7Lookback,trail7Str,
                     InpRegimeTrail7Lookback,filt7Str,
                     atr,spreadAtrPct,InpUseTakeProfit?"on":"off");
      }
    else
      reason=StringFormat("%s atr=%.2f vol=%.2fx spread=%.2f%%ATR tp=%s",
                    CarryModelName(),atr,ratio,spreadAtrPct,InpUseTakeProfit?"on":"off");
   return true;
  }

//==================================================================
// LIFECYCLE
//==================================================================
int OnInit()
  {
   if(_Symbol=="" || StringFind(_Symbol,"Volatility 75")<0)
      Log("WARNING: chart symbol is '"+_Symbol+"'. EA was designed for 'Volatility 75 Index'.");

   ResolveProfile(InpMode,g_prof);

   // Profile sets all defaults. User inputs override ONLY when explicitly set (non-zero).
   // This fixes the bug where default non-zero inputs always overrode the profile.
   g_eff_core_sl        = g_prof.core_sl_atr;
   g_eff_core_tp        = g_prof.core_tp_atr;
   g_eff_daily_loss_pct = g_prof.daily_loss_pct;
   g_eff_vol_skip       = g_prof.vol_skip_ratio;
   g_eff_max_trades     = g_prof.max_trades_day;

   // User overrides: only apply when explicitly set to non-zero
   if(InpCoreSLAtr>0.0)     g_eff_core_sl=InpCoreSLAtr;
   if(InpCoreTPAtr>0.0)     g_eff_core_tp=InpCoreTPAtr;
   if(InpDailyLossPct>0.0)  g_eff_daily_loss_pct=InpDailyLossPct;
   if(InpVolSkipRatio>0.0)  g_eff_vol_skip=InpVolSkipRatio;
   if(InpMaxTradesPerDay>0) g_eff_max_trades=InpMaxTradesPerDay;

   // Lot sizing: user fixed lot, optionally profile-scaled.
   g_eff_lot = InpLotSize;
   if(InpAutoScaleLotByMode) g_eff_lot *= g_prof.lot_factor;
   g_eff_lot = NormalizeLot(g_eff_lot);

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints((int)InpSlippagePoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetAsyncMode(false);

   // Only ATR is used -- drift-carry requires no directional indicators
   h_atr_sig = iATR(_Symbol,InpTFSignal,InpATRPeriod);
   if(h_atr_sig==INVALID_HANDLE)
     { Log("ATR indicator init FAILED"); return INIT_FAILED; }

   // Per-M15 theoretical sigma: claimed_ann / sqrt(bars_per_year_M15)
   double bpy_m15 = 365.0*24.0*4.0; // 35040
   g_theoretical_sigma_m15 = InpTheoreticalAnnVol / MathSqrt(bpy_m15);

   // REGIME_REVERT, MOMENTUM, and PERIODIC all require D1 history. Validate up-front so we don't
   // silently block every entry due to missing bars. Force-load D1 by requesting the deepest series
   // we'll read (regime needs trailing-N-day return -- uses iClose at shift 1+lookback).
   int needD1=MathMax(InpRegimeLookbackDays,InpMomentumLookbackDays)+5;
   if(InpCarryModel==PHR_CARRY_REGIME_REVERT ||
      InpCarryModel==PHR_CARRY_REGIME_REVERT_BOTH ||
      InpCarryModel==PHR_CARRY_MOMENTUM)
     {
      double d1[]; ArraySetAsSeries(d1,true);
      int got=CopyClose(_Symbol,PERIOD_D1,0,needD1,d1);
      int barsHave=(int)Bars(_Symbol,PERIOD_D1);
      if(got<needD1 || barsHave<needD1)
        {
         Log(StringFormat("WARNING: only %d/%d D1 bars available -- %s entries will be BLOCKED until history loads. Open the D1 chart for %s in MT5 and re-run.",
             MathMax(got,barsHave),needD1,CarryModelName(),_Symbol));
        }
      else
        {
         Log(StringFormat("D1 history OK: %d bars loaded (needed %d for %s).",
             barsHave,needD1,CarryModelName()));
        }
     }

   ResetDay();

   string exitMode;
   if(InpAllowOvernight)
      exitMode=StringFormat("OVERNIGHT(max%dd)",InpMaxHoldDays>0?InpMaxHoldDays:99);
   else if(InpHoldUntilEOD)
      exitMode="EOD-flatten";
   else
      exitMode=StringFormat("TP=%.2fATR",g_eff_core_tp);

   string trail7FilterStr=(InpRegimeTrail7LongMinPct<=-99.0||InpRegimeTrail7Lookback<=0)
                         ?"off"
                         :StringFormat("trail%d>=%.1f%%",InpRegimeTrail7Lookback,InpRegimeTrail7LongMinPct);
     Log(StringFormat("Ready [%s/%s] lot=%.3f SL=%.2fATR exit=%s tp=%s dailyLoss=%.2f%% maxTrades=%d volGate=%s volSkip=%.2fx regime=%dd/%.1f%%/cool%dd/hi%dd trail7Filt=%s dip=%.2fATR maxDip=%s warmup=%d bounce=%s riskCap=%s spreadCap=%.2f%%ATR partialR=%.2f",
       g_prof.name,CarryModelName(),g_eff_lot,g_eff_core_sl,exitMode,InpUseTakeProfit?"ON":"OFF",
       g_eff_daily_loss_pct,g_eff_max_trades,InpUseVolatilityGate?"ON":"OFF",g_eff_vol_skip,
       (InpRegimeLookbackDays<1)?1:InpRegimeLookbackDays,MathAbs(InpRegimeOversoldPct),
       InpRegimeReentryCooldownDays,InpRegimeRecentHighDays,trail7FilterStr,
       InpDipAtr,
       InpMaxDipAtr>0.0?StringFormat("%.2fATR",InpMaxDipAtr):"off",
       InpDipWarmupBars,
       InpRequireBounce?"YES":"no",
       InpMaxRiskPctPerTrade>0.0?StringFormat("%.2f%%",InpMaxRiskPctPerTrade):"off",
       InpMaxSpreadAtrPct,InpPartialCloseAtR));
   Log(StringFormat("Symbol: point=%.5f tickVal=%.5f volMin=%.3f volStep=%.3f stopsLevel=%d",
       Point_(),SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE),VolMin_(),VolStep_(),(int)StopsLvl_()));
   Log(StringFormat("theoretical sigma M15 = %.6f",g_theoretical_sigma_m15));

   // Log effective SL distance in price units. SL=N ATR is opaque; users care about the absolute
   // distance, especially when the multiplier is very wide (e.g. 20 ATR effectively disables SL
   // and turns max-hold-days into the de-facto loss cutter).
   double atrSample=IndVal(h_atr_sig,0,1);
   if(atrSample!=EMPTY_VALUE && atrSample>0.0)
     {
      double slPts=g_eff_core_sl*atrSample/Point_();
      double tpPts=g_eff_core_tp*atrSample/Point_();
      double slUsdPerLot=slPts*TickVal_();
      Log(StringFormat("Effective stops @ ATR=%.2f: SL=%.0f pts (~%.2f USD per 1.0 lot) | TP=%.0f pts",
          atrSample,slPts,slUsdPerLot,tpPts));
      if(g_eff_core_sl>=15.0)
        Log(StringFormat("NOTE: SL=%.1f ATR is very wide -- max-hold-days is the de-facto loss cutter.",g_eff_core_sl));
     }
   else
     {
      Log(StringFormat("Effective stops will be SL=%.2f x ATR (~%.0f pts at median ATR=344) | TP=%.2f x ATR",
          g_eff_core_sl,g_eff_core_sl*344.0/Point_(),g_eff_core_tp));
     }

   // Pass-2: initialize peak tracker (uses ACCOUNT_BALANCE -- see UpdateDdCircuitBreaker)
   g_peakEquity = AccountInfoDouble(ACCOUNT_BALANCE);
   if(g_peakEquity<=0.0) g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   g_currentDdTier = 0;
   g_ddLockoutUntil = 0;
   ArrayResize(g_groupEntries,0);

   Log(StringFormat("Pass-3 modules: shortSide=%s mfeTrail=%s(min%.1f%%,hardSL%.1f%%) pyramid=%s sizing=%s DDcb=%s startEquity=%.2f",
       InpCarryModel==PHR_CARRY_REGIME_REVERT_BOTH?"BOTH":(InpCarryModel==PHR_CARRY_REGIME_REVERT?"LONG-only":"n/a"),
       InpUseMfeTrailLong?"ON":"off",
       InpMfeTrailMinPct,InpMfeHardSlPct,
       InpEnablePyramidLong?StringFormat("ON(max%d, kill%.0f%%)",InpPyramidMaxAdds,InpPyramidAggregateMaxLossPct):"off",
       InpSizingMode==PHR_SIZE_FIXED?"FIXED":(InpSizingMode==PHR_SIZE_RISK_PCT?StringFormat("RISK %.1f%%",InpRiskPctPerTradeSize):StringFormat("STEP $%.0f",InpEquityStepDollars)),
       InpUseDdCircuitBreaker?StringFormat("T1=%.0f T2=%.0f T3=%.0f",InpDdTier1Pct,InpDdTier2Pct,InpDdTier3Pct):"off",
       g_peakEquity));
   Log(StringFormat("Pass-3 stops: long SL=%.2fATR TP=%.2fATR maxHold=%dd | short SL=%.2fATR TP=%.2fATR maxHold=%dd",
       g_eff_core_sl, g_eff_core_tp, InpMaxHoldDays,
       InpShortSLAtr>0.0?InpShortSLAtr:g_eff_core_sl,
       InpShortTPAtr>0.0?InpShortTPAtr:g_eff_core_tp,
       InpMaxHoldDaysShort));
   Log(StringFormat("Pass-3+ enhancements: adaptiveTP=%s(mult=%.2f,cap%.1fATR) cooldown=%dd(loss)/%dd(win)",
       InpUseAdaptiveTp?"ON":"off",InpAdaptiveTpMultiplier,InpAdaptiveTpMaxAtr,
       InpRegimeReentryCooldownDays,InpRegimeReentryCooldownAfterWinDays));

   // Pass-2: Show what the active preset RECOMMENDS, for user reference.
   string recSizing = (g_prof.rec_sizing_mode==PHR_SIZE_FIXED)?"FIXED"
                    : (g_prof.rec_sizing_mode==PHR_SIZE_RISK_PCT)?StringFormat("RISK %.1f%%",g_prof.rec_risk_pct)
                    : StringFormat("STEP $%.0f",g_prof.rec_equity_step_dollars);
   Log(StringFormat("[%s] Preset recommends: oversold=%.1f%% overbought=%.1f%% trail7L=%.1f%% trail7S=%.1f%% sizing=%s pyramid=%s(max%d)",
       g_prof.name,
       g_prof.rec_oversold_pct,g_prof.rec_overbought_pct,
       g_prof.rec_trail7_long_min_pct,g_prof.rec_trail7_short_min_pct,
       recSizing,
       g_prof.rec_pyramid_enabled?"ON":"off",g_prof.rec_pyramid_max_adds));

   // PASS-3 FIX: capital adequacy check. With 0.01 minimum V75 lot, per-trade $ risk scales with
   // V75 absolute price. Account must be sized to survive at least 3 consecutive losses without
   // breaching the 30% DD ceiling, otherwise the DD circuit breaker locks out trading.
   double curBid = Bid_();
   double curEqInit = AccountInfoDouble(ACCOUNT_EQUITY);
   if(curBid>0.0 && atrSample!=EMPTY_VALUE && atrSample>0.0 && curEqInit>0.0)
     {
      double worstSlAtr = MathMax(g_eff_core_sl, InpShortSLAtr>0.0?InpShortSLAtr:g_eff_core_sl);
      double slPriceDistance = worstSlAtr * atrSample;
      double tickSizeLocal = TickSize_();
      double tickValueLocal = TickVal_();
      if(tickSizeLocal>0.0 && tickValueLocal>0.0)
        {
         double slUsdPer001Lot = (slPriceDistance / tickSizeLocal) * tickValueLocal * 0.01;
         double recommendedMin = slUsdPer001Lot * 6.0;
         double pctOfEquity = slUsdPer001Lot / curEqInit * 100.0;
         Log(StringFormat("CAPITAL CHECK: worst-case loss @ 0.01 lot ~ $%.2f (%.1f%% of $%.2f equity). Safe minimum equity: $%.0f.",
             slUsdPer001Lot, pctOfEquity, curEqInit, recommendedMin));
         if(curEqInit < recommendedMin)
           {
            Log("[!] INSUFFICIENT CAPITAL [!]");
            Log(StringFormat("[!] Equity $%.2f is below recommended $%.0f. Per-trade risk is %.1f%% of equity.",curEqInit,recommendedMin,pctOfEquity));
            Log("[!] A typical 2-3 loss streak will breach the 30% DD ceiling and lock out trading.");
            Log(StringFormat("[!] Options: (1) deposit to $%.0f+, (2) tighten InpCoreSLAtr below %.1f, (3) demo only.",recommendedMin,g_eff_core_sl));
           }
         else
           {
            Log(StringFormat("[OK] Capital sufficient: equity $%.2f >= safe minimum $%.0f.",curEqInit,recommendedMin));
           }
        }
     }

   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   IndicatorRelease(h_atr_sig);
  }

void OnTick()
  {
   MaybeRollDay();
   UpdateDayHigh();
   ManageOpenPositions();
   ManageMfeTrailLong();   // Pass-2: long-side trail-40%-of-MFE exit + hard SL

   // Pass-2: rolling drawdown circuit breaker. Updates g_peakEquity and may set g_ddLockoutUntil.
   double curEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   double ddSizingMult = UpdateDdCircuitBreaker(curEquity);

   // Max hold days: force-close if position held too long. Side-aware (Pass-2): shorts have a tighter limit.
   if(InpAllowOvernight && g_positionOpenTime>0 && CountMyPositions()>0)
     {
      int effMaxHold = (g_positionSide<0 && InpMaxHoldDaysShort>0) ? InpMaxHoldDaysShort : InpMaxHoldDays;
      if(effMaxHold>0)
        {
         int daysHeld=(int)((TimeCurrent()-g_positionOpenTime)/86400);
         if(daysHeld>=effMaxHold)
           {
            CloseAllMyPositions(StringFormat("max hold %d days (%s)",daysHeld,g_positionSide<0?"SHORT":"LONG"));
            g_positionOpenTime=0;
            g_positionSide=0;
            return;
           }
        }
     }

   // EOD flatten -- skipped when InpAllowOvernight is true
   if(!InpAllowOvernight && IsFlattenHour() && CountMyPositions()>0)
     {
      CloseAllMyPositions("EOD flatten");
      return;
     }

   // Daily loss cap is intraday discipline only. In overnight mode, floating multi-day drawdown
   // is expected and should be handled by the position SL / max-hold logic instead.
   if(!InpAllowOvernight)
     {
      double eq=AccountInfoDouble(ACCOUNT_EQUITY);
      double dayPnLPct=(eq-g_dayStartEquity)/MathMax(1.0,g_dayStartEquity)*100.0;
      if(dayPnLPct<=-g_eff_daily_loss_pct)
        {
         if(!g_dailyLockout)
           {
            Log(StringFormat("DAILY LOSS LOCKOUT at %.2f%% (%.2f)",dayPnLPct,eq-g_dayStartEquity));
            CloseAllMyPositions("daily loss cap");
            g_dailyLockout=true;
           }
         return;
        }
      if(g_dailyLockout) return;
     }

   if(!InTradingWindow()) return;
   if(!CanOpenBeforeFlatten()) return;
   if(SpreadPts_()>InpMaxSpreadPoints) return;

   // Pass-2: DD circuit breaker lockout -- no new entries while frozen. Pyramids are blocked too
   // because adding risk during drawdown contradicts the circuit breaker's purpose.
   if(IsDdLockoutActive()) return;

   // PYRAMID ADDS (Pass-2): If a position is already open, try to pyramid BEFORE the tradesToday
   // cap. Pyramids are part of the existing trade group and should not be blocked by daily limits.
   if(CountMyPositions()>0)
     {
      TryPyramidAdd();
      return;
     }

   // Fresh-entry gates apply only when no position is open.
   if(g_tradesToday>=g_eff_max_trades) return;

   // Post-loss cooldown
   if(InpCooldownMinutesAfterLoss>0 && g_lastLossTime>0 &&
      (TimeCurrent()-g_lastLossTime)<InpCooldownMinutesAfterLoss*60) return;

   // Evaluate once per M15 bar close
   datetime bar=iTime(_Symbol,InpTFSignal,0);
   if(bar==g_lastSignalBar) return;
   g_lastSignalBar=bar;
   g_dayBarCount=ClosedBarsSinceDayStart();

   // Evaluate drift-carry signal
   int dir=0; double entry=0,sl=0,tp=0; string reason="";
   bool have=false;
   if(EvaluateCore(dir,entry,sl,tp,reason)) have=true;
   else Log("CORE skip: "+reason);
   if(!have) return;

   // PASS-2: compute auto-scaled lot from current equity using the ACTUAL SL distance of this trade,
   // then apply DD-circuit-breaker sizing multiplier (1.0 normally, 0.5 in Tier-1 drawdown).
   double slDist = MathAbs(entry - sl);
   double basedLot = ComputeAutoLot(g_eff_lot, curEquity, entry, slDist);
   basedLot = NormalizeLot(basedLot * ddSizingMult);
   double execLot = CapLotByRisk(basedLot, slDist);
   if(execLot<=0.0)
     {
      Log("SIGNAL skipped: risk cap reduced lot below broker minimum");
      return;
     }

   // PASS-3+: per-trade $ risk visibility -- shows ACTUAL dollar exposure for this trade.
   double slDistanceForLog = MathAbs(entry - sl);
   double tickSizeLog = TickSize_();
   double tickValLog = TickVal_();
   double slUsdAtExec = 0.0;
   double slPctOfEquity = 0.0;
   if(tickSizeLog>0.0 && tickValLog>0.0)
     {
      slUsdAtExec = (slDistanceForLog/tickSizeLog) * tickValLog * execLot;
      slPctOfEquity = (curEquity>0)?(slUsdAtExec/curEquity*100.0):0.0;
     }
   Log(StringFormat("SIGNAL dir=%+d entry=%.2f sl=%.2f tp=%.2f lot=%.3f risk=$%.2f (%.1f%% of $%.2f) (base=%.3f ddx=%.2f) [%s]",
                    dir,entry,sl,tp,execLot,slUsdAtExec,slPctOfEquity,curEquity,basedLot,ddSizingMult,reason));
   if(OpenMarket(dir,execLot,sl,tp,InpTradeComment))
     {
      g_tradesToday++;
      g_positionOpenTime=TimeCurrent();
      g_lastEntryTime=TimeCurrent();
      g_partialClosed=false;
      g_initialPositionVolume=execLot;
      // Pass-2: track position side, entry price, reset MFE, init pyramid group.
      g_positionSide=dir;
      g_positionEntryPrice=entry;
      g_positionMfePct=0.0;
      ArrayResize(g_groupEntries,1);
      g_groupEntries[0]=entry;
      g_groupAddCount=0;
      int effMax = (dir<0 && InpMaxHoldDaysShort>0) ? InpMaxHoldDaysShort : InpMaxHoldDays;
      Log(StringFormat("Trade #%d opened today side=%s (overnight=%s maxHold=%dd)",
          g_tradesToday,dir>0?"LONG":"SHORT",InpAllowOvernight?"YES":"no",effMax));
     }
  }

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest     &req,
                        const MqlTradeResult      &res)
  {
   if(trans.type!=TRADE_TRANSACTION_DEAL_ADD) return;
   ulong dealTicket=trans.deal;
   if(dealTicket==0 || !HistoryDealSelect(dealTicket)) return;
   if(HistoryDealGetInteger(dealTicket,DEAL_MAGIC)!=InpMagic) return;
   long entry=HistoryDealGetInteger(dealTicket,DEAL_ENTRY);
   if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY) return;

   double profit=HistoryDealGetDouble(dealTicket,DEAL_PROFIT)
               + HistoryDealGetDouble(dealTicket,DEAL_SWAP)
               + HistoryDealGetDouble(dealTicket,DEAL_COMMISSION);

   // Distinguish a partial-close OUT from a final OUT -- only treat the latter as the position closing.
   bool fullClose=(CountMyPositions()==0);
   if(fullClose)
     {
      Log(StringFormat("Position closed P/L=%.2f side=%s adds=%d",profit,g_positionSide>0?"LONG":(g_positionSide<0?"SHORT":"-"),g_groupAddCount));
      g_positionOpenTime=0;
      g_lastExitTime=TimeCurrent();
      g_lastExitWasWin=(profit>0);   // Pass-3+: track for asymmetric cooldown
      g_partialClosed=false;
      g_initialPositionVolume=0.0;
      // Pass-2: clear position-group state.
      g_positionSide=0;
      g_positionEntryPrice=0.0;
      g_positionMfePct=0.0;
      g_groupAddCount=0;
      ArrayResize(g_groupEntries,0);
      if(profit<0) g_lastLossTime=TimeCurrent();
     }
   else
     {
      Log(StringFormat("Partial deal closed P/L=%.2f (position still open)",profit));
      if(profit<0) g_lastLossTime=TimeCurrent();
     }
  }
//+------------------------------------------------------------------+
