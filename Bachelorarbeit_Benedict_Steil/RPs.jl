# ==============================================================================
# RPs.jl
# Generiert und speichert hochauflösende Recurrence Plots (300 DPI) für ALLE
# Testsysteme der Bachelorarbeit (Klassen 1A bis 8D inkl. 2-Torus, SNA,
# Doppelpendel und GEOFON-Seismik-Geysir-Daten).
# ==============================================================================

using Plots
using DifferentialEquations
using Random

# ==============================================================================
# 0. PFAD-KONFIGURATION & BASIS-HELFER
# ==============================================================================
# Quellordner der vorbereiteten CSV-Datensätze (SNA, Doppelpendel, GEOFON Geysir):
const LITERATUR_DIR = raw"C:\Users\Benedict\OneDrive\Dokumente\Phzsik\Bachelor\PIK\Bachelorarbeit\Marwan\Literatur"

# Zielordner für alle gespeicherten Recurrence Plots:
const OUTPUT_DIR = raw"C:\Users\Benedict\OneDrive\Dokumente\Phzsik\Bachelor\PIK\Bachelorarbeit\Marwan\Git\BA - Steil\RPs_der_Testsysteme\4"

# Legt den Zielordner inklusive fehlender Unterordner automatisch an, falls er noch nicht existiert:
mkpath(OUTPUT_DIR)

"""
    load_csv_matrix(filepath::String) -> Matrix{Float64}

Liest eine vorbereitete CSV-Datei rein mit Base-Julia-Funktionen ein (kein CSV.jl nötig).
"""
function load_csv_matrix(filepath::String)
    lines = filter(!isempty, readlines(filepath)) # Leere Zeilen am Dateiende entfernen
    n_rows = length(lines)
    first_parts = split(lines[1], ',')
    n_cols = length(first_parts)
    mat = Matrix{Float64}(undef, n_rows, n_cols)
    @inbounds for r in 1:n_rows
        parts = split(lines[r], ',')
        for c in 1:n_cols
            mat[r, c] = parse(Float64, parts[c])
        end
    end
    return mat
end


# ==============================================================================
# 1. SYSTEM-GENERATOREN (100% identisch zu my_test_big_RP_8.jl!)
# ==============================================================================

# Parametrisiertes Rössler-ODE-System (für Standard-Chaos UND Funnel-Regime):
function roessler!(du, u, p, t)
    a, b, c = p
    du[1] = -u[2] - u[3]
    du[2] = u[1] + a * u[2]
    du[3] = b + u[3] * (u[1] - c)
end

# Explizites Euler-Lorenz-System (Standard-Parameter σ=10, ρ=28, β=8/3):
function generate_lorenz(N::Int; dt::Float64=0.01, σ::Float64=10.0, ρ::Float64=28.0, β::Float64=8/3)
    x = zeros(Float64, N, 3)
    x[1, :] .= [1.0, 1.0, 1.0]
    @inbounds for i in 1:(N - 1)
        dx = σ * (x[i, 2] - x[i, 1])
        dy = x[i, 1] * (ρ - x[i, 3]) - x[i, 2]
        dz = x[i, 1] * x[i, 2] - β * x[i, 3]
        x[i + 1, 1] = x[i, 1] + dx * dt
        x[i + 1, 2] = x[i, 2] + dy * dt
        x[i + 1, 3] = x[i, 3] + dz * dt
    end
    return x
end

# 4D Quasiperiodischer 2-Torus mit inkommensurablem Frequenzverhältnis 1 : √2:
# Sauberes 4D-Embedding auf S¹ × S¹ -> distanzabhängig NUR von |i - j| -> spärliche lange Diagonalen!
function generate_2torus(N::Int; dt::Float64=0.2)
    t = range(0.0, step=dt, length=N)
    return hcat(cos.(t), sin.(t), cos.(sqrt(2.0) .* t), sin.(sqrt(2.0) .* t))
end

# Logistische Abbildung x_{n+1} = a * x_n * (1 - x_n) mit 500 Schritten Einschwing-Transiente:
function generate_logistic_map(N::Int; a::Float64=4.0, x0::Float64=0.4)
    x = zeros(Float64, N + 500, 1)
    x[1, 1] = x0
    @inbounds for i in 1:(N + 499)
        x[i + 1, 1] = a * x[i, 1] * (1.0 - x[i, 1])
    end
    return x[501:end, :]
end

# Autoregressives Rotes Klima-Rauschen AR(1): x_{n+1} = α * x_n + 0.5 * η_n
function generate_ar1_red_noise(N::Int; α::Float64=0.86, seed::Int=123)
    rng = MersenneTwister(seed)
    x = zeros(Float64, N, 1)
    x[1, 1] = randn(rng)
    @inbounds for i in 1:(N - 1)
        x[i + 1, 1] = α * x[i, 1] + 0.5 * randn(rng)
    end
    return x
