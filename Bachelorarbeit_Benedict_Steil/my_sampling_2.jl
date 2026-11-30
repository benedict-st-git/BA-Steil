# ==============================================================================
# BLOCK 0: MASTER-MASKE — hybrid_auto
# Chronologische 3-Wege-Architektur für alle realen und theoretischen Systeme:
#   Phase 1: Basisgrößen definieren (ε², W_theiler, W_soujorn)
#   Phase 2: Periodizitätscheck (strikt O(1))
#   Phase 3: Falls periodisch -> direkt rand_sample_lfb_svec (spart 2000 RR-Proben!)
#   Phase 4: Falls nicht periodisch -> 0-Kosten 4-Zonen-RR- & χ²-Drift-Prüfung
#   Phase 5: Falls reiner Drift -> smi_1D_lfb_svec (Diagonalstreifen)
#   Phase 6: Sonst -> smi_2D_lfb_svec (2D-Kacheln + >75%-Fallback auf rand_sample)
# ==============================================================================
"""
    hybrid_auto(x, ε, M; G=12, s=nothing, epsilon_quantile=false,
                apply_artefact_correction=false, compute_vertical=false, rng=default_rng())

Vollautomatischer, selbstadaptiver RQA-Sampler.

Rückgabe:
- `compute_vertical == false`: `(L_local, countAll_scaled)`
- `compute_vertical == true` : `(L_local, V_local, countAll_scaled)`
"""
function hybrid_auto(
    x::AbstractVector{<:SVector}, # Eingebettete Zeitreihe: 1D-Vektor aus N statischen Zustandsvektoren x[t] ∈ ℝ^dim
    ε::T,                         # Phasenraum-Radius ε (generisch für Float64 oder Float32)
    M::Int;                       # Maximale Anzahl an zu sammelnden diagonalen Linien (vor Konvergenz-Abbruch)
    G::Int = 12,                  # 2D-Kachelgitter pro Achse (G=12 -> 78 Kacheln; skaleninvariant ~4.8% Overhead)
    s::Union{Float64, Nothing} = nothing,     # Optionaler manueller 1D-Boxfaktor; `nothing` = skaleninvariantes B=64
    epsilon_quantile::Bool = false,           # Optional: `true` schätzt ε² automatisch für globale Ziel-RR = 5%
    apply_artefact_correction::Bool = false,  # Optional: `true` aktiviert Theiler-Ausschluss + Seed-Ridge-Filter
    compute_vertical::Bool = false,           # Optional: `true` misst zusätzlich vertikale/horizontale Linien (LAM, TT)
    rng::AbstractRNG = Random.default_rng()   # Optional: deterministischer RNG (z.B. MersenneTwister(42)) für Benchmarks
) where {T<:AbstractFloat}

    # --- PHASE 1: Basisgrößen einmalig definieren ---
    N = length(x) # Länge der Zeitreihe (Anzahl der Phasenraum-Zustände)

    # Schwellenwert quadrieren, damit der gesamte Code ohne teure sqrt() bei Distanzprüfungen auskommt:
    if epsilon_quantile
        target_rr = 0.05
        # T(...) garantiert Typstabilität (Float32 bleibt Float32, Float64 bleibt Float64):
        ε2 = T(estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=100000))
    else
        ε2 = ε^2
    end

    # Theiler-Fenster W_theiler (typische Verweilzeit nahe LOI) direkt mit ε² schätzen (nur 5 kurze Walks):
    W_theiler = estimate_W(rng, x, ε2)
    # Sojourn-Sprungweite für den Periodizitätscheck (mind. 3 Pixel, um Banddicken sauber zu überspringen):
    W_soujorn = max(3, W_theiler)

    # Parameter für den deterministischen O(1)-Periodizitätscheck:
    check_length = clamp(N ÷ 20, 15, 100) # Mindestlänge einer langen Diagonale (5% von N, geklemmt auf 15..100)
    max_misses = 3                        # Max. 3 weiße Pixel am Stück (toleriert leichtes Rauschen in der Heuristik)
    period_equidistance_error = 2         # Erlaubte Diskretisierungsabweichung ±2 Pixel zwischen Periodenabständen
    max_fails = 45                        # Fester Fast-Abort-Deckel (macht 2000-Sample-RR-Schätzung VOR dem Check überflüssig!)

    # --- PHASE 2 & 3: Periodizitätscheck -> falls periodisch, sofort wurzelfreies rand_sample ---
    is_periodic = check_periodicity_block(
        x, N, check_length, max_misses, period_equidistance_error, W_soujorn, max_fails, ε2
    )
    if is_periodic
        # Periodische Systeme sparen die komplette 2000-Proben-RR-Sonde und springen direkt ins Folding!
        return rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_artefact_correction, compute_vertical)
    end

    # --- PHASE 4: 4-Zonen-RR- & χ²-Drift-Prüfung (läuft NUR für nicht-periodische Systeme!) ---
    # Wenn vertikale Maße aktiv sind, dürfen wir in der Sonde/Aktivierung NICHT mit `is_ridge` filtern,
    # weil rein vertikale (laminare) Blöcke sonst durch den Diagonal-Ridge-Test weggefiltert würden:
    filter_ridge_on_probe = apply_artefact_correction && !compute_vertical

    rr_probe, is_pure_drift = estimate_RR_and_drift_svec(
        rng, x, ε2, W_theiler, apply_artefact_correction, filter_ridge_on_probe
    )
    # Bei Quantil-ε ohne Artefaktkorrektur ist die wahre globale RR exakt 0.05 (genauer als 2000er-Sonde):
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? 0.05 : rr_probe

    # --- PHASE 5 & 6: Routing zwischen 1D-Diagonal-SMI (Drift) und 2D-Kachel-SMI (Rest + Fallback) ---
    if is_pure_drift
        # Statistisch bestätigter, zeitlich stationärer Drift -> 1D-Diagonalstreifen schmiegen sich eng ans Band!
        return smi_1D_lfb_svec(rng, x, ε2, M, estimated_RR, s, W_theiler, apply_artefact_correction, compute_vertical)
    else
        # Regimewechsel, A-B-A-Rückkehr, Geysir-Bursts, weiße Bänder & homogenes Chaos/Rauschen
        # (schaltet bei >75% aktiver Kachelfläche automatisch intern auf rand_sample_lfb_svec um!)
        return smi_2D_lfb_svec(rng, x, ε2, M, estimated_RR, G, W_theiler, apply_artefact_correction, compute_vertical)
    end
end


# ==============================================================================
# BLOCK 1: BASIS-HILFSFUNKTIONEN FÜR PHASE 1 (Distanz, Quantil-ε², Theiler-W)
# ==============================================================================

"""
    sq_dist_svec(x, i, j)

Quadrierte euklidische Distanz ||x[i] - x[j]||₂² zwischen den Zuständen zu Zeitpunkten i und j.
"""
@inline function sq_dist_svec(x::AbstractVector{<:SVector}, i::Int, j::Int)
    # x[i] liest alle `dim` Koordinaten von Zeitpunkt i am Stück aus dem L1-Cache in SIMD-Register.
    # Julia rollt `sum(abs2, p_i - p_j)` zur Compile-Zeit komplett ohne Schleife aus (0 Overhead).
    @inbounds p_i = x[i]
    @inbounds p_j = x[j]
    return sum(abs2, p_i - p_j)
