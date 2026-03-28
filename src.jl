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
            ylims!(ax, 0, 1)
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
