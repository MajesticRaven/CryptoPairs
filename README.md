# Crypto Pairs

Crypto Pairs is a personal iPhone watchlist for Kraken crypto pairs and the VWCE/EUR market price from Yahoo Finance. It includes a Home Screen widget, uses SwiftUI, and requires iOS 17 or later. It runs without a server, account, API key, or third-party libraries.

## Features

- The initial watchlist contains BTC/USD, ETH/USD, NEAR/USD, VWCE/EUR, and NEAR/ETH.
- When the app first reads older settings, it adds VWCE.DE/EUR as the fourth entry and preserves the existing pairs, their identifiers, and the refresh interval. If you remove the ETF, you can add it again by choosing **ETF VWCE** in the editor. The app uses the latest positive VWCE.DE market price in EUR and its Xetra quote timestamp.
- Add, edit, remove, and reorder pairs using the Kraken currency catalog. Search by ticker or by common English and Russian names such as Cardano or Кардано. A new pair starts with an empty base. Duplicate pairs cannot be saved.
- View direct quotes, inverse rates, and cross rates calculated through USD. The app treats USD, USDT, and USDC as distinct currencies.
- Refresh the full watchlist manually or enable automatic refresh while the app is active. Choose 5, 10, 15, 30, or 60 seconds, or set a custom interval.
- The medium widget shows up to four quotes and takes roughly half the height of the large widget, which shows up to six. Use page controls to see the rest of the watchlist. The refresh button works while the app is closed. Larger system text sizes reduce the number of rows to keep prices legible.
- The widget displays pairs on individual cards with full currency labels and a color accent. Prices are green when they rise since the last successful check, red when they fall, and neutral for the first quote or when the price stays the same. Arrows also indicate direction. The refresh button sits next to the timestamp at the bottom.
- A shared cache keeps the last successful price and check time visible when a request fails.
- Tap a pair to open its 24-hour chart. Drag across the chart to inspect prices, or use **Edit** to change the currencies. Tap a widget row to open the corresponding pair by ID. The list opens if that pair has been removed. The widget shows a mini chart when space permits, giving the pair and price priority. Chart color reflects the movement over the available history, while price color reflects the movement since the last successful check.
- The interface supports light and dark appearances, Dynamic Type, large titles, and the system's Liquid Glass presentation.
- The app and widget support English and Russian. English is the default. Choose a language under **Settings → Language**. The app remembers your choice between launches.

The list header reports the latest attempt, including failures. Each price has a receipt time and the widget clock refers to the earliest receipt on the visible page. Times use a 24-hour clock. VWCE also has a separate market timestamp that remains the same after Xetra closes even when a check succeeds. Crypto prices come from the latest trade. Your broker's execution price may differ from the displayed VWCE market price or calculated rate.

Prices normally show up to six decimal places. Small prices below 0.01 use up to seven significant digits and prices below 0.000001 use scientific notation. Chart labels adapt to the vertical range. Calculations and cached prices use full Decimal precision.

The calculator treats one comma or period as a decimal separator in both languages. For example, 1,234 means 1.234 until you choose the displayed whole-number alternative. Use spaces to group thousands. Pasted scientific notation accepts a decimal mantissa and an integer exponent within Decimal range.

## Install on an iPhone

1. Copy `.env.example` to `.env` in the project root. Set `CRYPTOPAIRS_TEAM_ID`, `CRYPTOPAIRS_BUNDLE_ID`, and `CRYPTOPAIRS_APP_GROUP` to your team, app, and App Group identifiers.
2. Open `CryptoPairs.xcodeproj` in Xcode and select the **CryptoPairs** scheme. Xcode loads `.env` through `Config/Signing.xcconfig`.
3. In **Signing & Capabilities**, confirm that **CryptoPairs** and **CryptoPairsWidget** use the same team and App Group. The widget's bundle identifier appends `.widget` to the app's identifier.
4. Select the connected iPhone and press **Command-R**. If prompted on the device, trust the developer and enable Developer Mode.
5. Open the app once to load the catalog and prices.
6. On the Home Screen, touch and hold a blank area, then choose **Edit → Add Widget**. Find **Crypto Pairs / Price Watchlist**, choose a size, and tap **Add Widget**.

