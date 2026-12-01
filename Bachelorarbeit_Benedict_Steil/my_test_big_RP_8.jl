# ==============================================================================
# my_test_big_RP_8.jl
# Umfassende Benchmark-, Optionalen- & Parameter-Sensitivitäts-Suite
# für die Bachelorarbeit ("Efficient algorithm for recurrence quantification analysis")
#
# Bindet ein:
#   - ../Norberts_RQA_Code/RPLineLengths.jl (Norberts Original-Sampler & rqa)
#   - my_sampling.jl                        (Legacy-Matrix-Sampler, u.a. SMI LFBOTH)
#   - my_sampling_2.jl                      (Optimierte SVector-Hybride: hybrid1_smi_1D,
#                                            hybrid1_smi_2D, hybrid_auto, get_hist_woRP_2,
#                                            compute_rqa_measures)
# ==============================================================================

using BenchmarkTools
using Random
using Statistics
using StaticArrays
using DifferentialEquations
using Printf

# Exakte Reihenfolge der Includes (keine Namenskonflikte zwischen my_sampling und my_sampling_2!):
include(joinpath(@__DIR__, "../Norberts_RQA_Code/RPLineLengths.jl"))
include(joinpath(@__DIR__, "my_sampling.jl"))
include(joinpath(@__DIR__, "my_sampling_2.jl"))

# ==============================================================================
# 0. GLOBALE KONFIGURATION (Steuerung für Schnelltest vs. finale Thesis-Läufe)
# ==============================================================================
const LITERATUR_DIR = raw"C:\Users\Benedict\OneDrive\Dokumente\Phzsik\Bachelor\PIK\Bachelorarbeit\Marwan\Literatur"

# Modus-Schalter:
#   :fast   -> Schneller Komplettdurchlauf aller Systeme, Optionale & Sweeps (ideal zum Prüfen!)
#   :thesis -> Hohe statistische Präzision für finale Tabellen & Plots der Bachelorarbeit
const RUN_MODE = :fast

const N_POINTS         = 10000                          # Zeitreihenlänge (Standard: 10000)
const BENCH_SECONDS    = RUN_MODE === :thesis ? 1.5  : 0.25 # Max. Zeit pro @benchmark-Aufruf
const BENCH_SAMPLES    = RUN_MODE === :thesis ? 40   : 12   # Max. Wiederholungen pro @benchmark
const N_STAT_CLASSIC   = RUN_MODE === :thesis ? 30   : 10   # Statistische Läufe für klassische Sampler
const N_STAT_OPTIONALS = RUN_MODE === :thesis ? 20   : 5    # Statistische Läufe je 16er-Optional-Kombi
const N_STAT_SWEEP     = RUN_MODE === :thesis ? 15   : 5    # Statistische Läufe je Parameter-Sweep-Konfig

# Schalter, um Teilblöcke gezielt an-/abzuschalten:
const RUN_CLASSIC_REFS   = true # Block A: Norbert + Matrix-SMI-LFboth
const RUN_ALL_OPTIONALS  = true # Block B: Alle 16 Kombinationen der 4 Optionalen (quantil, corr, vert, horiz)
const RUN_PARAM_SWEEP    = true # Block C: Systematischer OFAT-Parameter-Sweep für 1D, 2D & hybrid_auto


# ==============================================================================
# 1. LOGGER, CSV-WRITER, SVector-KONVERTIERUNG & BASE-JULIA CSV-LOADER
# ==============================================================================

# Schreibt jede Zeile gleichzeitig ins Terminal (stdout) und in die Logdatei:
@inline function log_println(io::IO, args...)
    println(stdout, args...)
    flush(stdout)
    if io !== stdout
        println(io, args...)
        flush(io)
    end
end

# Schreibt die CSV-Kopfzeile für die spätere automatische Plot-/LaTeX-Auswertung:
function write_csv_header(csv_io::IO)
    println(csv_io,
        "system,N,dim,block,algorithm,config_name,opt_quant,opt_corr,opt_vert,opt_horiz," *
        "route_seed42,time_ms,allocs,mem_kib,countAll_mean,countAll_std," *
        "RR_mean,RR_std,RR_dRef,DET_mean,DET_std,DET_dRef," *
        "L_mean,L_std,L_dRef,ENTR_mean,ENTR_std,ENTR_dRef," *
        "Lmax_mean,DIV_mean,LAM_mean,LAM_dRef,TT_mean,TT_dRef,Vmax_mean,VENTR_mean," *
        "LAM_H_mean,TT_H_mean"
    )
    flush(csv_io)
end

# Schreibt eine einzelne Messzeile sauber formatiert in die CSV-Datei:
function write_csv_row(
    csv_io::IO, sys_name::String, N::Int, dim::Int, block::String, algo::String,
    cfg_name::String, opt_q::Bool, opt_c::Bool, opt_v::Bool, opt_h::Bool,
    route::Symbol, time_ms::Float64, allocs::Int, mem_kib::Float64,
    cnt_m::Float64, cnt_s::Float64,
    rr_m::Float64, rr_s::Float64, rr_d::Float64,
    det_m::Float64, det_s::Float64, det_d::Float64,
    l_m::Float64, l_s::Float64, l_d::Float64,
    entr_m::Float64, entr_s::Float64, entr_d::Float64,
    lmax_m::Float64, div_m::Float64,
    lam_m::Float64, lam_d::Float64, tt_m::Float64, tt_d::Float64,
    vmax_m::Float64, ventr_m::Float64, lamh_m::Float64, tth_m::Float64
)
    # Kommas im System-/Konfigurationsnamen entschärfen, damit CSV-Spalten nicht verrutschen:
    s_clean = replace(sys_name, ',' => ';')
    c_clean = replace(cfg_name, ',' => ';')
    @printf(csv_io, "%s,%d,%d,%s,%s,%s,%s,%s,%s,%s,%s,%.4f,%d,%.2f,%.1f,%.1f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.2f,%.6f,%.6f,%.6f,%.6f,%.6f,%.2f,%.6f,%.6f,%.6f\n",
        s_clean, N, dim, block, algo, c_clean,
        string(opt_q), string(opt_c), string(opt_v), string(opt_h), string(route),
        time_ms, allocs, mem_kib, cnt_m, cnt_s,
        rr_m, rr_s, rr_d, det_m, det_s, det_d, l_m, l_s, l_d, entr_m, entr_s, entr_d,
        lmax_m, div_m, lam_m, lam_d, tt_m, tt_d, vmax_m, ventr_m, lamh_m, tth_m
    )
    flush(csv_io)
end

"""
    to_svec(x_mat::Matrix{Float64}) -> Vector{SVector{D, Float64}}

Konvertiert eine N×D Matrix in einen reinen, zusammenhängenden Vector{SVector{D, Float64}}.
Durch `collect(...)` vermeiden wir jeden ReinterpretArray-Indizierungs-Overhead in heißen Schleifen!
"""
@inline function to_svec(x_mat::Matrix{Float64})
    D = size(x_mat, 2)
    mat_t = copy(transpose(x_mat)) # Transponieren, damit alle D Koordinaten von Zeitpunkt t im RAM nebeneinander liegen
    return collect(reinterpret(SVector{D, Float64}, vec(mat_t)))
