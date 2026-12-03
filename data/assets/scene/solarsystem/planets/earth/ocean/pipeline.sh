#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# CONFIGURATION SWITCHES & PERFORMANCE TUNING
# ==============================================================================
INCLUDE_GREAT_LAKES="${INCLUDE_GREAT_LAKES:-true}"

# Use all available CPU cores and a 2 GB GDAL block cache for fast warping
export GDAL_NUM_THREADS=ALL_CPUS
export GDAL_CACHEMAX=2048

mkdir -p data && cd data

# Helper: timestamped step logger with elapsed duration tracking
STEP_START=$(date +%s)
log_step() {
    local now
    now=$(date +%s)
    local elapsed=$((now - STEP_START))
    STEP_START=$now
    printf "\n\033[1;36m[%s] (+%ss) === %s ===\033[0m\n" "$(date +%H:%M:%S)" "${elapsed}" "$1"
}

report_file() {
    local file="$1"
    if [ -f "$file" ]; then
        local size
        size=$(du -h "$file" | cut -f1)
        printf "  -> Ready: %s (%s)\n" "$file" "$size"
    fi
}

build_overviews() {
    local file="$1"
    local compress="${2:-DEFLATE}"
    printf "  -> Building pyramid overviews for %s...\n" "${file}"
    gdaladdo -r average --config COMPRESS_OVERVIEW "${compress}" "${file}" 2 4 8 16 32 64 128
}

PIPELINE_START=$(date +%s)

# ==============================================================================
# PART 1: GLOBAL GEBCO_2026 OCEAN BATHYMETRY, FEATHERED COLOR & HILLSHADE
# ==============================================================================

log_step "Step 1/8: Checking GEBCO_2026 global source"
if [ ! -f "gebco_2026_raw.tif" ]; then
    echo "  -> Downloading GEBCO_2026_raw.tif..."
    curl -# -L -o gebco_2026_raw.tif "https://data.source.coop/ausantarctic/gebco/GEBCO_2026.tif"
else
    echo "  -> Skipping download: gebco_2026_raw.tif already exists."
fi
report_file "gebco_2026_raw.tif"

log_step "Step 2/8: Tiling global GEBCO_2026 grid (EPSG:4326)"
if [ ! -f "gebco_wgs84.tif" ]; then
    gdal_translate -of GTiff \
        -a_srs EPSG:4326 \
        -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
        -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES \
        gebco_2026_raw.tif gebco_wgs84.tif
    build_overviews "gebco_wgs84.tif" "DEFLATE"
else
    echo "  -> Skipping: gebco_wgs84.tif already exists."
fi
report_file "gebco_wgs84.tif"

log_step "Step 3/8: Multi-threaded 2x cubic shoreline smoothing (gebco_wgs84_smooth.tif)"
if [ ! -f "gebco_wgs84_smooth.tif" ]; then
    # 2x upsample (7.5 arc-sec / ~225m) across all CPU cores: 4x faster than 4x upsample
    gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
        -r cubic -tr 0.0020833333333 0.0020833333333 \
        -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
        -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS \
        gebco_wgs84.tif gebco_wgs84_smooth.tif
else
    echo "  -> Skipping: gebco_wgs84_smooth.tif already exists."
fi
report_file "gebco_wgs84_smooth.tif"

log_step "Step 4/8: Generating smoothed global ocean DEM (gebco_ocean_dem.tif)"
gdal_calc.py -A gebco_wgs84_smooth.tif \
    --outfile=gebco_ocean_dem.tif \
    --calc="where(A < 0, A, -32768)" \
    --NoDataValue=-32768 \
    --type=Int16 \
    --overwrite \
    --co="TILED=YES" --co="BLOCKXSIZE=512" --co="BLOCKYSIZE=512" \
    --co="COMPRESS=DEFLATE" --co="PREDICTOR=2" --co="BIGTIFF=YES" --co="NUM_THREADS=ALL_CPUS"
build_overviews "gebco_ocean_dem.tif" "DEFLATE"
report_file "gebco_ocean_dem.tif"

log_step "Step 5/8: Generating feathered global bathymetry color map (gebco_ocean_color_rgba.tif)"
cat << 'EOF' > bathy_alpha_colors.txt
nv     0   0   0   0
-11000 5   10  30  255
-6000  10  30  75  255
-3000  20  65  130 255
-1000  35  115 175 255
-200   70  165 210 255
-25    105 185 215 255
-5     120 195 220 110
0      120 195 220 0
8850   0   0   0   0
EOF

gdaldem color-relief gebco_wgs84_smooth.tif bathy_alpha_colors.txt gebco_ocean_color_rgba.tif \
    -alpha \
    -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
    -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS
build_overviews "gebco_ocean_color_rgba.tif" "DEFLATE"
report_file "gebco_ocean_color_rgba.tif"

