#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# CONFIGURATION SWITCHES
# ==============================================================================
INCLUDE_GREAT_LAKES="${INCLUDE_GREAT_LAKES:-true}"

mkdir -p data && cd data

build_overviews() {
    local file="$1"
    local compress="${2:-DEFLATE}"
    echo "Building overviews for ${file}..."
    gdaladdo -r average --config COMPRESS_OVERVIEW "${compress}" "${file}" 2 4 8 16 32 64 128
}

# ==============================================================================
# PART 1: GLOBAL GEBCO_2026 OCEAN BATHYMETRY & HILLSHADE
# ==============================================================================

if [ ! -f "gebco_2026_raw.tif" ]; then
    echo "Downloading GEBCO_2026_raw.tif..."
    curl -L -o gebco_2026_raw.tif "https://data.source.coop/ausantarctic/gebco/GEBCO_2026.tif"
else
    echo "Skipping download: gebco_2026_raw.tif already exists."
fi

if [ ! -f "gebco_wgs84.tif" ]; then
    echo "Creating tiled gebco_wgs84.tif..."
    gdal_translate -of GTiff \
        -a_srs EPSG:4326 \
        -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
        -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES \
        gebco_2026_raw.tif gebco_wgs84.tif
    build_overviews "gebco_wgs84.tif" "DEFLATE"
fi

if [ ! -f "gebco_ocean_dem.tif" ]; then
    echo "Generating gebco_ocean_dem.tif..."
    gdal_calc.py -A gebco_wgs84.tif \
        --outfile=gebco_ocean_dem.tif \
        --calc="where(A < 0, A, -32768)" \
        --NoDataValue=-32768 \
        --type=Int16 \
        --overwrite \
        --co="TILED=YES" --co="BLOCKXSIZE=512" --co="BLOCKYSIZE=512" \
        --co="COMPRESS=DEFLATE" --co="PREDICTOR=2" --co="BIGTIFF=YES"
    build_overviews "gebco_ocean_dem.tif" "DEFLATE"
fi

if [ ! -f "gebco_ocean_color_rgba.tif" ]; then
    echo "Generating gebco_ocean_color_rgba.tif..."
    cat << 'EOF' > bathy_alpha_colors.txt
-11000 5   10  30  255
-6000  10  30  75  255
-3000  20  65  130 255
-1000  35  115 175 255
-200   70  165 210 255
-1     120 195 220 255
0      0   0   0   0
8850   0   0   0   0
EOF

    gdaldem color-relief gebco_wgs84.tif bathy_alpha_colors.txt gebco_ocean_color_rgba.tif \
        -alpha \
        -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
        -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES
    build_overviews "gebco_ocean_color_rgba.tif" "DEFLATE"
fi

if [ ! -f "gebco_ocean_hillshade.tif" ]; then
    echo "Generating 1-band gebco_ocean_hillshade.tif..."
    gdaldem hillshade gebco_ocean_dem.tif bathy_hillshade_raw.tif \
        -multidirectional -z 2.5 -s 111120 -compute_edges \
        -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES

    gdaldem slope gebco_ocean_dem.tif bathy_slope_raw.tif \
        -s 111120 -compute_edges \
        -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES

    gdal_calc.py -A bathy_hillshade_raw.tif -B bathy_slope_raw.tif -C gebco_wgs84.tif \
        --outfile=gebco_ocean_hillshade.tif \
        --calc="where(C < 0, clip(A * (1.0 - clip(B / 65.0, 0.0, 0.55)), 20, 255), 255)" \
        --type=Byte \
        --overwrite \
        --co="TILED=YES" --co="BLOCKXSIZE=512" --co="BLOCKYSIZE=512" \
        --co="COMPRESS=DEFLATE" --co="PREDICTOR=2" --co="BIGTIFF=YES"
    build_overviews "gebco_ocean_hillshade.tif" "DEFLATE"

    rm -f bathy_hillshade_raw.tif bathy_slope_raw.tif gebco_ocean_hillshade_rgba.tif
fi

# ==============================================================================
# PART 2: HIGH-RES GREAT LAKES BATHYMETRY (NOAA NCEI 3 ARC-SECOND, WGS84 DATUM)
# ==============================================================================