end

"""
    load_csv_matrix(filepath::String) -> Matrix{Float64}

Liest vorbereitete CSV-Datensätze rein mit Base-Julia-Funktionen ein (kein externes Paket nötig).
"""
function load_csv_matrix(filepath::String)
    lines = filter(!isempty, readlines(filepath))
    n_rows = length(lines)
    n_cols = length(split(lines[1], ','))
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
# 2. UNPACK-HELFER & EXAKTER BASELINE-CACHE (get_hist_woRP_2)
# ==============================================================================

# Entpackt das variable Rückgabe-Tupel der Sampler einheitlich in (L, V_or_nothing, H_or_nothing, countAll):
@inline function unpack_sampler_result(res, compute_vertical::Bool, compute_horizontal::Bool)
    if compute_vertical && compute_horizontal
        return res[1], res[2], res[3], res[4]
    elseif compute_vertical
        return res[1], res[2], nothing, res[3]
    elseif compute_horizontal
        return res[1], nothing, res[2], res[3]
    else
        return res[1], nothing, nothing, res[2]
    end
end

"""
    get_or_compute_baseline!(cache, io, csv_io, sys_name, x_svec, ε_base;
                             epsilon_quantile, target_rr, apply_corr, artefact_steps,
                             W_override, need_vh)

Berechnet die exakte O(N²)-Referenz (`get_hist_woRP_2`) pro einzigartiger Konfiguration genau EINMAL
und speichert sie im Cache. Bei `epsilon_quantile=true` wird das Referenz-ε exakt mit Seed 42 geschätzt,
sodass die Referenzwerte exakt zum Quantil-Ziel passen!
"""
function get_or_compute_baseline!(
    cache::Dict{Tuple{Float64, Bool, Int, Int, Bool}, NamedTuple},
    io::IO, csv_io::IO, sys_name::String,
    x_svec::Vector{SVector{D, Float64}},
    ε_base::Float64;
    epsilon_quantile::Bool = false,
    target_rr::Float64 = 0.05,
    apply_corr::Bool = false,
    artefact_steps::Int = 1,
    W_override::Union{Int, Nothing} = nothing,
    need_vh::Bool = false
) where {D}
    N = length(x_svec)

    # Effektives ε für die exakte Referenz bestimmen:
    ε_eff = if epsilon_quantile
        sqrt(Float64(estimate_epsilon_sq_by_rr(MersenneTwister(42), x_svec, target_rr; samples=100000)))
    else
        ε_base
    end

    # Effektives Theiler-Fenster bestimmen (mit deterministischem Seed 42 für Reproduzierbarkeit):
    W_eff = if !apply_corr
        0
    elseif W_override !== nothing
        W_override
    else
        estimate_W(MersenneTwister(42), x_svec, ε_eff^2)
    end

    # Cache-Schlüssel (ε auf 8 signifikante Stellen gerundet gegen Float-Rauschen):
    key = (round(ε_eff, sigdigits=8), apply_corr, artefact_steps, W_eff, need_vh)
    if haskey(cache, key)
        return cache[key], ε_eff, W_eff
    end

    # Exakte O(N²)-Baseline messen und berechnen:
    t_start = time_ns()
    if need_vh
        L_ref, V_ref = get_hist_woRP_2(
            x_svec, ε_eff, apply_corr;
            artefact_steps=artefact_steps, compute_vertical=true, compute_horizontal=false,
            W_theiler=W_eff, rng=MersenneTwister(42)
        )
        H_ref = V_ref # Symmetrie im Auto-RP
    else
        L_ref = get_hist_woRP_2(
            x_svec, ε_eff, apply_corr;
            artefact_steps=artefact_steps, compute_vertical=false, compute_horizontal=false,
            W_theiler=W_eff, rng=MersenneTwister(42)
        )
        V_ref = nothing
        H_ref = nothing
    end
    t_ms = (time_ns() - t_start) / 1e6

    # Exakte Anzahl gültiger Pixel-Paare im oberen Dreieck außerhalb des Theiler-Fensters:
    min_dist = apply_corr ? max(1, W_eff + 1) : 1
    L_tri = max(0, N - min_dist)
    eff_pairs = (L_tri * (L_tri + 1)) >> 1

    # Alle RQA-Maße (Standard + Extended + Vertikal/Horizontal) auf der exakten Referenz berechnen:
    rqa_ref = compute_rqa_measures(
        L_ref, eff_pairs;
        V_hist=V_ref, H_hist=H_ref, compute_extended=true
    )

    # Übersichtlich loggen und als Referenzzeile in CSV schreiben:
    tag = @sprintf("woRP_2 [ε=%.4f, q=%s, corr=%s(st=%d,W=%d), vh=%s]",
                   ε_eff, string(epsilon_quantile), string(apply_corr), artefact_steps, W_eff, string(need_vh))
    if need_vh
        log_println(io, @sprintf(
            "  [BASELINE] %-54s | %7.1f ms | RR=%.5f DET=%.5f L=%.4f ENTR=%.4f | LAM=%.5f TT=%.4f",
            tag, t_ms, rqa_ref.RR, rqa_ref.DET, rqa_ref.L, rqa_ref.ENTR, rqa_ref.LAM, rqa_ref.TT
        ))
    else
        log_println(io, @sprintf(
            "  [BASELINE] %-54s | %7.1f ms | RR=%.5f DET=%.5f L=%.4f ENTR=%.4f | Lmax=%d",
            tag, t_ms, rqa_ref.RR, rqa_ref.DET, rqa_ref.L, rqa_ref.ENTR, rqa_ref.L_max
        ))
    end

    write_csv_row(
        csv_io, sys_name, N, D, "BASELINE", "woRP_2", tag,
        epsilon_quantile, apply_corr, need_vh, need_vh,
        :exact_woRP, t_ms, 0, 0.0, Float64(eff_pairs), 0.0,
        rqa_ref.RR, 0.0, 0.0, rqa_ref.DET, 0.0, 0.0, rqa_ref.L, 0.0, 0.0, rqa_ref.ENTR, 0.0, 0.0,
        Float64(rqa_ref.L_max), rqa_ref.DIV,
        need_vh ? rqa_ref.LAM : NaN, 0.0, need_vh ? rqa_ref.TT : NaN, 0.0,
        need_vh ? Float64(rqa_ref.V_max) : NaN, need_vh ? rqa_ref.V_ENTR : NaN,
        need_vh ? rqa_ref.LAM_H : NaN, need_vh ? rqa_ref.TT_H : NaN
    )

    cache[key] = rqa_ref
    return rqa_ref, ε_eff, W_eff
end