end

"""
    estimate_epsilon_sq_by_rr(rng, x, target_rr; samples=100000)

Bestimmt ε² so, dass die globale Rekurrenzrate im oberen Dreieck `target_rr` (z.B. 5%) beträgt.
Nutzt wurzelfreies Branchless Triangle-Folding und in-place Quickselect (`quantile!`) in O(samples).
"""
function estimate_epsilon_sq_by_rr(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector{D, T}}, # Extrahiert Dimension D und Zahlentyp T (Float32/Float64) im Funktionskopf
    target_rr::Float64;                 # Wahrscheinlichkeit ∈ (0, 1) -> immer Float64
    samples::Int = 100000
) where {D, T<:AbstractFloat}
    N = length(x)
    L_tri = N - 1                       # Globales Quantil über alle Paare mit i - j >= 1 (ohne LOI)
    total_pairs = (N * L_tri) >> 1      # Exakte Paar-Anzahl N*(N-1)/2 per schnellem Bitshift
    actual_samples = min(samples, total_pairs)

    # Allokiert exakt im Zahlentyp T der Zeitreihe (spart 50% RAM bei Float32):
    D2_samples = Vector{T}(undef, actual_samples)

    @inbounds for k in 1:actual_samples
        # Branchless Triangle-Folding für min_dist = 1 (0% Rejection, 100% Gleichverteilung):
        a = rand(rng, 1:L_tri)
        b = rand(rng, 1:(L_tri + 1))
        is_upper = a < b
        j = ifelse(is_upper, a, L_tri + 1 - a)
        i = ifelse(is_upper, b, L_tri + 2 - b)
        D2_samples[k] = sq_dist_svec(x, i, j)
    end

    # `quantile!` findet das Quantil in-place in O(actual_samples) statt O(n log n) für volle Sortierung:
    return quantile!(D2_samples, target_rr)
end

"""
    sample_sojourn_time(rng, x, ε2, N) & estimate_W(rng, x, ε2)

Schätzt die charakteristische Verweilzeit (Theiler-Fenster W_theiler) als Median aus 5 zufälligen
Rückwärts-Läufen weg von der Hauptdiagonale (LOI).
"""
@inline function sample_sojourn_time(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    N::Int
) where {T<:AbstractFloat}
    idx = rand(rng, 2:N) # Zufälliger Startpunkt auf der Hauptdiagonale (LOI)
    misses = 0
    j = idx - 1          # Wir wandern zeitlich rückwärts von idx weg (1 statt 3 Laufvariablen)
    last_black_W = 0
    max_misses = 3       # Toleriert kurze Rausch-Lücken im ε-Schlauch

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

@inline function estimate_W(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T
) where {T<:AbstractFloat}
    N = length(x)
    if N < 2
        return 0
    end
    # 5 unabhängige Stichproben auf einem stack-allokierten SVector (0 Heap-Allokation!) -> Median glättet Ausreißer:
    w1 = sample_sojourn_time(rng, x, ε2, N)
    w2 = sample_sojourn_time(rng, x, ε2, N)
    w3 = sample_sojourn_time(rng, x, ε2, N)
    w4 = sample_sojourn_time(rng, x, ε2, N)
    w5 = sample_sojourn_time(rng, x, ε2, N)
    return round(Int, median(SVector(w1, w2, w3, w4, w5)))
end


# ==============================================================================
# BLOCK 2: PHASE 2 — PERIODIZITÄTSCHECK (check_periodicity_block)
# ==============================================================================
"""
    check_periodicity_block(x, N, check_length, max_misses, period_equidistance_error,
                            W_soujorn, max_fails, ε2; max_steps=2500) -> Bool

Prüft in strikt O(1) Rechenzeit entlang der Zeile `i = N - check_length` links der LOI,
ob mindestens 3 lange diagonale Linien (>= `check_length`) in äquidistantem Abstand vorliegen.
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
    max_steps::Int = 2500 # Harter O(1)-Deckel: verhindert O(N)-Durchlauf bei komplett weißer Endzeile (Drift/Regime)
) where {T<:AbstractFloat}
    long_lines = 0
    d1 = d2 = d3 = d4 = d5 = -1 # Gefundene Diagonal-IDs d = i - current (bis zu 5 für 2 Störlinien-Puffer)
    d12 = d23 = d34 = d45 = d13 = d24 = d14 = d15 = d25 = d35 = 0

    i = N - check_length                  # Oberste Zeile, die noch `check_length` Schritte nach oben zulässt
    current = i - W_soujorn               # Start links der LOI (mit Abstand W_soujorn >= 3)
    min_col = max(1, current - max_steps) # Maximal 2500 Spalten scannen (deckt Perioden bis T ≈ 800 sicher ab)
    failed_attempts = 0

    @inbounds while current >= min_col
        if failed_attempts >= max_fails
            return false # Schneller Abbruch bei Rauschen / Chaos nach 45 kurzen/abgebrochenen Linien
        end

        if sq_dist_svec(x, i, current) <= ε2
            # Schwarzer Punkt auf Zeile i gefunden -> verfolge Diagonale `check_length` Schritte nach rechts oben:
            is_long_line = true
            misses = 0
            for offset in 1:check_length
                if sq_dist_svec(x, i + offset, current + offset) > ε2
                    misses += 1
                    if misses >= max_misses
                        is_long_line = false
                        failed_attempts += 1 # Zählt jeden Fehlschlag (wichtig für schnellen Abbruch auf Rauschen!)
                        break
                    end
                else
                    misses = 0
                end
            end

            if is_long_line
                d = i - current # Diagonal-ID (= Zeitabstand zur LOI)
                # Sprung `current -= W_soujorn` verlässt die physische Banddicke in O(1) ohne weitere sq_dist-Aufrufe!
                if long_lines == 0
                    long_lines += 1; d1 = d; current -= W_soujorn
                elseif long_lines == 1
                    long_lines += 1; d2 = d; current -= W_soujorn
                elseif long_lines == 2
                    long_lines += 1; d3 = d; current -= W_soujorn
                    d12 = d1 - d2; d23 = d2 - d3
                    # Äquidistanz-Prüfung: |T1 - T2| <= ±2 Pixel => periodisch!
                    if abs(d12 - d23) <= period_equidistance_error
                        return true
                    end
                elseif long_lines == 3
                    long_lines += 1; d4 = d; current -= W_soujorn
                    d34 = d3 - d4; d24 = d2 - d4; d13 = d1 - d3
                    # Puffer für max. 1 Stör-Diagonale unter den ersten 4 gefundenen langen Linien:
                    if (abs(d12 - d24) <= period_equidistance_error) ||
                       (abs(d13 - d34) <= period_equidistance_error) ||
                       (abs(d23 - d34) <= period_equidistance_error)
                        return true
                    end
                elseif long_lines == 4
                    long_lines += 1; d5 = d; current -= W_soujorn
                    d15 = d1 - d5; d25 = d2 - d5; d35 = d3 - d5; d45 = d4 - d5
                    # Puffer für max. 2 Stör-Diagonalen unter den ersten 5 gefundenen langen Linien:
                    if (abs(d12 - d25) <= period_equidistance_error) ||
                       (abs(d13 - d35) <= period_equidistance_error) ||
                       (abs(d14 - d45) <= period_equidistance_error) ||
                       (abs(d23 - d35) <= period_equidistance_error) ||
                       (abs(d24 - d45) <= period_equidistance_error) ||
                       (abs(d34 - d45) <= period_equidistance_error)
                        return true
                    else
                        return false # 5 lange Diagonalen ohne gemeinsame Periode -> nicht periodisch
                    end
                end
            else
                current -= 1
            end
        else
            current -= 1
        end
    end
    return false
end


# ==============================================================================
# BLOCK 3: PHASE 3 — UNIFORM-SAMPLER (rand_sample_lfb_svec) & KERN-HELFER
# Die drei Kern-Helfer (is_ridge, sample_vertical_at_seed!, calc_rel_change)
# werden von rand_sample, smi_1D und smi_2D gleichermaßen genutzt!
# ==============================================================================

"""
    is_ridge(x, i, j, d2, N) -> Bool