if [ "${INCLUDE_GREAT_LAKES}" = "true" ]; then
    mkdir -p great_lakes_raw
    NCEI_BASE="https://www.ngdc.noaa.gov/mgg/greatlakes"
    LAKES=("superior" "michigan" "huron" "erie" "ontario")

    for lake in "${LAKES[@]}"; do
        existing=$(find great_lakes_raw -type f \( -iname "*${lake}*.tif" -o -iname "*${lake}*.tiff" \) | head -n 1)

        if [ -z "${existing}" ]; then
            tarball="great_lakes_raw/${lake}_lld.geotiff.tar.gz"
            url="${NCEI_BASE}/${lake}/data/geotiff/${lake}_lld.geotiff.tar.gz"
            echo "Downloading ${url}..."
            curl -fL -o "${tarball}" "${url}"

            echo "Extracting ${tarball}..."
            tar -xzf "${tarball}" -C great_lakes_raw/
            rm -f "${tarball}"
        else
            echo "Skipping download: ${lake} GeoTIFF already extracted (${existing})."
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
            echo "Processing Lake ${lake} (${src} + ${offset} m LWD -> WGS84)..."

            # Mask out land (>= 0) and NoData (<= -1000) cleanly per lake
            gdalwarp -s_srs EPSG:4326 -t_srs EPSG:4326 -r bilinear -dstnodata -32768 -overwrite \
                "${src}" "gl_${lake}_raw_warp.tif"

            gdal_calc.py -A "gl_${lake}_raw_warp.tif" \
                --outfile="gl_${lake}_depth.tif" \
                --calc="where((A < 0) & (A > -1000), A, -32768)" \
                --NoDataValue=-32768 \
                --type=Float32 \
                --overwrite \
                --co="TILED=YES" --co="COMPRESS=DEFLATE"

            gdal_calc.py -A "gl_${lake}_depth.tif" \
                --outfile="gl_${lake}_wgs84.tif" \
                --calc="where((A < 0) & (A > -1000), A + ${offset}, -32768)" \
                --NoDataValue=-32768 \
                --type=Float32 \
                --overwrite \
                --co="TILED=YES" --co="COMPRESS=DEFLATE"

            SHIFTED_FILES+=("gl_${lake}_wgs84.tif")
            DEPTH_FILES+=("gl_${lake}_depth.tif")
        fi
    done

    if [ ${#SHIFTED_FILES[@]} -gt 0 ]; then
        echo "Mosaicking ${#SHIFTED_FILES[@]} Great Lakes rasters onto global sparse grid..."

        # Pad to full global bounds (-180 -90 180 90) with SPARSE_OK=YES so OpenSpace
        # GlobeBrowsing never culls Earth outside the regional bounding box
        gdalwarp -t_srs EPSG:4326 -te -180 -90 180 90 -tr 0.0008333333333 0.0008333333333 \
            -r bilinear -dstnodata -32768 -overwrite \
            -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
            -co COMPRESS=DEFLATE -co PREDICTOR=3 -co SPARSE_OK=YES -co BIGTIFF=YES \
            "${SHIFTED_FILES[@]}" great_lakes_dem.tif
        build_overviews "great_lakes_dem.tif" "DEFLATE"

        # Build local basin mosaic first for fast color-relief & hillshade math
        gdalwarp -t_srs EPSG:4326 -r bilinear -dstnodata -32768 -overwrite \
            -co TILED=YES -co COMPRESS=DEFLATE \
            "${DEPTH_FILES[@]}" gl_mosaic_depth.tif

cat << 'EOF' > gl_alpha_colors.txt
nv     0   0   0   0
-410   5   18  52  255
-250   12  45  105 255
-150   22  85  150 255
-75    40  130 185 255
-25    75  175 215 255
-0.1   130 205 225 255
0      0   0   0   0
1000   0   0   0   0
EOF

        gdaldem color-relief gl_mosaic_depth.tif gl_alpha_colors.txt gl_color_local.tif \
            -alpha \
            -co TILED=YES -co COMPRESS=DEFLATE

        # Expand color overlay to full global bounds (-180 -90 180 90) preserving alpha transparency
        gdalwarp -t_srs EPSG:4326 -te -180 -90 180 90 -tr 0.0008333333333 0.0008333333333 \
            -r near -dstalpha -overwrite \
            -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
            -co COMPRESS=DEFLATE -co PREDICTOR=2 -co SPARSE_OK=YES -co BIGTIFF=YES \
            gl_color_local.tif great_lakes_color_rgba.tif
        build_overviews "great_lakes_color_rgba.tif" "DEFLATE"

        gdaldem hillshade gl_mosaic_depth.tif gl_hs_raw.tif \
            -multidirectional -z 3.0 -s 111120 -compute_edges \
            -co TILED=YES -co COMPRESS=DEFLATE

        gdaldem slope gl_mosaic_depth.tif gl_sl_raw.tif \
            -s 111120 -compute_edges \
            -co TILED=YES -co COMPRESS=DEFLATE

        # Only shade valid submerged lakebed (-1000 < C < 0); set everything else to 255 (white)
        gdal_calc.py -A gl_hs_raw.tif -B gl_sl_raw.tif -C gl_mosaic_depth.tif \
            --outfile=gl_hillshade_local.tif \
            --calc="where((C < 0) & (C > -1000), clip(A * (1.0 - clip(B / 55.0, 0.0, 0.55)), 25, 255), 255)" \
            --type=Byte \
            --overwrite \
            --co="TILED=YES" --co="COMPRESS=DEFLATE"

        # Expand hillshade to full global bounds (-180 -90 180 90) initialized to 255 (1.0x multiply)
        gdalwarp -t_srs EPSG:4326 -te -180 -90 180 90 -tr 0.0008333333333 0.0008333333333 \
            -r bilinear -dstnodata 255 -overwrite \
            -co TILED=YES -co BLOCKXSIZE=512 -co BLOCKYSIZE=512 \
            -co COMPRESS=DEFLATE -co PREDICTOR=2 -co SPARSE_OK=YES -co BIGTIFF=YES \
            gl_hillshade_local.tif great_lakes_hillshade.tif
        build_overviews "great_lakes_hillshade.tif" "DEFLATE"

        rm -f gl_*_raw_warp.tif gl_*_depth.tif gl_*_wgs84.tif gl_mosaic_depth.tif \
              gl_color_local.tif gl_hillshade_local.tif gl_hs_raw.tif gl_sl_raw.tif
    else
        echo "Warning: No Great Lakes GeoTIFFs found after extraction."
    fi
else
    echo "INCLUDE_GREAT_LAKES=false: Skipping Great Lakes download and build."
fi

# Burn the Great Lakes WGS84 elevations directly into gebco_ocean_dem.tif
        # so OpenSpace uses a single unified HeightLayer with full ocean depth AND lake depth
        echo "Merging Great Lakes elevations into gebco_ocean_dem.tif..."
        gdalwarp -r bilinear -srcnodata -32768 -dstnodata -32768 \
            great_lakes_dem.tif gebco_ocean_dem.tif
        build_overviews "gebco_ocean_dem.tif" "DEFLATE"

echo "Pipeline complete!"