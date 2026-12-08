# ==============================================================================
# my_sampling_2.jl
# Optimierte, SVector-basierte Hybrid-RQA-Sampling-Suite
#
# Chronologische Struktur (Top-Down entlang des Ausführungsflusses):
#   BLOCK 0: Master-Maske `hybrid_auto` (alle Parameter exponiert)
#   BLOCK 1: Phase 1 — Basis-Helfer (sq_dist_svec, estimate_epsilon_sq_by_rr, estimate_W)
#   BLOCK 2: Phase 2 — Periodizitäts- & Sparse-Diagonal-Check (check_periodicity_block)
#   BLOCK 3: Phase 3 — Kern-Helfer (is_ridge, sample_vert_horiz_at_seed!, calc_rel_change)
#                      & Uniform-Sampler (rand_sample_lfb_svec)
#   BLOCK 4: Phase 4 — 0-Kosten 4-Zonen-RR- & χ²-Drift-Router (classify_rp_drift, estimate_RR_and_drift_svec)
#   BLOCK 5: Phase 5 — 1D-Diagonal-SMI (activate_boxes_1D, smi_1D_lfb_svec)
#   BLOCK 6: Phase 6 — 2D-Kachel-SMI (activate_tiles_2D, smi_2D_lfb_svec)
#   BLOCK 7: Exakte O(N²)-Referenz (get_hist_woRP_2) & RQA-Auswertung (compute_rqa_measures)
#   BLOCK 8: Dedizierte Benchmark-Wrapper (`hybrid1_smi_1D`, `hybrid1_smi_2D`)
# ==============================================================================

using Statistics
using StaticArrays
using Random


# ==============================================================================
# BLOCK 0: MASTER-MASKE — hybrid_auto
# ==============================================================================
"""
    hybrid_auto(x, ε, M; kwargs...)

Vollautomatischer, selbstadaptiver RQA-Sampler für alle realen und theoretischen Systeme.
Alle internen Parameter sind als Keyword-Argumente exponiert, um sowohl im Produktiveinsatz
(mit optimalen Defaults) als auch für systematische Sensitivitäts-Benchmarks zu dienen.

Rückgabe (abhängig von `compute_vertical` und `compute_horizontal`):
- `(false, false)` -> `(L_local, countAll_scaled)`
- `(true,  false)` -> `(L_local, V_local, countAll_scaled)`
- `(false, true)`  -> `(L_local, H_local, countAll_scaled)`
- `(true,  true)`  -> `(L_local, V_local, H_local, countAll_scaled)`
"""
function hybrid_auto(
    x::AbstractVector{<:SVector},                      # Eingebettete Zeitreihe: Vektor aus N Zuständen x[t] ∈ ℝ^dim
    ε::T,                                              # Phasenraum-Schwellenwert ε (Float64 oder Float32)
    M::Int;                                            # Maximale Anzahl diagonaler Linien vor Zwangsabbruch
    # --- Optionale Hauptfunktionen (alle beliebig kombinierbar!) ---
    epsilon_quantile::Bool = false,                    # true: bestimmt ε² automatisch über target_rr
    apply_artefact_correction::Bool = false,           # true: Theiler-Fenster + Seed-Ridge-Filter für Diagonalen
    compute_vertical::Bool = false,                    # true: misst zusätzlich unverzerrtes vertikales Histogramm V
    compute_horizontal::Bool = false,                  # true: misst zusätzlich unverzerrtes horizontales Histogramm H
    # --- Parameter für Quantil-ε² (Phase 1) ---
    target_rr::Float64 = 0.05,                         # Ziel-RR für Quantil-Schätzung (z.B. 0.05 = 5%)
    eps_samples::Int = 100000,                         # Stichprobenanzahl für estimate_epsilon_sq_by_rr
    # --- Parameter für Theiler- & Sojourn-Fenster (Phase 1) ---
    W_theiler::Union{Int, Nothing} = nothing,          # Manuelles W_theiler (nothing -> automatisch über estimate_W)
    W_soujorn::Union{Int, Nothing} = nothing,          # Manuelles W_soujorn (nothing -> max(3, W_theiler))
    W_samples::Int = 5,                                # Anzahl Stichproben für Median-Schätzung in estimate_W
    sojourn_max_misses::Int = 3,                       # Lückentoleranz beim Rückwärtslauf in sample_sojourn_time                                       ??
    # --- Parameter für Artefaktkorrektur (is_ridge) ---
    artefact_steps::Int = 1,                           # Geprüfte Nachbarn ober-/unterhalb in Spalte j (1=glatt, 2=stark verrauscht)                    ??
    # --- Parameter für Periodizitäts- & Sparse-Diag-Check (Phase 2) ---
    check_length::Union{Int, Nothing} = nothing,       # Mindestlänge langer Diagonale (nothing -> clamp(N÷20, 15, 100))
    period_max_misses::Int = 3,                        # Max. weiße Pixel am Stück beim Periodizitätscheck
    period_equidistance_error::Int = 2,                # Erlaubte Abweichung ±Pixel zwischen Periodenabständen
    max_fails::Int = 80,                               # Max. abgebrochene Linien vor schnellem Rausch-Abbruch
    max_steps::Int = 2500,                             # Harter O(1)-Spaltendeckel links der LOI
    max_diags_check::Int = 5,                          # Max. gespeicherte lange Diagonalen im Check (3..16)
    # --- Parameter für 1D-vs-2D-Router (Phase 4) ---
    routing_mode::Symbol = :auto_chi2_gap,             # :auto_chi2_gap | :chi2_only | :ratio_only                                                      ?? 
    rr_samples::Int = 2000,                            # Proben in estimate_RR_and_drift_svec (Sweet Spot: 2000)
    far_zone_frac::Float64 = 0.30,                     # Schwelle zwischen Nahband (<30% L_tri) & Fernzone (>=30% L_tri)
    far_near_ratio_thresh::Float64 = 0.35,             # Max. erlaubtes Verhältnis p_far / p_near für Drift                                             ??
    chi2_far_near_crit::Float64 = 6.635,               # χ²-Schwelle für Far < Near (df=1, α=0.01)                                                      ??
    chi2_near_crit::Float64 = 5.991,                   # χ²-Schwelle für Stationarität entlang LOI (df=2, α=0.05)                                       ??
    sparse_gap_factor::Float64 = 2.0,                  # Mindest-Gap langer Diagonalen in Vielfachen einer 1D-Boxbreite                                 ??
    min_sparse_diags::Int = 2,                         # Mindestzahl gefundener langer Diagonalen für Gap-Trigger
    sparse_rr_thresh::Float64 = 0.05,                  # Max. globale RR, damit Gap-Trigger smi_1D aktiviert (2-Torus/SNA)                              ??
    target_diags::Int = 3,                             # Testparameter für :ratio_only (Mindestzahl langer Diagonalen)                                  ??
    smi_1D_ratio_diags_RR::Float64 = 40.0,             # Testparameter für :ratio_only (Schwelle long_lines / estimated_RR)                             ??
    # --- Parameter für SMI-1D & SMI-2D (Phase 5 & 6) ---
    B_1D::Int = 64,                                    # Feste skaleninvariante Boxanzahl für smi_1D (~3.9% Overhead)                                   ??
    s::Union{Float64, Nothing} = nothing,              # Optionaler alter Box-Faktor (überschreibt B_1D mit M*s, falls != nothing)                      ??
    G::Int = 12,                                       # Gitterteile pro Achse in smi_2D (G=12 -> 78 Kacheln, ~4.8% Overhead)                           ??
    K_min_probes::Int = 8,                             # Mindest-Aktivierungsproben pro Box/Kachel                                                      ??
    K_max_probes::Int = 500,                           # Obergrenze Aktivierungsproben (500 verhindert RR-Bias bei RR=0.005!)                           ??
    probe_confidence_factor::Float64 = 2.5,            # Konfidenzexponent: 1 - exp(-2.5) ≈ 91.8% Aktivierungssicherheit
    fallback_active_frac::Float64 = 0.75,              # Ab >75% aktiver Fläche -> Fallback auf wurzelfreies rand_sample
    max_search_factor::Int = 200,                      # Notausstiegs-Faktor: max_searches = max(M * factor, 2 * eff_pairs)
    # --- Parameter für Konvergenz-Abbruch ---
    K_conv::Int = 50,                                  # Konvergenz-Prüfintervall (alle K_conv gefundene Linien)
    W_conv::Int = 5,                                   # Fenstergröße des Konvergenz-Ringpuffers
    tol::Float64 = 1e-3,                               # Relative Konvergenz-Toleranz für DET und L
    min_samples::Int = 500,                            # Mindestanzahl gefundener Linien vor erster Konvergenzprüfung
    # --- RNG & Diagnose ---
    rng::AbstractRNG = Random.default_rng(),           # Zufallsgenerator (für Reproduzierbarkeit z.B. MersenneTwister(42))
    route_out::Union{Base.RefValue{Symbol}, Nothing} = nothing # Optional: speichert gewählten Pfad (:periodic_rand, :smi_1D, :smi_2D, :fallback_rand) ??
) where {T<:AbstractFloat}

    # --- PHASE 1: Basisgrößen definieren ---
    N = length(x) # Anzahl der Zeitpunkte der eingebetteten Zeitreihe

    # Quadrierter Schwellenwert ε² vermeidet Millionen teurer sqrt()-Aufrufe bei Distanzprüfungen:
    ε2 = if epsilon_quantile
        T(estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=eps_samples))                                                                            # was macht T()?
    else
        ε^2
    end

    # Theiler-Fenster (Autokorrelations-/Verweilzeit) und Sojourn-Sprungweite bestimmen:
    W_t = W_theiler !== nothing ? W_theiler : estimate_W(rng, x, ε2; n_samples=W_samples, max_misses=sojourn_max_misses)                               # auswirkungen der extraabgfrage auf die dauer von hybrid?? ist ja nur um die optimale definition zu finden, für die parameterdefinitionstests.
    W_s = W_soujorn !== nothing ? W_soujorn : max(3, W_t)

    # Effektive Mindestlänge einer "langen" Diagonale im Periodizitätscheck:
    cl = check_length !== nothing ? check_length : clamp(N ÷ 20, 15, 100)

    # --- PHASE 2 & 3: O(1)-Periodizitäts- & Sparse-Diagonal-Check ---
    # Läuft VOR der 2000-Proben-RR-Sonde -> periodische Systeme sparen den gesamten RR-Check!
    is_periodic, has_sparse_long_diags, n_long_diags, _mean_gap = check_periodicity_block(                                                            # hier wird ein bunch von werten gespeichert. nötig? verlangsamt?
        x, N, cl, period_max_misses, period_equidistance_error, W_s, max_fails, ε2;
        max_steps=max_steps, max_diags_check=max_diags_check,
        B_1D=B_1D, sparse_gap_factor=sparse_gap_factor, min_sparse_diags=min_sparse_diags
    )

    if is_periodic
        # Periodisches System erkannt -> 0 Box-Overhead, direkt wurzelfreies Branchless Triangle-Folding!
        if route_out !== nothing; route_out[] = :periodic_rand; end                                                                                    # was sit das ? wozu? optimal?
        return rand_sample_lfb_svec(
            rng, x, ε2, M, W_t, apply_artefact_correction;
            artefact_steps=artefact_steps,
            compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal,
            K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
            max_search_factor=max_search_factor
        )
    end

    # --- PHASE 4: 0-Kosten 4-Zonen-RR- & χ²-Drift-Prüfung (nur für nicht-periodische Systeme!) ---
    # WICHTIG: Bei aktivem Vertikal-/Horizontal-Caching dürfen wir Boxen/Sonde NICHT über is_ridge filtern,
    # weil rein vertikale laminare Blöcke sonst durch den Diagonal-Ridge-Filter verloren gingen.
    need_vh = compute_vertical || compute_horizontal                                                                                # was?? wozu?? optimal??
    filter_ridge_on_probe = apply_artefact_correction && !need_vh                                                                   # was hat das eine mit dme anderen zu tun?? weshalb hier nötig zu definieren?

    rr_probe, is_pure_drift = estimate_RR_and_drift_svec(
        rng, x, ε2, W_t, apply_artefact_correction, filter_ridge_on_probe;
        artefact_steps=artefact_steps,
        rr_samples=rr_samples,
        far_zone_frac=far_zone_frac,
        far_near_ratio_thresh=far_near_ratio_thresh,
        chi2_far_near_crit=chi2_far_near_crit,
        chi2_near_crit=chi2_near_crit
    )

    # Falls Quantil-ε ohne Artefaktkorrektur genutzt wurde, kennen wir die wahre globale RR exakt (= target_rr):
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? target_rr : rr_probe                                          # gehört dies nicht vor estimate_RR_and_drift? was hat !apply_corr hier mit irgendwas zu tun?

    # --- PHASE 5 & 6: Routing-Entscheidung zwischen smi_1D und smi_2D ---
    use_1D = if routing_mode === :auto_chi2_gap                                                                                     # diese routing scheiße ist nur nötig, wenn die zwei anderen varianten überhaupt getestet werden sollten, welches ich bezweifle!?
        # Standard (First-Principles-Optimum):                                                                                      # was ist diese schreibweise "=== :...." ? wie sicher ist welches ausmaß an relevanz der starken trennung der langen diagonalen und der gesamt estimated_RR für smi_1D oder 2D nutzen?? sollte ich das noch geneinander testen? oder gibt es dazu daten deren quellen du mir geben kannst?
        # 1) Statistisch gesicherter, stationärer Drift (χ²) ODER
        # 2) Spärliche lange Diagonalen mit großen weißen Lücken (z.B. quasi-periodischer 2-Torus / SNA)
        is_pure_drift || (has_sparse_long_diags && estimated_RR < sparse_rr_thresh)
    elseif routing_mode === :chi2_only
        # Reiner 4-Zonen-χ²-Test ohne Gap-Erweiterung (zum Vergleich in Benchmarks)
        is_pure_drift
    elseif routing_mode === :ratio_only
        # Testvariante deines Ratio-Kriteriums: a_lot_diags && (n_long_diags / RR >= smi_1D_ratio_diags_RR)
        a_lot_diags = n_long_diags >= target_diags
        a_lot_diags && (n_long_diags / max(estimated_RR, 1e-6) >= smi_1D_ratio_diags_RR)
    else
        throw(ArgumentError("Unbekannter routing_mode: $routing_mode (erlaubt: :auto_chi2_gap, :chi2_only, :ratio_only)"))
    end

    if use_1D
        if route_out !== nothing; route_out[] = :smi_1D; end
        return smi_1D_lfb_svec(
            rng, x, ε2, M, estimated_RR, s, W_t, apply_artefact_correction;
            artefact_steps=artefact_steps,
            compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal,
            B_1D=B_1D, K_min_probes=K_min_probes, K_max_probes=K_max_probes,
            probe_confidence_factor=probe_confidence_factor,
            fallback_active_frac=fallback_active_frac,
            K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
            max_search_factor=max_search_factor,
            route_out=route_out
        )
    else
        if route_out !== nothing; route_out[] = :smi_2D; end
        return smi_2D_lfb_svec(
            rng, x, ε2, M, estimated_RR, G, W_t, apply_artefact_correction;
            artefact_steps=artefact_steps,
            compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal,
            K_min_probes=K_min_probes, K_max_probes=K_max_probes,
            probe_confidence_factor=probe_confidence_factor,
            fallback_active_frac=fallback_active_frac,
            K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
            max_search_factor=max_search_factor,
            route_out=route_out
        )
    end