Optionaler Seed-Skelettierungsfilter (Pflicht nur bei `apply_artefact_correction = true`).
Prüft, ob (i, j) lokales Distanzminimum in Spalte j ist (entfernt verdickte tangentiale Schatten-Diagonalen).
"""
@inline function is_ridge(
    x::AbstractVector{<:SVector},
    i::Int,
    j::Int,
    d2::T,
    N::Int
) where {T<:AbstractFloat}
    # Asymmetrie (`<` unterhalb, `<=` oberhalb) bricht exakte Gleichstände eindeutig (genau 1 Gewinner).
    # Short-Circuit `&&`: schlägt der erste Nachbar fehl, wird der zweite gar nicht mehr berechnet!
    (i - 1 > j) && (sq_dist_svec(x, i - 1, j) < d2) && return false
    (i + 1 <= N) && (sq_dist_svec(x, i + 1, j) <= d2) && return false
    return true
end

"""
    sample_vertical_at_seed!(V_local, x, i_start, j_start, ε2, N, min_dist)

Optionales Vertikal-Caching (nur bei `compute_vertical = true`).
Misst vom selben schwarzen Seed sowohl die vertikale als auch die horizontale Linienlänge im oberen Dreieck.
Weil horizontale Linien oben exakt das Spiegelbild vertikaler Linien unten sind, ergibt die Summe beider
die exakte, unverzerrte vertikale Linienverteilung der vollen symmetrischen N×N Matrix!
"""
@inline function sample_vertical_at_seed!(
    V_local::Vector{Float64},
    x::AbstractVector{<:SVector},
    i_start::Int,
    j_start::Int,
    ε2::T,
    N::Int,
    min_dist::Int
) where {T<:AbstractFloat}
    # 1. Vertikale Linie im oberen Dreieck (Spalte j_start fest, Zeile i läuft mit i >= j_start + min_dist)
    cnt_v = 1
    @inbounds for i_up in (i_start + 1):N
        if sq_dist_svec(x, i_up, j_start) <= ε2; cnt_v += 1; else; break; end
    end
    i_min = j_start + min_dist
    @inbounds for i_dn in (i_start - 1):-1:i_min
        if sq_dist_svec(x, i_dn, j_start) <= ε2; cnt_v += 1; else; break; end
    end
    @inbounds V_local[cnt_v] += 1.0 / cnt_v

    # 2. Horizontale Linie im oberen Dreieck (Zeile i_start fest, Spalte j läuft mit j <= i_start - min_dist)
    cnt_h = 1
    @inbounds for j_lt in (j_start - 1):-1:1
        if sq_dist_svec(x, i_start, j_lt) <= ε2; cnt_h += 1; else; break; end
    end
    j_max = i_start - min_dist
    @inbounds for j_rt in (j_start + 1):j_max
        if sq_dist_svec(x, i_start, j_rt) <= ε2; cnt_h += 1; else; break; end
    end
    @inbounds V_local[cnt_h] += 1.0 / cnt_h
    return nothing
end

"""
    calc_rel_change(window) -> Float64

Allokationsfreier 1-Pass-Konvergenzindikator `(max - min) / mean` über den Konvergenz-Ringpuffer.
"""
@inline function calc_rel_change(window)
    @inbounds mn = mx = sum_val = window[1]
    @inbounds for i in 2:length(window)
        val = window[i]
        if val < mn; mn = val; end
        if val > mx; mx = val; end
        sum_val += val
    end
    avg = sum_val / length(window)
    # Schutz vor 0/0 = NaN, falls bisher keine Linie der Länge >= 2 gefunden wurde:
    return avg == 0.0 ? 1.0 : (mx - mn) / avg
end

"""
    rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_correction, compute_vertical=false)

Uniformer Basis-Sampler via Branchless Triangle-Folding (0% Rejection, 0 Wurzeln, 100% Gleichverteilung).
Wird direkt genutzt für periodische Systeme sowie als automatischer Fallback für homogene RPs (>75% aktiv).
"""
function rand_sample_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    W_theiler::Int,
    apply_correction::Bool,
    compute_vertical::Bool = false
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    # V_local wird nur bei compute_vertical=true allokiert (sonst leerer 0-Byte-Vektor):
    V_local = compute_vertical ? zeros(Float64, N) : Float64[]

    # Minimaler Diagonal-Abstand d = i - j (ohne oberes clamp, damit W_theiler >= N-1 sauber abgefangen wird):
    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1
        return compute_vertical ? (L_local, V_local, 0) : (L_local, 0)
    end

    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    max_searches = max(M * 200, total_effective_pairs << 1) # Notausstieg bei nahezu leerem RP

    # Allokationsfreie Konvergenz-Steuerung über feste Ringpuffer der Länge W_conv = 5:
    K = 50; W_conv = 5; tol = 1e-3; min_samples = 500
    next_conv_check = min_samples # Ersetzt teure Modulo-Division `count % K` durch 1-Zyklus-Vergleich!
    det_ring = zeros(Float64, W_conv)
    l_ring   = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0
    sum_n2_L = 0.0; sum_L2 = 0.0
    count = 0; countAll = 0

    while count < M
        if countAll > max_searches; break; end
        countAll += 1

        # 1. Branchless Triangle-Folding auf dem Rechteck L_tri × (L_tri + 1):
        # Zwei deckungsgleiche Dreiecke bilden exakt dieses Rechteck -> 0% Ausschuss, 0 Wurzeln!
        a = rand(rng, 1:L_tri)
        b = rand(rng, 1:(L_tri + 1))
        is_upper = a < b
        # `ifelse` kompiliert zu `cmov` (1 Taktzyklus) statt Branch-Misprediction beim 50/50-Münzwurf:
        j_start = ifelse(is_upper, a, L_tri + 1 - a)
        i_start = ifelse(is_upper, b - 1 + min_dist, L_tri + 1 - b + min_dist)

        d2 = sq_dist_svec(x, i_start, j_start)
        if d2 > ε2; continue; end # Weißer Pixel -> nächster Versuch

        # 2. Vertikale Strukturen IMMER auf dem rohen RP (VOR is_ridge!) messen
        if compute_vertical
            sample_vertical_at_seed!(V_local, x, i_start, j_start, ε2, N, min_dist)
        end

        # 3. Optionaler Seed-Ridge-Filter gegen dicke diagonale Bänder
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N)
            continue
        end

        # 4. Bidirektionales Line-Following (vorwärts bis N, rückwärts bis 1):
        # Da i_start > j_start gilt, erreicht i_start den Rand N garantiert zuerst -> kein min() nötig!
        cnt = 1
        @inbounds for k_offset in 1:(N - i_start)
            if sq_dist_svec(x, i_start + k_offset, j_start + k_offset) <= ε2; cnt += 1; else; break; end
        end
        @inbounds for k_offset in 1:(j_start - 1)
            if sq_dist_svec(x, i_start - k_offset, j_start - k_offset) <= ε2; cnt += 1; else; break; end
        end

        # 5. Unverzerrte 1/cnt-Gewichtung (algebraisch gekürzt: cnt * (1/cnt) = 1.0 spart Multiplikationen!)
        weight = 1.0 / cnt
        @inbounds L_local[cnt] += weight
        count += 1

        is_long = cnt >= 2
        sum_n2_L += ifelse(is_long, 1.0, 0.0)
        sum_L2   += ifelse(is_long, weight, 0.0)

        # 6. Konvergenzprüfung alle K Linien ab min_samples:
        if count == next_conv_check
            next_conv_check += K
            @inbounds det_ring[ring_idx] = sum_n2_L / count
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0 # Verhindert 0/0 = NaN!
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    return compute_vertical ? (L_local, V_local, countAll) : (L_local, countAll)
end

# ==============================================================================
# BLOCK 4: PHASE 4 — 4-ZONEN-RR- & χ²-DRIFT-PRÜFUNG (0 zusätzliche sq_dist!)
# Läuft in hybrid_auto NUR noch für nicht-periodische Systeme.
# ==============================================================================

"""
    classify_rp_drift(n0, h0, n1, h1, n2, h2, n3, h3) -> Bool

