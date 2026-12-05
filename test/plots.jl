# Looking at WGLMakie plots from the outside.
#
# A canvas has no queryable state: the element exists long before any pixel is
# painted, and its contents are invisible to the DOM. So these helpers work on
# two levels -- the identity of the Bonito (sub)session that owns the plot,
# which says a swap happened, and the pixels themselves, which say the plot
# actually rendered and actually changed.

using PNGFiles
using Playwright

# Bonito publishes its connection on the window; driving a plot before that is
# a silent no-op.
bonito_ready(page; timeout = plot_timeout()) =
    wait_for_function(page, "() => window.Bonito?.can_send_to_julia() === true"; timeout)

"""
    plot_fingerprint(page) -> Vector{UInt8}

A PNG of the plot's canvas. Capture only the canvas so that controls,
scrolling and changes to the surrounding layout do not affect comparisons.
"""
function plot_fingerprint(page)
    canvas = first(locator(page, "canvas"; strict = false))
    return screenshot_bytes(canvas; timeout = plot_timeout())
end

distinct_colours(png::Vector{UInt8}) = length(Set(vec(PNGFiles.load(IOBuffer(png)))))

# The loading state has about 120 colours. A rendered single-item heatmap
# can have only about 350 because it uses a discrete colour palette.
const PAINTED_COLOURS = 250

"""
    wait_painted(page; timeout) -> (painted::Bool, colours::Int)

Poll until the plot has really painted -- there is no DOM event for "WebGL has
drawn something", so count colours until the picture stops being a blank panel
or a spinner.
"""
function wait_painted(page; timeout = plot_timeout(), min_colours = PAINTED_COLOURS)
    colours = Ref(0)
    painted = retry_until(; timeout, interval = 500, on_timeout = :false) do
        colours[] = distinct_colours(plot_fingerprint(page))
        colours[] > min_colours
    end
    return painted, colours[]
end

"""
    plot_marker(page) -> Union{String,Nothing}

Identity of the Bonito session rendering into `#plot-panel`. An htmx `Update`
swaps a freshly rendered sub-session in, so this string changes exactly when
the plot was re-rendered by the server.
"""
plot_marker(page) = evaluate(
    page,
    """() => {
      const el = document.querySelector('#plot-panel > div');
      return el ? el.id : null;
    }""",
)

"""
    wait_swapped(page, before; timeout) -> Bool

Wait for `#plot-panel` to be owned by a different Bonito session than `before`.
"""
wait_swapped(page, before; timeout = plot_timeout()) =
    retry_until(; timeout, interval = 200, on_timeout = :false) do
        marker = plot_marker(page)
        marker !== nothing && marker != before
    end

"""
    check_plot_update!(act!, page; label)

Run `act!()` -- something that makes the server re-render `#plot-panel` -- and
assert the plot really was replaced: a new Bonito session owns the panel, the
new canvas paints, and the picture is not the one from before.
"""
function check_plot_update!(act!, page; label::AbstractString)
    before_marker = plot_marker(page)
    before_shot = plot_fingerprint(page)
    act!()
    @test wait_swapped(page, before_marker)
    painted, colours = wait_painted(page)
    painted || @warn "plot did not paint after update" label colours
    @test painted
    changed = plot_fingerprint(page) != before_shot
    changed || @warn "plot pixels did not change after update" label colours
    @test changed
    return
end

"""
    interact_with_plot!(page, before; timeout, vertical_position) -> Bool

Drive the plot like a user would and report whether the picture changed.
`before` is a fingerprint taken while the plot was at rest.
"""
function interact_with_plot!(page, before; timeout = plot_timeout(), vertical_position = 0.35)
    canvas = first(locator(page, "canvas"; strict = false))
    scroll_into_view_if_needed!(canvas)
    x, y = evaluate(canvas, """
        (el, position) => {
          const r = el.getBoundingClientRect();
          return [r.left + r.width / 2, r.top + r.height * position];
        }
        """, vertical_position)
    # Makie zooms around the last cursor position it received from the canvas.
    mouse_move!(page, x, y)
    mouse_wheel!(page, 0, -120)
    return retry_until(; timeout, interval = 400, on_timeout = :false) do
        plot_fingerprint(page) != before
    end
end

"""
    plot_is_stable(page, before; timeout) -> Bool

Whether the picture stays put when nothing touches it. The control for
`interact_with_plot!`: without it, a plot that redraws on its own would look
like a plot that responded.
"""
plot_is_stable(page, before; timeout = 6000) =
    !retry_until(; timeout, interval = 400, on_timeout = :false) do
        plot_fingerprint(page) != before
    end