end


# ==============================================================================
# BLOCK 1: PHASE 1 — BASIS-HILFSFUNKTIONEN (Distanz, Quantil-ε², Theiler-W)
# ==============================================================================

"""
    sq_dist_svec(x, i, j)

Berechnet die quadrierte euklidische Distanz ||x[i] - x[j]||₂² zweier Phasenraumzustände.
"""
@inline function sq_dist_svec(x::AbstractVector{<:SVector}, i::Int, j::Int)
    # Jedes Element x[t] ist ein SVector{dim, T}, dessen Koordinaten zusammenhängend im L1-Cache liegen.
    # Julia entrollt `sum(abs2, p_i - p_j)` zur Compile-Zeit in direkte SIMD-Registerbefehle (0 Schleifen-Overhead).
    @inbounds p_i = x[i]
    @inbounds p_j = x[j]
    return sum(abs2, p_i - p_j)                                                                                             # sum() verstehe ich, aber was ist abs2 sum(abs2, vektor)
end

"""
    estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=100000)

Bestimmt ε² so, dass die globale Rekurrenzrate im oberen Dreieck `target_rr` (z.B. 0.05) beträgt.
Nutzt wurzelfreies Branchless Triangle-Folding und in-place Quickselect (`quantile!`) in O(samples).
"""
function estimate_epsilon_sq_by_rr(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector{D, T}}, # Extrahiert Dimension D und Zahlentyp T (Float32/Float64)
    target_rr::Float64;                 # Ziel-Wahrscheinlichkeit ∈ (0, 1) -> immer Float64
    samples::Int = 100000
) where {D, T<:AbstractFloat}
    N = length(x)
    L_tri = N - 1                       # Alle Paare im oberen Dreieck (i - j >= 1, ohne LOI)
    total_pairs = (N * L_tri) >> 1      # Exakte Paarzahl N*(N-1)/2 per schnellem Bitshift
    actual_samples = min(samples, total_pairs)
    if actual_samples < 1
        return zero(T)
    end

    # Allokiert im exakten Datentyp T von x (spart 50% Speicher bei Float32):
    D2_samples = Vector{T}(undef, actual_samples)

    @inbounds for k in 1:actual_samples
        # Branchless Triangle-Folding auf dem Rechteck L_tri × (L_tri + 1) für min_dist = 1:                               # L_tri und L_tri+1 nur, damit die gewissheit gegeben ist, dass falls a>=b beide maximal L_tri sein können?
        a = rand(rng, 1:L_tri)                                                                                             # aber ginge das nicht auch mit 1  bis L_tri beide?
        b = rand(rng, 1:(L_tri + 1))                                                                                       # mit dem hintergrund, dass doch L_tri+1 genau die hälfte der wahrscheinlihckeit hat, mit welcher alle 1 bis L_tri werte gezogen werden?!?
        is_upper = a < b                                                                                                   # und damit liegt keine gleichverteilung vor UND wir ziehen möglicherweise aus der diag, welche wir vermeiden wollen, da min_dist = W_theiler+1
        j = ifelse(is_upper, a, L_tri + 1 - a)                                                                             # und dann L_tri + 1 = N - W_theiler + 1 - 1
        i = ifelse(is_upper, b, L_tri + 2 - b)
        D2_samples[k] = sq_dist_svec(x, i, j)
    end

    # In-place Quickselect in O(actual_samples) statt O(n log n) für volle Sortierung:
    return quantile!(D2_samples, target_rr)                                                                                # Was genau macht quantile!()?? findet den wert unter welchem target_rr elemente liegen? wie? und was genau ist die ausgabe?
end                                                                                                                        #  gibt es einen schnelleren und oder besseren weg?

"""
    sample_sojourn_time(rng, x, ε2, N; max_misses=3)

Misst von einem zufälligen Punkt `idx` auf der LOI zeitlich rückwärts die Verweilzeit
in der ε-Umgebung (bis mehr als `max_misses` weiße Pixel am Stück auftreten).
"""
@inline function sample_sojourn_time(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    N::Int;
    max_misses::Int = 3
) where {T<:AbstractFloat}
    idx = rand(rng, 2:N) # Zufälliger Referenzzeitpunkt auf der Hauptdiagonale                                           # weshalb 2 bis N? damit wir in jedem Fall im oberen dreieck sein können. siehe j berechnung
    misses = 0
    j = idx - 1          # Einziger Laufindex rückwärts (minimaler CPU-Registerdruck)
    last_black_W = 0

    @inbounds while misses <= max_misses && j >= 1
        if sq_dist_svec(x, idx, j) <= ε2
            misses = 0
            last_black_W = idx - j # Abstand des letzten noch schwarzen Punkts zur LOI
        else
            misses += 1
        end
        j -= 1
    end
    return last_black_W
end

