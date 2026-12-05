module CATServer

using Bonito
using Oxygen
@oxidize
using HTTP
using HTTP.WebSockets
using HTTP.WebSockets: send, receive
using JSON3
using WGLMakie
using Bonnie
using PsychometricsBazaarBase
using ComputerAdaptiveTesting
using ComputerAdaptiveTesting.Aggregators: PointAbilityEstimator
using Random
using ItemResponseDatasets: SelectMultipleExact, SelectMultiplePartial, SelectMultiple, PromptedTask, answers
using FittedItemBanks: ItemResponse, ResponseType, item_params, responses
using ComputerAdaptiveTesting.Responses
using ComputerAdaptiveTesting.Responses: add_response!
using ComputerAdaptiveTesting.Aggregators: TrackedResponses, AbilityIntegrator
using ComputerAdaptiveTesting.Sim: NextItemError, record!
using ComputerAdaptiveTesting.NextItemRules: best_item
using FittedItemBanks: BooleanResponse
using AdaptiveTestPlots: CatRecorder, summary_plot, plot_item_bank

export serve_cat

include("./otera.jl")
using .OteraEngineTemplating: otera, register_template_filter
include("./utils.jl")
include("./summary.jl")
include("./widgets.jl")
include("./config.jl")
include("./snippets.jl")
include("./inspect.jl")
include("./middleware.jl")

const TEMPLATE_DIR::String = dirname(Base.source_path()) * "/../templates/"
templates::Dict{String, Any} = Dict()

function update_templates()
    register_template_filter("render_stacked", render_stacked)
    register_template_filter("render_row", render_row)
    register_template_filter("render_options", render_options)
    for (root, dirs, files) in walkdir(TEMPLATE_DIR)
        for fn in files
            if !endswith(fn, ".html")
                continue
            end
            if occursin("base", fn)
                continue
            end
            full_path = joinpath(root, fn)
            path = full_path[length(TEMPLATE_DIR) + 1:end]
            template_compiled = otera(full_path; config=Dict("dir" => TEMPLATE_DIR))
            templates[path] = template_compiled
        end
    end
end

const BONNIE = Ref{Any}(nothing)

function __init__()
    update_templates()
    init_config()

    @info "Setting up Bonnie to serve Bonito through Oxygen"
    BONNIE[] = Bonnie.setup!(Val(:oxygen); app=@__MODULE__)
end

#function __init__()
@get "/" function index()
    return templates["index.html"](
        init=Dict(
            "render_stacked" => render_stacked,
            "render_row" => render_row,
            "form" => form,
            "render_options" => render_options,
            "datasets" => datasets_select,
            "ability_estimation_distribution" => ability_estimation_distribution,
            "ability_estimation" => ability_estimation,
            "ability_tracker" => ability_tracker,
            "next_item_rules" => next_item_rules,
            "termination_conditions" => termination_conditions,
            "integrators" => integrators,
            "optimizers" => optimizers,
        )
    )
end

@get "/test" function test(req)
    query = HTTP.URI(req.target).query
    params = queryparams(req)
    @info "test" params query

    if !haskey(params, "record")
        return templates["test.html"](init=Dict("query" => query, "bonnie_bootstrap" => ""))
    end
    return Bonnie.render_page() do page
        templates["test.html"](
            init=Dict(
                "query" => query * "&bonnie_page=" * Bonnie.page_id(page),
                "bonnie_bootstrap" => Bonnie.head_content(page),
            ),
            headers=["Cache-Control" => "no-store"],
        )
    end
end

#end

function parse_cat_rules(parse)
    abildist = parse(ability_estimation_distribution)
    abilest = parse(ability_estimation)
    lower_bound = parse(form.lower_bound)
    upper_bound = parse(form.upper_bound)
    order = parse(form.integrator_order)
    integrator = parse(integrators, lower_bound, upper_bound, order)
    optimizer = parse(optimizers, lower_bound, upper_bound)
    full_abilest = PointAbilityEstimator(abilest, abildist, integrator, optimizer)
    next_item_rule = parse(next_item_rules, full_abilest, abildist, integrator, optimizer)
    nitems = parse(form.nitems)
    termination_condition = parse(termination_conditions, nitems)
    @info "stuff" abilest abildist full_abilest next_item_rule termination_condition integrator optimizer
    ComputerAdaptiveTesting.CatRules(full_abilest, next_item_rule, termination_condition)
end

function question_progress(question_idx, termination_condition::FixedLength)
    "$(question_idx)/$(termination_condition.num_items)"
end

function question_progress(question_idx, termination_condition)
    "$(question_idx)/?"
end

format_response(::BooleanResponse, value) = value ? "Correct" : "Incorrect"

max_responses(item_bank, termination_condition::FixedLength) = termination_condition.num_items
max_responses(item_bank, termination_condition) = length(item_bank)