Entscheidet rein statistisch auf den 4 Zonen-Zählern (Versuche `n`, Treffer `h`), ob ein
reiner, zeitlich stationärer Drift vorliegt:
- Zone 0 (`Far`)       : d_shift >= 0.30 * L_tri  (49% der Fläche, fern der LOI)
- Zone 1 (`Near-Early`): d_shift <  0.30 * L_tri, 1. Drittel jeder Diagonale (17%)
- Zone 2 (`Near-Mid`)  : d_shift <  0.30 * L_tri, 2. Drittel jeder Diagonale (17%)
- Zone 3 (`Near-Late`) : d_shift <  0.30 * L_tri, 3. Drittel jeder Diagonale (17%)

Rückgabe:
- `true`  => Statistisch gesicherter reiner Drift -> `smi_1D_lfb_svec`
- `false` => Regimewechsel, Bursts, A-B-A, weiße Bänder oder homogenes RP -> `smi_2D_lfb_svec`
"""
@inline function classify_rp_drift(
    n0::Int, h0::Int,
    n1::Int, h1::Int,
    n2::Int, h2::Int,
    n3::Int, h3::Int
)::Bool
    n_near = n1 + n2 + n3
    h_near = h1 + h2 + h3
    n_tot  = n0 + n_near
    h_tot  = h0 + h_near

    # Sicherheits-Guard gegen Division durch 0 (leeres RP, komplett schwarzes RP oder winziges N):
    if h_tot == 0 || h_tot == n_tot || n0 == 0 || n1 == 0 || n2 == 0 || n3 == 0
        return false
    end

    p_far  = h0 / n0         # Empirische Rekurrenzrate fern der LOI
    p_near = h_near / n_near # Empirische Rekurrenzrate im Nahband (d < 30% L_tri)

    # 1. Effektstärke-Prüfung:
    # 1D-Diagonalstreifen lohnen sich nur, wenn der Fernbereich wirklich stark ausgedünnt ist (< 35% des Nahbands).
    if p_far >= 0.35 * p_near
        return false
    end

    # 2. Signifikanztest Far < Near (2×2 Pearson-χ²-Test, df = 1, α = 0.01 -> kritischer Wert 6.635):
    # Algebraisch gekürzte, numerisch exakte z²-Form (verhindert Falsch-Drift bei dünnem homogenem Chaos):
    p_tot = h_tot / n_tot
    chi2_far_near = (Float64(n0) * Float64(n_near) * (p_far - p_near)^2) /
                    (Float64(n_tot) * p_tot * (1.0 - p_tot))
    if chi2_far_near < 6.635
        return false
    end

    # 3. Stationaritätstest entlang der LOI (2×3 Pearson-χ²-Test, df = 2, α = 0.05 -> -2*ln(0.05) ≈ 5.991):
    # Dank diagonal-proportionaler Drittelung gilt für JEDES reine Drift-Profil p(i,j) = f(i-j) exakt p1 == p2 == p3!
    # Bei Regimewechseln (z.B. 0..30%) oder zwei getrennten Regimen (0..25% & 75..100%) wird chi2_near >> 5.991 -> smi_2D!
    # Sonderfall h_near == n_near (100% schwarzes Nahband): alle drei Zonen haben p=1.0 -> perfekt stationär (kein Test nötig).
    if h_near > 0 && h_near < n_near
        inv_var_unit = 1.0 / (p_near * (1.0 - p_near))
        chi2_near = (
            (h1 - n1 * p_near)^2 / n1 +
            (h2 - n2 * p_near)^2 / n2 +
            (h3 - n3 * p_near)^2 / n3
        ) * inv_var_unit
        if chi2_near >= 5.991
            return false # Zeitlich inhomogen entlang der LOI -> 2D-Kacheln!
        end
    end

    return true # Statistisch gesicherter, zeitlich stationärer Drift -> 1D-Diagonalstreifen!
end

"""
    estimate_RR_and_drift_svec(rng, x, ε2, W_theiler=0, apply_theiler=false, filter_ridge=false)

