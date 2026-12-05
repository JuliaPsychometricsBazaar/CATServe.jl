using PsychometricsBazaarBase.Integrators: Integrators
using ComputerAdaptiveTesting.Aggregators
using AdaptiveTestPlots: plot_likelihoods
using ComputerAdaptiveTesting.Compat.MirtCAT: mirtcat_quadpts
using Oxygen: redirect
using HTTP: HTTP
import URIs

function is_htmx(req)
    return HTTP.hasheader(req, "HX-Request")
end

function render_inspect_plot(render_template, req, app)
    cache_control = "Cache-Control" => "no-store"
    if is_htmx(req)
        id = HTTP.header(req, "X-Bonnie-Page", "")
        try
            fragment = Bonnie.attach_page(Bonnie.current_embedding(), id) do page
                Bonnie.app_html(page, app)
            end
            return Oxygen.html(fragment; headers = [cache_control])
        catch err
            err isa Bonnie.PageUnavailable || rethrow()
            return HTTP.Response(err.status, [cache_control, "HX-Refresh" => "true"])
        end
    end

    return Bonnie.render_page() do page
        # Keep the websocket's bootstrap outside the plot panel htmx replaces.
        bootstrap = Bonnie.head_content(page)
        fragment = Bonnie.app_html(page, app)
        response = render_template(bootstrap, fragment, Bonnie.page_id(page))
        HTTP.setheader(response, cache_control)
        return response
    end
end

@get "/inspect" function inspect(req)
    uri_parsed = URIs.URI(req.target)
    params = URIs.queryparams(uri_parsed)
    param_pairs = URIs.queryparampairs(uri_parsed)
    test = params["test"]
    if haskey(params, "abildist")
        return redirect("/inspect?test=" * test)
    end
    form_parse = ParamParser(params)
    datasets_parsed = form_parse(datasets_select)
    if datasets_parsed === nothing
        #send(ws, "<div id='info'>Error parsing datasets</div>")
        return
    end
    item_bank, question_bank = datasets_parsed

    WGLMakie.activate!()
    items = [parse(Int, value) for (name, value) in param_pairs if name == "item"]
    if isempty(items)
        items = eachindex(item_bank)
    end
    app = App() do session::Session
        plot_item_bank(
            item_bank,
            fig = Figure(size = (950, 1000)),
            zero_symmetric = false,
            include_outcome_toggles = true,
            item_selection = nothing,
            include_legend=false,
            items=items
        )
    end
    render_inspect_plot(req, app) do bootstrap, plot_html, page_id
        items = eachindex(item_bank)

        return templates["inspect/inspect_items.html"](
            init=Dict(
                "bonnie_bootstrap" => bootstrap,
                "page_id" => page_id,
                "item_bank" => item_bank,
                "question_bank" => question_bank,
                "plot_html" => plot_html,
                "items" => items,
                "test" => test
            )
        )
    end
end

@get "/inspect/outcomes" function inspect_outcomes(req)
    uri_parsed = URIs.URI(req.target)
    params = URIs.queryparams(uri_parsed)
    form_parse = ParamParser(params)
    item_bank, question_bank = form_parse(datasets_select)
    test = params["test"]

    integrator = Integrators.even_grid(-6.0, 6.0, mirtcat_quadpts(1))
    ability_integrator = AbilityIntegrator(integrator)
    lh_ability_est = LikelihoodAbilityEstimator()
    prior_ability_est = PosteriorAbilityEstimator(std_normal)
    bare_responses = BareResponses(ResponseType(item_bank))
    for item in eachindex(item_bank)
        name = "item-$item"
        if !(name in keys(params)) || params[name] == "unanswered"
            continue
        end
        response = inspect_response(item_bank, item, params[name])
        add_response!(
            bare_responses,
            ComputerAdaptiveTesting.Responses.Response(
                ResponseType(item_bank), item, response),
        )
    end

    tracked_responses = TrackedResponses(bare_responses, item_bank)
    app = App() do session::Session
        plot_likelihoods(
            [
                ("Likelihood", lh_ability_est),
                ("Prior", prior_ability_est),
            ],
            tracked_responses,
            ability_integrator,
            -6:0.1:6;
            fig = Figure(size = (950, 1000))
        )
    end

    render_inspect_plot(req, app) do bootstrap, plot_html, page_id
        rows = [
            (item = item, options = inspect_response_options(item_bank, item))
            for item in eachindex(item_bank)
        ]

        return templates["inspect/inspect_outcomes.html"](
            init=Dict(
                "bonnie_bootstrap" => bootstrap,
                "page_id" => page_id,
                "item_bank" => item_bank,
                "question_bank" => question_bank,
                "plot_html" => plot_html,
                "rows" => rows,
                "test" => test
            )
        )
    end
end

function inspect_response_options(item_bank, item)
    rt = ResponseType(item_bank)
    ir = ItemResponse(item_bank, item)
    if rt isa BooleanResponse
        return [
            (id = "correct", value = "correct", label = "✔️", response = true),
            (id = "incorrect", value = "incorrect", label = "❌", response = false),
        ]
    end
    return [
        (
            id = "category-$response",
            value = string(response),
            label = "Category $response",
            response = response,
        )
        for response in responses(ir)
    ]
end

function inspect_response(item_bank, item, value)
    for option in inspect_response_options(item_bank, item)
        option.value == value && return option.response
    end
    throw(ArgumentError("invalid response '$value' for item $item"))
end

@get "/preview" function preview(req)
    params = queryparams(req)
    parser = ParamParser(params)
    datasets_parsed = parser(datasets_select)
    if datasets_parsed === nothing
        return
    end
    item_bank, question_bank = datasets_parsed
    question_html = prompt_html(question_bank[parse(Int, params["item"])])
    is_hx = is_htmx(req)
    template_path = is_hx ? "inspect/preview_snip.html" : "inspect/preview.html"
    return templates[template_path](
        init=Dict(
            "question_html" => question_html,
            "width" => (is_hx ? "300" : "800")
        )
    )
end
