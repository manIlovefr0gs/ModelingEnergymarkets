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
    ax.yticks = ([-2e4, 0, 2e4], ["-2×10⁴", "0", "2×10⁴"])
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