0-Kosten-Sonde: Schätzt in einem einzigen Pass (<= 2000 Proben, 0 Heap-Allokationen) sowohl
die effektive Rekurrenzrate `estimated_RR` als auch die boolesche Routing-Entscheidung `is_pure_drift`.
"""
@inline function estimate_RR_and_drift_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    W_theiler::Int = 0,
    apply_theiler::Bool = false,
    filter_ridge::Bool = false
) where {T<:AbstractFloat}
    N = length(x)
    min_dist = apply_theiler ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1
        return 0.0, false
    end

    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    samples = min(2000, max(1, round(Int, 0.1 * total_effective_pairs)))

    # Ganzzahlige Grenze zwischen Nahband (51% Fläche) und Fernbereich (49% Fläche):
    d_thresh = round(Int, 0.30 * L_tri)

    # 8 reine CPU-Skalarregister (0 Arrays, 0 RAM-Schreibzugriffe in der Schleife!):
    n0 = 0; n1 = 0; n2 = 0; n3 = 0
    h0 = 0; h1 = 0; h2 = 0; h3 = 0

    @inbounds for _ in 1:samples
        # 1. Branchless Triangle-Folding direkt in verschobenen Koordinaten 1 <= v <= u <= L_tri:
        a = rand(rng, 1:L_tri)
        b = rand(rng, 1:(L_tri + 1))
        is_upper = a < b
        v = ifelse(is_upper, a, L_tri + 1 - a)
        u = ifelse(is_upper, b - 1, L_tri + 1 - b)

        j_start = v
        i_start = u + min_dist

        # 2. Einzige Distanzberechnung pro Probe:
        d2 = sq_dist_svec(x, i_start, j_start)
        is_hit = (d2 <= ε2) && (!filter_ridge || is_ridge(x, i_start, j_start, d2, N))
        hit_int = Int(is_hit) # Branchless: true -> 1, false -> 0

        # 3. 0-Kosten-Zonen-Zuordnung (reine Ganzzahl-Arithmetik, 0 Divisionen, 0 Floats):
        d_shift = u - v # Verschobener Diagonal-Abstand ∈ [0, L_tri - 1]
        if d_shift >= d_thresh
            n0 += 1; h0 += hit_int
        else
            # Diagonal-proportionale Drittelung auf Diagonale d_shift (Länge len_d = L_tri - d_shift):
            # v läuft auf dieser Diagonale von 1..len_d => 3*(v - 1) teilt exakt an len_d und 2*len_d!
            len_d = L_tri - d_shift
            pos3  = 3 * (v - 1)
            if pos3 < len_d
                n1 += 1; h1 += hit_int
            elseif pos3 < (len_d << 1) # `<< 1` entspricht `* 2`
                n2 += 1; h2 += hit_int
            else
                n3 += 1; h3 += hit_int
            end
        end
    end

    estimated_RR  = (h0 + h1 + h2 + h3) / samples
    is_pure_drift = classify_rp_drift(n0, h0, n1, h1, n2, h2, n3, h3)

    return estimated_RR, is_pure_drift
end


# ==============================================================================
# BLOCK 5: PHASE 5 — 1D-DIAGONAL-SMI (activate_boxes_1D + smi_1D_lfb_svec)
# Optimal für reinen, zeitlich stationären Drift (besonders schmale Drift-Bänder!)
# ==============================================================================

"""
    activate_boxes_1D(rng, x, ε2, target_boxes, total_pairs, estimated_tries_per_box,
                      W_theiler, apply_correction, filter_ridge_on_activate)

Teilt das gültige obere Dreieck (nach Theiler-Offset) Diagonale für Diagonale in `num_boxes`
gleich große 1D-Streifen (Standard: 64) und markiert alle Streifen mit mindestens einem Treffer als aktiv.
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
    filter_ridge_on_activate::Bool
) where {T<:AbstractFloat}
    N = length(x)

    # Anzahl der Pixel in den ersten W_theiler Nebendiagonalen (werden als 1D-Offset direkt übersprungen):
    offset = 0
    if apply_correction
        if W_theiler >= N - 1
            return Int[], 0, total_pairs, 1, 0 # Gesamtes RP liegt im Theiler-Fenster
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

    # Konstanten für die inverse Gauß-Abbildung (1D-Index idx -> Diagonale d):
    # P(d) = d*N - d*(d+1)/2 >= idx  <=>  d^2 - (2N-1)*d + 2*idx <= 0
    # Hinweis: In IEEE-754 Float64 exakt für alle N <= 4.7 * 10^7 (da (2N-1)^2 < 2^53).
    N2_1_int = 2 * N - 1
    N2_1_sq  = Float64(N2_1_int)^2

    @inbounds for current_box in 1:num_boxes
        l_b = offset + (current_box - 1) * box_length_dyn + 1
        u_b = current_box == num_boxes ? total_pairs : offset + current_box * box_length_dyn

        for _ in 1:estimated_tries_per_box
            idx = rand(rng, l_b:u_b)

            # Paritäts-exakte Berechnung von d ohne ceil():
            # Weil 2N - 1 immer ungerade ist, liefert (N2_1_int - trunc(sqrt(val)) + 1) >> 1 immer das exakte d!
            val = N2_1_sq - 8.0 * Float64(idx)
            S_int = trunc(Int, sqrt(val))
            d = (N2_1_int - S_int + 1) >> 1
            d_minus = d - 1
            j_start = idx - (d_minus * N - ((d_minus * d) >> 1))
            i_start = j_start + d

            d2 = sq_dist_svec(x, i_start, j_start)
            if d2 > ε2 || (filter_ridge_on_activate && !is_ridge(x, i_start, j_start, d2, N))
                continue
            end

            active_box_count += 1
            active_boxs[active_box_count] = current_box
            break # Streifen enthält Rekurrenzpunkte -> aktivieren und weiter zum nächsten Streifen
        end
    end

    return active_boxs, active_box_count, offset, box_length_dyn, num_boxes
end

"""
    smi_1D_lfb_svec(rng, x, ε2, M, estimated_RR, s, W_theiler, apply_correction, compute_vertical=false)

1D-Diagonal-SMI Hauptsampler mit skaleninvarianten B = 64 Streifen (konstant ~3.9% Overhead),
K_max = 500 (kein RR-Bias bei dünnem RR = 0.005!) und adaptivem >75%-Fallback auf Triangle-Folding.
"""
function smi_1D_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    estimated_RR::Float64,        # Immer Float64 (Wahrscheinlichkeit), unabhängig von T
    s::Union{Float64, Nothing},
    W_theiler::Int,
    apply_correction::Bool,
    compute_vertical::Bool = false
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    V_local = compute_vertical ? zeros(Float64, N) : Float64[]

    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    total_pairs = (N * (N - 1)) >> 1
    if total_pairs < 1 || (N - min_dist) < 1
        return compute_vertical ? (L_local, V_local, 0) : (L_local, 0)
    end
    max_searches = max(M * 200, total_pairs << 1)

    # First-Principles-Dimensionierung:
    # - B = 64 Streifen (entkoppelt von M und RR -> konstanter ~3.9% Overhead und ~5.1x Speedup auf schmalem Drift!)
    # - K aus der Geometrischen Verteilung für 91.8% Konfidenz: K = ceil(-2.5 / log1p(-rr)), gedeckelt erst bei 500
    #   (verhindert Unter-Aktivierung und RR-Bias bei sehr dünnen RPs mit RR = 0.005!)
    rr_clamped = clamp(estimated_RR, 0.005, 0.90)
    target_boxes = (s !== nothing) ? Float64(M) * s : 64.0
    estimated_tries_per_box = clamp(ceil(Int, -2.5 / log1p(-rr_clamped)), 8, 500)

    # Bei aktivem Vertikal-Caching darf die Box-Aktivierung nicht über is_ridge filtern:
    filter_ridge_on_activate = apply_correction && !compute_vertical

    # 1. Externe Box-Aktivierung
    active_boxs, active_box_count, offset, box_length_dyn, num_boxes = activate_boxes_1D(
        rng, x, ε2, target_boxes, total_pairs, estimated_tries_per_box,
        W_theiler, apply_correction, filter_ridge_on_activate
    )
    if active_box_count == 0
        return compute_vertical ? (L_local, V_local, 0) : (L_local, 0)
    end

    # Adaptiver Sicherheits-Fallback:
    # Sind >75% der Boxen aktiv (RP doch weitgehend homogen), ist wurzelfreies Triangle-Folding schneller!
    if s === nothing && active_box_count > 0.75 * num_boxes
        return rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_correction, compute_vertical)
    end

    K = 50; W_conv = 5; tol = 1e-3; min_samples = 500; next_conv_check = min_samples
    det_ring = zeros(Float64, W_conv); l_ring = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0; sum_n2_L = 0.0; sum_L2 = 0.0; count = 0; countAll = 0

    N2_1_int = 2 * N - 1
    N2_1_sq  = Float64(N2_1_int)^2

    while count < M
        if countAll > max_searches; break; end

        # Zufällige aktive Box wählen (alle Boxen sind gleich groß -> 0% Flächenbias!)
        @inbounds current_box = active_boxs[rand(rng, 1:active_box_count)]
        countAll += 1

        # On-the-fly Grenzen in CPU-Registern berechnen (0 Array-Lookups):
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

        # Vertikale/horizontale Strukturen IMMER auf rohem RP (VOR is_ridge!) messen
        if compute_vertical
            sample_vertical_at_seed!(V_local, x, i_start, j_start, ε2, N, min_dist)
        end

        # Diagonale Strukturen (optional mit Seed-Ridge-Filter)
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N)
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
            next_conv_check += K
            @inbounds det_ring[ring_idx] = sum_n2_L / count
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    # Exakte Hochskalierung von countAll für die globale RR-Schätzung (Int128 verhindert Überlauf):
    countAll_correct_scaled = Int(div(Int128(countAll) * num_boxes, active_box_count))
    return compute_vertical ? (L_local, V_local, countAll_correct_scaled) : (L_local, countAll_correct_scaled)