# ==============================================================================
# 3. KOMPAKTE BENCHMARK- & STATISTIK-AUSWERTUNG FÜR EINEN SAMPLER-AUFRUF
# ==============================================================================

"""
    eval_hybrid_config!(io, csv_io, sys_name, N, D, block_name, algo_name, cfg_name,
                        runner, ref_rqa; opt_q, opt_c, opt_v, opt_h, n_stat, route_ref)

Führt für eine konkrete `(Algorithmus, Konfiguration)`-Kombination aus:
1. Laufzeit- & Speicher-Benchmark (`@benchmark` mit konfiguriertem Zeit-/Sample-Limit).
2. Exakten Reproduzierbarkeits-Lauf mit `MersenneTwister(42)` (inkl. Routing-Pfad-Diagnose).
3. `n_stat` unabhängige statistische Läufe für Mittelwert ± Standardabweichung & Bias `Δ` zur Baseline.
4. Konsistenzprüfung von `compute_rqa_measures(..., compute_extended=false)` UND `compute_extended=true`.
5. Saubere Tabellenzeile in `.txt` + maschinenlesbare Zeile in `.csv`.
"""
@noinline function eval_hybrid_config!(
    io::IO, csv_io::IO, sys_name::String, N::Int, D::Int,
    block_name::String, algo_name::String, cfg_name::String,
    runner::F, ref_rqa::NamedTuple;
    opt_q::Bool = false, opt_c::Bool = false, opt_v::Bool = false, opt_h::Bool = false,
    n_stat::Int = 5,
    route_ref::Base.RefValue{Symbol} = Ref(:direct)
) where {F}
    # 1. Laufzeit- & Allokations-Benchmark (Warmup automatisch durch BenchmarkTools):
    b = @benchmark $runner(MersenneTwister(42)) seconds=BENCH_SECONDS samples=BENCH_SAMPLES evals=1
    t_ms    = median(b.times) / 1e6
    allocs  = b.allocs
    mem_kib = b.memory / 1024.0

    # 2. Exakter Seed-42-Lauf (erfasst gleichzeitig den gewählten Routing-Pfad in route_ref[]):
    route_ref[] = :direct
    res_42 = runner(MersenneTwister(42))
    route_42 = route_ref[]
    L42, V42, H42, c42 = unpack_sampler_result(res_42, opt_v, opt_h)

    # Prüfe sowohl Standard-RQA (`compute_extended=false`) als auch Extended-RQA (`compute_extended=true`):
    _rqa_std_42 = compute_rqa_measures(L42, c42; V_hist=V42, H_hist=H42, compute_extended=false)

    # 3. `n_stat` unabhängige statistische Läufe (jeder mit eigenem Seed 1000+k für volle Reproduzierbarkeit):
    cnt_arr   = Vector{Float64}(undef, n_stat)
    rr_arr    = Vector{Float64}(undef, n_stat)
    det_arr   = Vector{Float64}(undef, n_stat)
    l_arr     = Vector{Float64}(undef, n_stat)
    entr_arr  = Vector{Float64}(undef, n_stat)
    lmax_arr  = Vector{Float64}(undef, n_stat)
    div_arr   = Vector{Float64}(undef, n_stat)
    lam_arr   = fill(NaN, n_stat)
    tt_arr    = fill(NaN, n_stat)
    vmax_arr  = fill(NaN, n_stat)
    ventr_arr = fill(NaN, n_stat)
    lamh_arr  = fill(NaN, n_stat)
    tth_arr   = fill(NaN, n_stat)

    @inbounds for k in 1:n_stat
        res_k = runner(MersenneTwister(1000 + k))
        Lk, Vk, Hk, ck = unpack_sampler_result(res_k, opt_v, opt_h)
        rk = compute_rqa_measures(Lk, ck; V_hist=Vk, H_hist=Hk, compute_extended=true)
        cnt_arr[k]  = Float64(ck)
        rr_arr[k]   = rk.RR
        det_arr[k]  = rk.DET
        l_arr[k]    = rk.L
        entr_arr[k] = rk.ENTR
        lmax_arr[k] = Float64(rk.L_max)
        div_arr[k]  = rk.DIV
        if opt_v
            lam_arr[k]   = rk.LAM
            tt_arr[k]    = rk.TT
            vmax_arr[k]  = Float64(rk.V_max)
            ventr_arr[k] = rk.V_ENTR
        end
        if opt_h
            lamh_arr[k] = rk.LAM_H
            tth_arr[k]  = rk.TT_H
        end
    end

    # Statistische Kennzahlen & Bias Δ gegen exakte Referenz:
    cnt_m = mean(cnt_arr);  cnt_s = n_stat > 1 ? std(cnt_arr)  : 0.0
    rr_m  = mean(rr_arr);   rr_s  = n_stat > 1 ? std(rr_arr)   : 0.0; rr_d   = rr_m  - ref_rqa.RR
    det_m = mean(det_arr);  det_s = n_stat > 1 ? std(det_arr)  : 0.0; det_d  = det_m - ref_rqa.DET
    l_m   = mean(l_arr);    l_s   = n_stat > 1 ? std(l_arr)    : 0.0; l_d    = l_m   - ref_rqa.L
    en_m  = mean(entr_arr); en_s  = n_stat > 1 ? std(entr_arr) : 0.0; en_d   = en_m  - ref_rqa.ENTR # mind ein leerzeichen vor : ?!
    lmax_m = mean(lmax_arr); div_m = mean(div_arr)

    lam_m   = opt_v ? mean(lam_arr)   : NaN
    lam_d   = (opt_v && haskey(ref_rqa, :LAM)) ? (lam_m - ref_rqa.LAM) : NaN
    tt_m    = opt_v ? mean(tt_arr)    : NaN
    tt_d    = (opt_v && haskey(ref_rqa, :TT))  ? (tt_m - ref_rqa.TT)   : NaN
    vmax_m  = opt_v ? mean(vmax_arr)  : NaN
    ventr_m = opt_v ? mean(ventr_arr) : NaN
    lamh_m  = opt_h ? mean(lamh_arr)  : NaN
    tth_m   = opt_h ? mean(tth_arr)   : NaN

    # Kompakte, perfekt ausgerichtete Tabellenzeile für Terminal & .txt-Bericht:
    if opt_v || opt_h
        vh_str = opt_v ? @sprintf("LAM=%.4f(Δ%+.4f) TT=%.2f(Δ%+.2f)", lam_m, lam_d, tt_m, tt_d) :
                         @sprintf("LAM_H=%.4f TT_H=%.2f", lamh_m, tth_m)
        log_println(io, @sprintf(
            "  %-14s | %-28s | %-13s | %6.2f ms | RR=%.4f(Δ%+.4f) DET=%.4f(Δ%+.4f) L=%.2f(Δ%+.2f) | %s",
            algo_name, cfg_name, string(route_42), t_ms, rr_m, rr_d, det_m, det_d, l_m, l_d, vh_str
        ))
    else
        log_println(io, @sprintf(
            "  %-14s | %-28s | %-13s | %6.2f ms | RR=%.4f(Δ%+.4f) DET=%.4f(Δ%+.4f) L=%.2f(Δ%+.2f) ENTR=%.3f(Δ%+.3f)",
            algo_name, cfg_name, string(route_42), t_ms, rr_m, rr_d, det_m, det_d, l_m, l_d, en_m, en_d
        ))
    end

    # Vollständige Zeile in die CSV-Datei schreiben:
    write_csv_row(
        csv_io, sys_name, N, D, block_name, algo_name, cfg_name,
        opt_q, opt_c, opt_v, opt_h, route_42, t_ms, allocs, mem_kib,
        cnt_m, cnt_s, rr_m, rr_s, rr_d, det_m, det_s, det_d, l_m, l_s, l_d, en_m, en_s, en_d,
        lmax_m, div_m, lam_m, lam_d, tt_m, tt_d, vmax_m, ventr_m, lamh_m, tth_m
    )
