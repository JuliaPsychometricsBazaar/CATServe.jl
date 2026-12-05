# Renovation notes (July 2026)

Goal: get CATServe working against current versions of its dependencies, with
minimal, non-invasive changes. The Bonito-over-Oxygen integration previously
came from an experimental, abandoned branch of Oxygen.jl; it is now provided
by [Bonnie.jl](https://github.com/frankier/Bonnie.jl).

## Dependencies (Project.toml)

- Added **Bonnie** (unregistered, `[sources]` → GitHub `main`). It provides
  the Bonito/Oxygen integration (assets + per-session websockets served
  through the host Oxygen app under `/bonito`).
- **Oxygen** now comes from the `frankier/Oxygen.jl` `http-2` fork branch via
  `[sources]` (the HTTP.jl 2.x port, Oxygen PR pending) — required for
  co-installability with Bonnie, which needs HTTP 2.4+. This also means
  **HTTP 2.5** (was 1.x).
- **AdaptiveTestPlots** comes from GitHub `main` via `[sources]`: the last
  registered release caps Makie at 0.23, while Bonito 5.1 / WGLMakie 0.13
  need Makie 0.24.
- Removed **FlameGraphs**, **ProfileSVG** and the `FlamegraphMiddleware`
  that used them (src/middleware.jl): ProfileSVG is unmaintained and pins
  Colors ≤ 0.12, which is unsatisfiable alongside Makie 0.24. The middleware
  was debug-only tooling and already commented out in debug.jl.
- Removed the leftover `using Requires` (the dependency itself was already
  dropped in an earlier commit).
- Added compat: Bonito 5.1, HTTP 2.4, Oxygen 1.10.
- Resolved stack (highlights): Bonito 5.1, Makie/WGLMakie 0.24/0.13,
  ComputerAdaptiveTesting 0.4.1, FittedItemBanks 0.7.3,
  PsychometricsBazaarBase 0.8.7, RIrtWrappers 0.3.0,
  ItemResponseDatasets 0.2.2.

## Bonito/Oxygen integration → Bonnie (src/CATServe.jl, src/CATServer.jl)

- `@oxidise` → `@oxidize` (spelling deprecated upstream).
- `Oxygen.setup_bonito_connection(CONTEXT[]; setup_all=true)` in `__init__`
  → `Bonnie.setup!(Val(:oxygen); app=@__MODULE__)`, stored in
  `CATServer.BONNIE[]`. Bonnie registers `GET /bonito/assets/{key}` and
  `WS /bonito/ws/{session_id}` through the oxidized module's own routing.
- Bonnie's middleware (which scopes the per-request Bonito page context) must
  wrap every request, so `CATServe.serve` is now a thin wrapper around a new
  `CATServer.serve_cat` that prepends `BONNIE[].middleware` to any
  user-supplied middleware. `run.jl` is unchanged; `debug.jl` no longer
  passes `handler=ws_handler`.
- The hand-rolled `ws_handler` (stream-level websocket upgrade wrapped around
  `Oxygen.Core.stream_handler`) is gone: the current Oxygen has native
  websocket routes, so `/test-ws` is now `@websocket "/test-ws"` and the old
  `@get "/test-ws"` stub was removed. Query params come from
  `ws.handshake_request` (HTTP 2.x renamed the field from `request`).
- `force_asset_server!(NoServer())` calls removed (inspect.jl, summary.jl):
  Bonnie sessions carry their own embedded asset server; the old global
  Bonito asset-server override no longer exists/applies.

## htmx + Bonito session reuse (src/inspect.jl)

The old branch exposed Oxygen's `CONTEXT[].ext[:bonito_connection]` and
`show_html(io, app; parent=...)`. Ported to Bonnie:

- Parent lookup by the `Bonito-Session-ID` header now goes through Bonnie's
  session registry (`Bonnie.lookup(BONNIE[].context.sessions, sid)`).
- Full-page renders use `Bonnie.app_html(app)`; the page's root session id
  (owner of the page websocket) is `Bonnie.CURRENT_PAGE[].root.id` — a Bonnie
  internal, wrapped in `current_root_session_id()`. It is passed to the
  template callback instead of the former `app.session[].id`.
- htmx fragment renders for a live parent session attach a Bonito subsession
  (`Session(parent)` + `Bonito.session_dom`) over the page's existing
  websocket.
- `is_htmx` uses `HTTP.hasheader` instead of Oxygen's `LazyRequest`/`headers`.
- `redirect` now imported from `Oxygen` directly (was `Oxygen.Core.Util`).
- The end-of-test playback plot (summary.jl) renders inside the CAT websocket
  handler, outside any request scope, so it wraps `Bonnie.app_html` in
  `Bonnie.with_bonnie(BONNIE[].context)` and becomes a self-contained root
  session with its own websocket.

## ComputerAdaptiveTesting 0.4 API drift

- `PriorAbilityEstimator` → `PosteriorAbilityEstimator` (CATServer.jl,
  config.jl, inspect.jl).
- `add_response!` moved from `Aggregators` to `Responses`.
- `ExhaustiveSearch1Ply(false)` → `ExhaustiveSearch()` (config.jl).
- Next-item rules are no longer callable: `next_item(responses, item_bank)`
  → `best_item(next_item, responses, item_bank)` (run_cat_ws).
- `CatRecorder` was redesigned around named "requests"
  (`CatRecorder(dims, expected_responses; name=(type=..., estimator=...,
  integrator=..., points=...), ...)`) and is fed with
  `record!(recorder, tracked_responses)` instead of being called. The
  recorder in `run_cat_ws` now requests the posterior/raw ability
  distributions plus the point ability estimate.
- AdaptiveTestPlots' `lh_evolution_interactive` was not updated upstream for
  the new recorder (it reads fields that no longer exist), so the end-of-test
  playback tab now uses `summary_plot(recorder)`, which is the
  current-API equivalent.
- `mirtcat_quadpts` moved to `ComputerAdaptiveTesting.Compat.MirtCAT`
  (inspect.jl).
- `InformationItemCriterion` added to the explicit config.jl imports (it was
  previously picked up implicitly).

## Other dependency API drift

- **OteraEngine** (templating):
  - Template variables must be keyed by `Symbol`; the `otera()` wrapper
    converts the handlers' string-keyed `init` dicts (src/otera.jl).
  - The old `{< julia_code() >}` expression blocks are gone — anything
    parenthesized inside `{{ }}` is treated as an (invalid) `super()` block.
    The single-argument helper calls in `templates/index.html` became filter
    applications (`{{ form.nitems |> render_stacked }}` etc.), and
    `update_templates` registers `render_stacked`/`render_row`/
    `render_options` as OteraEngine filters
    (`register_template_filter` in src/otera.jl). The filters return
    `OteraEngine.SafeString` so that autoescape (which the templates rely on
    via `|> safe`) passes their HTML through.
- **PsychometricsBazaarBase 0.8**: `QuadGKIntegrator` is now keyword-only
  (`QuadGKIntegrator(lo=…, hi=…, order=…)`) — config.jl, CATServer.jl.
- **HTTP 2.x**: `send`/`receive` are no longer exported by
  `HTTP.WebSockets` (imported explicitly); `hasheader`/`header` retained.

## Upstream bug workaround

- PsychometricsBazaarBase 0.8.7 builds its QuadGK segment buffers with
  `[... for _ in Threads.nthreads()]` — iterating the *number*, which yields
  a 0-dimensional array — so any `QuadGKIntegrator` call from a thread with
  `threadid() > 1` throws a BoundsError. `CATServer.fix_pbb_segbufs()`
  (called from `__init__`) rebuilds the buffers with one entry per thread.
  Remove once fixed upstream.

## Datasets / preprocessing

- `preprocess_item_banks.jl`: removed a dead trailing block in
  `dummy_data()` that referenced the loop variable `spec` out of scope
  (UndefVarError as soon as the generator ran past the loop) and yielded
  nothing.
- config.jl no longer loads the serialized datasets into a `const` at
  precompile time (that baked the precompile worker's filesystem view — an
  empty dataset dict — into the package image). `datasets`,
  `datasets_select` and `form` are now globals populated by `init_config()`
  from `__init__`.

## Misc pre-existing bugs fixed along the way

- `run_cat_ws`: the `NextItemError` warning referenced an undefined variable
  (`e` instead of the caught `exc`).
- `handle_ws` parsed the raw `datasets` dict instead of the
  `datasets_select` widget (leftover from the earlier datasets refactor),
  so the CAT websocket flow always failed with a MethodError.
- The `dummy8` datasets carry plain strings as questions, which had no
  prompt/summary methods: added minimal `prompt_html(::AbstractString)`,
  `prompt_ws(ws, ::AbstractString)` (the tester self-reports the boolean
  outcome) and `summarise_task(::AbstractString)` fallbacks so the dummy
  datasets are usable end-to-end.

## Not done / caveats

- The R-based datasets (VocabIQ/MGKT via RIrtWrappers + RCall) still require
  an R setup (`setup_rcondapkg.jl` or system R with mirt/KernSmoothIRT);
  only the `dummy8` datasets were generated and smoke-tested here.
- The Dockerfile is stale (julia:1.9; the project now needs 1.11+ and the
  unregistered `[sources]` deps) and was left untouched.
- `Bonnie.CURRENT_PAGE` is not public Bonnie API; if Bonnie grows a public
  accessor for the page root session id, `current_root_session_id()` should
  switch to it.

## Smoke-tested

Against the `dummy8` datasets: `GET /` (full form renders), `GET /preview`,
`GET /inspect` and `GET /inspect/outcomes` (WGLMakie plots embedded via
Bonnie), the htmx partial-update path with `Bonito-Session-ID` parent-session
reuse (fragment renders as a Bonito subsession), the Bonito session websocket
(`/bonito/ws/{sid}` accepts and holds a connection), static files, Bonito
asset serving, and a complete CAT run over `/test-ws` (3 questions answered,
summary page with recorded playback plot delivered).