end


# ==============================================================================
# BLOCK 6: PHASE 6 — 2D-KACHEL-SMI (activate_tiles_2D + smi_2D_lfb_svec)
# Komplett wurzelfrei (0 sqrt()!), exakt flächengewichtet (cum_area),
# optimal für Regimewechsel, Intermittenz/Geysir-Bursts, A-B-A, weiße Bänder
# + automatischer >75%-Fallback auf rand_sample_lfb_svec für homogenes Chaos/Rauschen!
# ==============================================================================

"""
    activate_tiles_2D(rng, x, ε2, G, estimated_tries_per_tile, min_dist, filter_ridge_on_activate)

Zerlegt das verschobene gültige Dreieck `1 <= v <= u <= L_tri` in ein `G × G`-Schachbrett
(max. `G*(G+1)/2` Kacheln; für `G=12` -> 78 Kacheln) aus nur zwei reinen Grundformen:
- Diagonal-Kacheln (`gr == gc`): reine Dreiecke (Branchless Folding)
- Innen-Kacheln    (`gr >  gc`): reine Rechtecke (2 Integer-RNGs, 0 Arithmetik)

Gibt die aktiven Kachelgrenzen samt kumuliertem Flächen-Maßband `cum_area` zurück.
"""
function activate_tiles_2D(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    G::Int,
    estimated_tries_per_tile::Int,
    min_dist::Int,
    filter_ridge_on_activate::Bool
) where {T<:AbstractFloat}
    N = length(x)
    L_tri = N - min_dist
    if L_tri < 1
        return Int[], Int[], Int[], Int[], Int[], 0, 0
    end

    # KOORDINATEN-SHIFT: u = i - min_dist, v = j  ==>  gültiger Bereich ist exakt 1 <= v <= u <= L_tri!
    # Dadurch liegen Theiler-Grenzen immer exakt auf der Kachel-Diagonale u == v (0 abgeschnittene Trapeze).
    G_eff = min(G, L_tri)
    max_tiles = (G_eff * (G_eff + 1)) >> 1

    # Gitter-Trennlinien ganzzahlig ohne Lücken/Überlappungen auf [1..L_tri] berechnen:
    edges = Vector{Int}(undef, G_eff + 1)
    @inbounds for k in 0:G_eff
        edges[k + 1] = (k * L_tri) ÷ G_eff
    end

    # Flache Struct-of-Arrays (für G=12 nur 78*8 = 624 Bytes je Array -> komplett im L1-Cache!):
    cum_area = Vector{Int}(undef, max_tiles) # Kumuliertes Flächen-Maßband für exakt flächengewichtete Ziehung
    u_lo_arr = Vector{Int}(undef, max_tiles)
    u_hi_arr = Vector{Int}(undef, max_tiles)
    v_lo_arr = Vector{Int}(undef, max_tiles)
    v_hi_arr = Vector{Int}(undef, max_tiles)

    active_count = 0
    running_area = 0

    @inbounds for gr in 1:G_eff
        u_lo = edges[gr] + 1
        u_hi = edges[gr + 1]
        sr = u_hi - u_lo + 1 # Zeilenhöhe dieser Kachelreihe

        for gc in 1:gr # Nur oberes Dreieck: Spaltenblock gc <= Zeilenblock gr
            v_lo = edges[gc] + 1
            v_hi = edges[gc + 1]
            sc = v_hi - v_lo + 1 # Spaltenbreite dieser Kachel
            is_diag = (gr == gc) # `true` => Dreieck (u >= v); `false` => reines Rechteck

            found = false
            for _ in 1:estimated_tries_per_tile
                if is_diag
                    # Dreiecks-Kachel: lokales Branchless Triangle-Folding auf sr × (sr + 1)
                    a = rand(rng, 1:sr)
                    b = rand(rng, 1:(sr + 1))
                    is_upper = a < b
                    dv = ifelse(is_upper, a - 1, sr - a)
                    du = ifelse(is_upper, b - 2, sr - b)
                    j_start = v_lo + dv
                    i_start = u_lo + du + min_dist # Rückshift ins echte RP
                else
                    # Rechteck-Kachel: direkte 2D-Koordinaten, 0 Wurzeln, 0 Bedingungen
                    j_start = rand(rng, v_lo:v_hi)
                    i_start = rand(rng, u_lo:u_hi) + min_dist
                end

                d2 = sq_dist_svec(x, i_start, j_start)
                if d2 > ε2 || (filter_ridge_on_activate && !is_ridge(x, i_start, j_start, d2, N))
                    continue
                end
                found = true
                break
            end

            if found
                # Exakte Pixelanzahl dieser Kachel (Dreieck = sr*(sr+1)/2, Rechteck = sr*sc):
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

    # `cum_area` auf exakte Länge `active_count` kürzen, damit `searchsortedfirst` nur aktive Einträge durchsucht:
    resize!(cum_area, active_count)
    return cum_area, u_lo_arr, u_hi_arr, v_lo_arr, v_hi_arr, active_count, running_area
end