"""
    estimate_W(rng, x, ε2; n_samples=5, max_misses=3) -> Int

Schätzt das Theiler-Fenster W_theiler als robusten Median aus `n_samples` unabhängigen Verweilzeit-Läufen.
"""
@inline function estimate_W(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T;
    n_samples::Int = 5,
    max_misses::Int = 3
) where {T<:AbstractFloat}
    N = length(x)
    if N < 2                                                                                                            # was ist das für ein eklatanter safety, ist der nötig?
        return 0
    end
    # Zero-Allocation Fast-Path für den Standardfall n_samples == 5 (komplett auf dem Stack):                           # wehsalb 5? wegen des schenllen speichers und alles darüber der langsame speicher?
    if n_samples == 5
        w1 = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
        w2 = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
        w3 = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
        w4 = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
        w5 = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
        return round(Int, median(SVector(w1, w2, w3, w4, w5)))                                                         # weshalb alle diese einzelnen parts? round() wollen wir hoch oder runter runden? weshalb? Int, verstehe ich. median() weshalb exakt diese funktion? SVector hat hier welchen nutzen?
    end
    # Allgemeiner Pfad für beliebige n_samples (z.B. Parameter-Sweep in Benchmarks):                                   # verlangsamt das? eh rausnehmen, sobald die beste definition gefunden ist!
    ws = Vector{Int}(undef, max(1, n_samples))
    @inbounds for k in eachindex(ws)                                                                                   # schleife wie hier oder ausschreiben besser und oder schenller?
        ws[k] = sample_sojourn_time(rng, x, ε2, N; max_misses=max_misses)
    end
    return round(Int, median!(ws))
end


# ==============================================================================
# BLOCK 2: PHASE 2 — PERIODIZITÄTS- & SPARSE-DIAGONAL-CHECK
# ==============================================================================
"""
    check_periodicity_block(x, N, check_length, max_misses, period_equidistance_error,
                            W_soujorn, max_fails, ε2;
                            max_steps=2500, max_diags_check=5, B_1D=64,
                            sparse_gap_factor=2.0, min_sparse_diags=2)

Scannt entlang der Zeile `i = N - check_length` maximal `max_steps` Spalten links der LOI (strikt O(1))
und sucht nach langen Diagonalen (>= `check_length`).

Rückgabe als 4-Tupel `(is_periodic, has_sparse_long_diags, long_lines, mean_diag_gap)`:
- `is_periodic`           : true, sobald 3 äquidistante lange Diagonalen unter bis zu `max_diags_check` gefunden wurden.
- `has_sparse_long_diags` : true, falls nicht periodisch, aber >= `min_sparse_diags` lange Diagonalen mit einem
                            mittleren Abstand > `sparse_gap_factor * (N / (2 * B_1D))` gefunden wurden
                            (erkennbar: zwischen den Diagonalen liegen ganze leere 1D-Boxen -> 2-Torus/SNA!).
- `long_lines`            : Anzahl gefundener langer Diagonalen (für Diagnose & `:ratio_only`-Modus).
- `mean_diag_gap`         : Mittlerer Abstand zwischen den gefundenen langen Diagonalen.
"""
@inline function check_periodicity_block(
    x::AbstractVector{<:SVector},
    N::Int,
    check_length::Int,
    max_misses::Int,
    period_equidistance_error::Int,
    W_soujorn::Int,
    max_fails::Int,
    ε2::T;
    max_steps::Int = 2500,
    max_diags_check::Int = 5,
    B_1D::Int = 64,
    sparse_gap_factor::Float64 = 2.0,
    min_sparse_diags::Int = 2
) where {T<:AbstractFloat}
    # Stack-allokierter Puffer für bis zu 16 Diagonal-IDs (0 Heap-Allokationen!):                                                              # hatten wir nicht oben schon nur maximal 5 ID speicherungen?!? wie genau funktioniert das mit dem schnellen und langsamen speicher??
    max_d = clamp(max_diags_check, 3, 16)
    d_buf = MVector{16, Int}(undef)                                                                                                            # was ist Mvector und Svector und was verbessert das weshalb?
    long_lines = 0

    i = N - check_length                  # Oberste Zeile mit mindestens `check_length` Platz nach oben
    if i < 2                                                                                                                                   # weshalb dieser komische check? nötig?
        return false, false, 0, 0.0
    end
    start_col = i - W_soujorn             # Start links der LOI (überspringt LOI-Banddicke W_soujorn >= 3)
    current = start_col
    min_col = max(1, current - max_steps) # Harter O(1)-Deckel gegen O(N)-Degradation bei weißer Endzeile
    failed_attempts = 0

    @inbounds while current >= min_col
        if failed_attempts >= max_fails
            break # Schneller Abbruch bei Rauschen / Chaos -> unten noch Gap-Auswertung für bisherige Funde
        end

        if sq_dist_svec(x, i, current) <= ε2
            # Schwarzer Punkt auf Zeile i -> prüfe ob Diagonale mindestens `check_length` anhält:
            is_long_line = true
            misses = 0
            for offset in 1:check_length
                if sq_dist_svec(x, i + offset, current + offset) > ε2
                    misses += 1
                    if misses >= max_misses
                        is_long_line = false
                        failed_attempts += 1 # Jede abgebrochene Linie zählt für schnellen Rausch-Abbruch
                        break
                    end
                else
                    misses = 0
                end
            end

            if is_long_line
                # Da `current` nach links läuft (fällt), steigt `d_new = i - current` streng monoton: d_1 < d_2 < ...
                d_new = i - current
                long_lines += 1
                d_buf[long_lines] = d_new

                # Sobald >= 3 lange Diagonalen vorliegen, prüfe alle Tripel (d_a, d_b, d_new) mit a < b < long_lines:                                                               # schleife relevant schlechter als ausgeschrieben? max_d sollte auch durch tests festzulegen sein oder? und dann kann man es ausgeschrieben implmeentieren wieder?!
                # Toleriert automatisch bis zu (max_d - 3) Stör-Diagonalen (für max_d = 5 also bis zu 2 Störlinien)!                                                                # und dann immer nur falls nötig ein neues dx = id in einer afolge an if bedingung abfragen definieren?
                if long_lines >= 3
                    for a in 1:(long_lines - 2)
                        da = d_buf[a]
                        for b in (a + 1):(long_lines - 1)
                            db = d_buf[b]
                            if abs((db - da) - (d_new - db)) <= period_equidistance_error                                                 
                                # 3 äquidistante lange Diagonalen bestätigt -> streng periodisch!
                                return true, false, long_lines, Float64(d_new - db)
                            end
                        end
                    end
                end

                # O(1)-Sprung über die physische Banddicke W_soujorn (verhindert Doppelzählung desselben Bandes):
                current -= W_soujorn

                # Maximale Anzahl zu prüfender Diagonalen erreicht, aber keine Periodizität gefunden:
                if long_lines >= max_d
                    break
                end
            else
                current -= 1
            end
        else
            current -= 1
        end
    end

    # --- Nicht-periodische Auswertung: Liegen spärliche lange Diagonalen vor (z.B. 2-Torus / SNA)? ---
    scanned_span = max(1, start_col - max(current, min_col) + 1)                                                                                   # weshalb nicht nur minus current, statt max(....)+1?
    mean_diag_gap = if long_lines >= 2
        Float64(d_buf[long_lines] - d_buf[1]) / Float64(long_lines - 1)
    elseif long_lines == 1
        Float64(scanned_span)
    else
        0.0
    end

    # Geometrische Breite einer einzelnen 1D-Box nahe der LOI: Δd_box ≈ N / (2 * B_1D).
    # Ist der mittlere Abstand der langen Diagonalen > sparse_gap_factor * Δd_box (Standard: > 2 * Δd_box = N / B_1D),
    # liegen garantiert ganze leere 1D-Boxen zwischen den Diagonalen -> smi_1D schlägt smi_2D deutlich!
    box_diag_width = Float64(N) / Float64(2 * max(1, B_1D))                                                                                       # weshalb nicht einfach die box_length (also B_1D?)? was hat es mit box_diag_width = Float64(N) / Float64(2 * max(1, B_1D)) auf sich?
    has_sparse_long_diags = (long_lines >= min_sparse_diags) && (mean_diag_gap > sparse_gap_factor * box_diag_width)                              # und was ist mit diesem gap factor (mean_diag_gap > sparse_gap_factor * box_diag_width)  ?
                                                                                                                                                  # kostet uns das viel das an die box_länge zu knüpfen, im Vergleich zu arbiträren lückengrößen, die wir durchtesten udn eine als am besten wählen? 
    return false, has_sparse_long_diags, long_lines, mean_diag_gap                                                                                # oder gibt es schon wissenschaft, die uns die frage beantworten kann, welche lücke optimal ist und welche abhängigkeiten dieser größe (siehe prompt, dort fordere cih ja schon mit der vollständigen liste der in frage kommenden parameterdefinitionen und ihrer quellen, die beantwortung dieser einen frage)?
end


# ==============================================================================
# BLOCK 3: PHASE 3 — KERN-HELFER & UNIFORM-SAMPLER (rand_sample_lfb_svec)
# ==============================================================================

