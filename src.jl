using CSV
using DataFrames
using Dates
using Gurobi
using JLD2
using JuMP
using Makie, GLMakie, CairoMakie
using SDDP
using Statistics


function modify_dates(df::DataFrame)
    @assert issorted(df[!, "Start date"])

    df.Year .= year.(df[!, "Start date"])
    df.Month .= month.(df[!, "Start date"])
    df.Day .= day.(df[!, "Start date"])
    filter!([:Month, :Day] => (m, d) -> !(m == 2 && d == 29), df)

    df = combine(groupby(df, :Year)) do g
        @assert nrow(g) == 8760
        g.hour_of_year = 1:8760
        return g
    end
end

function read_generation_data(area::String)
    df = CSV.read(
        joinpath(
            @__DIR__,
            "Data",
            "Actual_generation_202001010000_202601010000_Hour_$(area).csv",
        ),
        DataFrame;
        delim = ";",
        groupmark = ',',
        decimal = '.',
        dateformat = dateformat"u d, yyyy HH:MM p",
        types = Dict(
            "Start date" => DateTime,
            "End date" => DateTime,
        ),
        missingstring = "-",
        select = [
            "Start date",
            "Wind offshore [MWh] Calculated resolutions",
            "Wind onshore [MWh] Calculated resolutions",
            "Photovoltaics [MWh] Calculated resolutions",
        ],
    )
    rename!(n -> Symbol(replace(String(n), r"\s+Calculated resolutions$" => "")), df)
    if "Wind offshore [MWh]" ∉ names(df)
        df[!, "Wind offshore [MWh]"] .= 0.0
    end
    df[!, :Area] .= area

    foreach(c -> replace!(c, missing => 0), eachcol(df))
    disallowmissing!(df)

    modify_dates(df)

    @assert issorted(df[!, "Start date"])

    return df
end

function read_generation_data(areas::Vector{String})
    dfs = vcat((read_generation_data(area) for area in areas)...)
    return dfs
end

function read_demand_data(area::String)
    df = CSV.read(
        joinpath(
            @__DIR__,
            "Data",
            "Actual_consumption_202001010000_202601010000_Hour_$(area).csv",
        ),
        DataFrame;
        delim = ";",
        groupmark = ',',
        decimal = '.',
        dateformat = dateformat"u d, yyyy HH:MM p",
        types = Dict(
            "Start date" => DateTime,
            "End date" => DateTime,        ),
        select = ["Start date", "grid load [MWh] Calculated resolutions"],
    )
    rename!(n -> Symbol(replace(String(n), r"\s+Calculated resolutions$" => "")), df)
    df[!, :Area] .= area
    foreach(c -> replace!(c, missing => 0), eachcol(df))
    disallowmissing!(df)
    modify_dates(df)
    return df
end

function read_demand_data(areas::Vector{String})
    dfs = vcat((read_demand_data(area) for area in areas)...)
    return dfs
end

function read_price_data()
    df = CSV.read(
        joinpath(@__DIR__, "Data", "Day-ahead_prices_202001010000_202601010000_Hour.csv"),
        DataFrame;
        delim = ";",
        groupmark = ',',
        decimal = '.',
        dateformat = dateformat"u d, yyyy HH:MM p",
        types = Dict(
            "Start date" => DateTime,
            "End date" => DateTime,
            "Germany/Luxembourg [€/MWh] Calculated resolutions" => Float64,
        ),
        select = ["Start date", "Germany/Luxembourg [€/MWh] Calculated resolutions"],
    )
    rename!(n -> Symbol(replace(String(n), r"\s+Calculated resolutions$" => "")), df)
    foreach(c -> replace!(c, missing => 0), eachcol(df))
    disallowmissing!(df)

    modify_dates(df)
    return df
end

function read_capacity_data(area::String)
    df = CSV.read(
        joinpath(
            @__DIR__,
            "Data",
            "Installed_generation_capacity_202001010000_202601010000_Year_$(area).csv",
        ),
        DataFrame;
        delim = ";",
        groupmark = ',',
        decimal = '.',
        dateformat = dateformat"u d, yyyy HH:MM p",
        types = Dict(
            "Start date" => DateTime,
            "End date" => DateTime,
            # "Wind offshore [MW] Original resolutions" => Float64,
            # "Wind onshore [MW] Original resolutions" => Float64,
            # "Photovoltaics [MW] Original resolutions" => Float64,
        ),
        select = [
            "Start date",
            "Wind offshore [MW] Original resolutions",
            "Wind onshore [MW] Original resolutions",
            "Photovoltaics [MW] Original resolutions",
        ],
    )

    rename!(n -> Symbol(replace(String(n), r"\s+Original resolutions$" => "")), df)
    if "Wind offshore [MW]" ∉ names(df)
        df[!, "Wind offshore [MW]"] .= 0.0
    end
    foreach(c -> replace!(c, missing => 0), eachcol(df))
    disallowmissing!(df)
    df[!, :Area] .= area
    df.Year .= year.(df[!, "Start date"])

    return df
end

function read_capacity_data(areas::Vector{String})
    dfs = vcat((read_capacity_data(area) for area in areas)...)
    return dfs
end

function calculate_availabilities(df)
    for source in ["Wind offshore", "Wind onshore", "Photovoltaics"]
        df[!, "$(source) availability"] =
            df[!, "$(source) [MWh]"] ./ df[!, "$(source) [MW]"]
        replace!(df[!, "$(source) availability"], NaN => 0.0)
    end
end

function generate_inverse_demand_parameters(data; price_elasticity = -0.2)
    data.a =
        replace(v -> v <= 0 ? 1 : v, data[!, "Germany/Luxembourg [€/MWh]"]) .*
        (1-1/price_elasticity)
    data.b =
        replace(v -> v <= 0 ? 1 : v, data[!, "Germany/Luxembourg [€/MWh]"]) ./
        (price_elasticity .* data[!, "grid load [MWh]"])
    return nothing
end

function combine_data()
    generation_data = read_generation_data(["50Hertz", "Amprion", "TenneT", "TransnetBW"])
    demand_data = read_demand_data(["50Hertz", "Amprion", "TenneT", "TransnetBW"])
    price_data = read_price_data()
    capacity_data = read_capacity_data(["50Hertz", "Amprion", "TenneT", "TransnetBW"])
    data = leftjoin(
        generation_data,
        demand_data,
        on = ["Start date", :Month, :Day, :Area, :Year, :hour_of_year],
    )
    leftjoin!(data, price_data, on = ["Start date", :Month, :Day, :Year, :hour_of_year])
    leftjoin!(data, capacity_data[!, Not(["Start date"])], on = [:Area, :Year])
    select!(
        data,
        [
            "Start date",
            "Year",
            "Month",
            "Day",
            "hour_of_year",
            "Area",
            "grid load [MWh]",
            "Wind offshore [MWh]",
            "Wind onshore [MWh]",
            "Photovoltaics [MWh]",
            "Germany/Luxembourg [€/MWh]",
            "Wind offshore [MW]",
            "Wind onshore [MW]",
            "Photovoltaics [MW]",
        ],
    )
    calculate_availabilities(data)
    generate_inverse_demand_parameters(data)
    @save joinpath(@__DIR__, "results", "data.jld2") data
    return nothing
end

function create_data_inspection(;
    plotcols = [
        "Wind offshore availability",
        "Wind onshore availability",
        "Photovoltaics availability",
    ],
    areas = ["50Hertz", "Amprion", "TenneT", "TransnetBW"],
    plotgrouping = [:Year, :Month, :Area],
)

    @load joinpath(@__DIR__, "results", "data.jld2") data
    years = sort!(unique(data[!, :Year]))
    months = sort!(unique(data[!, :Month]))

    group_map = Dict{Tuple{Int,Int,String},DataFrame}()
    for (k, g) in pairs(groupby(data, plotgrouping))
        @assert issorted(g[!, "Start date"])
        group_map[k...] = g
    end

    fig = Figure(size = (1100, 700))
    axs = [Axis(fig[i+1, 1:3], title = v) for (i, v) in enumerate(plotcols)]

    dd_year = Menu(fig[1, 1], options = years)
    dd_month = Menu(fig[1, 2], options = months)
    dd_area = Menu(fig[1, 3], options = areas)

    subdf = @lift begin
        y = years[$(dd_year.i_selected)]
        m = months[$(dd_month.i_selected)]
        a = areas[$(dd_area.i_selected)]
        group_map[(y, m, a)]
    end

    x = @lift($subdf[!, "hour_of_year"])
    ys = [@lift($subdf[!, v]) for v in plotcols]

    ls = [lines!(axs[i], x, ys[i]) for i in eachindex(plotcols)]

    on(subdf) do _
        for ax in axs
            autolimits!(ax)
        end
    end

    display(fig)

end
#-------------------------------------------------- get_deterministic_cost_minimization_results --------------------------------------------------
annuity(r, n) = r / (1 - (1 + r)^(-n))
    
const Gₛ = ["Wind offshore", "Wind onshore", "Photovoltaics", "Loss of Load"]   # G\_s um s runterzustellen :)
const Sₛ = ["Batteries", "Hydrogen"]
const Zₛ = ["50Hertz", "Amprion", "TenneT", "TransnetBW"]
const Tₛ = 1:8760                                              # in Stunden
const T₍prev₎ = Dict(t => t == 1 ? 8760 : t - 1 for t in Tₛ)  