function run_cat_ws(ws, rules, item_bank, question_bank, display_prefs)
    (; next_item, termination_condition, ability_estimator, ability_tracker) = rules
    responses = TrackedResponses(
        BareResponses(ResponseType(item_bank)),
        item_bank,
        ability_tracker
    )
    if display_prefs.record
        xs = collect(range(-2.5, 2.5, length=100))
        integrator = AbilityIntegrator(QuadGKIntegrator(lo=-6.0, hi=6.0, order=7))
        dist_ability_est = PosteriorAbilityEstimator(std_normal)
        ability_estimator = MeanAbilityEstimator(dist_ability_est, integrator)
        raw_estimator = LikelihoodAbilityEstimator()
        recorder = CatRecorder(0, max_responses(item_bank, termination_condition);
            posterior_dist=(type=:ability_distribution, estimator=dist_ability_est, integrator=integrator, points=xs),
            raw_dist=(type=:ability_distribution, estimator=raw_estimator, integrator=integrator, points=xs),
            ability=(type=:ability, estimator=ability_estimator),
        )
    else
        recorder = nothing
    end
    response_type = ResponseType(item_bank)
    question_idx = 1
    response = nothing
    while true
        local next_index
        try
            next_index = best_item(next_item, responses, item_bank)
        catch exc
            if isa(exc, NextItemError)
                @warn "Terminating early due to error getting next item" err=sprint(showerror, exc)
                break
            else
                rethrow()
            end
        end
        prog = question_progress(question_idx, termination_condition)
        if display_prefs.results_cont && response !== nothing
            formatted_response = format_response(response_type, response)
            send(ws, "<div id='info'>$(formatted_response)<br>$(prog)</div>")
        else
            send(ws, "<div id='info'>$(prog)</div>")
        end
        response = prompt_ws(ws, question_bank[next_index])
        @info "Got response" response
        add_response!(responses, ComputerAdaptiveTesting.Responses.Response(response_type, next_index, response))
        terminating = termination_condition(responses, item_bank)
        if recorder !== nothing
            record!(recorder, responses)
        end
        if terminating
            @info "Met termination condition"
            break
        end
        question_idx += 1
    end
    summary_page = result_summary(question_bank, ability_estimator, responses, display_prefs; recorder=recorder)
    @info "summary" summary_page
    send(ws, summary_page)
end

function prompt_ws(ws, task::PromptedTask)
    @info "prompt_ws" task.prompt task.task
    send(ws, "<div id='question'>" * task.prompt * "</div>")
    prompt_ws(ws, task.task)
end

function prompt_ws(ws, task::SelectMultipleExact)
    answer_html = prompt_html(task)
    send(ws, answer_html)
    resp_str = receive(ws)
    #resp_str, _ = iterate(ws)
    resp = JSON3.read(resp_str)
    if resp[:action] != "Answer"
        return false
    end
    if !haskey(resp, "answer")
        return false
    end
    response_answers = Set(resp["answer"])
    return response_answers == task.correct
end

function prompt_ws(ws, task::SelectMultiplePartial)
    html = prompt_html(task)
    send(ws, html)
    resp = iterate(ws)
end

# Dummy datasets carry bare strings as questions: show the question text and
# let the tester decide the (boolean) outcome themselves.
function prompt_ws(ws, question::AbstractString)
    send(ws, prompt_html(question))
    resp_str = receive(ws)
    resp = JSON3.read(resp_str)
    return resp[:action] == "Answer"
end

function prompt_html(question::AbstractString)
    return """
        <div id="question">$(question)</div>
        <div id="response">
            $(submit_cancel_buttons)
        </div>
    """
end

function prompt_html(task::PromptedTask)
    return (
        "<div id='question'>" * task.prompt * "</div>" *
        prompt_html(task.task)
    )
end

function prompt_html(task::SelectMultipleExact)
    return """
        <div id="response">
            $(exact_checkboxes("answer", answers(task)))
            $(submit_cancel_buttons)
        </div>
    """
end

function prompt_html(task::SelectMultiplePartial)
    return partial_checkboxes("answer", answers(task))
end

function handle_ws(ws)
    params = queryparams(ws.handshake_request)
    log(msg) = send(ws, "<div id='info'>" * msg * "</div>")
    #descget = mk_descget(params)
    parse = ParamParser(params)
    datasets_parsed = parse(datasets_select)
    if datasets_parsed === nothing
        send(ws, "<div id='info'>Error parsing datasets</div>")
        return
    end
    dataset, question_bank = datasets_parsed
    cat_rules = parse_cat_rules(parse)
    display_prefs = (
        ability_end = parse(form.ability_end),
        results_end = parse(form.results_end),
        record = parse(form.record),
        playback_page = Base.get(params, "bonnie_page", ""),
        results_cont = parse(form.results_cont),
        answer_cont = parse(form.answer_cont),
    )
    run_cat_ws(ws, cat_rules, dataset, question_bank, display_prefs)
end

@get "/test-ws" function test_ws(req::HTTP.Request)
    HTTP.WebSockets.isupgrade(req) || return HTTP.Response(426, ["Upgrade" => "websocket"])
    stream = req.context[:stream]
    HTTP.WebSockets.upgrade(handle_ws, stream)
    # The upgrade already sent the handshake and closed the HTTP write side.
    return stream.response
end

function serve_cat(; middleware=[], kwargs...)
    if !isopen(BONNIE[])
        BONNIE[] = Bonnie.setup!(Val(:oxygen); app=@__MODULE__)
    end
    serve(; middleware=[BONNIE[].middleware, middleware...], kwargs...)
end

staticfiles("static", "static")

end