"""
    is_ridge(x, i, j, d2, N, artefact_steps=1) -> Bool

Seed-Skelettierungsfilter gegen tangentiale Bewegung (verdickte diagonale Bänder).
Prüft, ob (i, j) lokales Distanzminimum in Spalte j über `1..artefact_steps` Schritte nach oben/unten ist.
- `artefact_steps = 1`: Optimal für glatte deterministische Systeme (0 unnötige Distanzen).
- `artefact_steps = 2`: Optional für stark hochfrequent verrauschte Realdaten (glättet Mikro-Dellen).
"""
@inline function is_ridge(
    x::AbstractVector{<:SVector},
    i::Int,
    j::Int,
    d2::T,
    N::Int,
    artefact_steps::Int = 1                                                                                                                      # nur bis optimaler wert oder abhängigkeit durch tests und oder literatur belegt ist.
) where {T<:AbstractFloat}
    # Fast-Path für den Standardfall artefact_steps == 1 (minimale Verzweigung, perfektes Short-Circuiting):
    if artefact_steps == 1
        # Asymmetrie (`<` unterhalb, `<=` oberhalb) bricht Gleichstände eindeutig (genau 1 Ridge-Gewinner):                                       # was?? soll heißen beide <= würde gleicheiten übersehen komplett obwohl gleichheiten die nach außen nur größere haben, ja genau den optimalen punkt enthalten müssten? und beide < würde gleicheiten genau so ignorieren? nur asymmetrische bedingungen nehmen eine korrekte wahrheit an einem Rand als is_ridge an?!
        (i - 1 > j) && (sq_dist_svec(x, i - 1, j) < d2) && return false                                                                           # weshalb ist return false eine bedingung mit &&, dafür dass is_ridge == false, das sollte doch die konsequenz aus den beiden bedingungen davor sein??
        (i + 1 <= N) && (sq_dist_svec(x, i + 1, j) <= d2) && return false                                                                         # kann man immer in Julia einfach bedingungen hinschrieben und dann && Konsequenz; anstatt von if ? Konsequenz??
        return true
    end
    # Allgemeiner Pfad für artefact_steps >= 2:                                                                                                   # nur bis optimaler wert oder abhängigkeit durch tests und oder literatur belegt ist.
    @inbounds for step in 1:artefact_steps
        if (i - step > j) && (sq_dist_svec(x, i - step, j) < d2)
            return false
        end
        if (i + step <= N) && (sq_dist_svec(x, i + step, j) <= d2)
            return false
        end
    end
    return true
end

"""
    sample_vert_horiz_at_seed!(target_hist, x, i_start, j_start, ε2, N, min_dist)

Misst vom gefundenen schwarzen Seed (i_start, j_start) im oberen Dreieck (i - j >= min_dist)
sowohl die vertikale (Spalte j fest) als auch die horizontale (Zeile i fest) Linienlänge und
addiert jeweils `1 / cnt` in `target_hist`.

Beweis der Unverzerrtheit im symmetrischen Auto-RP:
Eine horizontale Linie im oberen Dreieck ist exakt das Spiegelbild einer vertikalen Linie im unteren Dreieck.
Die Summe aus oberer vertikaler + oberer horizontaler Verteilung ergibt daher exakt die vertikale (und
identische horizontale) Verteilung des gesamten symmetrischen N×N Recurrence Plots!
"""
@inline function sample_vert_horiz_at_seed!(                                                                                   # ist das alles optimal??
    target_hist::Vector{Float64},
    x::AbstractVector{<:SVector},
    i_start::Int,
    j_start::Int,
    ε2::T,
    N::Int,
    min_dist::Int
) where {T<:AbstractFloat}
    # 1. Vertikale Linie im oberen Dreieck (Spalte j_start fest, Zeile i läuft mit i >= j_start + min_dist):
    cnt_v = 1
    @inbounds for i_up in (i_start + 1):N
        if sq_dist_svec(x, i_up, j_start) <= ε2; cnt_v += 1; else; break; end
    end
    i_min = j_start + min_dist
    @inbounds for i_dn in (i_start - 1):-1:i_min
        if sq_dist_svec(x, i_dn, j_start) <= ε2; cnt_v += 1; else; break; end
    end
    @inbounds target_hist[cnt_v] += 1.0 / cnt_v                                                                              
                                                                                                                              
    # 2. Horizontale Linie im oberen Dreieck (Zeile i_start fest, Spalte j läuft mit j <= i_start - min_dist):
    cnt_h = 1
    @inbounds for j_lt in (j_start - 1):-1:1
        if sq_dist_svec(x, i_start, j_lt) <= ε2; cnt_h += 1; else; break; end
    end
    j_max = i_start - min_dist
    @inbounds for j_rt in (j_start + 1):j_max
        if sq_dist_svec(x, i_start, j_rt) <= ε2; cnt_h += 1; else; break; end
    end
    @inbounds target_hist[cnt_h] += 1.0 / cnt_h
    return nothing
end

"""
    calc_rel_change(window) -> Float64

Allokationsfreier 1-Pass-Konvergenzindikator `(max - min) / mean` über den Konvergenz-Ringpuffer.
"""
@inline function calc_rel_change(window)
    @inbounds mn = mx = sum_val = window[1]
    @inbounds for i in 2:length(window)                                                                                        # ist die schleife mit den if abfragen besser als einfach minmax() doer wie das nochmal war von window gesamt zu machen und das ganze zu summieren mit sum(window) oder so?
        val = window[i]
        if val < mn; mn = val; end
        if val > mx; mx = val; end
        sum_val += val
    end
    avg = sum_val / length(window)
    # Expliziter Schutz vor 0/0 = NaN, falls noch keine Linien mit Länge >= 2 gefunden wurden:
    return avg == 0.0 ? 1.0 : (mx - mn) / avg
end

"""
    _pack_sampler_return(L_local, VH_local, countAll_scaled, compute_vertical, compute_horizontal)

Einheitliche, saubere Rückgabe-Packfunktion für alle drei Sampler (rand, 1D, 2D):
- (false, false) -> (L_local, countAll_scaled)
- (true,  false) -> (L_local, V_local, countAll_scaled)
- (false, true)  -> (L_local, H_local, countAll_scaled)
- (true,  true)  -> (L_local, V_local, copy(V_local), countAll_scaled) [Auto-RP Symmetrie: H_full == V_full]
"""
@inline function _pack_sampler_return(                                                                                 # was?? weshalb?? optimal??
    L_local::Vector{Float64},
    VH_local::Vector{Float64},
    countAll_scaled::Int,
    compute_vertical::Bool,
    compute_horizontal::Bool
)
    if compute_vertical && compute_horizontal
        return L_local, VH_local, copy(VH_local), countAll_scaled
    elseif compute_vertical || compute_horizontal
        return L_local, VH_local, countAll_scaled
    else
        return L_local, countAll_scaled
    end
end

"""
    rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_correction; kwargs...)

Uniformer Basis-Sampler über Branchless Triangle-Folding (0% Rejection, 0 Wurzeln, 100% Gleichverteilung).
Genutzt für periodische Systeme sowie als automatischer Fallback bei homogenen RPs (> fallback_active_frac).
"""
function rand_sample_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    W_theiler::Int,
    apply_correction::Bool;
    artefact_steps::Int = 1,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    K_conv::Int = 50,
    W_conv::Int = 5,
    tol::Float64 = 1e-3,
    min_samples::Int = 500,
    max_search_factor::Int = 200
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    need_vh = compute_vertical || compute_horizontal
    # Nur 1 gemeinsames Histogramm VH_local allokieren (0 Speicher bei need_vh == false):
    VH_local = need_vh ? zeros(Float64, N) : Float64[]                                                                 # nur eins für vertikale und horizontale linien, da beide in summe für die selben rqa werte verwendet werden?

    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1                                                                                                       # nötiger notausgang?
        return _pack_sampler_return(L_local, VH_local, 0, compute_vertical, compute_horizontal)
    end

    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    max_searches = max(M * max_search_factor, total_effective_pairs << 1)

    next_conv_check = min_samples # Ersetzt Modulo-Division `count % K_conv` durch 1-Zyklus-Vergleich
    det_ring = zeros(Float64, W_conv)
    l_ring   = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0
    sum_n2_L = 0.0; sum_L2 = 0.0
    count = 0; countAll = 0

    while count < M
        if countAll > max_searches; break; end
        countAll += 1

        # 1. Branchless Triangle-Folding auf dem Rechteck L_tri × (L_tri + 1):
        # Exakt 2 deckungsgleiche Dreiecke ohne Rest -> 0% Ausschuss, 0 Wurzeln, 100% Gleichverteilung!
        a = rand(rng, 1:L_tri)
        b = rand(rng, 1:(L_tri + 1))                                                                            # weshalb +1?
        is_upper = a < b
        j_start = ifelse(is_upper, a, L_tri + 1 - a)                                                            # wie kommen nochmal diese konkreten gleichungen zustande?
        i_start = ifelse(is_upper, b - 1 + min_dist, L_tri + 1 - b + min_dist)

        d2 = sq_dist_svec(x, i_start, j_start)
        if d2 > ε2; continue; end # Weißer Punkt -> nächster Versuch

        # 2. Vertikale/horizontale Strukturen IMMER auf rohem RP (VOR is_ridge!) messen                         # vertikale und horizontale wird unabhängig von ridge aufgenommen? auch wenn apply_correction true ist?! ja, logisch, da das ja eben die verweildauer ist!?! wenn man diese punkte durch skelettierung ignorieren würde, würde man die vertikalen und horizontalen werte verfälschen!?!
        if need_vh
            sample_vert_horiz_at_seed!(VH_local, x, i_start, j_start, ε2, N, min_dist)
        end

        # 3. Optionaler Seed-Ridge-Filter ausschließlich für diagonale Linien
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N, artefact_steps)
            continue
        end

        # 4. Bidirektionales Line-Following (i_start > j_start => i_start erreicht Rand N immer zuerst!)
        cnt = 1
        @inbounds for k_offset in 1:(N - i_start)
            if sq_dist_svec(x, i_start + k_offset, j_start + k_offset) <= ε2; cnt += 1; else; break; end
        end
        @inbounds for k_offset in 1:(j_start - 1)
            if sq_dist_svec(x, i_start - k_offset, j_start - k_offset) <= ε2; cnt += 1; else; break; end
        end

        # 5. Unverzerrte 1/cnt-Gewichtung (cnt * (1/cnt) = 1.0 spart Multiplikation in sum_n2_L)
        weight = 1.0 / cnt
        @inbounds L_local[cnt] += weight                                                                      # die L werte haben bei manchen systemen riesen Fehler. was tun? was anpassen an der gewichtung? ist es einfach weil wir die gewichtung nutzen ? kann man was optimeiren?
        count += 1

        is_long = cnt >= 2                     
        sum_n2_L += ifelse(is_long, 1.0, 0.0)                                                                  # = gesamtlänge aller linien länger gleich 2 ?! wie soll das gleich sein, wenn immer nur + 1 gerechnet wird, wenn eine linie länger gleich 2 ist? muss doch + cnt sein?!
        sum_L2   += ifelse(is_long, weight, 0.0)                                                               # = anzahl der Linien mit länge größer gleich 2?!

        # 6. Konvergenzprüfung alle K_conv Linien ab min_samples
        if count == next_conv_check
            next_conv_check += K_conv
            @inbounds det_ring[ring_idx] = sum_n2_L / count                                                    # count = sum_n_L = gesamtlänge aller linien zusammen ?? ist nicht count einfach die anzahl aller schwarzen Punkte die eine linienverfolgung starten?? und damit ist det hier falsch berechnet und wir müssen noch ein sum_n_L einführen, das sum(n*L_local[n]) entspricht?!? also mit sum_n_L = 0 oben und dann sum_n_L += weight?! wie viel kostet mich das an Zeit? gibt es einen optimaleren Weg??
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0                            
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    return _pack_sampler_return(L_local, VH_local, countAll, compute_vertical, compute_horizontal)
end