end

"""
    eval_legacy_matrix_sampler!(...)

Benchmarkt Norberts Original-Sampler (`get_hist_diagonal_sampled`) und das alte Matrix-SMI-LFboth
(`my_sampling.jl`) einmalig im Standardmodus (ausgenommen vom Parameter-Sweep!).
"""
@noinline function eval_legacy_matrix_sampler!(
    io::IO, csv_io::IO, sys_name::String, x_mat::Matrix{Float64},
    algo_name::String, func::F, ref_rqa::NamedTuple; n_stat::Int = 10
) where {F}
    N, D = size(x_mat)
    b = @benchmark $func($x_mat) setup=(Random.seed!(42)) seconds=BENCH_SECONDS samples=BENCH_SAMPLES evals=1
    t_ms    = median(b.times) / 1e6
    allocs  = b.allocs
    mem_kib = b.memory / 1024.0

    cnt_arr = Vector{Float64}(undef, n_stat)
    rr_arr  = Vector{Float64}(undef, n_stat)
    det_arr = Vector{Float64}(undef, n_stat)
    l_arr   = Vector{Float64}(undef, n_stat)
    en_arr  = Vector{Float64}(undef, n_stat)

    @inbounds for k in 1:n_stat
        Random.seed!(1000 + k)
        hk, ck = func(x_mat)
        rk = compute_rqa_measures(hk, ck; compute_extended=false)
        cnt_arr[k] = Float64(ck)
        rr_arr[k]  = rk.RR
        det_arr[k] = rk.DET
        l_arr[k]   = rk.L
        en_arr[k]  = rk.ENTR
    end

    cnt_m = mean(cnt_arr); cnt_s = n_stat > 1 ? std(cnt_arr) : 0.0
    rr_m  = mean(rr_arr);  rr_s  = n_stat > 1 ? std(rr_arr)  : 0.0; rr_d  = rr_m  - ref_rqa.RR
    det_m = mean(det_arr); det_s = n_stat > 1 ? std(det_arr) : 0.0; det_d = det_m - ref_rqa.DET
    l_m   = mean(l_arr);   l_s   = n_stat > 1 ? std(l_arr)   : 0.0; l_d   = l_m   - ref_rqa.L
    en_m  = mean(en_arr);  en_s  = n_stat > 1 ? std(en_arr)  : 0.0; en_d  = en_m  - ref_rqa.ENTR

    log_println(io, @sprintf(
        "  %-14s | %-28s | %-13s | %6.2f ms | RR=%.4f(Δ%+.4f) DET=%.4f(Δ%+.4f) L=%.2f(Δ%+.2f) ENTR=%.3f(Δ%+.3f)",
        algo_name, "classic_default", "legacy_matrix", t_ms, rr_m, rr_d, det_m, det_d, l_m, l_d, en_m, en_d
    ))

    write_csv_row(
        csv_io, sys_name, N, D, "CLASSIC_REF", algo_name, "classic_default",
        false, false, false, false, :legacy_matrix, t_ms, allocs, mem_kib,
        cnt_m, cnt_s, rr_m, rr_s, rr_d, det_m, det_s, det_d, l_m, l_s, l_d, en_m, en_s, en_d,
        NaN, NaN, NaN, NaN, NaN, NaN, NaN, NaN, NaN, NaN
    )
end


# ==============================================================================
# 4. SYSTEM-EVALUATOR: BLOCK A (CLASSIC), BLOCK B (16 OPTIONALE), BLOCK C (SWEEP)
# ==============================================================================