log_step "Step 6/8: Generating feathered global hillshade (gebco_ocean_hillshade.tif)"
echo "  -> Computing multi-directional hillshade..."
gdaldem hillshade gebco_ocean_dem.tif bathy_hillshade_raw.tif \
    -multidirectional -z 2.5 -s 111120 -compute_edges \
    -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS

echo "  -> Computing seafloor slope..."
gdaldem slope gebco_ocean_dem.tif bathy_slope_raw.tif \
    -s 111120 -compute_edges \
    -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS

echo "  -> Blending hillshade + slope with shallow coastal feathering..."
gdal_calc.py -A bathy_hillshade_raw.tif -B bathy_slope_raw.tif -C gebco_wgs84_smooth.tif \
    --outfile=gebco_ocean_hillshade.tif \
    --calc="where(C < 0, 255 - (255 - clip(A * (1.0 - clip(B / 65.0, 0.0, 0.55)), 20, 255)) * clip(-C / 25.0, 0.0, 1.0), 255)" \
    --type=Byte \
    --overwrite \
    --co="TILED=YES" --co="BLOCKXSIZE=512" --co="BLOCKYSIZE=512" \
    --co="COMPRESS=DEFLATE" --co="PREDICTOR=2" --co="BIGTIFF=YES" --co="NUM_THREADS=ALL_CPUS"
build_overviews "gebco_ocean_hillshade.tif" "DEFLATE"
report_file "gebco_ocean_hillshade.tif"

rm -f bathy_hillshade_raw.tif bathy_slope_raw.tif gebco_ocean_hillshade_rgba.tif

# ==============================================================================
# PART 2: HIGH-RES GREAT LAKES BATHYMETRY (NOAA NCEI 3 ARC-SECOND, WGS84 DATUM)
# ==============================================================================