# ==============================================================================
# BLOCK 4: PHASE 4 — 0-KOSTEN 4-ZONEN-RR- & χ²-DRIFT-ROUTER
# ==============================================================================

"""
    classify_rp_drift(n0, h0, n1, h1, n2, h2, n3, h3;
                      far_near_ratio_thresh=0.35, chi2_far_near_crit=6.635, chi2_near_crit=5.991) -> Bool

Entscheidet anhand der 4 Zonen-Zähler (Zone 0: Far; Zonen 1–3: drei diagonal-proportionale Nahdrittel),
ob ein statistisch gesicherter, zeitlich stationärer reiner Drift vorliegt.
"""
@inline function classify_rp_drift(
    n0::Int, h0::Int,
    n1::Int, h1::Int,
    n2::Int, h2::Int,
    n3::Int, h3::Int;
    far_near_ratio_thresh::Float64 = 0.35,
    chi2_far_near_crit::Float64 = 6.635,
    chi2_near_crit::Float64 = 5.991
)::Bool
    n_near = n1 + n2 + n3                                                                                                  # n = count und h = schwarze = hits ??
    h_near = h1 + h2 + h3
    n_tot  = n0 + n_near
    h_tot  = h0 + h_near

    if h_tot == 0 || h_tot == n_tot || n0 == 0 || n1 == 0 || n2 == 0 || n3 == 0                                            # weshalb ist h_tot == n_tot ein ausschlusskriterium? und weshalb ist, dass auch nur ein intervall leer geblieben ist eines? n1 == 0 && n2 == 0 && n3 == 0 würde ich verstehen, aber so??
        return false
    end

    p_far  = h0 / n0                                                                                                        # = RR_far ?    
    p_near = h_near / n_near                                                                                                # = RR_near ?

    # 1. Praktische Effektstärke: Fernbereich muss deutlich leerer sein als das Nahband
    if p_far >= far_near_ratio_thresh * p_near
        return false
    end

    # 2. Statistische Signifikanz Far < Near (2×2 Pearson-χ², df=1, z²-Form):
    p_tot = h_tot / n_tot                                                                                                   # wir haben doch estimated_RR, direkt bevor wir classify_rp_drift anwerfen, in estimate_RR_and_drift_svec bestimmt, weshalb also nochmal berechnen hier??
    chi2_far_near = (Float64(n0) * Float64(n_near) * (p_far - p_near)^2) /                                                  # = ??, bzw. wo kommt diese formel her und weshalb ist sie optimal hier? und weshalb die ganzen expliziten Float64() ?
                    (Float64(n_tot) * p_tot * (1.0 - p_tot))
    if chi2_far_near < chi2_far_near_crit
        return false
    end

    # 3. Zeitliche Stationarität entlang der LOI (2×3 Pearson-χ², df=2):                                                     # was passiert hier im Folgenden und weshalb notwendig, geschweige denn optimal??
    # Durch diagonal-proportionale Drittelung gilt für JEDES reine Drift-Profil exakt p1 == p2 == p3!
    # Regimewechsel oder zwei getrennte Regime verletzen dies massiv (chi2_near >> crit) -> smi_2D!
    if h_near > 0 && h_near < n_near
        inv_var_unit = 1.0 / (p_near * (1.0 - p_near))
        chi2_near = (
            (h1 - n1 * p_near)^2 / n1 +
            (h2 - n2 * p_near)^2 / n2 +
            (h3 - n3 * p_near)^2 / n3
        ) * inv_var_unit
        if chi2_near >= chi2_near_crit
            return false
        end
    end

    return true
end

"""
    estimate_RR_and_drift_svec(rng, x, ε2, W_theiler=0, apply_theiler=false, filter_ridge=false; kwargs...)

0-Kosten-Sonde: Schätzt in einem einzigen Pass (<= `rr_samples`, 0 Allokationen) sowohl
die effektive Rekurrenzrate `estimated_RR` als auch die boolesche Drift-Entscheidung `is_pure_drift`.
"""
@inline function estimate_RR_and_drift_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    W_theiler::Int = 0,
    apply_theiler::Bool = false,
    filter_ridge::Bool = false;
    artefact_steps::Int = 1,
    rr_samples::Int = 2000,
    far_zone_frac::Float64 = 0.30,
    far_near_ratio_thresh::Float64 = 0.35,
    chi2_far_near_crit::Float64 = 6.635,
    chi2_near_crit::Float64 = 5.991
) where {T<:AbstractFloat}
    N = length(x)
    min_dist = apply_theiler ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1
        return 0.0, false
    end

    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    samples = min(rr_samples, max(1, round(Int, 0.1 * total_effective_pairs)))

    # Ganzzahlige Schwelle zwischen Nahband und Fernbereich:
    d_thresh = round(Int, far_zone_frac * L_tri)

    # 8 reine Skalarregister (0 Heap-Allokationen, 0 Array-Indizierung):
    n0 = 0; n1 = 0; n2 = 0; n3 = 0
    h0 = 0; h1 = 0; h2 = 0; h3 = 0

    @inbounds for _ in 1:samples
        # 1. Branchless Triangle-Folding in verschobenen Koordinaten 1 <= v <= u <= L_tri:
        a = rand(rng, 1:L_tri)
        b = rand(rng, 1:(L_tri + 1))
        is_upper = a < b
        v = ifelse(is_upper, a, L_tri + 1 - a)
        u = ifelse(is_upper, b - 1, L_tri + 1 - b)

        j_start = v                                                                                                       # weshalb ergibt das so nochmal sinn und mit u+min_dist nur? und weshalb ist das gleichverteilt?
        i_start = u + min_dist

        # 2. Einzige Distanzberechnung pro Probe:
        d2 = sq_dist_svec(x, i_start, j_start)
        is_hit = (d2 <= ε2) && (!filter_ridge || is_ridge(x, i_start, j_start, d2, N, artefact_steps))                    # aha, in der maske ist filter_ridge = apply_corr && !(compute_horizontal || compute_vertical) oder so, da wir danach richten welche schwarzen punkte für unsere estimated_RR relevant sind?? wie bestimmen wir die finale RR? berücksichtigen wir da auch apply_corr und compute vert und horiz?? wofür benutzen wir estrimate_RR nochmal alles und ergibt das demnach optimal sinn, so apply_corr und compute h und v zu berücksichtigen??
        hit_int = Int(is_hit)                                                                                             # aber wirrd nicht is_ridge in jedem fall hier ausgeführt, obwohl es das gar nicht muss/sollte um Zeit zu sparen, falls !filter_ridge true ist?!?

        # 3. 0-Kosten-Zonen-Zuordnung (reine Ganzzahl-Arithmetik, 0 Divisionen):
        d_shift = u - v
        if d_shift >= d_thresh
            n0 += 1; h0 += hit_int
        else
            # Diagonal-proportionale Drittelung auf Diagonale d_shift (Länge len_d = L_tri - d_shift):
            len_d = L_tri - d_shift                                                                                       # länge der diagonalen?!? weshalb benutzt man die länge der diagonalen für die einteilung in drittel des weit von LOI entfernten Bereichs?? weshalb sollte das optimal sein??
            pos3  = 3 * (v - 1)                                                                                           # wo kommt das her, weshalb ist das der optimale wert für dieses kriterium?? 
            if pos3 < len_d
                n1 += 1; h1 += hit_int
            elseif pos3 < (len_d << 1)                                                                                    # gilt das nicht nur, wenn das vorige kriterium auch schon gilt? weshalb ergibt das sinn?
                n2 += 1; h2 += hit_int
            else
                n3 += 1; h3 += hit_int
            end
        end
    end

    estimated_RR  = (h0 + h1 + h2 + h3) / samples
    is_pure_drift = classify_rp_drift(
        n0, h0, n1, h1, n2, h2, n3, h3;
        far_near_ratio_thresh=far_near_ratio_thresh,
        chi2_far_near_crit=chi2_far_near_crit,
        chi2_near_crit=chi2_near_crit
    )

    return estimated_RR, is_pure_drift
end


# ==============================================================================
# BLOCK 5: PHASE 5 — 1D-DIAGONAL-SMI (activate_boxes_1D + smi_1D_lfb_svec)
# ==============================================================================

"""
    activate_boxes_1D(rng, x, ε2, target_boxes, total_pairs, estimated_tries_per_box,
                      W_theiler, apply_correction, filter_ridge_on_activate; artefact_steps=1)

Teilt das gültige obere Dreieck Diagonale für Diagonale in `num_boxes` gleich große 1D-Streifen
und markiert alle Streifen mit mindestens einem Treffer in `estimated_tries_per_box` Versuchen als aktiv.
"""
function activate_boxes_1D(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    target_boxes::Float64,
    total_pairs::Int,
    estimated_tries_per_box::Int,
    W_theiler::Int,
    apply_correction::Bool,
    filter_ridge_on_activate::Bool;
    artefact_steps::Int = 1
) where {T<:AbstractFloat}
    N = length(x)

    offset = 0
    if apply_correction
        if W_theiler >= N - 1
            return Int[], 0, total_pairs, 1, 0
        end
        W_eff = max(0, W_theiler)
        offset = (W_eff * N) - ((W_eff * (W_eff + 1)) >> 1)
    end

    total_effective_pairs = total_pairs - offset
    if total_effective_pairs < 1
        return Int[], 0, offset, 1, 0
    end

    num_boxes = min(total_effective_pairs, max(1, round(Int, target_boxes)))
    box_length_dyn = total_effective_pairs ÷ num_boxes

    active_boxs = Vector{Int}(undef, num_boxes)
    active_box_count = 0

    N2_1_int = 2 * N - 1
    N2_1_sq  = Float64(N2_1_int)^2

    @inbounds for current_box in 1:num_boxes
        l_b = offset + (current_box - 1) * box_length_dyn + 1
        u_b = current_box == num_boxes ? total_pairs : offset + current_box * box_length_dyn

        for _ in 1:estimated_tries_per_box
            idx = rand(rng, l_b:u_b)

            # Paritäts-exakte inverse Gauß-Formel (idx -> Diagonale d, Spalte j_start, Zeile i_start):
            val = N2_1_sq - 8.0 * Float64(idx)
            S_int = trunc(Int, sqrt(val))
            d = (N2_1_int - S_int + 1) >> 1
            d_minus = d - 1
            j_start = idx - (d_minus * N - ((d_minus * d) >> 1))
            i_start = j_start + d

            d2 = sq_dist_svec(x, i_start, j_start)
            if d2 > ε2 || (filter_ridge_on_activate && !is_ridge(x, i_start, j_start, d2, N, artefact_steps))
                continue
            end

            active_box_count += 1
            active_boxs[active_box_count] = current_box
            break
        end
    end

    return active_boxs, active_box_count, offset, box_length_dyn, num_boxes