"""
    build_parameter_sweep_specs(N::Int, M_default::Int)

Definiert alle als optimal in Frage kommenden Parameter-Kandidaten (absolut & N-abhängig)
als One-Factor-At-a-Time (OFAT) Liste. Jeder Eintrag ist ein NamedTuple:
- `name`: Kurzname für Tabelle & CSV
- `algos`: welche der drei Hybrid-Algorithmen getestet werden (`:all`, `:only_1D`, `:only_2D`, `:only_auto`)
- `M`: Stichproben-Obergrenze
- `kw`: Keyword-NamedTuple, das direkt per `...; kw...` an die Hybrid-Funktion übergeben wird
"""
function build_parameter_sweep_specs(N::Int, M_default::Int)
    return [
        # --- 0. THEORETISCHE FIRST-PRINCIPLES-BASELINE (Standard-Defaults) ---
        (name="00_DEFAULT_OPT",            algos=:all,       M=M_default,            kw=(;)),

        # --- 1. STICHPROBENGRÖSSE M (absolut vs. N-abhängig) ---
        (name="M_0.10N",                   algos=:all,       M=round(Int, 0.10 * N), kw=(;)),
        (name="M_abs_5000",                algos=:all,       M=5000,                 kw=(;)),

        # --- 2. QUANTIL-ε² PARAMETER (eps_samples & target_rr) ---
        (name="epsQ_samples_10k",          algos=:only_auto, M=M_default,            kw=(epsilon_quantile=true, target_rr=0.05, eps_samples=10000)),
        (name="epsQ_samples_50k",          algos=:only_auto, M=M_default,            kw=(epsilon_quantile=true, target_rr=0.05, eps_samples=50000)),
        (name="epsQ_targetRR_0.01",        algos=:only_auto, M=M_default,            kw=(epsilon_quantile=true, target_rr=0.01)),
        (name="epsQ_targetRR_0.03",        algos=:only_auto, M=M_default,            kw=(epsilon_quantile=true, target_rr=0.03)),
        (name="epsQ_targetRR_0.10",        algos=:only_auto, M=M_default,            kw=(epsilon_quantile=true, target_rr=0.10)),

        # --- 3. KONVERGENZ-PARAMETER (K_conv, W_conv, tol, min_samples) ---
        (name="conv_K25",                  algos=:only_auto, M=M_default,            kw=(K_conv=25,)),
        (name="conv_K100",                 algos=:only_auto, M=M_default,            kw=(K_conv=100,)),
        (name="conv_W3",                   algos=:only_auto, M=M_default,            kw=(W_conv=3,)),
        (name="conv_W8",                   algos=:only_auto, M=M_default,            kw=(W_conv=8,)),
        (name="conv_tol_5e-3",             algos=:only_auto, M=M_default,            kw=(tol=5e-3,)),
        (name="conv_tol_2e-4",             algos=:only_auto, M=M_default,            kw=(tol=2e-4,)),
        (name="conv_minSamp_250",          algos=:only_auto, M=M_default,            kw=(min_samples=250,)),
        (name="conv_minSamp_1000",         algos=:only_auto, M=M_default,            kw=(min_samples=1000,)),

        # --- 4. THEILER-, SOJOURN- & ARTEFAKTKORREKTUR-PARAMETER ---
        (name="W_samples_11",              algos=:only_auto, M=M_default,            kw=(W_samples=11,)),
        (name="W_sojMisses_1",             algos=:only_auto, M=M_default,            kw=(sojourn_max_misses=1,)),
        (name="W_sojMisses_5",             algos=:only_auto, M=M_default,            kw=(sojourn_max_misses=5,)),
        (name="W_soj_dep_Ndiv50",          algos=:only_auto, M=M_default,            kw=(W_soujorn=clamp(N ÷ 50, 15, 100),)),
        (name="corr_artSteps_1",           algos=:only_auto, M=M_default,            kw=(apply_artefact_correction=true, artefact_steps=1)),
        (name="corr_artSteps_2",           algos=:only_auto, M=M_default,            kw=(apply_artefact_correction=true, artefact_steps=2)),
        (name="corr_artSteps_3",           algos=:only_auto, M=M_default,            kw=(apply_artefact_correction=true, artefact_steps=3)),

        # --- 5. PERIODIZITÄTSCHECK-PARAMETER (check_length, misses, err, max_fails, max_steps, max_diags) ---
        (name="per_chkLen_abs25",          algos=:only_auto, M=M_default,            kw=(check_length=25,)),
        (name="per_chkLen_Ndiv10",         algos=:only_auto, M=M_default,            kw=(check_length=clamp(N ÷ 10, 20, 100),)),
        (name="per_misses_1",              algos=:only_auto, M=M_default,            kw=(period_max_misses=1,)),
        (name="per_misses_5",              algos=:only_auto, M=M_default,            kw=(period_max_misses=5,)),
        (name="per_eqErr_1",               algos=:only_auto, M=M_default,            kw=(period_equidistance_error=1,)),
        (name="per_eqErr_4",               algos=:only_auto, M=M_default,            kw=(period_equidistance_error=4,)),
        (name="per_maxFails_45",           algos=:only_auto, M=M_default,            kw=(max_fails=45,)),
        (name="per_maxFails_150",          algos=:only_auto, M=M_default,            kw=(max_fails=150,)),
        (name="per_maxFails_depN20",       algos=:only_auto, M=M_default,            kw=(max_fails=clamp(N ÷ 20, 50, 300),)),
        (name="per_maxSteps_1000",         algos=:only_auto, M=M_default,            kw=(max_steps=1000,)),
        (name="per_maxSteps_5000",         algos=:only_auto, M=M_default,            kw=(max_steps=5000,)),
        (name="per_maxSteps_fullN",        algos=:only_auto, M=M_default,            kw=(max_steps=N,)),
        (name="per_maxDiags_3",            algos=:only_auto, M=M_default,            kw=(max_diags_check=3,)),
        (name="per_maxDiags_8",            algos=:only_auto, M=M_default,            kw=(max_diags_check=8,)),

        # --- 6. RR-SONDEN-PROBENZAHL (rr_samples) ---
        (name="rr_samples_500",            algos=:only_auto, M=M_default,            kw=(rr_samples=500,)),
        (name="rr_samples_1000",           algos=:only_auto, M=M_default,            kw=(rr_samples=1000,)),
        (name="rr_samples_4000",           algos=:only_auto, M=M_default,            kw=(rr_samples=4000,)),

        # --- 7. SMI-1D STRATA-PARAMETER (B_1D absolut vs. altes s*M) ---
        (name="smi1D_B32",                 algos=:only_1D,   M=M_default,            kw=(B_1D=32,)),
        (name="smi1D_B128",                algos=:only_1D,   M=M_default,            kw=(B_1D=128,)),
        (name="smi1D_legacy_s1.0",         algos=:only_1D,   M=M_default,            kw=(s=1.0,)),

        # --- 8. SMI-2D GITTERAUFLÖSUNG G (G×G Kacheln im verschobenen Dreieck) ---
        (name="smi2D_G8_36tiles",          algos=:only_2D,   M=M_default,            kw=(G=8,)),
        (name="smi2D_G16_136tiles",        algos=:only_2D,   M=M_default,            kw=(G=16,)),
        (name="smi2D_G20_210tiles",        algos=:only_2D,   M=M_default,            kw=(G=20,)),

        # --- 9. AKTIVIERUNGSPROBEN (K_max_probes, probe_confidence_factor, fallback_active_frac) ---
        (name="act_Kmax_60_old",           algos=:all,       M=M_default,            kw=(K_max_probes=60,)),
        (name="act_Kmax_200",              algos=:all,       M=M_default,            kw=(K_max_probes=200,)),
        (name="act_conf_2.0_86pct",        algos=:only_auto, M=M_default,            kw=(probe_confidence_factor=2.0,)),
        (name="act_conf_3.0_95pct",        algos=:only_auto, M=M_default,            kw=(probe_confidence_factor=3.0,)),
        (name="act_fallback_0.60",         algos=:all,       M=M_default,            kw=(fallback_active_frac=0.60,)),
        (name="act_fallback_0.90",         algos=:all,       M=M_default,            kw=(fallback_active_frac=0.90,)),
        (name="act_fallback_OFF",          algos=:all,       M=M_default,            kw=(fallback_active_frac=1.01,)),

        # --- 10. 1D-VS-2D-ROUTER-STRATEGIEN (hybrid_auto exklusiv: χ²+Gap vs. χ²-only vs. Ratio-only) ---
        (name="route_chi2_only",           algos=:only_auto, M=M_default,            kw=(routing_mode=:chi2_only,)),
        (name="route_chi2_strict_10.6",    algos=:only_auto, M=M_default,            kw=(routing_mode=:auto_chi2_gap, chi2_near_crit=10.597)),
        (name="route_gapFactor_1.5",       algos=:only_auto, M=M_default,            kw=(routing_mode=:auto_chi2_gap, sparse_gap_factor=1.5)),
        (name="route_gapFactor_3.0",       algos=:only_auto, M=M_default,            kw=(routing_mode=:auto_chi2_gap, sparse_gap_factor=3.0)),
        (name="route_ratio_td2_r30",       algos=:only_auto, M=M_default,            kw=(routing_mode=:ratio_only, target_diags=2, smi_1D_ratio_diags_RR=30.0)),
        (name="route_ratio_td3_r40",       algos=:only_auto, M=M_default,            kw=(routing_mode=:ratio_only, target_diags=3, smi_1D_ratio_diags_RR=40.0)),
        (name="route_ratio_td3_r80",       algos=:only_auto, M=M_default,            kw=(routing_mode=:ratio_only, target_diags=3, smi_1D_ratio_diags_RR=80.0)),
    ]