end


# ==============================================================================
# 2. RP-PLOTTER & SPEICHER-ROUTINE
# ==============================================================================
"""
    save_recurrence_plot(system_name, x, ε; max_plot_size=1200, downsample=false)

Berechnet die binäre Rekurrenzmatrix (als speichereffiziente BitMatrix) und speichert sie
als 300-DPI-PNG im konfigurierten `OUTPUT_DIR`.
- `downsample = false`: Plottet den fein aufgelösten Ausschnitt `x[1:max_plot_size, :]` (zeigt feine Diagonalen exakt).
- `downsample = true` : Nimmt `max_plot_size` gleichmäßig verteilte Zeitpunkte über die gesamte Zeitreihe
                        (optimal für globale Makrostrukturen wie Geysir-Ausbrüche oder Drift über N=10000!).
"""
function save_recurrence_plot(
    system_name::String,
    x::AbstractMatrix,
    ε::Float64;
    max_plot_size::Int = 1200,
    downsample::Bool = false
)
    N_total, dim = size(x)

    # Auswahl der Indizes für das Plotting (verhindert RAM-/Plot-Überlauf bei N=10000):
    if downsample && N_total > max_plot_size
        idxs = round.(Int, range(1, N_total, length=max_plot_size))
        mode_tag = "overview_stride"
    else
        N_cut = min(N_total, max_plot_size)
        idxs = 1:N_cut
        mode_tag = "window_1_$(N_cut)"
    end
    N_sys = length(idxs)

    # BitMatrix speichert 1 Bit pro Pixel (1200×1200 benötigt nur ~180 KB RAM!):
    R = falses(N_sys, N_sys)
    ε2 = ε^2
    black_count = 0

    @inbounds for a in 1:N_sys
        ia = idxs[a]
        R[a, a] = true # Hauptdiagonale (LOI) ist immer schwarz
        for b in 1:(a - 1)
            ib = idxs[b]
            D2 = 0.0
            for k in 1:dim
                diff = x[ia, k] - x[ib, k]
                D2 += diff * diff
            end
            if D2 <= ε2
                R[a, b] = true
                R[b, a] = true
                black_count += 2
            end
        end
    end

    # Empirische RR des geplotteten Ausschnitts (ohne LOI) für die Titelzeile:
    rr_plot = N_sys > 1 ? (black_count / (N_sys * (N_sys - 1))) : 0.0

    # Dateiname von Sonderzeichen säubern und vollständig im Zielordner OUTPUT_DIR ablegen:
    safe_name = replace(system_name, r"[^a-zA-Z0-9_\-]" => "_")
    safe_name = replace(safe_name, r"_+" => "_")
    filepath = joinpath(OUTPUT_DIR, "RP_$(safe_name)_$(mode_tag).png")

    # Plots.heatmap legt (1,1) unten links ab -> LOI verläuft exakt von links unten nach rechts oben!
    p = heatmap(
        1:N_sys, 1:N_sys, R;
        c = cgrad([:white, :black]),
        aspect_ratio = :equal,
        legend = false,
        xlims = (1, N_sys),
        ylims = (1, N_sys),
        xlabel = downsample ? "Time (downsampled index)" : "Time (index)",
        ylabel = downsample ? "Time (downsampled index)" : "Time (index)",
        title = "$system_name\n(N_plot=$N_sys, ε=$(round(ε, digits=4)), RR_plot=$(round(rr_plot*100, digits=2))%)",
        titlefontsize = 9,
        framestyle = :box,
        grid = false,
        dpi = 300
    )

    savefig(p, filepath)
    println("-> Gespeichert: $filepath  [RR_plot = $(round(rr_plot*100, digits=2))%]")
end

"""
    plot_csv_dataset(title, filename; max_plot_size=1200, also_overview=false)

Lädt eine CSV-Zeitreihe aus `LITERATUR_DIR`, berechnet ε = 0.1 * (max - min) auf der vollen
Zeitreihe (identisch zum Benchmark!) und speichert den Recurrence Plot (bei `also_overview=true`
zusätzlich einen Makro-Übersichts-RP über alle 10000 Punkte, z.B. für die Geysir-Bursts).
"""
function plot_csv_dataset(title::String, filename::String; max_plot_size::Int=1200, also_overview::Bool=false)
    filepath = joinpath(LITERATUR_DIR, filename)
    if !isfile(filepath)
        println("[WARNUNG] CSV nicht gefunden (übersprungen): $filepath")
        return
    end
    x_mat = load_csv_matrix(filepath)
    if !all(isfinite, x_mat)
        println("[FEHLER] CSV enthält NaN/Inf (übersprungen): $filename")
        return
    end
    ε_val = 0.1 * (maximum(x_mat) - minimum(x_mat))
    save_recurrence_plot(title, x_mat, ε_val; max_plot_size=max_plot_size, downsample=false)
    if also_overview
        save_recurrence_plot(title, x_mat, ε_val; max_plot_size=max_plot_size, downsample=true)
    end