end

"""
    smi_1D_lfb_svec(rng, x, ε2, M, estimated_RR, s, W_theiler, apply_correction; kwargs...)

1D-Diagonal-SMI Hauptsampler (optimal für reinen Drift und spärliche lange Diagonalen / 2-Torus).
"""
function smi_1D_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    estimated_RR::Float64,
    s::Union{Float64, Nothing},
    W_theiler::Int,
    apply_correction::Bool;
    artefact_steps::Int = 1,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    B_1D::Int = 64,
    K_min_probes::Int = 8,
    K_max_probes::Int = 500,
    probe_confidence_factor::Float64 = 2.5,
    fallback_active_frac::Float64 = 0.75,
    K_conv::Int = 50,
    W_conv::Int = 5,
    tol::Float64 = 1e-3,
    min_samples::Int = 500,
    max_search_factor::Int = 200,
    route_out::Union{Base.RefValue{Symbol}, Nothing} = nothing
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    need_vh = compute_vertical || compute_horizontal
    VH_local = need_vh ? zeros(Float64, N) : Float64[]

    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    total_pairs = (N * (N - 1)) >> 1
    if total_pairs < 1 || (N - min_dist) < 1
        return _pack_sampler_return(L_local, VH_local, 0, compute_vertical, compute_horizontal)
    end
    max_searches = max(M * max_search_factor, total_pairs << 1)

    # Skaleninvariante Box- & Probenzahl aus der Geometrischen Verteilung:
    # P(mind. 1 Treffer in K Proben) = 1 - (1 - rr)^K >= 1 - exp(-probe_confidence_factor) ≈ 91.8%
    rr_clamped = clamp(estimated_RR, 0.005, 0.90)
    target_boxes = (s !== nothing) ? Float64(M) * s : Float64(B_1D)
    estimated_tries_per_box = clamp(ceil(Int, -probe_confidence_factor / log1p(-rr_clamped)), K_min_probes, K_max_probes)

    filter_ridge_on_activate = apply_correction && !need_vh

    # 1. Externe Box-Aktivierung
    active_boxs, active_box_count, offset, box_length_dyn, num_boxes = activate_boxes_1D(
        rng, x, ε2, target_boxes, total_pairs, estimated_tries_per_box,
        W_theiler, apply_correction, filter_ridge_on_activate;
        artefact_steps=artefact_steps
    )
    if active_box_count == 0
        return _pack_sampler_return(L_local, VH_local, 0, compute_vertical, compute_horizontal)
    end

    # Adaptiver Fallback bei homogenem RP (> fallback_active_frac Boxen aktiv -> 0 Wurzeln!):
    if s === nothing && active_box_count > fallback_active_frac * num_boxes
        if route_out !== nothing; route_out[] = :fallback_rand; end
        return rand_sample_lfb_svec(
            rng, x, ε2, M, W_theiler, apply_correction;
            artefact_steps=artefact_steps,
            compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal,
            K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
            max_search_factor=max_search_factor
        )
    end

    next_conv_check = min_samples
    det_ring = zeros(Float64, W_conv); l_ring = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0; sum_n2_L = 0.0; sum_L2 = 0.0; count = 0; countAll = 0

    N2_1_int = 2 * N - 1
    N2_1_sq  = Float64(N2_1_int)^2

    while count < M
        if countAll > max_searches; break; end

        @inbounds current_box = active_boxs[rand(rng, 1:active_box_count)]
        countAll += 1

        l_b = offset + (current_box - 1) * box_length_dyn + 1
        u_b = current_box == num_boxes ? total_pairs : offset + current_box * box_length_dyn
        idx = rand(rng, l_b:u_b)

        val = N2_1_sq - 8.0 * Float64(idx)
        S_int = trunc(Int, sqrt(val))
        d = (N2_1_int - S_int + 1) >> 1
        d_minus = d - 1
        j_start = idx - (d_minus * N - ((d_minus * d) >> 1))
        i_start = j_start + d

        d2 = sq_dist_svec(x, i_start, j_start)
        if d2 > ε2; continue; end

        if need_vh
            sample_vert_horiz_at_seed!(VH_local, x, i_start, j_start, ε2, N, min_dist)
        end
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N, artefact_steps)
            continue
        end

        cnt = 1
        @inbounds for k_offset in 1:(N - i_start)
            if sq_dist_svec(x, i_start + k_offset, j_start + k_offset) <= ε2; cnt += 1; else; break; end
        end
        @inbounds for k_offset in 1:(j_start - 1)
            if sq_dist_svec(x, i_start - k_offset, j_start - k_offset) <= ε2; cnt += 1; else; break; end
        end

        weight = 1.0 / cnt
        @inbounds L_local[cnt] += weight
        count += 1

        is_long = cnt >= 2
        sum_n2_L += ifelse(is_long, 1.0, 0.0)
        sum_L2   += ifelse(is_long, weight, 0.0)

        if count == next_conv_check
            next_conv_check += K_conv
            @inbounds det_ring[ring_idx] = sum_n2_L / count
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    countAll_correct_scaled = Int(div(Int128(countAll) * num_boxes, active_box_count))
    return _pack_sampler_return(L_local, VH_local, countAll_correct_scaled, compute_vertical, compute_horizontal)
end


# ==============================================================================
# BLOCK 6: PHASE 6 — 2D-KACHEL-SMI (activate_tiles_2D + smi_2D_lfb_svec)
# ==============================================================================

"""
    activate_tiles_2D(rng, x, ε2, G, estimated_tries_per_tile, min_dist,
                      filter_ridge_on_activate; artefact_steps=1)

Zerlegt das verschobene Dreieck `1 <= v <= u <= L_tri` in ein `G × G`-Schachbrett aus
reinen Dreiecken (Diagonale) und reinen Rechtecken (Innenbereich) — 0 Wurzeln, 0 Trapeze!
"""
function activate_tiles_2D(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    G::Int,
    estimated_tries_per_tile::Int,
    min_dist::Int,
    filter_ridge_on_activate::Bool;
    artefact_steps::Int = 1
) where {T<:AbstractFloat}
    N = length(x)
    L_tri = N - min_dist
    if L_tri < 1
        return Int[], Int[], Int[], Int[], Int[], 0, 0
    end

    G_eff = clamp(G, 1, L_tri)
    max_tiles = (G_eff * (G_eff + 1)) >> 1

    # Gitter-Trennlinien ganzzahlig ohne Lücken/Überlappung auf 1..L_tri:
    edges = Vector{Int}(undef, G_eff + 1)
    @inbounds for k in 0:G_eff
        edges[k + 1] = (k * L_tri) ÷ G_eff
    end

    cum_area = Vector{Int}(undef, max_tiles) # Kumulierte Pixelfläche ("Maßband") für 0% Flächenbias
    u_lo_arr = Vector{Int}(undef, max_tiles)
    u_hi_arr = Vector{Int}(undef, max_tiles)
    v_lo_arr = Vector{Int}(undef, max_tiles)
    v_hi_arr = Vector{Int}(undef, max_tiles)

    active_count = 0
    running_area = 0

    @inbounds for gr in 1:G_eff
        u_lo = edges[gr] + 1
        u_hi = edges[gr + 1]
        sr = u_hi - u_lo + 1

        for gc in 1:gr
            v_lo = edges[gc] + 1
            v_hi = edges[gc + 1]
            sc = v_hi - v_lo + 1
            is_diag = (gr == gc)

            found = false
            for _ in 1:estimated_tries_per_tile
                if is_diag
                    # Dreiecks-Kachel: lokales Branchless Triangle-Folding (0 Wurzeln)
                    a = rand(rng, 1:sr)
                    b = rand(rng, 1:(sr + 1))
                    is_upper = a < b
                    dv = ifelse(is_upper, a - 1, sr - a)
                    du = ifelse(is_upper, b - 2, sr - b)
                    j_start = v_lo + dv
                    i_start = u_lo + du + min_dist
                else
                    # Rechteck-Kachel: 2 direkte Integer-RNGs, 0 Wurzeln
                    j_start = rand(rng, v_lo:v_hi)
                    i_start = rand(rng, u_lo:u_hi) + min_dist
                end

                d2 = sq_dist_svec(x, i_start, j_start)
                if d2 > ε2 || (filter_ridge_on_activate && !is_ridge(x, i_start, j_start, d2, N, artefact_steps))
                    continue
                end
                found = true
                break
            end

            if found
                area = is_diag ? ((sr * (sr + 1)) >> 1) : (sr * sc)
                running_area += area
                active_count += 1
                cum_area[active_count] = running_area
                u_lo_arr[active_count] = u_lo
                u_hi_arr[active_count] = u_hi
                v_lo_arr[active_count] = v_lo
                v_hi_arr[active_count] = v_hi
            end
        end
    end

    resize!(cum_area, active_count)
    return cum_area, u_lo_arr, u_hi_arr, v_lo_arr, v_hi_arr, active_count, running_area
end