end

"""
    evaluate_system_full(io, csv_io, system_name, x_mat, ε, M; run_norb=true)

Führt alle drei Auswertungsblöcke (A: Classic, B: 16 Optionale, C: Parameter-Sweep)
für ein einzelnes dynamisches System durch.
"""
function evaluate_system_full(
    io::IO, csv_io::IO, system_name::String,
    x_mat::Matrix{Float64}, ε::Float64, M::Int;
    run_norb::Bool = true
)
    N, D = size(x_mat)
    x_svec = to_svec(x_mat)
    baseline_cache = Dict{Tuple{Float64, Bool, Int, Int, Bool}, NamedTuple}()
    route_ref = Ref(:direct)

    log_println(io, "\n" * "="^118)
    log_println(io, " SYSTEM: $system_name  (N=$N, dim=$D, ε_base=$(round(ε, digits=5)), M_default=$M)")
    log_println(io, "="^118)

    # Standard-Referenz (ε_base, ohne Korrektur, ohne Vertikal) immer zuerst berechnen:
    ref_std, _, _ = get_or_compute_baseline!(
        baseline_cache, io, csv_io, system_name, x_svec, ε;
        epsilon_quantile=false, apply_corr=false, need_vh=false
    )

    # ------------------------------------------------------------------
    # BLOCK A: KLASSISCHE REFERENZ-SAMPLER (ausgenommen vom Sweep!)
    # ------------------------------------------------------------------
    if RUN_CLASSIC_REFS
        log_println(io, "\n--- [BLOCK A] KLASSISCHE REFERENZ-SAMPLER (Standardmodus) ---")
        if run_norb
            eval_legacy_matrix_sampler!(
                io, csv_io, system_name, x_mat, "Norbert_Orig",
                d -> get_hist_diagonal_sampled(d, ε, M), ref_std; n_stat=N_STAT_CLASSIC
            )
        end
        eval_legacy_matrix_sampler!(
            io, csv_io, system_name, x_mat, "SMI_LFboth_Mat",
            d -> get_hist_diagonal_importance_stratified_memory_sampled_LFboth(d, ε, M), ref_std;
            n_stat=N_STAT_CLASSIC
        )
    end

    # ------------------------------------------------------------------
    # BLOCK B: ALLE 16 KOMBINATIONEN DER 4 OPTIONALEN (quantil, corr, vert, horiz)
    # Getestet für hybrid1_smi_1D, hybrid1_smi_2D und hybrid_auto!
    # ------------------------------------------------------------------
    if RUN_ALL_OPTIONALS
        log_println(io, "\n--- [BLOCK B] ALLE 16 KOMBINATIONEN DER OPTIONALEN (q, corr, vert, horiz) ---")
        for opt_q in (false, true), opt_c in (false, true), opt_v in (false, true), opt_h in (false, true)
            need_vh = opt_v || opt_h
            # Passende exakte Baseline aus dem Cache holen (oder einmalig berechnen):
            ref_k, _, _ = get_or_compute_baseline!(
                baseline_cache, io, csv_io, system_name, x_svec, ε;
                epsilon_quantile=opt_q, target_rr=0.05, apply_corr=opt_c,
                artefact_steps=1, need_vh=need_vh
            )
            cfg_tag = "q=$(Int(opt_q))_c=$(Int(opt_c))_v=$(Int(opt_v))_h=$(Int(opt_h))"

            # 1) hybrid1_smi_1D
            eval_hybrid_config!(
                io, csv_io, system_name, N, D, "OPTIONALS", "hybrid1_smi_1D", cfg_tag,
                r -> hybrid1_smi_1D(x_svec, ε, M;
                    epsilon_quantile=opt_q, apply_artefact_correction=opt_c,
                    compute_vertical=opt_v, compute_horizontal=opt_h, rng=r, route_out=route_ref),
                ref_k; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                n_stat=N_STAT_OPTIONALS, route_ref=route_ref
            )
            # 2) hybrid1_smi_2D
            eval_hybrid_config!(
                io, csv_io, system_name, N, D, "OPTIONALS", "hybrid1_smi_2D", cfg_tag,
                r -> hybrid1_smi_2D(x_svec, ε, M;
                    epsilon_quantile=opt_q, apply_artefact_correction=opt_c,
                    compute_vertical=opt_v, compute_horizontal=opt_h, rng=r, route_out=route_ref),
                ref_k; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                n_stat=N_STAT_OPTIONALS, route_ref=route_ref
            )
            # 3) hybrid_auto
            eval_hybrid_config!(
                io, csv_io, system_name, N, D, "OPTIONALS", "hybrid_auto", cfg_tag,
                r -> hybrid_auto(x_svec, ε, M;
                    epsilon_quantile=opt_q, apply_artefact_correction=opt_c,
                    compute_vertical=opt_v, compute_horizontal=opt_h, rng=r, route_out=route_ref),
                ref_k; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                n_stat=N_STAT_OPTIONALS, route_ref=route_ref
            )
        end
    end

    # ------------------------------------------------------------------
    # BLOCK C: SYSTEMATISCHER PARAMETER-SWEEP (OFAT über alle Kandidaten)
    # ------------------------------------------------------------------
    if RUN_PARAM_SWEEP
        log_println(io, "\n--- [BLOCK C] PARAMETER-SWEEP (hybrid1_smi_1D, hybrid1_smi_2D, hybrid_auto) ---")
        specs = build_parameter_sweep_specs(N, M)

        for sp in specs
            kw = sp.kw
            opt_q = get(kw, :epsilon_quantile, false)
            opt_c = get(kw, :apply_artefact_correction, false)
            opt_v = get(kw, :compute_vertical, false)
            opt_h = get(kw, :compute_horizontal, false)
            t_rr  = get(kw, :target_rr, 0.05)
            a_st  = get(kw, :artefact_steps, 1)
            W_ov  = get(kw, :W_theiler, nothing)

            # Exakt passende Baseline für diese Parameterkonfiguration abrufen:
            ref_sp, _, _ = get_or_compute_baseline!(
                baseline_cache, io, csv_io, system_name, x_svec, ε;
                epsilon_quantile=opt_q, target_rr=t_rr, apply_corr=opt_c,
                artefact_steps=a_st, W_override=W_ov, need_vh=(opt_v || opt_h)
            )

            if sp.algos === :all || sp.algos === :only_1D
                eval_hybrid_config!(
                    io, csv_io, system_name, N, D, "PARAM_SWEEP", "hybrid1_smi_1D", sp.name,
                    r -> hybrid1_smi_1D(x_svec, ε, sp.M; rng=r, route_out=route_ref, kw...),
                    ref_sp; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                    n_stat=N_STAT_SWEEP, route_ref=route_ref
                )
            end
            if sp.algos === :all || sp.algos === :only_2D
                eval_hybrid_config!(
                    io, csv_io, system_name, N, D, "PARAM_SWEEP", "hybrid1_smi_2D", sp.name,
                    r -> hybrid1_smi_2D(x_svec, ε, sp.M; rng=r, route_out=route_ref, kw...),
                    ref_sp; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                    n_stat=N_STAT_SWEEP, route_ref=route_ref
                )
            end
            if sp.algos === :all || sp.algos === :only_auto
                eval_hybrid_config!(
                    io, csv_io, system_name, N, D, "PARAM_SWEEP", "hybrid_auto", sp.name,
                    r -> hybrid_auto(x_svec, ε, sp.M; rng=r, route_out=route_ref, kw...),
                    ref_sp; opt_q=opt_q, opt_c=opt_c, opt_v=opt_v, opt_h=opt_h,
                    n_stat=N_STAT_SWEEP, route_ref=route_ref
                )
            end
        end
    end