"""
    smi_2D_lfb_svec(rng, x, ε2, M, estimated_RR, G, W_theiler, apply_correction, compute_vertical=false)

2D-Kachel-SMI Hauptsampler (0 Wurzeln, 0% Flächenbias, K_max=500, >75%-Fallback auf Triangle-Folding).
"""
function smi_2D_lfb_svec(
    rng::AbstractRNG,
    x::AbstractVector{<:SVector},
    ε2::T,
    M::Int,
    estimated_RR::Float64,
    G::Int,
    W_theiler::Int,
    apply_correction::Bool,
    compute_vertical::Bool = false
) where {T<:AbstractFloat}
    N = length(x)
    L_local = zeros(Float64, N)
    V_local = compute_vertical ? zeros(Float64, N) : Float64[]

    min_dist = apply_correction ? max(1, W_theiler + 1) : 1
    L_tri = N - min_dist
    if L_tri < 1
        return compute_vertical ? (L_local, V_local, 0) : (L_local, 0)
    end
    total_effective_pairs = (L_tri * (L_tri + 1)) >> 1
    max_searches = max(M * 200, total_effective_pairs << 1)

    # K_max = 500 garantiert konstante ~92% Aktivierungs-Konfidenz selbst bei dünnem RR = 0.005 (~4.8% Overhead):
    rr_clamped = clamp(estimated_RR, 0.005, 0.90)
    estimated_tries_per_tile = clamp(ceil(Int, -2.5 / log1p(-rr_clamped)), 8, 500)
    filter_ridge_on_activate = apply_correction && !compute_vertical

    # 1. Externe 2D-Kachel-Aktivierung
    cum_area, u_lo_arr, u_hi_arr, v_lo_arr, v_hi_arr, active_count, active_area = activate_tiles_2D(
        rng, x, ε2, G, estimated_tries_per_tile, min_dist, filter_ridge_on_activate
    )
    if active_count == 0
        return compute_vertical ? (L_local, V_local, 0) : (L_local, 0)
    end

    # Adaptiver Fallback: Sind >75% der Fläche aktiv (homogenes Chaos/Rauschen),
    # schalten wir direkt auf rand_sample_lfb_svec um (spart sogar searchsortedfirst!):
    if active_area > 0.75 * total_effective_pairs
        return rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_correction, compute_vertical)
    end

    K = 50; W_conv = 5; tol = 1e-3; min_samples = 500; next_conv_check = min_samples
    det_ring = zeros(Float64, W_conv); l_ring = zeros(Float64, W_conv)
    ring_idx = 1; history_count = 0; sum_n2_L = 0.0; sum_L2 = 0.0; count = 0; countAll = 0

    while count < M
        if countAll > max_searches; break; end
        countAll += 1

        # 2. ZUFALLSZUG 1 — Flächengewichtete Kachel-Wahl über das Maßband `cum_area`:
        # Wählt Kachel t mit exakter Wahrscheinlichkeit P(t) = A_t / active_area (<= 7 Vergleiche im L1-Cache).
        r_area = rand(rng, 1:active_area)
        t = searchsortedfirst(cum_area, r_area)

        @inbounds u_lo = u_lo_arr[t]
        @inbounds u_hi = u_hi_arr[t]
        @inbounds v_lo = v_lo_arr[t]
        @inbounds v_hi = v_hi_arr[t]

        # 3. ZUFALLSZUG 2 — Gleichverteilter Pixel innerhalb Kachel t (Chance 1 / A_t):
        # Produktregel: P(Pixel) = (A_t / active_area) * (1 / A_t) = 1 / active_area für JEDEN Pixel (0% Bias!).
        if u_lo == v_lo
            # Diagonal-Kachel (Dreieck): lokales Branchless Triangle-Folding
            sr = u_hi - u_lo + 1
            a = rand(rng, 1:sr)
            b = rand(rng, 1:(sr + 1))
            is_upper = a < b
            dv = ifelse(is_upper, a - 1, sr - a)
            du = ifelse(is_upper, b - 2, sr - b)
            j_start = v_lo + dv
            i_start = u_lo + du + min_dist
        else
            # Innen-Kachel (Rechteck): zwei direkte Integer-RNGs, 0 Wurzeln
            j_start = rand(rng, v_lo:v_hi)
            i_start = rand(rng, u_lo:u_hi) + min_dist
        end

        d2 = sq_dist_svec(x, i_start, j_start)
        if d2 > ε2; continue; end

        # 4. Vertikale/horizontale Strukturen IMMER auf rohem RP (VOR is_ridge!) messen
        if compute_vertical
            sample_vertical_at_seed!(V_local, x, i_start, j_start, ε2, N, min_dist)
        end

        # 5. Diagonale Strukturen (optional mit Seed-Ridge-Filter)
        if apply_correction && !is_ridge(x, i_start, j_start, d2, N)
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
            next_conv_check += K
            @inbounds det_ring[ring_idx] = sum_n2_L / count
            @inbounds l_ring[ring_idx]   = sum_L2 > 0.0 ? (sum_n2_L / sum_L2) : 0.0
            ring_idx = ifelse(ring_idx == W_conv, 1, ring_idx + 1)
            history_count += 1

            if history_count >= W_conv && calc_rel_change(det_ring) < tol && calc_rel_change(l_ring) < tol
                break
            end
        end
    end

    # Exakte Flächen-Hochskalierung für die globale RR (über Int128 gegen Überlauf):
    countAll_correct_scaled = Int(div(Int128(countAll) * total_effective_pairs, active_area))
    return compute_vertical ? (L_local, V_local, countAll_correct_scaled) : (L_local, countAll_correct_scaled)
end


# ==============================================================================
# BLOCK 7: EXAKTE O(N²)-REFERENZ (get_hist_woRP_2) & RQA-AUSWERTUNG (compute_rqa_measures)
# ==============================================================================

"""
    get_hist_woRP_2(x, ε, apply_artefact_correction=false; compute_vertical=false,
                    W_theiler=nothing, rng=default_rng())

Exakte deterministische O(N²) Referenz-Baseline (ohne `seed_only_mode`):
- Ohne Korrektur: Klassisches RP-Histogramm über alle Diagonalen d = 1..(N-1).
- Mit Korrektur : Theiler-Ausschluss + exakter algebraischer Grenzwert unseres Seed-Ridge-Samplers
                  (`L[cnt] += ridge_cnt / cnt`, 0% Bias für M -> ∞).
- `compute_vertical=true`: Berechnet zusätzlich das exakte vertikale Histogramm `V` des vollen N×N RPs.
- `W_theiler`: Optional festes Theiler-Fenster übergeben (für exakten 1:1-Vergleich mit den Samplern).
"""
function get_hist_woRP_2(
    x::AbstractVector{<:SVector},
    ε::T,
    apply_artefact_correction::Bool = false;
    compute_vertical::Bool = false,
    W_theiler::Union{Int, Nothing} = nothing,
    rng::AbstractRNG = Random.default_rng()
) where {T<:AbstractFloat}
    N = length(x)
    L = zeros(Float64, N)
    V = compute_vertical ? zeros(Float64, N) : Float64[]
    ε2 = ε^2

    W_used = if !apply_artefact_correction
        0
    elseif W_theiler !== nothing
        W_theiler
    else
        estimate_W(rng, x, ε2)
    end
    d_start = apply_artefact_correction ? max(1, W_used + 1) : 1

    # 1. Exakte diagonale Linien (oberes Dreieck: d = r - c >= d_start)
    @inbounds for d in d_start:(N - 1)
        cnt = 0
        ridge_cnt = 0
        for c in 1:(N - d)
            r = c + d
            D2 = sq_dist_svec(x, r, c)
            if D2 <= ε2
                cnt += 1
                if apply_artefact_correction && is_ridge(x, r, c, D2, N)
                    ridge_cnt += 1
                end
            elseif cnt > 0
                # Exaktes deterministisches Äquivalent zum bidirektionalen Seed-Ridge-Sampling:
                # Σ_(r Ridge-Punkte auf dem Segment) (1 / cnt) == ridge_cnt / cnt!
                L[cnt] += apply_artefact_correction ? (ridge_cnt / cnt) : 1.0
                cnt = 0
                ridge_cnt = 0
            end
        end
        if cnt > 0
            L[cnt] += apply_artefact_correction ? (ridge_cnt / cnt) : 1.0
        end
    end

    # 2. Exakte vertikale Linien im gesamten symmetrischen N×N RP (IMMER ohne is_ridge!)
    if compute_vertical
        @inbounds for j in 1:N
            cnt = 0
            for i in 1:N
                if abs(i - j) >= d_start && sq_dist_svec(x, i, j) <= ε2
                    cnt += 1
                elseif cnt > 0
                    V[cnt] += 1.0
                    cnt = 0
                end
            end
            if cnt > 0
                V[cnt] += 1.0
            end
        end
    end

    return compute_vertical ? (L, V) : L