"""
    smi_2D_lfb_svec(rng, x, ε2, M, estimated_RR, G, W_theiler, apply_correction; kwargs...)

2D-Kachel-SMI Hauptsampler (0 Wurzeln, 0% Flächenbias über Maßband-Ziehung + lokales Sampling,
und automatischer Fallback auf `rand_sample_lfb_svec` bei > `fallback_active_frac` aktiver Fläche).
"""
function smi_2D_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    estimated_RR::Float64,
    G::Int,
    W_theiler::Int,
    apply_correction::Bool;
    artefact_steps::Int = 1,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    K_min_probes::Int = 8,
    K_max_probes::Int = 500,
    probe_confidence_factor::Float64 = 2.5,
    fallback_active_frac::Float64 = 0.75,
    K_conv::Int = 50,
    W_conv::Int = 5,
    tol::Float64 = 1e-3,
    min_samples::Int = 500,
    max_search_factor::Int = 200,
    route_out::Union{Base.RefValue{Symbol}, Nothing} = nothing
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    need_vh = compute_vertical || compute_horizontal
    VH_local = need_vh ? zeros(Float64, N) : Float64[]

    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1
        return _pack_sampler_return(L_local, VH_local, 0, compute_vertical, compute_horizontal)
    end
    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    max_searches = max(M * max_search_factor, total_effective_pairs << 1)

    rr_clamped = clamp(estimated_RR, 0.005, 0.90)
    estimated_tries_per_tile = clamp(ceil(Int, -probe_confidence_factor / log1p(-rr_clamped)), K_min_probes, K_max_probes)
    filter_ridge_on_activate = apply_correction && !need_vh

    # 1. Externe 2D-Kachel-Aktivierung
    cum_area, u_lo_arr, u_hi_arr, v_lo_arr, v_hi_arr, active_count, active_area = activate_tiles_2D(
        rng, x, ε2, G, estimated_tries_per_tile, min_dist, filter_ridge_on_activate;
        artefact_steps=artefact_steps
    )
    if active_count == 0
        return _pack_sampler_return(L_local, VH_local, 0, compute_vertical, compute_horizontal)
    end

    # Adaptiver Fallback bei homogenem RP (> fallback_active_frac aktiv -> spart sogar searchsortedfirst!):
    if active_area > fallback_active_frac * total_effective_pairs
        if route_out !== nothing; route_out[] = :fallback_rand; end
        return rand_sample_lfb_svec(
            rng, x, ε2, M, W_theiler, apply_correction;
            artefact_steps=artefact_steps,
            compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal,
            K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
            max_search_factor=max_search_factor
        )
    end

    next_conv_check = min_samples
    det_ring = zeros(Float64, W_conv); l_ring = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0; sum_n2_L = 0.0; sum_L2 = 0.0; count = 0; countAll = 0

    while count < M
        if countAll > max_searches; break; end
        countAll += 1

        # 2. ZUFALLSZUG 1 — Flächengewichtete Kachel-Wahl: P(Kachel t) = A_t / active_area
        r_area = rand(rng, 1:active_area)
        t = searchsortedfirst(cum_area, r_area)

        @inbounds u_lo = u_lo_arr[t]
        @inbounds u_hi = u_hi_arr[t]
        @inbounds v_lo = v_lo_arr[t]
        @inbounds v_hi = v_hi_arr[t]

        # 3. ZUFALLSZUG 2 — Gleichverteilter Pixel innerhalb Kachel t: P(Pixel | t) = 1 / A_t
        # Produktregel: P(Pixel) = (A_t / active_area) * (1 / A_t) = 1 / active_area (0% Flächenbias!)
        if u_lo == v_lo
            sr = u_hi - u_lo + 1
            a = rand(rng, 1:sr)
            b = rand(rng, 1:(sr + 1))
            is_upper = a < b
            dv = ifelse(is_upper, a - 1, sr - a)
            du = ifelse(is_upper, b - 2, sr - b)
            j_start = v_lo + dv
            i_start = u_lo + du + min_dist
        else
            j_start = rand(rng, v_lo:v_hi)
            i_start = rand(rng, u_lo:u_hi) + min_dist
        end

        d2 = sq_dist_svec(x, i_start, j_start)
        if d2 > ε2; continue; end

        if need_vh
            sample_vert_horiz_at_seed!(VH_local, x, i_start, j_start, ε2, N, min_dist)
        end
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N, artefact_steps)
            continue
        end

        cnt = 1
        @inbounds for k_offset in 1:(N - i_start)
            if sq_dist_svec(x, i_start + k_offset, j_start + k_offset) <= ε2; cnt += 1; else; break; end
        end
        @inbounds for k_offset in 1:(j_start - 1)
            if sq_dist_svec(x, i_start - k_offset, j_start - k_offset) <= ε2; cnt += 1; else; break; end
        end

        weight = 1.0 / cnt
        @inbounds L_local[cnt] += weight
        count += 1

        is_long = cnt >= 2
        sum_n2_L += ifelse(is_long, 1.0, 0.0)
        sum_L2   += ifelse(is_long, weight, 0.0)

        if count == next_conv_check
            next_conv_check += K_conv
            @inbounds det_ring[ring_idx] = sum_n2_L / count
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    countAll_correct_scaled = Int(div(Int128(countAll) * total_effective_pairs, active_area))
    return _pack_sampler_return(L_local, VH_local, countAll_correct_scaled, compute_vertical, compute_horizontal)
end


# ==============================================================================
# BLOCK 7: EXAKTE O(N²)-REFERENZ (get_hist_woRP_2) & RQA-AUSWERTUNG
# ==============================================================================

"""
    get_hist_woRP_2(x, ε, apply_artefact_correction=false; kwargs...)

Exakte deterministische O(N²) Referenz-Baseline (ohne `seed_only_mode` — exakt konsistent zu den Samplern!):
- Diagonale: bei `apply_artefact_correction=true` exaktes Äquivalent `ridge_cnt / cnt` + Theiler-Fenster.
- Vertikal/Horizontal: exakte Vollmatrix-Histogramme im gesamten symmetrischen N×N RP (ohne `is_ridge`!).
"""
function get_hist_woRP_2(
    x::AbstractVector{<:SVector},
    ε::T,
    apply_artefact_correction::Bool = false;
    artefact_steps::Int = 1,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    W_theiler::Union{Int, Nothing} = nothing,
    W_samples::Int = 5,
    sojourn_max_misses::Int = 3,
    rng::AbstractRNG = Random.default_rng()
) where {T<:AbstractFloat}
    N = length(x)
    L = zeros(Float64, N)
    need_vh = compute_vertical || compute_horizontal
    VH = need_vh ? zeros(Float64, N) : Float64[]
    ε2 = ε^2

    W_used = if !apply_artefact_correction
        0
    elseif W_theiler !== nothing
        W_theiler
    else
        estimate_W(rng, x, ε2; n_samples=W_samples, max_misses=sojourn_max_misses)
    end
    d_start = apply_artefact_correction ? max(1, W_used + 1) : 1

    # 1. Diagonale Linien (oberes Dreieck: d = r - c >= d_start)
    @inbounds for d in d_start:(N - 1)
        cnt = 0
        ridge_cnt = 0
        for c in 1:(N - d)
            r = c + d
            D2 = sq_dist_svec(x, r, c)
            if D2 <= ε2
                cnt += 1
                if apply_artefact_correction && is_ridge(x, r, c, D2, N, artefact_steps)
                    ridge_cnt += 1
                end
            elseif cnt > 0
                L[cnt] += apply_artefact_correction ? (ridge_cnt / cnt) : 1.0
                cnt = 0
                ridge_cnt = 0
            end
        end
        if cnt > 0
            L[cnt] += apply_artefact_correction ? (ridge_cnt / cnt) : 1.0
        end
    end

    # 2. Exakte vertikale (= horizontale) Linien im gesamten symmetrischen N×N RP (IMMER ohne is_ridge!)
    if need_vh
        @inbounds for j in 1:N
            cnt = 0
            for i in 1:N
                if abs(i - j) >= d_start && sq_dist_svec(x, i, j) <= ε2
                    cnt += 1
                elseif cnt > 0
                    VH[cnt] += 1.0
                    cnt = 0
                end
            end
            if cnt > 0
                VH[cnt] += 1.0
            end
        end
    end

    if compute_vertical && compute_horizontal
        return L, VH, copy(VH)
    elseif need_vh
        return L, VH
    else
        return L
    end
end

