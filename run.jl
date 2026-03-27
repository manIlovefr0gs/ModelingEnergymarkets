# 123456, 098765 (mat no of group members) <-- ERST AUSTAUSCHEN WENN FERTIG, SONST MARNR IM INTERNET

include(joinpath(@__DIR__, "src.jl"))

optimizer = Gurobi.Optimizer
print("Combining Data: ")
combine_data()
println("Done.")
print("Creating Data Inspection: ")
create_data_inspection()
println("Done.")

println("Running Deterministic Cost Minimization:")
get_deterministic_cost_minimization_results(optimizer)
println("Done.")

#create_deterministic_cost_minimization_results_visualization()

#get_deterministic_welfare_maximization_results(optimizer)
#get_deterministic_strategic_behavior_results(optimizer)
#create_deterministic_elastic_results_visualization()

#get_stochastic_cost_minimization_results(optimizer, true, 10, 1e+10)
#create_stochastic_cost_minimization_results_visualization()