end

"""
    evaluate_csv_dataset(io, csv_io, title, filename, M; run_norb=true)

Lädt eine externe CSV-Zeitreihe aus `LITERATUR_DIR`, prüft auf NaN/Inf und ruft `evaluate_system_full` auf.
"""
function evaluate_csv_dataset(io::IO, csv_io::IO, title::String, filename::String, M::Int; run_norb::Bool = true)
    filepath = joinpath(LITERATUR_DIR, filename)
    if !isfile(filepath)
        log_println(io, "\n[WARNUNG] Datei nicht gefunden: $filepath")
        log_println(io, "Bitte führe zuvor `.\\.venv\\Scripts\\python.exe prepare_thesis_datasets.py` aus!")
        return
    end
    x_mat = load_csv_matrix(filepath)
    if !all(isfinite, x_mat)
        log_println(io, "\n[FEHLER] Matrix $filename enthält NaN/Inf — übersprungen!")
        return
    end
    ε_val = 0.1 * (maximum(x_mat) - minimum(x_mat))
    if ε_val <= 0.0 || !isfinite(ε_val)
        log_println(io, "\n[FEHLER] Ungültiges ε = $ε_val für $filename — übersprungen!")
        return
    end
    evaluate_system_full(io, csv_io, title, x_mat, ε_val, M; run_norb=run_norb)
end


# ==============================================================================
# 5. MODELL-GENERATOREN & HAUPTSCHLEIFE ÜBER ALLE SYSTEMKLASSEN (1A BIS 8D)
# ==============================================================================
function roessler!(du, u, p, t)
    a, b, c = p
    du[1] = -u[2] - u[3]
    du[2] = u[1] + a * u[2]
    du[3] = b + u[3] * (u[1] - c)
end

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

# 4D Quasiperiodischer 2-Torus (inkommensurable Frequenzen 1 : √2 -> spärliche lange Diagonalen!):
function generate_2torus(N::Int; dt::Float64=0.2)
    t = range(0.0, step=dt, length=N)
    return hcat(cos.(t), sin.(t), cos.(sqrt(2.0) .* t), sin.(sqrt(2.0) .* t))
end

function generate_logistic_map(N::Int; a::Float64=4.0, x0::Float64=0.4)
    x = zeros(Float64, N + 500, 1)
    x[1, 1] = x0
    @inbounds for i in 1:(N + 499)
        x[i + 1, 1] = a * x[i, 1] * (1.0 - x[i, 1])
    end
    return x[501:end, :]
end

function generate_ar1_red_noise(N::Int; α::Float64=0.86, seed::Int=123)
    rng = MersenneTwister(seed)
    x = zeros(Float64, N, 1)
    x[1, 1] = randn(rng)
    @inbounds for i in 1:(N - 1)
        x[i + 1, 1] = α * x[i, 1] + 0.5 * randn(rng)
    end
    return x
end