"""
    compute_rqa_measures(L_hist, count_denom; V_hist=nothing, H_hist=nothing,
                         compute_extended=false, l_min=2, v_min=2)

Allokationsfreie O(N)-Berechnung aller RQA-Maße (Marwan et al., 2007):
- Pflicht-Kern (`compute_extended=false`, ohne V/H): `(RR, DET, L, ENTR)`
- Mit `compute_extended=true`                      : zusätzlich `(L_max, DIV)`
- Mit `V_hist !== nothing`                         : zusätzlich `(LAM, TT)` (+ `V_max, V_ENTR` falls extended)
- Mit `H_hist !== nothing`                         : zusätzlich `(LAM_H, TT_H)` (+ `H_max, H_ENTR` falls extended)
"""
function compute_rqa_measures(
    L_hist::AbstractVector{<:Real},
    count_denom::Real;
    V_hist::Union{AbstractVector{<:Real}, Nothing} = nothing,
    H_hist::Union{AbstractVector{<:Real}, Nothing} = nothing,
    compute_extended::Bool = false,
    l_min::Int = 2,
    v_min::Int = 2
)
    # 1. Diagonale Pflichtmaße (RR, DET, L, ENTR) + optional (L_max, DIV)
    N = length(L_hist)
    sum_all_pts = 0.0; sum_diag_pts = 0.0; sum_diag_lines = 0.0; L_max = 0
    @inbounds for l in 1:N
        c = Float64(L_hist[l])
        if c > 0.0
            pts = l * c
            sum_all_pts += pts
            if l >= l_min
                sum_diag_pts += pts
                sum_diag_lines += c
                L_max = l
            end
        end
    end

    RR   = count_denom > 0 ? (sum_all_pts / count_denom) : 0.0
    DET  = sum_all_pts > 0.0 ? (sum_diag_pts / sum_all_pts) : 0.0
    L    = sum_diag_lines > 0.0 ? (sum_diag_pts / sum_diag_lines) : 0.0
    ENTR = 0.0
    if sum_diag_lines > 0.0
        inv_lines = 1.0 / sum_diag_lines
        @inbounds for l in l_min:L_max
            c = Float64(L_hist[l])
            if c > 0.0
                p = c * inv_lines
                ENTR -= p * log(p)
            end
        end
    end

    res = if compute_extended
        DIV = L_max > 0 ? (1.0 / L_max) : 0.0
        (RR = RR, DET = DET, L = L, ENTR = ENTR, L_max = L_max, DIV = DIV)
    else
        (RR = RR, DET = DET, L = L, ENTR = ENTR)
    end

    # Interner Helfer für ein vertikales oder horizontales Histogramm:
    @inline function _vh_stats(hist::AbstractVector{<:Real})
        s_all = 0.0; s_pts = 0.0; s_lines = 0.0; vmax = 0
        @inbounds for v in 1:length(hist)
            c = Float64(hist[v])
            if c > 0.0
                pts = v * c
                s_all += pts
                if v >= v_min
                    s_pts += pts
                    s_lines += c
                    vmax = v
                end
            end
        end
        lam = s_all > 0.0 ? (s_pts / s_all) : 0.0
        tt  = s_lines > 0.0 ? (s_pts / s_lines) : 0.0
        ventr = 0.0
        if compute_extended && s_lines > 0.0
            inv_v = 1.0 / s_lines
            @inbounds for v in v_min:vmax
                c = Float64(hist[v])
                if c > 0.0
                    p = c * inv_v
                    ventr -= p * log(p)
                end
            end
        end
        return lam, tt, vmax, ventr
    end

    # 2. Optional vertikale Maße anhängen
    if V_hist !== nothing
        LAM, TT, V_max, V_ENTR = _vh_stats(V_hist)
        res = compute_extended ?
            merge(res, (LAM = LAM, TT = TT, V_max = V_max, V_ENTR = V_ENTR)) :
            merge(res, (LAM = LAM, TT = TT))
    end

    # 3. Optional horizontale Maße anhängen
    if H_hist !== nothing
        LAM_H, TT_H, H_max, H_ENTR = _vh_stats(H_hist)
        res = compute_extended ?
            merge(res, (LAM_H = LAM_H, TT_H = TT_H, H_max = H_max, H_ENTR = H_ENTR)) :
            merge(res, (LAM_H = LAM_H, TT_H = TT_H))
    end

    return res
end


# ==============================================================================
# BLOCK 8: DEDIZIERTE BENCHMARK-WRAPPER (hybrid1_smi_1D & hybrid1_smi_2D)
# Exponieren exakt dieselben Parameter wie hybrid_auto für faire 1D-vs-2D-vs-Auto-Benchmarks!
# ==============================================================================

"""
    hybrid1_smi_1D(x, ε, M; kwargs...)

Erzwingt nach dem Periodizitätscheck immer den 1D-Diagonal-SMI-Pfad (mit internem >75%-Fallback).
"""
function hybrid1_smi_1D(
    x::AbstractVector{<:SVector},
    ε::T,
    M::Int;
    epsilon_quantile::Bool = false,
    apply_artefact_correction::Bool = false,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    target_rr::Float64 = 0.05,
    eps_samples::Int = 100000,
    W_theiler::Union{Int, Nothing} = nothing,
    W_soujorn::Union{Int, Nothing} = nothing,
    W_samples::Int = 5,
    sojourn_max_misses::Int = 3,
    artefact_steps::Int = 1,
    check_length::Union{Int, Nothing} = nothing,
    period_max_misses::Int = 3,
    period_equidistance_error::Int = 2,
    max_fails::Int = 80,
    max_steps::Int = 2500,
    max_diags_check::Int = 5,
    rr_samples::Int = 2000,
    B_1D::Int = 64,
    s::Union{Float64, Nothing} = nothing,
    K_min_probes::Int = 8,
    K_max_probes::Int = 500,
    probe_confidence_factor::Float64 = 2.5,
    fallback_active_frac::Float64 = 0.75,
    max_search_factor::Int = 200,
    K_conv::Int = 50,
    W_conv::Int = 5,
    tol::Float64 = 1e-3,
    min_samples::Int = 500,
    rng::AbstractRNG = Random.default_rng(),
    route_out::Union{Base.RefValue{Symbol}, Nothing} = nothing
) where {T<:AbstractFloat}
    N = length(x)
    ε2 = epsilon_quantile ? T(estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=eps_samples)) : ε^2
    W_t = W_theiler !== nothing ? W_theiler : estimate_W(rng, x, ε2; n_samples=W_samples, max_misses=sojourn_max_misses)
    W_s = W_soujorn !== nothing ? W_soujorn : max(3, W_t)
    cl = check_length !== nothing ? check_length : clamp(N ÷ 20, 15, 100)

    is_periodic, _, _, _ = check_periodicity_block(
        x, N, cl, period_max_misses, period_equidistance_error, W_s, max_fails, ε2;
        max_steps=max_steps, max_diags_check=max_diags_check, B_1D=B_1D
    )
    if is_periodic
        if route_out !== nothing; route_out[] = :periodic_rand; end
        return rand_sample_lfb_svec(
            rng, x, ε2, M, W_t, apply_artefact_correction;
            artefact_steps=artefact_steps, compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal, K_conv=K_conv, W_conv=W_conv,
            tol=tol, min_samples=min_samples, max_search_factor=max_search_factor
        )
    end

    need_vh = compute_vertical || compute_horizontal
    filter_ridge = apply_artefact_correction && !need_vh
    rr_probe, _ = estimate_RR_and_drift_svec(
        rng, x, ε2, W_t, apply_artefact_correction, filter_ridge;
        artefact_steps=artefact_steps, rr_samples=rr_samples
    )
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? target_rr : rr_probe

    if route_out !== nothing; route_out[] = :smi_1D; end
    return smi_1D_lfb_svec(
        rng, x, ε2, M, estimated_RR, s, W_t, apply_artefact_correction;
        artefact_steps=artefact_steps, compute_vertical=compute_vertical,
        compute_horizontal=compute_horizontal, B_1D=B_1D,
        K_min_probes=K_min_probes, K_max_probes=K_max_probes,
        probe_confidence_factor=probe_confidence_factor,
        fallback_active_frac=fallback_active_frac,
        K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
        max_search_factor=max_search_factor, route_out=route_out
    )
end

"""
    hybrid1_smi_2D(x, ε, M; kwargs...)

Erzwingt nach dem Periodizitätscheck immer den 2D-Kachel-SMI-Pfad (mit internem >75%-Fallback).
"""
function hybrid1_smi_2D(
    x::AbstractVector{<:SVector},
    ε::T,
    M::Int;
    epsilon_quantile::Bool = false,
    apply_artefact_correction::Bool = false,
    compute_vertical::Bool = false,
    compute_horizontal::Bool = false,
    target_rr::Float64 = 0.05,
    eps_samples::Int = 100000,
    W_theiler::Union{Int, Nothing} = nothing,
    W_soujorn::Union{Int, Nothing} = nothing,
    W_samples::Int = 5,
    sojourn_max_misses::Int = 3,
    artefact_steps::Int = 1,
    check_length::Union{Int, Nothing} = nothing,
    period_max_misses::Int = 3,
    period_equidistance_error::Int = 2,
    max_fails::Int = 80,
    max_steps::Int = 2500,
    max_diags_check::Int = 5,
    rr_samples::Int = 2000,
    G::Int = 12,
    K_min_probes::Int = 8,
    K_max_probes::Int = 500,
    probe_confidence_factor::Float64 = 2.5,
    fallback_active_frac::Float64 = 0.75,
    max_search_factor::Int = 200,
    K_conv::Int = 50,
    W_conv::Int = 5,
    tol::Float64 = 1e-3,
    min_samples::Int = 500,
    rng::AbstractRNG = Random.default_rng(),
    route_out::Union{Base.RefValue{Symbol}, Nothing} = nothing
) where {T<:AbstractFloat}
    N = length(x)
    ε2 = epsilon_quantile ? T(estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=eps_samples)) : ε^2
    W_t = W_theiler !== nothing ? W_theiler : estimate_W(rng, x, ε2; n_samples=W_samples, max_misses=sojourn_max_misses)
    W_s = W_soujorn !== nothing ? W_soujorn : max(3, W_t)
    cl = check_length !== nothing ? check_length : clamp(N ÷ 20, 15, 100)

    is_periodic, _, _, _ = check_periodicity_block(
        x, N, cl, period_max_misses, period_equidistance_error, W_s, max_fails, ε2;
        max_steps=max_steps, max_diags_check=max_diags_check
    )
    if is_periodic
        if route_out !== nothing; route_out[] = :periodic_rand; end
        return rand_sample_lfb_svec(
            rng, x, ε2, M, W_t, apply_artefact_correction;
            artefact_steps=artefact_steps, compute_vertical=compute_vertical,
            compute_horizontal=compute_horizontal, K_conv=K_conv, W_conv=W_conv,
            tol=tol, min_samples=min_samples, max_search_factor=max_search_factor
        )
    end

    need_vh = compute_vertical || compute_horizontal
    filter_ridge = apply_artefact_correction && !need_vh
    rr_probe, _ = estimate_RR_and_drift_svec(
        rng, x, ε2, W_t, apply_artefact_correction, filter_ridge;
        artefact_steps=artefact_steps, rr_samples=rr_samples
    )
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? target_rr : rr_probe

    if route_out !== nothing; route_out[] = :smi_2D; end
    return smi_2D_lfb_svec(
        rng, x, ε2, M, estimated_RR, G, W_t, apply_artefact_correction;
        artefact_steps=artefact_steps, compute_vertical=compute_vertical,
        compute_horizontal=compute_horizontal,
        K_min_probes=K_min_probes, K_max_probes=K_max_probes,
        probe_confidence_factor=probe_confidence_factor,
        fallback_active_frac=fallback_active_frac,
        K_conv=K_conv, W_conv=W_conv, tol=tol, min_samples=min_samples,
        max_search_factor=max_search_factor, route_out=route_out
    )
end