end


# ==============================================================================
# 3. AUSFÜHRUNG FÜR ALLE TESTSYSTEME (KLASSEN 1A BIS 8D)
# ==============================================================================
function generate_all_rps(; N_points::Int=10000, max_plot_size::Int=1200)
    println("="^72)
    println("Starte RP-Generierung für alle Testsysteme -> Zielordner:")
    println("  $OUTPUT_DIR")
    println("="^72)

    # --- KLASSE 1: KONTINUIERLICHES STANDARD-CHAOS ---
    prob_r = ODEProblem(roessler!, [-6.2668, -1.3413, 0.0166], (0.0, (N_points + 100 - 1) * 0.2), (0.2, 0.2, 5.7))
    sol_r  = solve(prob_r, Tsit5(), saveat=0.2)
    x_c1   = copy(transpose(reduce(hcat, sol_r.u)))[101:end, :]
    ε_c1   = 0.1 * (maximum(x_c1) - minimum(x_c1))
    save_recurrence_plot("KLASSE_1A_CHAOS_ROESSLER", x_c1, ε_c1; max_plot_size=max_plot_size)

    x_lorenz = generate_lorenz(N_points)
    ε_lorenz = 0.1 * (maximum(x_lorenz) - minimum(x_lorenz))
    save_recurrence_plot("KLASSE_1B_CHAOS_LORENZ", x_lorenz, ε_lorenz; max_plot_size=max_plot_size)

    # --- KLASSE 2: PERIODISCHE & QUASIPERIODISCHE SYSTEME (inkl. 4D 2-Torus) ---
    t_h1 = range(0.0, step=0.1, length=N_points)
    x_h1 = reshape(sin.(t_h1), :, 1)
    ε_h1 = 0.1 * (maximum(x_h1) - minimum(x_h1))
    save_recurrence_plot("KLASSE_2A_PERIODIC_BE_1D", x_h1, ε_h1; max_plot_size=max_plot_size)

    x_h2 = hcat(sin.(t_h1), cos.(t_h1))
    ε_h2 = 0.1 * (maximum(x_h2) - minimum(x_h2))
    save_recurrence_plot("KLASSE_2B_PERIODIC_PD_2D", x_h2, ε_h2; max_plot_size=max_plot_size)

    rng_2c = MersenneTwister(123)
    x_h3 = hcat(sin.(t_h1), cos.(t_h1)) .+ 0.05 .* randn(rng_2c, N_points, 2)
    ε_h3 = 0.1 * (maximum(x_h3) - minimum(x_h3))
    save_recurrence_plot("KLASSE_2C_PERIODIC_NOISY", x_h3, ε_h3; max_plot_size=max_plot_size)

    x_h4 = hcat(sin.(t_h1) .+ sin.(sqrt(2.0) .* t_h1), cos.(t_h1) .+ cos.(sqrt(2.0) .* t_h1))
    ε_h4 = 0.1 * (maximum(x_h4) - minimum(x_h4))
    save_recurrence_plot("KLASSE_2D_QUASIPERIODIC_2D", x_h4, ε_h4; max_plot_size=max_plot_size)

    t_h5 = range(0.0, step=0.1 * pi, length=N_points)
    x_h5 = hcat(sin.(t_h5), cos.(t_h5))
    ε_h5 = 0.1 * (maximum(x_h5) - minimum(x_h5))
    save_recurrence_plot("KLASSE_2E_PERIODIC_RESONANZ", x_h5, ε_h5; max_plot_size=max_plot_size)

    # NEU: 4D Quasiperiodischer 2-Torus (spärliche lange nicht-äquidistante Diagonalen -> Test für Gap-Router!)
    x_torus = generate_2torus(N_points; dt=0.2)
    ε_torus = 0.15 * (maximum(x_torus) - minimum(x_torus)) # ε = 0.30 -> RR ≈ 0.7% (klare spärliche Diagonalen!)
    save_recurrence_plot("KLASSE_2F_QUASIPERIODIC_2TORUS_4D", x_torus, ε_torus; max_plot_size=max_plot_size)

    # --- KLASSE 3: WEISSES RAUSCHEN ---
    rng_3 = MersenneTwister(123)
    x_noise = reshape(randn(rng_3, N_points), :, 1)
    ε_noise = 0.1 * (maximum(x_noise) - minimum(x_noise))
    save_recurrence_plot("KLASSE_3_WHITE_NOISE", x_noise, ε_noise; max_plot_size=max_plot_size)

    # --- KLASSE 4: DRIFT (RANDOM WALK) ---
    rng_4 = MersenneTwister(123)
    x_drift = reshape(cumsum(randn(rng_4, N_points)), :, 1)
    ε_drift = 0.1 * (maximum(x_drift) - minimum(x_drift))
    # Sowohl Detailfenster als auch Makro-Übersicht (zeigt das schmale Drift-Band über alle 10000 Punkte!):
    save_recurrence_plot("KLASSE_4_DRIFT_RANDOM_WALK", x_drift, ε_drift; max_plot_size=max_plot_size, downsample=false)
    save_recurrence_plot("KLASSE_4_DRIFT_RANDOM_WALK", x_drift, ε_drift; max_plot_size=max_plot_size, downsample=true)

    # --- KLASSE 5: STRANGE NONCHAOTIC ATTRACTORS (CSV aus Literatur-Ordner) ---
    plot_csv_dataset("KLASSE_5A_SNA_CUBIC_HH", "sna_cubic_heagy_hammel_N$(N_points).csv"; max_plot_size=max_plot_size)
    plot_csv_dataset("KLASSE_5B_SNA_LOGISTIC_FRACTAL", "sna_logistic_fractal_N$(N_points).csv"; max_plot_size=max_plot_size)

    # --- KLASSE 6: QUANTEN- & KLASSISCHES DOPPELPENDEL (CSV aus Literatur-Ordner) ---
    plot_csv_dataset("KLASSE_6A_QUANTUM_DOUBLE_PENDULUM", "quantum_double_pendulum_Perotti2004_N$(N_points).csv"; max_plot_size=max_plot_size)
    plot_csv_dataset("KLASSE_6B_CLASSICAL_DOUBLE_PENDULUM", "classical_double_pendulum_chaotic_N$(N_points).csv"; max_plot_size=max_plot_size)

    # --- KLASSE 7: GEOFON SEISMIK STROKKUR GEYSIR 2017 & 2020 (CSV aus Literatur-Ordner) ---
    # `also_overview=true` erstellt zusätzlich den vollen 10000-Punkte-Überblick (zeigt die Ausbruchs-Regimeblöcke!):
    plot_csv_dataset("KLASSE_7A_GEOFON_7L_2017_STROKKUR_GEYSER", "geofon_7L_2017_Strokkur_G1_embedded_N$(N_points).csv"; max_plot_size=max_plot_size, also_overview=true)
    plot_csv_dataset("KLASSE_7B_GEOFON_2Z_2020_STROKKUR_GEYSER", "geofon_2Z_2020_Strokkur_GE2_embedded_N$(N_points).csv"; max_plot_size=max_plot_size, also_overview=true)

    # --- KLASSE 8: WEITERE SCHLÜSSEL-SYSTEME AUS MARWAN ET AL. (2007, 2026) ---
    x_log4 = generate_logistic_map(N_points; a=4.0)
    ε_log4 = 0.1 * (maximum(x_log4) - minimum(x_log4))
    save_recurrence_plot("KLASSE_8A_LOGISTIC_CHAOS_a40", x_log4, ε_log4; max_plot_size=max_plot_size)

    x_log_lam = generate_logistic_map(N_points; a=3.679)
    ε_log_lam = 0.1 * (maximum(x_log_lam) - minimum(x_log_lam))
    save_recurrence_plot("KLASSE_8B_LOGISTIC_INTERMITTENCY_a3679", x_log_lam, ε_log_lam; max_plot_size=max_plot_size)

    prob_rf = ODEProblem(roessler!, [-6.2668, -1.3413, 0.0166], (0.0, (N_points + 100 - 1) * 0.2), (0.2925, 0.1, 8.5))
    sol_rf  = solve(prob_rf, Tsit5(), saveat=0.2)
    x_rf    = copy(transpose(reduce(hcat, sol_rf.u)))[101:end, :]
    ε_rf    = 0.1 * (maximum(x_rf) - minimum(x_rf))
    save_recurrence_plot("KLASSE_8C_ROESSLER_FUNNEL", x_rf, ε_rf; max_plot_size=max_plot_size)

    x_ar1 = generate_ar1_red_noise(N_points; α=0.86)
    ε_ar1 = 0.1 * (maximum(x_ar1) - minimum(x_ar1))
    save_recurrence_plot("KLASSE_8D_RED_NOISE_AR1", x_ar1, ε_ar1; max_plot_size=max_plot_size)

    println("\nAlle verfügbaren Recurrence Plots wurden erfolgreich generiert!")
end

generate_all_rps()