if [ "${INCLUDE_GREAT_LAKES}" = "true" ]; then
    log_step "Step 7/8: Downloading & smoothing NOAA NCEI Great Lakes rasters"
    mkdir -p great_lakes_raw
    NCEI_BASE="https://www.ngdc.noaa.gov/mgg/greatlakes"
    LAKES=("superior" "michigan" "huron" "erie" "ontario")

    for lake in "${LAKES[@]}"; do
        existing=$(find great_lakes_raw -type f \( -iname "*${lake}*.tif" -o -iname "*${lake}*.tiff" \) | head -n 1)

        if [ -z "${existing}" ]; then
            tarball="great_lakes_raw/${lake}_lld.geotiff.tar.gz"
            url="${NCEI_BASE}/${lake}/data/geotiff/${lake}_lld.geotiff.tar.gz"
            echo "  -> Downloading ${url}..."
            curl -# -fL -o "${tarball}" "${url}"

            echo "  -> Extracting ${tarball}..."
            tar -xzf "${tarball}" -C great_lakes_raw/
            rm -f "${tarball}"
        else
            echo "  -> Found extracted source for Lake ${lake}: ${existing}"
        fi
    done

    declare -A LWD_OFFSETS=(
        ["superior"]="183.2"
        ["michigan"]="176.0"
        ["huron"]="176.0"
        ["erie"]="173.5"
        ["ontario"]="74.2"
    )

    SHIFTED_FILES=()
    DEPTH_FILES=()

    for lake in "${LAKES[@]}"; do
        src=$(find great_lakes_raw -type f \( -iname "*${lake}*.tif" -o -iname "*${lake}*.tiff" \) | head -n 1)

        if [ -n "${src}" ]; then
            offset="${LWD_OFFSETS[$lake]}"
            echo "  -> Smoothing & shifting Lake ${lake} (+${offset} m LWD -> WGS84)..."

            gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
                -s_srs EPSG:4326 -t_srs EPSG:4326 -tr 0.0002777777778 0.0002777777778 \
                -r cubicspline -dstnodata -32768 -overwrite \
                "${src}" "gl_${lake}_raw_warp.tif"

            gdal_calc.py -A "gl_${lake}_raw_warp.tif" \
                --outfile="gl_${lake}_depth.tif" \
                --calc="where((A < 0) & (A > -1000), A, -32768)" \
                --NoDataValue=-32768 \
                --type=Float32 \
                --overwrite \
                --co="TILED=YES" --co="COMPRESS=DEFLATE" --co="NUM_THREADS=ALL_CPUS"

            gdal_calc.py -A "gl_${lake}_depth.tif" \
                --outfile="gl_${lake}_wgs84.tif" \
                --calc="where((A < 0) & (A > -1000), A + ${offset}, -32768)" \
                --NoDataValue=-32768 \
                --type=Float32 \
                --overwrite \
                --co="TILED=YES" --co="COMPRESS=DEFLATE" --co="NUM_THREADS=ALL_CPUS"

            SHIFTED_FILES+=("gl_${lake}_wgs84.tif")
            DEPTH_FILES+=("gl_${lake}_depth.tif")
        fi
    done

    log_step "Step 8/8: Merging Great Lakes into DEM & building feathered overlays"
    if [ ${#SHIFTED_FILES[@]} -gt 0 ]; then
        echo "  -> Burning Great Lakes WGS84 elevations into gebco_ocean_dem.tif..."
        gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
            -r bilinear -srcnodata -32768 -dstnodata -32768 \
            "${SHIFTED_FILES[@]}" gebco_ocean_dem.tif
        build_overviews "gebco_ocean_dem.tif" "DEFLATE"
        report_file "gebco_ocean_dem.tif"

        echo "  -> Building local Great Lakes depth mosaic..."
        gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
            -t_srs EPSG:4326 -r bilinear -dstnodata -32768 -overwrite \
            -co TILED=YES -co COMPRESS=DEFLATE \
            "${DEPTH_FILES[@]}" gl_mosaic_depth.tif

        cat << 'EOF' > gl_alpha_colors.txt
nv     0   0   0   0
-410   5   18  52  255
-250   12  45  105 255
-150   22  85  150 255
-75    40  130 185 255
-25    75  175 215 255
-10    105 190 220 255
-2     130 205 225 110
0      130 205 225 0
1000   0   0   0   0
EOF

        echo "  -> Generating feathered Great Lakes color overlay..."
        gdaldem color-relief gl_mosaic_depth.tif gl_alpha_colors.txt gl_color_local.tif \
            -alpha \
            -co TILED=YES -co COMPRESS=DEFLATE -co NUM_THREADS=ALL_CPUS

        gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
            -t_srs EPSG:4326 -te -180 -90 180 90 -tr 0.0005555555556 0.0005555555556 \
            -r near -dstalpha -overwrite \
            -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
            -co COMPRESS=DEFLATE -co PREDICTOR=2 -co SPARSE_OK=YES -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS \
            gl_color_local.tif great_lakes_color_rgba.tif
        build_overviews "great_lakes_color_rgba.tif" "DEFLATE"
        report_file "great_lakes_color_rgba.tif"

        echo "  -> Generating feathered Great Lakes hillshade overlay..."
        gdaldem hillshade gl_mosaic_depth.tif gl_hs_raw.tif \
            -multidirectional -z 3.0 -s 111120 -compute_edges \
            -co TILED=YES -co COMPRESS=DEFLATE -co NUM_THREADS=ALL_CPUS

        gdaldem slope gl_mosaic_depth.tif gl_sl_raw.tif \
            -s 111120 -compute_edges \
            -co TILED=YES -co COMPRESS=DEFLATE -co NUM_THREADS=ALL_CPUS

        gdal_calc.py -A gl_hs_raw.tif -B gl_sl_raw.tif -C gl_mosaic_depth.tif \
            --outfile=gl_hillshade_local.tif \
            --calc="where((C < 0) & (C > -1000), 255 - (255 - clip(A * (1.0 - clip(B / 55.0, 0.0, 0.55)), 25, 255)) * clip(-C / 10.0, 0.0, 1.0), 255)" \
            --type=Byte \
            --overwrite \
            --co="TILED=YES" --co="COMPRESS=DEFLATE" --co="NUM_THREADS=ALL_CPUS"

        gdalwarp -multi -wo NUM_THREADS=ALL_CPUS \
            -t_srs EPSG:4326 -te -180 -90 180 90 -tr 0.0005555555556 0.0005555555556 \
            -r near -dstnodata 255 -overwrite \
            -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
            -co COMPRESS=DEFLATE -co PREDICTOR=2 -co SPARSE_OK=YES -co BIGTIFF=YES -co NUM_THREADS=ALL_CPUS \
            gl_hillshade_local.tif great_lakes_hillshade.tif
        build_overviews "great_lakes_hillshade.tif" "DEFLATE"
        report_file "great_lakes_hillshade.tif"

        rm -f gl_*_raw_warp.tif gl_*_depth.tif gl_*_wgs84.tif gl_mosaic_depth.tif \
              gl_color_local.tif gl_hillshade_local.tif gl_hs_raw.tif gl_sl_raw.tif
    else
        echo "  -> Warning: No Great Lakes GeoTIFFs found after extraction."
    fi
else
    log_step "Step 7-8/8: Skipping Great Lakes (INCLUDE_GREAT_LAKES=false)"
fi

TOTAL_ELAPSED=$(($(date +%s) - PIPELINE_START))
printf "\n\033[1;32m[%s] Pipeline complete in %dm %ds!\033[0m\n" "$(date +%H:%M:%S)" $((TOTAL_ELAPSED / 60)) $((TOTAL_ELAPSED % 60))