To resize an existing widget, touch and hold it and select the medium size. If iOS does not offer a size switch, replace the widget from the gallery. The watchlist and settings are stored in the app. See [Change the widget size in the iPhone User Guide](https://support.apple.com/guide/iphone/iph385473442/ios).

A free Personal Team provisioning profile lasts seven days. Run the same scheme on the iPhone to renew signing. Install over the existing app and keep its bundle identifiers and App Group to preserve your watchlist and settings.

The October 8, 2026 build was installed on an iPhone 15 Pro Max using a profile valid through October 15, 2026.

## Refresh behavior

The app cancels polling and any in-flight app refresh when it becomes inactive. It checks prices when you return, even with periodic refresh disabled.

For more than 50 markets the app reports completed ticker batches. Kraken prices appear together after the ticker results are saved, while the app finishes loading history or waiting for Yahoo. Opening a chart for a priced pair requests only missing or stale candles. It keeps the price, its comparison baseline, and the next automatic price check intact. The price button in details checks all prices. The separate chart action checks only stale candles for this pair. With only VWCE in the list, the main screen shows the next eligible Yahoo check while manual refresh is unavailable.

A dirty custom interval blocks swipe dismissal. Save with Done or explicitly discard the change. The app and widget share a lock for refresh cycles. If a separate process holds it, the app waits up to 30 seconds and the widget up to 8 seconds. These limits apply only to acquiring the lock. The app keeps the watchlist available and the widget reloads any prices already saved by the other process. If there is no progress the widget shows a busy status for up to a minute and requests another cache read after 15 seconds. WidgetKit controls actual timing.

The widget reads the shared cache. If storage is temporarily unavailable, such as before the first unlock, WidgetKit can retry in 30 minutes. The medium and large widgets remember their pages independently. Manual refresh and watchlist changes request a widget reload immediately. Periodic app refresh writes to the cache, then requests one widget reload when the app leaves the foreground. This reduces widget extension work at short polling intervals. The widget refresh button performs a one-off refresh and restores a missing Kraken catalog. Changing pages uses cached data. Widget refresh timing is managed by WidgetKit.

The app stores the previous successful price alongside the current price under a shared file lock. It compares values at full `Decimal` precision before formatting. Errors, repeated writes with the same timestamp, and late responses preserve the last recorded direction. The old cache format remains readable, and changing a pair clears its comparison baseline. Color updates use the existing quotes and refresh schedule. iOS may adjust widget colors in tinted and clear appearances. Arrows and VoiceOver also convey direction.

Automatic and manual Yahoo refreshes share a 30-minute interval across the app and widget. If the first fetch is interrupted before a price arrives, the app allows one retry after five seconds. With a saved quote, an interrupted request keeps its original 30-minute reservation. The app displays the interruption and next eligible time. A successful response clears the warning. The 30-minute interval is configured by the app. After an error, the delay starts at 30 minutes and can grow to one hour. A longer `Retry-After` takes precedence. Upgrades from the old one-minute limit compute the next eligible check from the last attempt using the 30-minute interval. Yahoo limits are independent of Kraken limits. The providers run independently during an active refresh, and partial writes preserve the other provider's quotes and errors. Leaving the app cancels both app requests. When you add VWCE again, the app restores the last received price and its timestamp. ETF refresh uses the same foreground and manual triggers.

Release builds and Xcode Analyze passed for both targets after the Yahoo interval changed to 30 minutes. Local tests covered the shared 1,800-second interval across two storage instances, migration from the old one-minute limit, rejection after 10 minutes, eligibility after 31 minutes, the minimum 30-minute error delay, longer `Retry-After` values, and independence from Kraken. These tests used local responses.

VWCE uses Yahoo's chart endpoint at `/v8/finance/chart/VWCE.DE?interval=1d&range=5d`. A single response provides `regularMarketPrice`, `currency`, `symbol`, and `regularMarketTime`. The app uses the website endpoint directly, whose availability may change. It accepts a positive `Decimal` market price for VWCE.DE in EUR with a valid quote time. HTTP 429 responses honor `Retry-After`. Failures preserve the last successful price and both timestamps. The 30-minute rate limit persists across app updates. The JSON source identifier `yahooAsk` remains for compatibility with existing watchlists. The widget displays the ETF’s quote time when space permits. A market timestamp more than four days old triggers a warning beside the price. This grace period covers weekends and short holidays. The timestamp still refers to the original trade.

Current-price requests are batched by unique underlying market, with up to 50 markets per request. Cross-rate legs are placed together where possible. If receipts differ by over five seconds the rate carries a warning and the timestamp uses the earlier leg. With `U` underlying markets, the number of price requests is `Q = ceil(U / 50)`. If `U > 0`, the interval also allows for one history request per cycle, yielding a minimum of `max(5, 2 × (Q + 1))` seconds. An empty watchlist has a five-second minimum. The app raises the selected interval to the minimum as the watchlist grows. The interval starts after the cycle finishes, so network latency and rate limits can extend the time between checks.

The app loads five-minute history from Kraken's public OHLC endpoint. Each point uses the close time of a completed candle. The first request covers one day. Once the cache covers the start of the window, subsequent requests overlap the cache to account for recent price corrections. Each underlying market needs its own request. Cached history is reused for five minutes, and a normal cycle refreshes at most one stale market. Visible pairs get priority interleaved with oldest-first turns. The list distinguishes queued charts from unavailable history and displays the time of the last plotted point. Large lists may require many cycles to catch up. Opening a chart reuses fresh history or loads up to two underlying markets for the selected pair, including when automatic refresh is off. History ordinarily loads after current prices are saved. An open chart can still refresh history when the current-price request fails without a provider-wide limit. All requests share the same limiter. If OHLC fails or returns no completed candles, the existing history remains visible and the app waits at least two minutes before retrying. History refresh uses the existing refresh cycle.

Inverse and calculated charts use `Decimal` and align points by timestamp. Each history snapshot caches up to 32 calculated series in memory. A market update invalidates only series that depend on the changed points. Older snapshots keep their own results. The chart appends a live quote to the five-minute history when the gap is small and breaks the line across gaps longer than ten minutes. It estimates the price at the start of the 24-hour window by interpolating between adjacent five-minute points, so the change is marked with `≈`. The percentage is hidden if the beginning is missing or the end is stale. Endpoint changes can remain meaningful across gaps longer than ten minutes. Those gaps are labeled and isolated points are drawn separately. The full-day widget label requires continuous coverage on every visible crypto row. Presentation updates at expiry and local midnight read cached data only. The detail screen shows separate check times for the current price and history. Before history loads, the app shows a loading state and the widget displays a dash. The widget recalculates the chart window from cached history for future WidgetKit entries and hides a chart when its window expires.

A shared file-based limiter spaces app and widget requests at least two seconds apart. The app handles Kraken HTTP 429 responses, JSON API errors, and `Retry-After` headers with backoff from 15 to 120 seconds. Kraken limits requests by IP, which other devices may share.

Automatic polling waits for the provider's limit to expire. If all requested prices fail with network errors, retry delays grow from 15 to 120 seconds. A successful fetch restores the configured interval. Manual refresh uses the same API limits. When a catalog update fails or contains malformed rows, the app retains usable routes for those rows and waits two minutes to retry. An expired catalog with a working route can still serve the widget. The widget can repair an unresolved expired route. Two successful ticker responses missing a market activate a fallback. Transport and rate-limit errors do not count as omissions. If Kraken rejects a market, the app refreshes the catalog and uses an available inverse or calculated route. It rechecks the preferred market after the cooldown.

Use a 30- or 60-second interval to reduce network activity. Shorter intervals wake the network more often. Polling runs in the foreground. Actual power consumption depends on the connection and should be measured on a physical device.

## Storage and recovery

Shared snapshots and atomic updates use a separate file lock with a one-second acquisition deadline. If storage is busy, retry after the other writer finishes. Unreadable rate limits pause only the affected provider. The app preserves the original limiter files. Restore a valid budget before retrying.

A readable settings file gets a backup in the same container. After a format error, retry reading or confirm restoration of the verified copy. Restoration keeps a separate copy of the damaged original and rechecks the primary file under lock. A temporary access error alone never triggers replacement.

For up to eight markets the original history cache is retained. Larger lists switch to per-market files named by UUID with an atomic index in history.json. The index is published after the data files. An older reader sees an empty derived cache and can fetch fresh candles. Replacing the index retires its previous files. Widget reads load only the markets needed across the supported text sizes on the current page. Settings, Yahoo source identifiers, quote timestamps in milliseconds and provider reservations retain their existing formats.

## Device verification checklist

Use isolated test data and a test App Group. Repeat in English and Russian, at normal and accessibility text sizes, with VoiceOver.

1. Launch with the timer disabled. Confirm one eligible check on launch, no periodic calls, cancellation in the background and a check on return. Leave a chart open through the ten-minute freshness boundary and midnight. Confirm the change and day labels update without network traffic.
2. Enter 1,23, then 1,234 and 1,2345 at a price of 2,000. Expect 2,460, 2,468 and 2,469. Reverse the calculation and select the whole-number interpretation explicitly. Check tiny prices and the 00, 06, 12 and 18 hour labels.
3. Add a pair, search for ADA and Кардано, try a duplicate and edit a saved pair. Type a 45-second interval and swipe down. Check discard, invalid input, a failed save, retry and reopening.
4. Exercise a stale ETF trade, canceled checks, a missing ticker, repeated omissions, a split cross and old candles. Check warnings, receipt times, chart-only refresh, all-price refresh and successful recovery. Try a damaged budget for each provider separately.
5. On a disposable watchlist, test lock contention and invalid settings. Cancel restoration, retry, then confirm it. Reopen and verify the restored list and the retained damaged file.
6. On both medium and large widgets, check CHILLHOUSE/EUR with a long price, currency and warning. Verify paging in each direction, tap targets, chart gaps, busy status, refresh and row links on cold and warm opens. Remove a linked pair and verify the list fallback. Confirm opening a link while editing keeps the draft intact.

## Project structure and testing

- `CryptoPairsApp` contains the app UI, settings, and foreground polling.
- `CryptoPairsWidget` contains the widget UI and interactive actions.
- `Shared` contains the market catalog, `Decimal` calculations, provider requests, and shared JSON storage with atomic writes and file locking.
- `Shared/Localization` contains language preferences, shared app and widget localization, and `Translations.xcstrings`.

Run the checks from the repository root on macOS. They cover Kraken and Yahoo responses, price and history calculations, cache recovery, rate limiting, app startup, and widget pagination. They also check early quote delivery, chart-only requests, poller release, lock contention, malformed rows, and late responses. The tests use temporary directories and local API responses.

```sh
bash Tests/run.sh
```

### December 12, 2026 verification

The comparison used revision `fc2138f` and the updated working tree on the same Mac, with Swift optimization enabled. In a two-pair fixture with a saved catalog, local ticker and candle responses, and the normal two-second Kraken limiter, the first quotes reached `PriceStore` in 13 ms instead of 2.02 s. Opening the second chart took 2.11 s instead of 4.06 s. The two operations together used one ticker request instead of two. This measured data availability before screen rendering.

The cache benchmark used 2,000 catalog entries and 32 histories with 289 candles each. Each number below is the median of three runs, each reporting the median of seven samples.

| Operation | Before | After |
|---|---:|---:|
| Read a snapshot with a new store instance | 25.8 ms | 26.0 ms |
| Read the same snapshot 100 times with a warm cache | 40.4 ms | 44.1 ms |
| Write one market history and read the updated snapshot | 66.0 ms | 53.2 ms |
| Build 1,000 chart windows from the same USD cross rate | 587.0 ms | 1.1 ms |

Repeated cross-rate windows reuse the aligned closes. The first calculation still performs the timestamp join and decimal conversions. The warm read took about 0.04 ms more per snapshot. History writes still encode the entire JSON file, so their cost increases with the size of the watchlist.

With two store instances sharing a directory, two writers and four readers completed 1,000 quote batch submissions, 40 history updates and 4,000 snapshot reads. The median of three runs fell from 4.72 s to 3.58 s. Each run checked consistent prices across 12 pairs and monotonic updates. File descriptor counts were unchanged at completion. This short test does not measure long-term battery or memory behavior on an iPhone.

All seven local check suites, unsigned Release builds, and Xcode Analyze passed for the relevant targets. Both the device and arm64 simulator builds included the app and widget. CoreSimulator was unavailable for a UI run. The checks used local provider responses.

### November 26, 2026 verification

In a 51-market test, Kraken rejected a batch that included one unknown ticker. The original implementation recorded 51 errors. After the fix, the app fetched 50 prices, loaded the selected valid pair's chart, and deferred the retry for the unknown ticker. Separate scenarios covered app and widget coordination, older settings, cache corruption, and extended provider cooldowns.

Benchmarks ran on a Mac with compiler optimizations and synthetic data.

| Operation | Before | After |
|---|---:|---:|
| Load cached data at launch for 32 pairs with 289 candles per market, median of seven runs | 28.9 ms | 16.2 ms |
| Resolve 5,000 USD cross rates in a catalog of 1,500 markets | 81.1 ms | 4.2 ms |
| Read the catalog, history, and shared state 100 times for 2,000 markets and 3,456 candles | 1.55 s | 0.051 s |

After a ten-minute interruption, fetching five candles produced the same daily history as reloading the full window. These measurements cover Mac execution with synthetic data. Rendering time on a physical iPhone, exchange latency, and battery consumption were outside the benchmark.

The scheme builds both the app and widget extension. To check a simulator build, select the iPhone 15 Pro Max simulator and run **Product → Build** and **Product → Analyze**. For device checks, launch the installed app from its icon with the debugger detached.

On October 8, 2026, an iPhone Release build signed with a Personal Team, a simulator build, and Xcode Analyze all passed. Live API checks covered the market catalog, four initial pairs, direct and inverse rates, USD cross rates, and preservation of previous quotes on Kraken errors. Further checks covered small-value precision, batches of 50, 51, and 151 markets, shared rate limiting, cancellation, settings persistence, pagination, and protection against pairing a price with the wrong symbol when reads and edits overlap. Testing also covered recovery after a market was removed and the cooldown following a catalog error.

The iPhone 15 Pro Max simulator covered the currency picker, light and dark appearances, larger system text, the large widget, five-second polling, and cancellation of requests when the app left the foreground. With a shared 60-second API cooldown, polling left quotes and the limiter state intact and resumed automatically after the cooldown. The simulator session could not exercise the widget's refresh and page buttons. Those controls and launch on a physical iPhone were left for manual checks.

After the redesign, checks covered reversing a pair, searching by Russian currency name, setting a custom interval, and restoring a preset. Widget previews covered six rows with a two-line warning and pagination, including at the largest system text size. On the main screen, today's quotes show a time and older quotes show the full date. VoiceOver also reads the full check timestamp.

After the medium widget was added, Release builds and Xcode Analyze passed for the simulator and device. The iPhone 15 Pro Max simulator gallery showed three rows in light and dark appearances and one paginated row at the largest system text size. Rows express the direction as one unit of the base currency, such as 1 ETH, priced in USD. Calculated prices use `≈`. The footer shows the oldest timestamp among the visible quotes, and VoiceOver reads the full time for each row. General warnings are distinct from a failed refresh for an individual visible quote. The updated build was installed over the existing app on an iPhone 15 Pro Max. An already placed large widget can be switched to medium through the iOS controls.

After charts were added, Release builds and Xcode Analyze passed for devices and simulators. Live Kraken checks covered history for three source markets, reuse of fresh cache entries, both markets needed for NEAR/ETH with auto-refresh off, and the timestamps of completed candles. Local checks covered exact timestamp alignment, inverse and calculated charts, small `Decimal` values, data preservation on errors, old cache compatibility, interval minimums for 0, 1, 50, 51, 100, 101, and 151 markets, interpolation at the start of the 24-hour window, and hiding the percentage for an incomplete or stale window. Simulator checks used live data for the NEAR/USD detail chart and covered light and dark appearances, maximum text size, a medium widget with three mini charts, and its single-row layout at maximum text size. Chart selection gestures and widget controls on a physical iPhone were left for manual testing. The chart build was installed over the existing app. An additional on-device battery measurement was outside this check.

After the compact redesign, Release builds and Xcode Analyze passed again for the simulator and device. The iPhone 15 Pro Max gallery showed three individual cards without a header in light and dark appearances, including green, red, and neutral prices. At the largest system text size, the widget showed one pair per page with its full price and time. The medium widget was placed on a test Home Screen with live prices and mini charts. Local checks covered old JSON, first prices, increases, decreases, unchanged prices, failures, duplicate and late writes, precision with small values, and resetting the baseline after editing a pair. The build was installed over the existing app on an iPhone 15 Pro Max. iOS controls the size of an already placed widget.

Cache reads run off the main thread. The widget reads the saved catalog to resolve chart routes. Formatting uses system `FormatStyle` instances without creating a formatter per row or converting prices from `Decimal` to `Double`. Prices, derived chart points, and percentages use `Decimal`. Rendering coordinates and Swift Charts axes use `Double`. The detail chart's range is computed once per render. Very small numbers use scientific notation to stay visible above zero. In a local formatting microbenchmark, 1,000 price and time formatting operations took about 12 ms after the change, down from about 72 ms before it.

In a 30-second Time Profiler recording of a Release simulator build with four pairs and a ten-second interval, sampled CPU time totaled 283 ms, including 239 ms on the main thread. Time Profiler recorded zero Potential Hangs in that run. Long-running memory and battery measurements on an iPhone were outside the test.

Validation uses local builds and Xcode Analyze. The project currently has no CI or SonarQube quality gate.

The original VWCE version used Ask pricing. Release builds and Xcode Analyze passed for the device and simulator after VWCE/EUR was added. Local checks covered positive EUR Ask values, rejection of Bid and last-trade values, malformed responses, independent provider limits and partial writes, preserving the quote and its timestamp on errors, refresh cancellation, inserting the default fourth row once, and remembering its removal. The iPhone 15 Pro Max simulator gallery showed four rows in the medium widget in light and dark appearances. Maximum system text size showed one row and page controls with the full price and timestamp visible. Gallery prices were demonstration values.

In the original Ask version, a live simulator refresh received HTTP 429 from Yahoo. With an empty cache, the widget showed a dash and warning. Crypto quotes continued to update, and the app deferred the next Yahoo request by at least 15 minutes. A previously saved Ask price stayed visible after later errors. The October 8, 2026 build was installed over the existing app on a connected iPhone 15 Pro Max. Device launch was left for manual verification.

After switching to market pricing on October 8, 2026, the Yahoo chart endpoint returned HTTP 200 for VWCE.DE in EUR, with a price of 171.9 and a market timestamp of 17:35:57 Warsaw time. This matched the market price published by Vanguard. A live simulator request also succeeded, and the price appeared on the card, in its details, and in the medium widget. Repeated manual refreshes and Kraken polling cycles left the Yahoo request timestamp and 30-minute limit intact. Checks covered `Decimal` precision, rejection of invalid currencies, symbols, prices, and timestamps, preservation of both timestamps on errors, older pairs and cache formats, rate limiting, and provider independence. Release builds and Xcode Analyze passed for the device and simulator. The live check used an expired application interval on the test simulator after the provider cooldown had ended. The data and rate limit on the physical phone were untouched. The update was installed over the existing iPhone app. Device launch was left for manual verification.

## App design

The main screen shows individual cards with a currency icon, current price, mini chart, and approximate 24-hour change. The price color and arrow compare the current value with the previous successful check. The chart color reflects movement within the displayed period. Each card shows its last successful check time. If a request fails, the saved price stays visible with a warning. Tap the card to see details. VWCE displays its EUR market price and Xetra quote timestamp in place of an ETF chart.

The manual refresh button sits next to the check time, and the watchlist edit control is in the top bar. Cards draw from cached history and use the existing refresh cycle. At larger text sizes, the price and chart stack vertically. The pair detail screen has separate cards for the current price, daily chart, and data source.

The iPhone 15 Pro Max simulator covered the main screen with live quotes in light and dark appearances, larger and maximum system text sizes, navigation to the full ETH/USD chart, and its colored price card. Release builds and Xcode Analyze passed for both the simulator and device. Battery use on a physical device was outside this visual review.

## October 11, 2026 audit

The audit covered Kraken and Yahoo networking, `Decimal` calculations and formatting, history and chart gaps, shared writes by the app and widget, settings migration, task cancellation, polling, forms, and accessibility. The project still had no third-party dependencies.

### Fixes

- An ETF-only watchlist sleeps until Yahoo is next eligible for refresh. Kraken cooldowns leave Yahoo requests independent, and successful ETF fetches leave Kraken error backoff in place.
- The app rereads the shared cache when it returns to the foreground so widget refreshes show up immediately. Saving settings also refreshes in-memory history.
- **Next Yahoo check** displays the same deadline the limiter enforces. It takes the latest of the 30-minute interval, error backoff, and `Retry-After`, including for the older rate-limit format. When a Yahoo request is skipped for an ETF-only watchlist, the last check time stays the same.
- An older Yahoo market timestamp leaves the newer saved quote in place. The shared cache's last-attempt timestamp is monotonic.
- A Kraken catalog fetch failure marks each affected pair. Its previous price stays visible with a warning.
- Concurrent taps on the widget refresh button reuse the in-flight refresh. Completion reloads all widgets of the same kind.
- Custom refresh intervals are capped at one day. The app applies the same cap to larger values stored by older versions.

### Additions

- In Low Power Mode, automatic crypto refresh runs at most once per minute. The app keeps the chosen interval and restores it when Low Power Mode ends. Manual refresh follows the same API limits. Polling remains foreground-only.
- The pair detail calculator converts between the base and quote currencies using the saved `Decimal` price, excluding fees and without making network requests. It accepts both decimal commas and decimal points, rejects invalid input and overflow, and supports selecting and copying the result.

Release builds and Xcode Analyze passed for the app and widget on both device and simulator targets. The audit used the local acceptance runner with its default mode and the `--audit`, `--yahoo`, `--chart`, `--movement`, `--format`, and `--history-selected` modes. Checks covered live Kraken catalog responses, prices, and errors, both underlying markets for NEAR/ETH, shared cache reads and writes, cancellation, API limits, last-price retention, precision for small values, old settings, and the fixes above. The audit used local checks. Long-running physical iPhone testing and quantitative battery measurements were outside its scope. The Yahoo endpoint remained subject to availability.

Simulator checks covered the calculator in light and dark appearances, including 250 VWCE → 43,215 EUR and 172.86 EUR → 1 VWCE with comma input. Yahoo returned a price of 172.86 EUR with a market timestamp of October 9 at 17:35:52. The check time on October 11 appeared separately, and the next check was scheduled 30 minutes later. Repeated Kraken cycles left the Yahoo limit intact. The price card and next-check date remained legible at larger text sizes. With a ten-second refresh interval configured, the price cache, history, and request budgets remained unchanged during 45 seconds on the Home Screen. The build was installed over the existing app on an iPhone 15 Pro Max on October 11, 2026. Device launch was left for manual verification.

## Official references

- [Kraken AssetPairs](https://docs.kraken.com/api-reference/market-data/get-tradable-asset-pairs)
- [Kraken Ticker](https://docs.kraken.com/api-reference/market-data/get-ticker-information)
- [VWCE.DE on Yahoo Finance](https://finance.yahoo.com/quote/VWCE.DE/)
- [VWCE market price in EUR from Vanguard](https://global.vanguard.com/de-de/investment-products/etf/equities/9679/ftse-all-world-ucits-etf-usd-accumulating)
- [Yahoo Finance exchanges and quote delays](https://help.yahoo.com/kb/SLN2352.html)
- [Kraken OHLC history](https://docs.kraken.com/api-reference/market-data/get-ohlc-data)
- [Swift Charts](https://developer.apple.com/documentation/charts/chart)
- [Kraken public API rate limits](https://support.kraken.com/articles/206548367-what-are-the-api-rate-limits-)
- [Keeping a widget up to date](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)
- [Adding interactivity to widgets](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities)
- [Add widgets on iPhone](https://support.apple.com/guide/iphone/iphb8f1bf206/ios)
- [Change widget sizes on iPhone](https://support.apple.com/guide/iphone/iph385473442/ios)
- [Apple Developer account capabilities for iOS](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)
- [Apple Developer membership and provisioning limits](https://developer.apple.com/support/compare-memberships/)
- [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)
- [Widget rendering in tinted and clear appearances](https://developer.apple.com/documentation/widgetkit/optimizing-your-widget-for-accented-rendering-mode-and-liquid-glass)