function load_optimization_problem(optimizer, params)
 

    (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext, η_inj, η_ext, c_flow, f_max, availability, demand) = params

    model = Model(optimizer)


    # Investment variables (capacity decisions):

    # Generierungscaps je Technologie und Zone
    @variable(model, g_cap[g in Gₛ, z in Zₛ] >= 0)
    # Speicherkapazitäten je Speicher und Zone
    @variable(model, s_cap[s in Sₛ, z in Zₛ] >= 0)
    # Lade/Einspeiseleistung [MW] je Speicher und Zone
    @variable(model, s_cap_inj[s in Sₛ, z in Zₛ] >= 0)
    # Entlade/Ausspeiseleistung [MW] je Speicher und Zone
    @variable(model, s_cap_ext[s in Sₛ, z in Zₛ] >= 0)


    #Operational variables (time-dependent)
    #Erzeugung [MWh] je Technologie, Zone und Zeitschritt
    @variable(model, g_out[g in Gₛ, z in Zₛ, t in Tₛ] >= 0)
    # Laden/Einspeisen [MWh] je Speicher, Zone und Zeitschritt
    @variable(model, s_inj[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    # Entladen/Ausspeisen [MWh] je Speicher, Zone und Zeitschritt
    @variable(model, s_ext[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    # Speicherstand [MWh] je Speicher, Zone und Zeitschritt
    @variable(model, soc[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    # Fluss [MWh] zwischen Zonenpaaren je Zeitschritt
    @variable(model, flow[z1 in Zₛ, z2 in Zₛ, t in Tₛ])
    @variable(model, flow_abs[z1 in Zₛ, z2 in Zₛ, t in Tₛ] >= 0)


    # Investitionskosten Erzeugung
    gen_inv_cost = sum(c_g[g] * g_cap[g, z] for g in Gₛ, z in Zₛ)
    # Investitionskosten Speicher-Energiekapazität
    storage_energy_cap_inv_cost = sum(c_s_energy[s] * s_cap[s, z] for s in Sₛ, z in Zₛ)    
    # Investitionskosten Ladeleistung
    injection_power_cap_inv_cost = sum(c_s_inj[s] * s_cap_inj[s, z] for s in Sₛ, z in Zₛ)
    # Investitionskosten Entladeleistung
    extract_power_cap_inv_cost = sum(c_s_ext[s] * s_cap_ext[s, z] for s in Sₛ, z in Zₛ)
    # Variable Erzeugungskosten
    var_gen_cost = sum(c_var[g] * g_out[g, z, t] for g in Gₛ, z in Zₛ, t in Tₛ)
    # Übertragungskosten
    lin_transm_flow_cost = sum(c_flow * flow_abs[z1, z2, t] for z1 in Zₛ, z2 in Zₛ, t in Tₛ)

    # ZF: min Gesmatskosten
    @objective(model, Min,
    gen_inv_cost +
    storage_energy_cap_inv_cost + 
    injection_power_cap_inv_cost +
    extract_power_cap_inv_cost +
    var_gen_cost +
    lin_transm_flow_cost
    )


    @constraint(model, gen_avail[g in Gₛ, z in Zₛ, t in Tₛ],
    g_out[g, z, t] <= g_cap[g, z] * availability[(g, z, t)])

    @constraint(model, inj_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        s_inj[s, z, t] <= s_cap_inj[s, z])

    @constraint(model, ext_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        s_ext[s, z, t] <= s_cap_ext[s, z])

    @constraint(model, soc_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        soc[s, z, t] <= s_cap[s, z])

    @constraint(model, storage_dynamics[s in Sₛ, z in Zₛ, t in Tₛ],
        soc[s, z, t] == soc[s, z, T₍prev₎[t]] + s_inj[s, z, t] - s_ext[s, z, t])

    @constraint(model, flow_upper[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow[z1, z2, t] <= f_max[(z1, z2)])
    @constraint(model, flow_lower[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow[z1, z2, t] >= -f_max[(z1, z2)])

    @constraint(model, flow_abs_pos[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[z1, z2, t] >= flow[z1, z2, t])
    @constraint(model, flow_abs_neg[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[z1, z2, t] >= -flow[z1, z2, t])

    @constraint(model, market_clearing[z in Zₛ, t in Tₛ],
        sum(g_out[g, z, t] for g in Gₛ) +
        sum(η_ext[s] * s_ext[s, z, t] for s in Sₛ) +
        sum(flow[z2, z, t] for z2 in Zₛ if z2 != z)
        >=
        demand[(z, t)] +
        sum(s_inj[s, z, t] / η_inj[s] for s in Sₛ) +
        sum(flow[z, z2, t] for z2 in Zₛ if z2 != z))

    return model
end

function extract_timeseries(data, year)
    availability = Dict((g, z, t) => 0.0 for g in Gₛ, z in Zₛ, t in Tₛ)
    demand = Dict((z, t) => 0.0 for z in Zₛ, t in Tₛ)

    df_year = filter(row -> row.Year == year, data)
    for row in eachrow(df_year)
        z, t = row.Area, row.hour_of_year
        availability[("Wind offshore", z, t)] = row[Symbol("Wind offshore availability")]
        availability[("Wind onshore", z, t)]  = row[Symbol("Wind onshore availability")]
        availability[("Photovoltaics", z, t)] = row[Symbol("Photovoltaics availability")]
        availability[("Loss of Load", z, t)]  = 1.0
        demand[(z, t)] = row[Symbol("grid load [MWh]")]
    end
    return availability, demand
end

function define_parameters(data, year, local_pricing::Bool)
    r = 0.05
    af_30 = annuity(r, 30)
    af_15 = annuity(r, 15)

    c_g = Dict(
        "Wind offshore" => 2.8e6 * af_30,
        "Wind onshore"  => 1.2e6 * af_30,
        "Photovoltaics" => 0.6e6 * af_30,
        "Loss of Load"  => 1.0 * af_30,
    )
    c_var = Dict(
        "Wind offshore" => 1.0, "Wind onshore" => 1.0,
        "Photovoltaics" => 1.0, "Loss of Load" => 1000.0,
    )
    c_s_energy = Dict("Batteries" => 0.3e6 * af_15, "Hydrogen" => 0.003e6 * af_30)
    c_s_inj    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 1.4e6 * af_30)
    c_s_ext    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 0.6e6 * af_30)
    η_inj      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    η_ext      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    c_flow     = 1.0

    f_max = Dict(
        (z1, z2) => (local_pricing ? 0.0 : 100_000.0)
        for z1 in Zₛ, z2 in Zₛ
    )

    availability, demand = extract_timeseries(data, year)

    return (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
              η_inj, η_ext, c_flow, f_max, availability, demand)
end

function build_model(optimizer, data, year, local_pricing::Bool)
    params = define_parameters(data, year, local_pricing)
    model  = load_optimization_problem(optimizer, params)
    return model, params
end


function get_deterministic_cost_minimization_results(optimizer)
    @load joinpath(@__DIR__, "results", "data.jld2") data
    years = sort!(unique(data.Year))
    scenarios = [true, false]
    total_runs = length(years) * length(scenarios)

    results = Dict()
    run = 0
    elapsed_total = 0.0

    for year in years
        for local_pricing in scenarios
            run += 1
            println("═" ^ 50)
            println("Run $run/$total_runs: Year=$year, Local=$local_pricing")
            println("═" ^ 50)

            t_start = time()

            model, params = build_model(optimizer, data, year, local_pricing)
            set_optimizer_attribute(model, "Method", 2)
            set_optimizer_attribute(model, "NumericFocus", 2)
            optimize!(model)

            t_elapsed = time() - t_start
            elapsed_total += t_elapsed
            avg_per_run = elapsed_total / run
            remaining = avg_per_run * (total_runs - run)

            println("\n✓ Run $run fertig in $(round(t_elapsed/60, digits=1)) min")
            println("  Durchschnitt: $(round(avg_per_run/60, digits=1)) min/run")
            println("  Geschätzte Restzeit: $(round(remaining/60, digits=1)) min")
            println("  Status: $(JuMP.termination_status(model))\n")

            demand_array = JuMP.Containers.DenseAxisArray(
                [params.demand[(z, t)] for z in Zₛ, t in Tₛ],
                Zₛ, Tₛ
            )

            results[(year, local_pricing)] = Dict(
                "generation"          => value.(model[:g_out]),
                "generation_capacity" => value.(model[:g_cap]),
                "storage_capacity"    => value.(model[:s_cap]),
                "injection_capacity"  => value.(model[:s_cap_inj]),
                "extraction_capacity" => value.(model[:s_cap_ext]),
                "injection"           => value.(model[:s_inj]),
                "extraction"          => value.(model[:s_ext]),
                "storage_level"       => value.(model[:soc]),
                "flow"                => value.(model[:flow]),
                "prices"              => dual.(model[:market_clearing]),
                "demand"              => demand_array,
                "total_cost"          => objective_value(model),
            )

            deterministic_cost_minimization_results = results
            @save joinpath(@__DIR__, "results", "deterministic_cost_minimization_results.jld2") deterministic_cost_minimization_results
            println("  Zwischenstand gespeichert.\n")
        end
    end

    return results
end

#-------------------------------------------------- create_deterministic_cost_minimization_results_visualization() --------------------------------------------------


# Colours 

const ZONE_COLORS = Dict(
    "50Hertz"    => Makie.to_color(:steelblue),
    "Amprion"    => Makie.to_color(:darkorange),
    "TenneT"     => Makie.to_color(:forestgreen),
    "TransnetBW" => Makie.to_color(:crimson),
)

const CMAP = Dict(
    "Generation - Wind offshore"    => Makie.to_color("#215968"),
    "Generation - Wind onshore"     => Makie.to_color("#518696"),
    "Generation - Photovoltaics"    => Makie.to_color("#ffeb3b"),
    "Generation - Loss of Load"     => Makie.to_color("#e54213"),
    "Storage Extraction - Battery"  => Makie.to_color("#ae393f"),
    "Storage Extraction - Hydrogen" => Makie.to_color("#0d47a1"),
    "Storage Injection - Battery"   => Makie.to_color("#ae393f"),
    "Storage Injection - Hydrogen"  => Makie.to_color("#0d47a1"),
    "Imports"                       => Makie.to_color("#4d3e35"),
    "Exports"                       => Makie.to_color("#754937"),
)

const GEN_KEYS  = ["Wind offshore", "Wind onshore", "Photovoltaics", "Loss of Load"]
const STO_KEYS  = ["Batteries", "Hydrogen"]
const GEN_COLORS = [CMAP["Generation - Wind offshore"], CMAP["Generation - Wind onshore"], CMAP["Generation - Photovoltaics"], CMAP["Generation - Loss of Load"]]
const STO_COLORS = [CMAP["Storage Injection - Battery"], CMAP["Storage Injection - Hydrogen"]]

# Sub-draw functions 

function draw_prices!(ax, r)
    empty!(ax)
    for z in Zₛ
        lines!(ax, collect(Tₛ), [r["prices"][z, t] for t in Tₛ],
               color = ZONE_COLORS[z], label = z, linewidth = 1)
    end
    axislegend(ax, position = :rt, framevisible = true)
    autolimits!(ax)
end

function draw_dispatch!(ax, r, z)
    empty!(ax)
    ts = collect(Tₛ)

    supply_layers = [
        ("Generation - Wind offshore",    [r["generation"]["Wind offshore", z, t] for t in ts]),
        ("Generation - Wind onshore",     [r["generation"]["Wind onshore",  z, t] for t in ts]),
        ("Generation - Photovoltaics",    [r["generation"]["Photovoltaics", z, t] for t in ts]),
        ("Generation - Loss of Load",     [r["generation"]["Loss of Load",  z, t] for t in ts]),
        ("Storage Extraction - Battery",  [r["extraction"]["Batteries",     z, t] for t in ts]),
        ("Storage Extraction - Hydrogen", [r["extraction"]["Hydrogen",      z, t] for t in ts]),
        ("Imports",                       [max(0.0, sum(r["flow"][z2, z, t] for z2 in Zₛ if z2 != z)) for t in ts]),
    ]
    demand_layers = [
        ("Storage Injection - Battery",  [r["injection"]["Batteries", z, t] for t in ts]),
        ("Storage Injection - Hydrogen", [r["injection"]["Hydrogen",  z, t] for t in ts]),
        ("Exports",                      [max(0.0, sum(r["flow"][z, z2, t] for z2 in Zₛ if z2 != z)) for t in ts]),
    ]

    cum_pos = zeros(length(ts))
    for (label, vals) in supply_layers
        band!(ax, ts, cum_pos, cum_pos .+ vals, color = (CMAP[label], 0.85), label = label)
        cum_pos .+= vals
    end

    cum_neg = zeros(length(ts))
    for (label, vals) in demand_layers
        band!(ax, ts, -(cum_neg .+ vals), -cum_neg, color = (CMAP[label], 0.7), label = label)
        cum_neg .+= vals
    end

    lines!(ax, ts, [r["demand"][z, t] for t in ts],
           color = :black, linewidth = 1.5, label = "Demand")

    xlims!(ax, 1, 8760)
    ylims!(ax, -2e4, 2e4)
    ax.yticks = ([-2e4, 0, 2e4], ["-2x10⁴", "0", "2x10⁴"])
end

function draw_capacities!(ax_cap, r)
    for (j, z) in enumerate(Zₛ)
        # Generation capacity
        empty!(ax_cap[1, j])
        barplot!(ax_cap[1, j], 1:length(GEN_KEYS),
                 [r["generation_capacity"][g, z] for g in GEN_KEYS],
                 color = GEN_COLORS)
        ax_cap[1, j].xticks = (1:length(GEN_KEYS), GEN_KEYS)
        ax_cap[1, j].xticklabelrotation = π/4
        ax_cap[1, j].yticks = ([0, 5e4, 1e5], ["0", "5×10⁴", "1×10⁵"])
        ylims!(ax_cap[1, j], 0, 1e5)

        # Injection capacity
        empty!(ax_cap[2, j])
        barplot!(ax_cap[2, j], 1:length(STO_KEYS),
                 [r["injection_capacity"][s, z] for s in STO_KEYS],
                 color = STO_COLORS)
        ax_cap[2, j].yticks = ([0, 5e3, 1e4, 1.5e4], ["0", "5×10³", "1×10⁴", "1.5×10⁴"])
        ylims!(ax_cap[2, j], 0, 1.5e4)

        # Extraction capacity
        empty!(ax_cap[3, j])
        barplot!(ax_cap[3, j], 1:length(STO_KEYS),
                 [r["extraction_capacity"][s, z] for s in STO_KEYS],
                 color = STO_COLORS)
        ax_cap[3, j].yticks = ([0, 1e4, 2e4, 3e4], ["0", "1×10⁴", "2×10⁴", "3×10⁴"])
        ylims!(ax_cap[3, j], 0, 3e4)

        # Storage energy capacity
        empty!(ax_cap[4, j])
        barplot!(ax_cap[4, j], 1:length(STO_KEYS),
                 [r["storage_capacity"][s, z] for s in STO_KEYS],
                 color = STO_COLORS)
        ax_cap[4, j].yticks = ([0, 5e6, 1e7], ["0", "5×10⁶", "1×10⁷"])
        ylims!(ax_cap[4, j], 0, 1e7)
    end
end

# visualization  
function create_deterministic_cost_minimization_results_visualization()
    GLMakie.activate!()

    @load joinpath(@__DIR__, "results", "deterministic_cost_minimization_results.jld2") deterministic_cost_minimization_results
    results   = deterministic_cost_minimization_results
    keys_list = collect(keys(results))
    years     = sort!(unique(first.(keys_list)))
    scenarios = ["Local Pricing", "Copper Plate"]
    scen_vals = [true, false]

    # Fig 1 dispatch and prices
    fig1 = Figure(size = (1400, 1800))

    dd_scen1 = Menu(fig1[1, 1], options = scenarios, width = 2000)
    dd_year1 = Menu(fig1[1, 2], options = years,     width = 120)

    ax_price    = Axis(fig1[2, 1], title = "Prices",              xlabel = "Hour of Year", ylabel = "Price [€/MWh]")
    ax_dispatch = Dict(
        z => Axis(fig1[2+i, 1], title = "Dispatch $z", xlabel = "Hour of Year", ylabel = "Generation [MW]")
        for (i, z) in enumerate(Zₛ)
    )

    legend_entries = [
        [PolyElement(color = (CMAP[k], 0.85)) for k in [
            "Generation - Wind offshore", "Generation - Wind onshore",
            "Generation - Photovoltaics", "Generation - Loss of Load",
            "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
            "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        ]];
        [LineElement(color = :black, linewidth = 1.5)]
    ]
    legend_labels = [
        "Generation - Wind offshore", "Generation - Wind onshore",
        "Generation - Photovoltaics", "Generation - Loss of Load",
        "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
        "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        "Demand",
    ]
    Legend(fig1[3:6, 2], legend_entries, legend_labels, framevisible = true)

    rowsize!(fig1.layout, 2, 150)
    for row in 3:6; rowsize!(fig1.layout, row, 150); end

    # Fig 2 capacities 
    fig2 = Figure(size = (1400, 1000))

    dd_scen2 = Menu(fig2[1, 1], options = scenarios, width = 250)
    dd_year2 = Menu(fig2[1, 2], options = years,     width = 120)

    cap_ylabels = ["Gen [MW]", "Inj [MW]", "Ext [MW]", "Sto [MWh]"]
    ax_cap = [
        Axis(fig2[1+i, j],
             title  = i == 1 ? "$(Zₛ[j]) Capacities" : "",
             ylabel = cap_ylabels[i])
        for i in 1:4, j in 1:4
    ]

    for i in 1:4, j in 1:4
        ax_cap[i, j].xticklabelsvisible = false
        ax_cap[i, j].xticksvisible = false
    end

    Legend(fig2[2:5, 5], legend_entries, legend_labels, framevisible = true)


    for row in 2:5; rowsize!(fig2.layout, row, 200); end

    #  Redraw callbacks 
    function redraw1!()
        r = results[(years[dd_year1.i_selected[]], scen_vals[dd_scen1.i_selected[]])]
        draw_prices!(ax_price, r)
        for z in Zₛ
            draw_dispatch!(ax_dispatch[z], r, z)
        end
    end

    function redraw2!()
        r = results[(years[dd_year2.i_selected[]], scen_vals[dd_scen2.i_selected[]])]
        draw_capacities!(ax_cap, r)
    end

    redraw1!()
    redraw2!()

    on(dd_scen1.i_selected) do _; redraw1!(); end
    on(dd_year1.i_selected)  do _; redraw1!(); end
    on(dd_scen2.i_selected) do _; redraw2!(); end
    on(dd_year2.i_selected)  do _; redraw2!(); end

    display(GLMakie.Screen(), fig1)
    display(GLMakie.Screen(), fig2)
end

#-------------------------------------------------- get_deterministic_welfare_maximization_results --------------------------------------------------

# Firms = TSOs, one per zone
const Fₛ = copy(Zₛ)

function extract_timeseries_welfare(data, year)
    # writes output directly into the cmdline, instaed of buffering 
    flush(stdout)
    _t = time()

    availability = Dict{Tuple{String,String,Int}, Float64}()
    a_param = Dict{Tuple{String,Int}, Float64}()
    b_param = Dict{Tuple{String,Int}, Float64}()

    # Pre-size dicts for performance
    sizehint!(availability, length(Gₛ) * length(Zₛ) * length(Tₛ))
    sizehint!(a_param, length(Zₛ) * length(Tₛ))
    sizehint!(b_param, length(Zₛ) * length(Tₛ))

    df_year = filter(row -> row.Year == year, data)
    flush(stdout)

    for row in eachrow(df_year)
        z, t = row.Area, row.hour_of_year
        availability[("Wind offshore", z, t)] = row[Symbol("Wind offshore availability")]
        availability[("Wind onshore", z, t)]  = row[Symbol("Wind onshore availability")]
        availability[("Photovoltaics", z, t)] = row[Symbol("Photovoltaics availability")]
        availability[("Loss of Load", z, t)]  = 1.0
        a_param[(z, t)] = row[:a]
        b_param[(z, t)] = row[:b]
    end

    flush(stdout)
    return availability, a_param, b_param
end

function define_welfare_parameters(data, year, local_pricing::Bool)
    flush(stdout)
    _t = time()

    r = 0.05
    af_30 = annuity(r, 30)
    af_15 = annuity(r, 15)

    c_g = Dict(
        "Wind offshore" => 2.8e6 * af_30,
        "Wind onshore"  => 1.2e6 * af_30,
        "Photovoltaics" => 0.6e6 * af_30,
        "Loss of Load"  => 1.0 * af_30,
    )
    c_var = Dict(
        "Wind offshore" => 1.0, "Wind onshore" => 1.0,
        "Photovoltaics" => 1.0, "Loss of Load" => 1000.0,
    )
    c_s_energy = Dict("Batteries" => 0.3e6 * af_15, "Hydrogen" => 0.003e6 * af_30)
    c_s_inj    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 1.4e6 * af_30)
    c_s_ext    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 0.6e6 * af_30)
    η_inj      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    η_ext      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    c_flow     = 1.0

    f_max = Dict(
        (z1, z2) => (local_pricing ? 0.0 : 100_000.0)
        for z1 in Zₛ, z2 in Zₛ
    )

    availability, a_param, b_param = extract_timeseries_welfare(data, year)
    flush(stdout)

    return (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
              η_inj, η_ext, c_flow, f_max, availability, a_param, b_param)
end


function load_welfare_optimization_problem(optimizer, params)
    (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
       η_inj, η_ext, c_flow, f_max, availability, a_param, b_param) = params

    _t0 = time()
    flush(stdout)
    model = Model(optimizer)


    _tv = time()
    flush(stdout)

    # Investment variables
    @variable(model, g_cap[f in Fₛ, g in Gₛ, z in Zₛ] >= 0)
    @variable(model, s_cap[s in Sₛ, z in Zₛ] >= 0)
    @variable(model, s_cap_inj[s in Sₛ, z in Zₛ] >= 0)
    @variable(model, s_cap_ext[s in Sₛ, z in Zₛ] >= 0)

    # Operational variables
    @variable(model, g_out[f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, s_inj[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, s_ext[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, soc[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, flow[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ])
    @variable(model, flow_abs[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ] >= 0)
    @variable(model, sales[f in Fₛ, z in Zₛ, t in Tₛ] >= 0)

    flush(stdout)


    #  Q_total[z,t] = Σ_f sales[f,z,t]  
    _te = time()
    flush(stdout)

    @expression(model, Q_total[z in Zₛ, t in Tₛ], sum(sales[f, z, t] for f in Fₛ))

    flush(stdout)

    #  at each step: O(n²)-> use add_to_expression!-> works in-place: O(n).
    _tobj = time()
    flush(stdout)

    obj = QuadExpr()

    #Consumer benefit: Σ_{z,t} [ a*Q + (b/2)*Q² ] 
    flush(stdout)
    for z in Zₛ, t in Tₛ
        a = a_param[(z, t)]
        b_half = b_param[(z, t)] / 2
        # Linear part: a *Σ_f sales[f,z,t]
        for f in Fₛ
            add_to_expression!(obj, a, sales[f, z, t])
        end
        # Quadratic part: (b/2) * (Σ_f sales[f,z,t])² = (b/2) * Σ_{f1,f2} sales[f1]*sales[f2]
        for f1 in Fₛ, f2 in Fₛ
            add_to_expression!(obj, b_half, sales[f1, z, t], sales[f2, z, t])
        end
    end
    flush(stdout)

    #Generation investment cost: - Σ_{f,g,z} c_g[g] * g_cap[f,g,z]
    for f in Fₛ, g in Gₛ, z in Zₛ
        add_to_expression!(obj, -c_g[g], g_cap[f, g, z])
    end

    # Storage investment costs 
    for s in Sₛ, z in Zₛ
        add_to_expression!(obj, -c_s_energy[s], s_cap[s, z])
        add_to_expression!(obj, -c_s_inj[s], s_cap_inj[s, z])
        add_to_expression!(obj, -c_s_ext[s], s_cap_ext[s, z])
    end
    flush(stdout)

    #Variable generation cost: - Σ_{f,g,z,t} c_var[g] * g_out[f,g,z,t]
    flush(stdout)
    for f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ
        add_to_expression!(obj, -c_var[g], g_out[f, g, z, t])
    end
    flush(stdout)

    #Transmission flow cost: - Σ_{f,z1,z2,t} c_flow * flow_abs[f,z1,z2,t]
    flush(stdout)
    for f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ
        add_to_expression!(obj, -c_flow, flow_abs[f, z1, z2, t])
    end
    flush(stdout)

    flush(stdout)
    @objective(model, Max, obj)
    flush(stdout)

 
    _tc = time()
    flush(stdout)

    # Generation availability (per firm) —>each constraint is 1 var <= 1 var * scalar
    @constraint(model, gen_avail[f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ],
        g_out[f, g, z, t] <= g_cap[f, g, z] * availability[(g, z, t)])
    flush(stdout)

    # Storage injection power limit 
    @constraint(model, inj_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(s_inj[f, s, z, t] for f in Fₛ) <= s_cap_inj[s, z])

    #Storage extraction power limit 
    @constraint(model, ext_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(s_ext[f, s, z, t] for f in Fₛ) <= s_cap_ext[s, z])

    # Storage energy capacity limit 
    @constraint(model, soc_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(soc[f, s, z, t] for f in Fₛ) <= s_cap[s, z])
    flush(stdout)

    #Storage dynamics 
    @constraint(model, storage_dynamics[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ],
        soc[f, s, z, t] == soc[f, s, z, T₍prev₎[t]] + s_inj[f, s, z, t] - s_ext[f, s, z, t])
    flush(stdout)

    # Transmission flow limits (aggregate across firms)
    @constraint(model, flow_upper[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        sum(flow[f, z1, z2, t] for f in Fₛ) <= f_max[(z1, z2)])
    @constraint(model, flow_lower[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        sum(flow[f, z1, z2, t] for f in Fₛ) >= -f_max[(z1, z2)])
    flush(stdout)

    #Absolute flow per firm
    @constraint(model, flow_abs_pos[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[f, z1, z2, t] >= flow[f, z1, z2, t])
    @constraint(model, flow_abs_neg[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[f, z1, z2, t] >= -flow[f, z1, z2, t])
    flush(stdout)

    # Market clearing per firm and zone
    @constraint(model, market_clearing[f in Fₛ, z in Zₛ, t in Tₛ],
        sum(g_out[f, g, z, t] for g in Gₛ) +
        sum(η_ext[s] * s_ext[f, s, z, t] for s in Sₛ) +
        sum(flow[f, z2, z, t] for z2 in Zₛ if z2 != z)
        >=
        sales[f, z, t] +
        sum(s_inj[f, s, z, t] / η_inj[s] for s in Sₛ) +
        sum(flow[f, z, z2, t] for z2 in Zₛ if z2 != z))
    flush(stdout)


    

    return model
end


function build_welfare_model(optimizer, data, year, local_pricing::Bool)
    flush(stdout)
    _t = time()

    params = define_welfare_parameters(data, year, local_pricing)
    flush(stdout)

    model = load_welfare_optimization_problem(optimizer, params)
    flush(stdout)

    return model, params
end


function compute_welfare_prices(model, params)
    price_vals = [
        params.a_param[(z, t)] +
        params.b_param[(z, t)] * value(model[:Q_total][z, t])
        for z in Zₛ, t in Tₛ
    ]
    return JuMP.Containers.DenseAxisArray(price_vals, Zₛ, collect(Tₛ))
end


function compute_welfare_demand(model)
    demand_vals = [value(model[:Q_total][z, t]) for z in Zₛ, t in Tₛ]
    return JuMP.Containers.DenseAxisArray(demand_vals, Zₛ, collect(Tₛ))
end

function get_deterministic_welfare_maximization_results(optimizer)
    flush(stdout)

    _t_load = time()
    @load joinpath(@__DIR__, "results", "data.jld2") data
    flush(stdout)

    years = sort!(unique(data.Year))
    scenarios = [true, false]
    total_runs = length(years) * length(scenarios)
    flush(stdout)

    results = Dict()
    run = 0
    elapsed_total = 0.0

    for year in years

        for local_pricing in scenarios
            run += 1
            println("\n" * "═"^60)
            println("Welfare Max – Run $run/$total_runs: Year=$year, Local=$local_pricing")
            println("═"^60)
            flush(stdout)

            #Build model 
            t_build_start = time()
            model, params = build_welfare_model(optimizer, data, year, local_pricing)
            t_build = time() - t_build_start
            flush(stdout)

            #Solve
            t_solve_start = time()
            set_optimizer_attribute(model, "Method", 2)
            set_optimizer_attribute(model, "NumericFocus", 2)
            flush(stdout)
            optimize!(model)
            t_solve = time() - t_solve_start

            t_elapsed = t_build + t_solve
            elapsed_total += t_elapsed
            avg_per_run = elapsed_total / run
            remaining = avg_per_run * (total_runs - run)

            println("\n✓ Run $run fertig in $(round(t_elapsed/60, digits=1)) min")
            println("  ├─ Modellbau: $(round(t_build/60, digits=1)) min")
            println("  ├─ Lösung:    $(round(t_solve/60, digits=1)) min")
            println("  ├─ Durchschnitt: $(round(avg_per_run/60, digits=1)) min/run")
            println("  ├─ Geschätzte Restzeit: $(round(remaining/60, digits=1)) min")
            println("  └─ Status: $(JuMP.termination_status(model))")
            flush(stdout)

            #Extract results 
            t_extract_start = time()
            flush(stdout)

            demand_array = compute_welfare_demand(model)
            prices_array = compute_welfare_prices(model, params)

            results[(year, local_pricing)] = Dict(
                "generation"          => value.(model[:g_out]),
                "generation_capacity" => value.(model[:g_cap]),
                "storage_capacity"    => value.(model[:s_cap]),
                "injection_capacity"  => value.(model[:s_cap_inj]),
                "extraction_capacity" => value.(model[:s_cap_ext]),
                "injection"           => value.(model[:s_inj]),
                "extraction"          => value.(model[:s_ext]),
                "storage_level"       => value.(model[:soc]),
                "flow"                => value.(model[:flow]),
                "prices"              => prices_array,
                "demand"              => demand_array,
                "total_cost"          => objective_value(model),
            )

            t_extract = time() - t_extract_start
            flush(stdout)

            # Save results
            deterministic_welfare_maximization_results = results
            @save joinpath(@__DIR__, "results", "deterministic_welfare_maximization_results.jld2") deterministic_welfare_maximization_results
            flush(stdout)
        end
    end

    flush(stdout)
    return results
end
#-------------------------------------------------- get_deterministic_strategic_behavior_results --------------------------------------------------

function load_strategic_optimization_problem(optimizer, params)
    (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
       η_inj, η_ext, c_flow, f_max, availability, a_param, b_param) = params

    _t0 = time()
    flush(stdout)
    model = Model(optimizer)

    _tv = time()
    flush(stdout)

    # Investment variables
    @variable(model, g_cap[f in Fₛ, g in Gₛ, z in Zₛ] >= 0)
    @variable(model, s_cap[s in Sₛ, z in Zₛ] >= 0)
    @variable(model, s_cap_inj[s in Sₛ, z in Zₛ] >= 0)
    @variable(model, s_cap_ext[s in Sₛ, z in Zₛ] >= 0)

    # Operational variables
    @variable(model, g_out[f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, s_inj[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, s_ext[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, soc[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
    @variable(model, flow[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ])
    @variable(model, flow_abs[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ] >= 0)
    @variable(model, sales[f in Fₛ, z in Zₛ, t in Tₛ] >= 0)

    flush(stdout)

    _te = time()
    flush(stdout)

    @expression(model, Q_total[z in Zₛ, t in Tₛ], sum(sales[f, z, t] for f in Fₛ))

    flush(stdout)


    _tobj = time()
    flush(stdout)

    obj = QuadExpr()


    flush(stdout)
    for z in Zₛ, t in Tₛ
        a = a_param[(z, t)]
        b_half = b_param[(z, t)] / 2

        for f in Fₛ
            add_to_expression!(obj, a, sales[f, z, t])
        end

        for f1 in Fₛ, f2 in Fₛ
            add_to_expression!(obj, b_half, sales[f1, z, t], sales[f2, z, t])
        end

        for f in Fₛ
            add_to_expression!(obj, b_half, sales[f, z, t], sales[f, z, t])
        end
    end
    flush(stdout)

    #Generation investment cost 
    for f in Fₛ, g in Gₛ, z in Zₛ
        add_to_expression!(obj, -c_g[g], g_cap[f, g, z])
    end

    #Storage investment costs 
    for s in Sₛ, z in Zₛ
        add_to_expression!(obj, -c_s_energy[s], s_cap[s, z])
        add_to_expression!(obj, -c_s_inj[s], s_cap_inj[s, z])
        add_to_expression!(obj, -c_s_ext[s], s_cap_ext[s, z])
    end
    flush(stdout)

    #Variable generation cost
    flush(stdout)
    for f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ
        add_to_expression!(obj, -c_var[g], g_out[f, g, z, t])
    end
    flush(stdout)

    # Transmission flow cost 
    flush(stdout)
    for f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ
        add_to_expression!(obj, -c_flow, flow_abs[f, z1, z2, t])
    end
    flush(stdout)

    # Set objective 
    flush(stdout)
    @objective(model, Max, obj)
    flush(stdout)


    _tc = time()
    flush(stdout)

    @constraint(model, gen_avail[f in Fₛ, g in Gₛ, z in Zₛ, t in Tₛ],
        g_out[f, g, z, t] <= g_cap[f, g, z] * availability[(g, z, t)])
    flush(stdout)

    @constraint(model, inj_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(s_inj[f, s, z, t] for f in Fₛ) <= s_cap_inj[s, z])

    @constraint(model, ext_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(s_ext[f, s, z, t] for f in Fₛ) <= s_cap_ext[s, z])

    @constraint(model, soc_limit[s in Sₛ, z in Zₛ, t in Tₛ],
        sum(soc[f, s, z, t] for f in Fₛ) <= s_cap[s, z])
    flush(stdout)

    @constraint(model, storage_dynamics[f in Fₛ, s in Sₛ, z in Zₛ, t in Tₛ],
        soc[f, s, z, t] == soc[f, s, z, T₍prev₎[t]] + s_inj[f, s, z, t] - s_ext[f, s, z, t])
    flush(stdout)

    @constraint(model, flow_upper[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        sum(flow[f, z1, z2, t] for f in Fₛ) <= f_max[(z1, z2)])
    @constraint(model, flow_lower[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        sum(flow[f, z1, z2, t] for f in Fₛ) >= -f_max[(z1, z2)])
    flush(stdout)

    @constraint(model, flow_abs_pos[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[f, z1, z2, t] >= flow[f, z1, z2, t])
    @constraint(model, flow_abs_neg[f in Fₛ, z1 in Zₛ, z2 in Zₛ, t in Tₛ],
        flow_abs[f, z1, z2, t] >= -flow[f, z1, z2, t])
    flush(stdout)

    @constraint(model, market_clearing[f in Fₛ, z in Zₛ, t in Tₛ],
        sum(g_out[f, g, z, t] for g in Gₛ) +
        sum(η_ext[s] * s_ext[f, s, z, t] for s in Sₛ) +
        sum(flow[f, z2, z, t] for z2 in Zₛ if z2 != z)
        >=
        sales[f, z, t] +
        sum(s_inj[f, s, z, t] / η_inj[s] for s in Sₛ) +
        sum(flow[f, z, z2, t] for z2 in Zₛ if z2 != z))
    flush(stdout)


    return model
end


function compute_strategic_total_profit(model, params)
    correction = 0.0
    for z in Zₛ, t in Tₛ
        b_half = params.b_param[(z, t)] / 2
        Q = sum(value(model[:sales][f, z, t]) for f in Fₛ)
        sum_qf_sq = sum(value(model[:sales][f, z, t])^2 for f in Fₛ)
        correction += b_half * (Q^2 - sum_qf_sq)
    end
    return objective_value(model) + correction
end

function build_strategic_model(optimizer, data, year, local_pricing::Bool)
    flush(stdout)
    _t = time()

    params = define_welfare_parameters(data, year, local_pricing)
    flush(stdout)

    model = load_strategic_optimization_problem(optimizer, params)
    flush(stdout)

    return model, params
end


function get_deterministic_strategic_behavior_results(optimizer)
    flush(stdout)

    _t_load = time()
    @load joinpath(@__DIR__, "results", "data.jld2") data
    flush(stdout)

    years = sort!(unique(data.Year))
    scenarios = [true, false]
    total_runs = length(years) * length(scenarios)
    flush(stdout)

    results = Dict()
    run = 0
    elapsed_total = 0.0

    for year in years
        for local_pricing in scenarios
            run += 1
            println("\n" * "═"^60)
            println("Strategic – Run $run/$total_runs: Year=$year, Local=$local_pricing")
            println("═"^60)
            flush(stdout)

            # Build model 
            t_build_start = time()
            model, params = build_strategic_model(optimizer, data, year, local_pricing)
            t_build = time() - t_build_start
            flush(stdout)

            #Solve 
            t_solve_start = time()
            set_optimizer_attribute(model, "Method", 2)
            set_optimizer_attribute(model, "NumericFocus", 2)
            flush(stdout)
            optimize!(model)
            t_solve = time() - t_solve_start

            t_elapsed = t_build + t_solve
            elapsed_total += t_elapsed
            avg_per_run = elapsed_total / run
            remaining = avg_per_run * (total_runs - run)

            println("\n✓ Run $run fertig in $(round(t_elapsed/60, digits=1)) min")
            println("Modellbau: $(round(t_build/60, digits=1)) min")
            println("Lösung:    $(round(t_solve/60, digits=1)) min")
            println("Durchschnitt: $(round(avg_per_run/60, digits=1)) min/run")
            println("Geschätzte Restzeit: $(round(remaining/60, digits=1)) min")
            println(" Status: $(JuMP.termination_status(model))")
            flush(stdout)

            # Extract results
            t_extract_start = time()
            flush(stdout)

            # Demand and prices use the same formulas as welfare
            demand_array = compute_welfare_demand(model)
            prices_array = compute_welfare_prices(model, params)

            results[(year, local_pricing)] = Dict(
                "generation"          => value.(model[:g_out]),
                "generation_capacity" => value.(model[:g_cap]),
                "storage_capacity"    => value.(model[:s_cap]),
                "injection_capacity"  => value.(model[:s_cap_inj]),
                "extraction_capacity" => value.(model[:s_cap_ext]),
                "injection"           => value.(model[:s_inj]),
                "extraction"          => value.(model[:s_ext]),
                "storage_level"       => value.(model[:soc]),
                "flow"                => value.(model[:flow]),
                "prices"              => prices_array,
                "demand"              => demand_array,
                "total_cost"          => compute_strategic_total_profit(model, params),
            )

            t_extract = time() - t_extract_start
            flush(stdout)

            #Save intermediate results 
            deterministic_strategic_behavior_results = results
            @save joinpath(@__DIR__, "results", "deterministic_strategic_behavior_results.jld2") deterministic_strategic_behavior_results
            flush(stdout)
        end
    end

    flush(stdout)
    return results
end

# ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
#-------------------------------------------------- create_deterministic_elastic_results_visualization --------------------------------------------------
function aggregate_elastic_result(r)
    # generation: [f, g, z, t] ->[g, z, t]
    gen = r["generation"]
    agg_gen_vals = [sum(gen[f, g, z, t] for f in Fₛ) for g in Gₛ, z in Zₛ, t in Tₛ]
    agg_gen = JuMP.Containers.DenseAxisArray(agg_gen_vals, Gₛ, Zₛ, collect(Tₛ))
 
    # generation_capacity: [f, g, z] -> [g, z]
    gcap = r["generation_capacity"]
    agg_gcap_vals = [sum(gcap[f, g, z] for f in Fₛ) for g in Gₛ, z in Zₛ]
    agg_gcap = JuMP.Containers.DenseAxisArray(agg_gcap_vals, Gₛ, Zₛ)
 
    # inj: [f, s, z, t] -> [s, z, t]
    inj = r["injection"]
    agg_inj_vals = [sum(inj[f, s, z, t] for f in Fₛ) for s in Sₛ, z in Zₛ, t in Tₛ]
    agg_inj = JuMP.Containers.DenseAxisArray(agg_inj_vals, Sₛ, Zₛ, collect(Tₛ))
 
    #ext: [f, s, z, t] -> [s, z, t]
    ext = r["extraction"]
    agg_ext_vals = [sum(ext[f, s, z, t] for f in Fₛ) for s in Sₛ, z in Zₛ, t in Tₛ]
    agg_ext = JuMP.Containers.DenseAxisArray(agg_ext_vals, Sₛ, Zₛ, collect(Tₛ))
 
    # flow: [f, z1, z2, t] -> [z1, z2, t]
    fl = r["flow"]
    agg_flow_vals = [sum(fl[f, z1, z2, t] for f in Fₛ) for z1 in Zₛ, z2 in Zₛ, t in Tₛ]
    agg_flow = JuMP.Containers.DenseAxisArray(agg_flow_vals, Zₛ, Zₛ, collect(Tₛ))
 
    return Dict(
        "generation"          => agg_gen,
        "generation_capacity" => agg_gcap,
        "storage_capacity"    => r["storage_capacity"],     
        "injection_capacity"  => r["injection_capacity"],   
        "extraction_capacity" => r["extraction_capacity"],  
        "injection"           => agg_inj,
        "extraction"          => agg_ext,
        "flow"                => agg_flow,
        "prices"              => r["prices"],               
        "demand"              => r["demand"],               
        "total_cost"          => r["total_cost"],
    )
end

function create_deterministic_elastic_results_visualization()
    GLMakie.activate!()
 
    @load joinpath(@__DIR__, "results", "deterministic_welfare_maximization_results.jld2") deterministic_welfare_maximization_results
    @load joinpath(@__DIR__, "results", "deterministic_strategic_behavior_results.jld2") deterministic_strategic_behavior_results
 
    welfare_agg  = Dict(k => aggregate_elastic_result(v)
                        for (k, v) in deterministic_welfare_maximization_results)
    strategic_agg = Dict(k => aggregate_elastic_result(v)
                         for (k, v) in deterministic_strategic_behavior_results)
 
    all_results = Dict(
        "Perfect Competition" => welfare_agg,
        "Strategic Behavior"   => strategic_agg,
    )
 
    behaviors = ["Perfect Competition", "Strategic Behavior"]
    scenarios = ["Local Pricing", "Copper Plate"]
    scen_vals = [true, false]
    keys_list = collect(keys(welfare_agg))
    years     = sort!(unique(first.(keys_list)))
 

    fig1 = Figure(size = (1400, 1800))
 
    dd_behav1 = Menu(fig1[1, 1], options = behaviors, width = 1000)
    dd_scen1  = Menu(fig1[1, 2], options = scenarios, width = 200)
    dd_year1  = Menu(fig1[1, 3], options = years,     width = 120)
 
    ax_price = Axis(fig1[2, 1:3],
        title = "Prices", xlabel = "Hour of Year", ylabel = "Price [€/MWh]",
        xticks = (0:2000:8000, ["0", "2000", "4000", "6000", "8000"]))
    ax_dispatch = Dict(
        z => Axis(fig1[2+i, 1:3],
            title = "Dispatch $z", xlabel = "Hour of Year", ylabel = "Generation [MW]",
            xticks = (0:2000:8000, ["0", "2000", "4000", "6000", "8000"]))
        for (i, z) in enumerate(Zₛ)
    )
 
    legend_entries = [
        [PolyElement(color = (CMAP[k], 0.85)) for k in [
            "Generation - Wind offshore", "Generation - Wind onshore",
            "Generation - Photovoltaics", "Generation - Loss of Load",
            "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
            "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        ]];
        [LineElement(color = :black, linewidth = 1.5)]
    ]
    legend_labels = [
        "Generation - Wind offshore", "Generation - Wind onshore",
        "Generation - Photovoltaics", "Generation - Loss of Load",
        "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
        "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        "Demand",
    ]
    Legend(fig1[3:6, 4], legend_entries, legend_labels, framevisible = true)
 
    rowsize!(fig1.layout, 2, 150)
    for row in 3:6; rowsize!(fig1.layout, row, 150); end
 

    fig2 = Figure(size = (1400, 1000))
 
    dd_behav2 = Menu(fig2[1, 1], options = behaviors, width = 250)
    dd_scen2  = Menu(fig2[1, 2], options = scenarios, width = 200)
    dd_year2  = Menu(fig2[1, 3], options = years,     width = 120)
 
    cap_ylabels = ["Gen [MW]", "Inj [MW]", "Ext [MW]", "Sto [MWh]"]
    ax_cap = [
        Axis(fig2[1+i, j],
             title  = i == 1 ? "$(Zₛ[j]) Capacities" : "",
             ylabel = cap_ylabels[i])
        for i in 1:4, j in 1:4
    ]
 
    for i in 1:4, j in 1:4
        ax_cap[i, j].xticklabelsvisible = false
        ax_cap[i, j].xticksvisible = false
    end
 
    Legend(fig2[2:5, 5], legend_entries, legend_labels, framevisible = true)
 
    for row in 2:5; rowsize!(fig2.layout, row, 200); end

    function redraw1!()
        behav = behaviors[dd_behav1.i_selected[]]
        scen  = scen_vals[dd_scen1.i_selected[]]
        yr    = years[dd_year1.i_selected[]]
        r = all_results[behav][(yr, scen)]
        draw_prices!(ax_price, r)
        for z in Zₛ
            draw_dispatch!(ax_dispatch[z], r, z)
            ylims!(ax_dispatch[z], -1e4, 3e4)
            ax_dispatch[z].yticks = ([-1e4, 0, 1e4, 2e4, 3e4],
                ["-1x10⁴", "0", "1x10⁴", "2x10⁴", "3x10⁴"])
        end
    end
 
    function redraw2!()
        behav = behaviors[dd_behav2.i_selected[]]
        scen  = scen_vals[dd_scen2.i_selected[]]
        yr    = years[dd_year2.i_selected[]]
        r = all_results[behav][(yr, scen)]
        draw_capacities!(ax_cap, r)
        # Override ylims and yticks for elastic models
        for j in 1:4
            ylims!(ax_cap[1, j], 0, 4e4)
            ax_cap[1, j].yticks = ([0, 2e4, 4e4], ["0", "2x10⁴", "4x10⁴"])

            ylims!(ax_cap[2, j], 0, 8000)
            ax_cap[2, j].yticks = ([0, 2000, 4000, 6000, 8000], ["0", "2000", "4000", "6000", "8000"])

            ylims!(ax_cap[3, j], 0, 8000)
            ax_cap[3, j].yticks = ([0, 2000, 4000, 6000, 8000], ["0", "2000", "4000", "6000", "8000"])

            ylims!(ax_cap[4, j], 0, 6e5)
            ax_cap[4, j].yticks = ([0, 2e5, 4e5, 6e5],
                ["0", "2x10⁵", "4x10⁵", "6x10⁵"])
        end
    end
 
    redraw1!()
    redraw2!()
 
    on(dd_behav1.i_selected) do _; redraw1!(); end
    on(dd_scen1.i_selected)  do _; redraw1!(); end
    on(dd_year1.i_selected)  do _; redraw1!(); end
    on(dd_behav2.i_selected) do _; redraw2!(); end
    on(dd_scen2.i_selected)  do _; redraw2!(); end
    on(dd_year2.i_selected)  do _; redraw2!(); end
 
    display(GLMakie.Screen(), fig1)
    display(GLMakie.Screen(), fig2)
end



#-------------------------------------------------- get_stochastic_cost_minimization_results --------------------------------------------------
const Gₛ_bounded = filter(g -> g != "Loss of Load", Gₛ)
 
function define_stochastic_cost_params(local_pricing::Bool)
    r = 0.05
    af_30 = annuity(r, 30)
    af_15 = annuity(r, 15)
 
    c_g = Dict(
        "Wind offshore" => 2.8e6 * af_30,
        "Wind onshore"  => 1.2e6 * af_30,
        "Photovoltaics" => 0.6e6 * af_30,
        "Loss of Load"  => 1.0 * af_30,
    )
    c_var = Dict(
        "Wind offshore" => 1.0, "Wind onshore" => 1.0,
        "Photovoltaics" => 1.0, "Loss of Load" => 1000.0,
    )
    c_s_energy = Dict("Batteries" => 0.3e6 * af_15, "Hydrogen" => 0.003e6 * af_30)
    c_s_inj    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 1.4e6 * af_30)
    c_s_ext    = Dict("Batteries" => 1.0 * af_15,   "Hydrogen" => 0.6e6 * af_30)
    η_inj      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    η_ext      = Dict("Batteries" => 0.95, "Hydrogen" => 0.60)
    c_flow     = 1.0
 
    f_max = Dict(
        (z1, z2) => (local_pricing ? 0.0 : 100_000.0)
        for z1 in Zₛ, z2 in Zₛ
    )
 
    return (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
              η_inj, η_ext, c_flow, f_max)
end
 

function prepare_stochastic_scenarios(data)
    years = sort!(unique(data.Year))
    scenario_data = Dict{Int, NamedTuple}()
    for year in years
        availability, demand = extract_timeseries(data, year)
        scenario_data[year] = (availability=availability, demand=demand)
    end
    probabilities = fill(1.0 / length(years), length(years))
    return scenario_data, years, probabilities
end
 

function build_sddp_cost_model(optimizer, cost_params, scenario_data, years, probabilities, lower_bound)
    (; c_g, c_var, c_s_energy, c_s_inj, c_s_ext,
       η_inj, η_ext, c_flow, f_max) = cost_params
 
    _t0 = time()
    flush(stdout)
 
    model = SDDP.LinearPolicyGraph(;
        stages = 2,
        sense = :Min,
        lower_bound = lower_bound,
        optimizer = optimizer,
    ) do sp, stage
 
        @variable(sp, generation_capacity[g in Gₛ, z in Zₛ] >= 0,
            SDDP.State, initial_value = 0.0)
        @variable(sp, storage_capacity[s in Sₛ, z in Zₛ] >= 0,
            SDDP.State, initial_value = 0.0)
        @variable(sp, injection_capacity[s in Sₛ, z in Zₛ] >= 0,
            SDDP.State, initial_value = 0.0)
        @variable(sp, extraction_capacity[s in Sₛ, z in Zₛ] >= 0,
            SDDP.State, initial_value = 0.0)
 

        @variable(sp, generation[g in Gₛ, z in Zₛ, t in Tₛ] >= 0)
        @variable(sp, injection[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
        @variable(sp, extraction[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
        @variable(sp, soc[s in Sₛ, z in Zₛ, t in Tₛ] >= 0)
        @variable(sp, flow[z1 in Zₛ, z2 in Zₛ, t in Tₛ])
        @variable(sp, flow_abs[z1 in Zₛ, z2 in Zₛ, t in Tₛ] >= 0)
 
        #Auxiliary variables for recording demand and prices
        @variable(sp, demand[z in Zₛ, t in Tₛ] >= 0)
        @variable(sp, prices[z in Zₛ, t in Tₛ] >= 0)
 
        if stage == 1

            flush(stdout)
 
            @stageobjective(sp,
                sum(c_g[g] * generation_capacity[g, z].out
                    for g in Gₛ_bounded, z in Zₛ) +
                sum(c_s_energy[s] * storage_capacity[s, z].out
                    for s in Sₛ, z in Zₛ) +
                sum(c_s_inj[s] * injection_capacity[s, z].out
                    for s in Sₛ, z in Zₛ) +
                sum(c_s_ext[s] * extraction_capacity[s, z].out
                    for s in Sₛ, z in Zₛ))
             flush(stdout)
 
        else

            _ts2 = time()
            flush(stdout)
 
            #Fix capacities (pass through) 
            @constraint(sp, [g in Gₛ, z in Zₛ],
                generation_capacity[g, z].out == generation_capacity[g, z].in)
            @constraint(sp, [s in Sₛ, z in Zₛ],
                storage_capacity[s, z].out == storage_capacity[s, z].in)
            @constraint(sp, [s in Sₛ, z in Zₛ],
                injection_capacity[s, z].out == injection_capacity[s, z].in)
            @constraint(sp, [s in Sₛ, z in Zₛ],
                extraction_capacity[s, z].out == extraction_capacity[s, z].in)
 
            flush(stdout)
 
            @constraint(sp, gen_avail[g in Gₛ_bounded, z in Zₛ, t in Tₛ],
                generation[g, z, t] <= 1.0 * generation_capacity[g, z].in)
            flush(stdout)
 
            # Storage power limits
            @constraint(sp, inj_limit[s in Sₛ, z in Zₛ, t in Tₛ],
                injection[s, z, t] <= injection_capacity[s, z].in)
            @constraint(sp, ext_limit[s in Sₛ, z in Zₛ, t in Tₛ],
                extraction[s, z, t] <= extraction_capacity[s, z].in)
            @constraint(sp, soc_limit[s in Sₛ, z in Zₛ, t in Tₛ],
                soc[s, z, t] <= storage_capacity[s, z].in)
            flush(stdout)
 
            # Storage dynamics
            @constraint(sp, storage_dynamics[s in Sₛ, z in Zₛ, t in Tₛ],
                soc[s, z, t] == soc[s, z, T₍prev₎[t]] +
                    injection[s, z, t] - extraction[s, z, t])
            flush(stdout)
 
            # Flow limits
            @constraint(sp, flow_upper[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
                flow[z1, z2, t] <= f_max[(z1, z2)])
            @constraint(sp, flow_lower[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
                flow[z1, z2, t] >= -f_max[(z1, z2)])
            @constraint(sp, flow_abs_pos[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
                flow_abs[z1, z2, t] >= flow[z1, z2, t])
            @constraint(sp, flow_abs_neg[z1 in Zₛ, z2 in Zₛ, t in Tₛ],
                flow_abs[z1, z2, t] >= -flow[z1, z2, t])
            flush(stdout)
 
            # Market clearing (RHS = 0.0, updated in parameterize)
            @constraint(sp, market_clearing[z in Zₛ, t in Tₛ],
                sum(generation[g, z, t] for g in Gₛ) +
                sum(η_ext[s] * extraction[s, z, t] for s in Sₛ) +
                sum(flow[z2, z, t] for z2 in Zₛ if z2 != z)
                >=
                0.0 +
                sum(injection[s, z, t] / η_inj[s] for s in Sₛ) +
                sum(flow[z, z2, t] for z2 in Zₛ if z2 != z))
            flush(stdout)
 
            #Stage 2 objective
            flush(stdout)
            stage2_cost = AffExpr()
            for g in Gₛ, z in Zₛ, t in Tₛ
                add_to_expression!(stage2_cost, c_var[g], generation[g, z, t])
            end
            for z1 in Zₛ, z2 in Zₛ, t in Tₛ
                add_to_expression!(stage2_cost, c_flow, flow_abs[z1, z2, t])
            end
            @stageobjective(sp, stage2_cost)
            flush(stdout)
 
            #Parameterize 
            flush(stdout)
            SDDP.parameterize(sp, years, probabilities) do year
                avail = scenario_data[year].availability
                dem   = scenario_data[year].demand
                # Update availability coefficients
                for g in Gₛ_bounded, z in Zₛ, t in Tₛ
                    JuMP.set_normalized_coefficient(
                        gen_avail[g, z, t],
                        generation_capacity[g, z].in,
                        -avail[(g, z, t)])
                end
                # Update demand RHS and fix auxiliary variables
                for z in Zₛ, t in Tₛ
                    d = dem[(z, t)]
                    JuMP.set_normalized_rhs(market_clearing[z, t], d)
                    JuMP.fix(demand[z, t], d; force = true)
                    JuMP.fix(prices[z, t], 0.0; force = true)
                end
            end
 
            flush(stdout)
        end
    end
 
    flush(stdout)
    return model
end
 

function get_stochastic_cost_minimization_results(
    optimizer, local_pricing, iteration_limit = 1, lower_bound = -Inf,
)

    flush(stdout)
 
    _t_total = time()
 
    #Load data 
    _t = time()
    @load joinpath(@__DIR__, "results", "data.jld2") data
    flush(stdout)
 
    # Prep parameters
    cost_params = define_stochastic_cost_params(local_pricing)
    scenario_data, years, probabilities = prepare_stochastic_scenarios(data)
    n_scenarios = length(years)
    flush(stdout)
 
    #Build SDDP model
    _t_build = time()
    model = build_sddp_cost_model(
        optimizer, cost_params, scenario_data, years, probabilities, lower_bound)
    t_build = time() - _t_build
    flush(stdout)
 
    #4. Train 
    _t_train = time()
    flush(stdout)
    SDDP.train(model; iteration_limit = iteration_limit)
    t_train = time() - _t_train
    flush(stdout)
 
    # Simulate
    _t_sim = time()
    flush(stdout)
 
    record_vars = [
        :generation_capacity, :storage_capacity,
        :injection_capacity, :extraction_capacity,
        :generation, :injection, :extraction,
        :flow, :demand, :prices,
    ]
 
    # One simulation per year, in sorted order, using SDDP.Historical
    # -> result[idx][2][:noise_term] == years[idx]
    stochastic_cost_minimization_results = Vector{Vector{Dict{Symbol,Any}}}()
    for (i, year) in enumerate(years)
        sim = SDDP.simulate(
            model, 1, record_vars;
            sampling_scheme = SDDP.Historical([(1, nothing), (2, year)]),
        )
        push!(stochastic_cost_minimization_results, sim[1])
        flush(stdout)
    end
 
    t_sim = time() - _t_sim
    flush(stdout)
 
    # save raw simulate output
    @save joinpath(@__DIR__, "results", "stochastic_cost_minimization_results.jld2") stochastic_cost_minimization_results
 
    t_total = time() - _t_total
    flush(stdout)
 
    return stochastic_cost_minimization_results
end
 
 
function compute_marginal_prices(stage2)
    gen = stage2[:generation]
    c_var_local = Dict(
        "Wind offshore" => 1.0, "Wind onshore" => 1.0,
        "Photovoltaics" => 1.0, "Loss of Load" => 1000.0,
    )
    price_vals = [
        begin
            marginal = 0.0
            for g in Gₛ
                if gen[g, z, t] > 1e-6
                    marginal = max(marginal, c_var_local[g])
                end
            end
            marginal
        end
        for z in Zₛ, t in Tₛ
    ]
    return JuMP.Containers.DenseAxisArray(price_vals, Zₛ, collect(Tₛ))
end
 

function sddp_sim_to_result_dict(sim)
    stage1 = sim[1]
    stage2 = sim[2]
 
    return Dict(
        # capacities: extract .out from SDDP.State (first-stage decision)
        "generation_capacity" => JuMP.Containers.DenseAxisArray(
            [stage1[:generation_capacity][g, z].out for g in Gₛ, z in Zₛ],
            Gₛ, Zₛ),
        "storage_capacity" => JuMP.Containers.DenseAxisArray(
            [stage1[:storage_capacity][s, z].out for s in Sₛ, z in Zₛ],
            Sₛ, Zₛ),
        "injection_capacity" => JuMP.Containers.DenseAxisArray(
            [stage1[:injection_capacity][s, z].out for s in Sₛ, z in Zₛ],
            Sₛ, Zₛ),
        "extraction_capacity" => JuMP.Containers.DenseAxisArray(
            [stage1[:extraction_capacity][s, z].out for s in Sₛ, z in Zₛ],
            Sₛ, Zₛ),
        # operational variables from stage 2
        "generation" => stage2[:generation],
        "injection"  => stage2[:injection],
        "extraction" => stage2[:extraction],
        "flow"       => stage2[:flow],
        "demand"     => stage2[:demand],
        # Prices: not infered by JuMP variable
        "prices"     => compute_marginal_prices(stage2),
    )
end

#-------------------------------------------------- create_stochastic_cost_minimization_results_visualization --------------------------------------------------


function create_stochastic_cost_minimization_results_visualization()
    GLMakie.activate!()
 
    @load joinpath(@__DIR__, "results", "stochastic_cost_minimization_results.jld2") stochastic_cost_minimization_results
    raw = stochastic_cost_minimization_results
 
    # Build year -> converted result dict mapping
    n_sims = length(raw)
    sim_years = [raw[i][2][:noise_term] for i in 1:n_sims]
    result_map = Dict(sim_years[i] => sddp_sim_to_result_dict(raw[i]) for i in 1:n_sims)
    years = sort!(collect(keys(result_map)))
 
    #Fig 1: Prices; Dispatch
    fig1 = Figure(size = (1400, 1800))
 
    dd_year1 = Menu(fig1[1, 1], options = years, width = 1000)
 
    ax_price = Axis(fig1[2, 1],
        title = "Prices", xlabel = "Hour of Year", ylabel = "Price [€/MWh]")
    ax_dispatch = Dict(
        z => Axis(fig1[2+i, 1],
            title = "Dispatch $z", xlabel = "Hour of Year", ylabel = "Generation [MW]")
        for (i, z) in enumerate(Zₛ)
    )
 
    legend_entries = [
        [PolyElement(color = (CMAP[k], 0.85)) for k in [
            "Generation - Wind offshore", "Generation - Wind onshore",
            "Generation - Photovoltaics", "Generation - Loss of Load",
            "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
            "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        ]];
        [LineElement(color = :black, linewidth = 1.5)]
    ]
    legend_labels = [
        "Generation - Wind offshore", "Generation - Wind onshore",
        "Generation - Photovoltaics", "Generation - Loss of Load",
        "Storage Extraction - Battery", "Storage Extraction - Hydrogen", "Imports",
        "Storage Injection - Battery", "Storage Injection - Hydrogen", "Exports",
        "Demand",
    ]
    Legend(fig1[3:6, 2], legend_entries, legend_labels, framevisible = true)
 
    rowsize!(fig1.layout, 2, 150)
    for row in 3:6; rowsize!(fig1.layout, row, 150); end
 
    #Fig 2: Cap
    fig2 = Figure(size = (1400, 1000))
 
    dd_year2 = Menu(fig2[1, 1], options = years, width = 120)
 
    cap_ylabels = ["Gen [MW]", "Inj [MW]", "Ext [MW]", "Sto [MWh]"]
    ax_cap = [
        Axis(fig2[1+i, j],
             title  = i == 1 ? "$(Zₛ[j]) Capacities" : "",
             ylabel = cap_ylabels[i])
        for i in 1:4, j in 1:4
    ]
 
    for i in 1:4, j in 1:4
        ax_cap[i, j].xticklabelsvisible = false
        ax_cap[i, j].xticksvisible = false
    end
 
    Legend(fig2[2:5, 5], legend_entries, legend_labels, framevisible = true)
 
    for row in 2:5; rowsize!(fig2.layout, row, 200); end
 

    function redraw1!()
        r = result_map[years[dd_year1.i_selected[]]]
        draw_prices!(ax_price, r)
        for z in Zₛ
            draw_dispatch!(ax_dispatch[z], r, z)
        end
    end
 
    function redraw2!()
        r = result_map[years[dd_year2.i_selected[]]]
        draw_capacities!(ax_cap, r)
    end
 
    redraw1!()
    redraw2!()
 
    on(dd_year1.i_selected) do _; redraw1!(); end
    on(dd_year2.i_selected) do _; redraw2!(); end
 
    display(GLMakie.Screen(), fig1)
    display(GLMakie.Screen(), fig2)
end