function main_test_suite(io::IO = stdout, csv_io::IO = devnull)
    N_points  = N_POINTS
    M_default = Int(round(0.2 * N_points))

    log_println(io, "START BENCHMARK SUITE v8 | RUN_MODE=$RUN_MODE | N=$N_points | M_default=$M_default")
    write_csv_header(csv_io)

    # --- KLASSE 1: KONTINUIERLICHES STANDARD-CHAOS ---
    prob_r = ODEProblem(roessler!, [-6.2668, -1.3413, 0.0166], (0.0, (N_points + 100 - 1) * 0.2), (0.2, 0.2, 5.7))
    sol_r  = solve(prob_r, Tsit5(), saveat=0.2)
    x_c1   = copy(transpose(reduce(hcat, sol_r.u)))[101:end, :]
    ε_c1   = 0.1 * (maximum(x_c1) - minimum(x_c1))
    evaluate_system_full(io, csv_io, "KLASSE 1A: CHAOS (ROESSLER STANDARD)", x_c1, ε_c1, M_default; run_norb=true)

    x_lorenz = generate_lorenz(N_points)
    ε_lorenz = 0.1 * (maximum(x_lorenz) - minimum(x_lorenz))
    evaluate_system_full(io, csv_io, "KLASSE 1B: CHAOS (LORENZ SYSTEM)", x_lorenz, ε_lorenz, M_default; run_norb=true)

    # --- KLASSE 2: PERIODISCHE & QUASIPERIODISCHE SYSTEME (inkl. 4D 2-Torus) ---
    t_h1 = range(0.0, step=0.1, length=N_points)
    x_h1 = reshape(sin.(t_h1), :, 1)
    ε_h1 = 0.1 * (maximum(x_h1) - minimum(x_h1))
    evaluate_system_full(io, csv_io, "KLASSE 2A: BE+PD PERIODIC (HARMONIC OSCILLATOR)", x_h1, ε_h1, M_default; run_norb=true)

    x_h2 = hcat(sin.(t_h1), cos.(t_h1))
    ε_h2 = 0.1 * (maximum(x_h2) - minimum(x_h2))
    evaluate_system_full(io, csv_io, "KLASSE 2B: PD(unrecognizable) PERIODIC", x_h2, ε_h2, M_default; run_norb=false)

    rng_2c = MersenneTwister(123)
    x_h3 = hcat(sin.(t_h1), cos.(t_h1)) .+ 0.05 .* randn(rng_2c, N_points, 2)
    ε_h3 = 0.1 * (maximum(x_h3) - minimum(x_h3))
    evaluate_system_full(io, csv_io, "KLASSE 2C: PD(noise) PERIODIC", x_h3, ε_h3, M_default; run_norb=true)

    x_h4 = hcat(sin.(t_h1) .+ sin.(sqrt(2.0) .* t_h1), cos.(t_h1) .+ cos.(sqrt(2.0) .* t_h1))
    ε_h4 = 0.1 * (maximum(x_h4) - minimum(x_h4))
    evaluate_system_full(io, csv_io, "KLASSE 2D: QUASIPERIODIC (2D PROJECTION)", x_h4, ε_h4, M_default; run_norb=true)

    t_h5 = range(0.0, step=0.1 * pi, length=N_points)
    x_h5 = hcat(sin.(t_h5), cos.(t_h5))
    ε_h5 = 0.1 * (maximum(x_h5) - minimum(x_h5))
    evaluate_system_full(io, csv_io, "KLASSE 2E: PERIODIC (RESONANZ)", x_h5, ε_h5, M_default; run_norb=false)

    # NEU: 4D Quasiperiodischer 2-Torus (Testsystem für spärliche lange nicht-äquidistante Diagonalen!)
    x_torus = generate_2torus(N_points; dt=0.2)
    ε_torus = 0.15 * (maximum(x_torus) - minimum(x_torus)) # ε = 0.30 -> RR ≈ 0.7%
    evaluate_system_full(io, csv_io, "KLASSE 2F: QUASIPERIODIC 2-TORUS (4D SPARSE DIAGS)", x_torus, ε_torus, M_default; run_norb=true)

    # --- KLASSE 3: WEISSES RAUSCHEN ---
    rng_3 = MersenneTwister(123)
    x_noise = reshape(randn(rng_3, N_points), :, 1)
    ε_noise = 0.1 * (maximum(x_noise) - minimum(x_noise))
    evaluate_system_full(io, csv_io, "KLASSE 3: HOMOGENOUS RP (WHITE NOISE)", x_noise, ε_noise, M_default; run_norb=true)

    # --- KLASSE 4: DRIFT / RANDOM WALK ---
    rng_4 = MersenneTwister(123)
    x_drift = reshape(cumsum(randn(rng_4, N_points)), :, 1)
    ε_drift = 0.1 * (maximum(x_drift) - minimum(x_drift))
    evaluate_system_full(io, csv_io, "KLASSE 4: DRIFT (RANDOM WALK)", x_drift, ε_drift, M_default; run_norb=true)

    # --- KLASSE 5: STRANGE NONCHAOTIC DYNAMICS (Aus Literatur-Ordner) ---
    evaluate_csv_dataset(io, csv_io, "KLASSE 5A: STRANGE NONCHAOTIC ATTRACTOR (CUBIC MAP HH-ROUTE)", "sna_cubic_heagy_hammel_N$(N_points).csv", M_default; run_norb=true)
    evaluate_csv_dataset(io, csv_io, "KLASSE 5B: STRANGE NONCHAOTIC ATTRACTOR (FORCED LOGISTIC FRACTALIZATION)", "sna_logistic_fractal_N$(N_points).csv", M_default; run_norb=true)

    # --- KLASSE 6: QUANTEN- & KLASSISCHES DOPPELPENDEL (Aus Literatur-Ordner) ---
    evaluate_csv_dataset(io, csv_io, "KLASSE 6A: QUANTUM DOUBLE PENDULUM (ROTOR BASIS, Perotti PRE 2004)", "quantum_double_pendulum_Perotti2004_N$(N_points).csv", M_default; run_norb=true)
    evaluate_csv_dataset(io, csv_io, "KLASSE 6B: CLASSICAL HAMILTONIAN DOUBLE PENDULUM (CHAOTIC REGIME)", "classical_double_pendulum_chaotic_N$(N_points).csv", M_default; run_norb=true)

    # --- KLASSE 7: GEOFON SEISMIK STROKKUR GEYSIR (Aus Literatur-Ordner) ---
    evaluate_csv_dataset(io, csv_io, "KLASSE 7A: GEOFON 7L SEISMIC GEYSER (STROKKUR 2017, TAKENS EMBEDDED)", "geofon_7L_2017_Strokkur_G1_embedded_N$(N_points).csv", M_default; run_norb=true)
    evaluate_csv_dataset(io, csv_io, "KLASSE 7B: GEOFON 2Z SEISMIC GEYSER (STROKKUR 2020, TAKENS EMBEDDED)", "geofon_2Z_2020_Strokkur_GE2_embedded_N$(N_points).csv", M_default; run_norb=true)

    # --- KLASSE 8: WEITERE SCHLÜSSEL-SYSTEME AUS MARWAN ET AL. (2007, 2026) ---
    x_log4 = generate_logistic_map(N_points; a=4.0)
    ε_log4 = 0.1 * (maximum(x_log4) - minimum(x_log4))
    evaluate_system_full(io, csv_io, "KLASSE 8A: DISCRETE CHAOS WITHOUT TANGENTIAL MOTION (LOGISTIC MAP a=4.0)", x_log4, ε_log4, M_default; run_norb=true)

    x_log_lam = generate_logistic_map(N_points; a=3.679)
    ε_log_lam = 0.1 * (maximum(x_log_lam) - minimum(x_log_lam))
    evaluate_system_full(io, csv_io, "KLASSE 8B: LAMINAR INTERMITTENCY / BAND MERGING (LOGISTIC MAP a=3.679)", x_log_lam, ε_log_lam, M_default; run_norb=true)

    prob_rf = ODEProblem(roessler!, [-6.2668, -1.3413, 0.0166], (0.0, (N_points + 100 - 1) * 0.2), (0.2925, 0.1, 8.5))
    sol_rf  = solve(prob_rf, Tsit5(), saveat=0.2)
    x_rf    = copy(transpose(reduce(hcat, sol_rf.u)))[101:end, :]
    ε_rf    = 0.1 * (maximum(x_rf) - minimum(x_rf))
    evaluate_system_full(io, csv_io, "KLASSE 8C: NON-PHASE-COHERENT CHAOS (ROESSLER FUNNEL REGIME)", x_rf, ε_rf, M_default; run_norb=true)

    x_ar1 = generate_ar1_red_noise(N_points; α=0.86)
    ε_ar1 = 0.1 * (maximum(x_ar1) - minimum(x_ar1))
    evaluate_system_full(io, csv_io, "KLASSE 8D: CORRELATED RED CLIMATE NOISE (AR(1), alpha=0.86)", x_ar1, ε_ar1, M_default; run_norb=true)

    log_println(io, "\n" * "="^118)
    log_println(io, "ALLE SYSTEMKLASSEN ABGESCHLOSSEN!")
    log_println(io, "="^118)
end

if !isdefined(Main, :AUTO_RUN_MAIN) || Main.AUTO_RUN_MAIN
    ausgabe_txt = joinpath(@__DIR__, "my_test_ausgaben_8.txt")
    ausgabe_csv = joinpath(@__DIR__, "my_test_ausgaben_8_results.csv")
    open(ausgabe_txt, "w") do txt_io
        open(ausgabe_csv, "w") do csv_io
            main_test_suite(txt_io, csv_io)
        end
    end
end