end

"""
    compute_rqa_measures(L_hist, count_denom; V_hist=nothing, compute_extended=false, l_min=2, v_min=2)

Allokationsfreie O(N)-Berechnung aller RQA-Maße (Marwan et al., 2007):
- Pflicht-Kern (`compute_extended=false`, `V_hist=nothing`): `(RR, DET, L, ENTR)`
- Optional vertikal (`V_hist !== nothing`)                 : zusätzlich `(LAM, TT)`
- Optional erweitert (`compute_extended=true`)             : zusätzlich `(L_max, DIV)`
                                                             (und mit `V_hist`: zusätzlich `V_max, V_ENTR`)

Hinweise:
- `count_denom`: Für Sampler `countAll_scaled`, für Baseline `L_tri * (L_tri + 1) >> 1`.
- `LAM`, `TT`, `DET`, `L`, `ENTR` sind skaleninvariante Quotienten (hängen nicht von `count_denom` ab).
"""
function compute_rqa_measures(
    L_hist::AbstractVector{<:Real},
    count_denom::Real;
    V_hist::Union{AbstractVector{<:Real}, Nothing} = nothing,
    compute_extended::Bool = false,
    l_min::Int = 2,
    v_min::Int = 2
)
    N = length(L_hist)
    sum_all_pts = 0.0
    sum_diag_pts = 0.0
    sum_diag_lines = 0.0
    L_max = 0

    # 1. Pass über diagonales Histogramm: Pflicht-Summen & L_max (dient als enge Obergrenze für ENTR)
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

    RR  = count_denom > 0 ? (sum_all_pts / count_denom) : 0.0
    DET = sum_all_pts > 0.0 ? (sum_diag_pts / sum_all_pts) : 0.0
    L   = sum_diag_lines > 0.0 ? (sum_diag_pts / sum_diag_lines) : 0.0

    # Shannon-Entropie der diagonalen Linienlängenverteilung (natürlicher Logarithmus nach Marwan et al., 2007)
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

    if V_hist === nothing
        if compute_extended
            DIV = L_max > 0 ? (1.0 / L_max) : 0.0
            return (RR = RR, DET = DET, L = L, ENTR = ENTR, L_max = L_max, DIV = DIV)
        else
            return (RR = RR, DET = DET, L = L, ENTR = ENTR)
        end
    end

    # 2. Optional: Vertikale RQA-Maße aus V_hist (Pflicht: LAM, TT; erweitert: V_max, V_ENTR)
    sum_v_all = 0.0
    sum_v_pts = 0.0
    sum_v_lines = 0.0
    V_max = 0
    @inbounds for v in 1:length(V_hist)
        c = Float64(V_hist[v])
        if c > 0.0
            pts = v * c
            sum_v_all += pts
            if v >= v_min
                sum_v_pts += pts
                sum_v_lines += c
                V_max = v
            end
        end
    end

    LAM = sum_v_all > 0.0 ? (sum_v_pts / sum_v_all) : 0.0
    TT  = sum_v_lines > 0.0 ? (sum_v_pts / sum_v_lines) : 0.0

    if compute_extended
        DIV = L_max > 0 ? (1.0 / L_max) : 0.0
        V_ENTR = 0.0
        if sum_v_lines > 0.0
            inv_v = 1.0 / sum_v_lines
            @inbounds for v in v_min:V_max
                c = Float64(V_hist[v])
                if c > 0.0
                    p = c * inv_v
                    V_ENTR -= p * log(p)
                end
            end
        end
        return (
            RR = RR, DET = DET, L = L, ENTR = ENTR, L_max = L_max, DIV = DIV,
            LAM = LAM, TT = TT, V_max = V_max, V_ENTR = V_ENTR
        )
    else
        return (RR = RR, DET = DET, L = L, ENTR = ENTR, LAM = LAM, TT = TT)
    end
end


# ==============================================================================
# BLOCK 8: OPTIONALE BENCHMARK-WRAPPER (für 1D vs. 2D vs. Auto Vergleich!)
# Nutzen exakt dieselben optimierten Bausteine ohne Code-Duplikation.
# ==============================================================================

"""
Erzwingt nach dem Periodizitätscheck immer den 1D-SMI-Pfad (für direkte 1D-vs-2D-vs-Auto-Benchmarks).
"""
function hybrid1_smi_1D(
    x::AbstractVector{<:SVector}, ε::T, M::Int;
    s::Union{Float64, Nothing} = nothing,
    epsilon_quantile::Bool = false,
    apply_artefact_correction::Bool = false,
    compute_vertical::Bool = false,
    rng::AbstractRNG = Random.default_rng()
) where {T<:AbstractFloat}
    N = length(x)
    ε2 = epsilon_quantile ? T(estimate_epsilon_sq_by_rr(rng, x, 0.05; samples=100000)) : ε^2
    W_theiler = estimate_W(rng, x, ε2)
    W_soujorn = max(3, W_theiler)
    if check_periodicity_block(x, N, clamp(N ÷ 20, 15, 100), 3, 2, W_soujorn, 45, ε2)
        return rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_artefact_correction, compute_vertical)
    end
    filter_ridge = apply_artefact_correction && !compute_vertical
    rr_probe, _ = estimate_RR_and_drift_svec(rng, x, ε2, W_theiler, apply_artefact_correction, filter_ridge)
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? 0.05 : rr_probe
    return smi_1D_lfb_svec(rng, x, ε2, M, estimated_RR, s, W_theiler, apply_artefact_correction, compute_vertical)
end

"""
Erzwingt nach dem Periodizitätscheck immer den 2D-SMI-Pfad (für direkte 1D-vs-2D-vs-Auto-Benchmarks).
"""
function hybrid1_smi_2D(
    x::AbstractVector{<:SVector}, ε::T, M::Int;
    G::Int = 12,
    epsilon_quantile::Bool = false,
    apply_artefact_correction::Bool = false,
    compute_vertical::Bool = false,
    rng::AbstractRNG = Random.default_rng()
) where {T<:AbstractFloat}
    N = length(x)
    ε2 = epsilon_quantile ? T(estimate_epsilon_sq_by_rr(rng, x, 0.05; samples=100000)) : ε^2
    W_theiler = estimate_W(rng, x, ε2)
    W_soujorn = max(3, W_theiler)
    if check_periodicity_block(x, N, clamp(N ÷ 20, 15, 100), 3, 2, W_soujorn, 45, ε2)
        return rand_sample_lfb_svec(rng, x, ε2, M, W_theiler, apply_artefact_correction, compute_vertical)
    end
    filter_ridge = apply_artefact_correction && !compute_vertical
    rr_probe, _ = estimate_RR_and_drift_svec(rng, x, ε2, W_theiler, apply_artefact_correction, filter_ridge)
    estimated_RR = (epsilon_quantile && !apply_artefact_correction) ? 0.05 : rr_probe
    return smi_2D_lfb_svec(rng, x, ε2, M, estimated_RR, G, W_theiler, apply_artefact_correction, compute_vertical)
end