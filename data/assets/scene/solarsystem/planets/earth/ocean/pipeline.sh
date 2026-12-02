#!/usr/bin/env bash
set -euo pipefail

mkdir -p data && cd data

# Helper to build internal overview pyramids consistently
build_overviews() {
    local file="$1"
    local compress="${2:-DEFLATE}"
    echo "Building overviews for ${file}..."
    gdaladdo -r average --config COMPRESS_OVERVIEW "${compress}" "${file}" 2 4 8 16 32 64 128
}

# 1. Download full-resolution GEBCO_2026 global GeoTIFF (15 arc-second, EPSG:4326) if not already present
if [ ! -f "gebco_2026_raw.tif" ]; then
    echo "Downloading GEBCO_2026_raw.tif..."
    curl -L -o gebco_2026_raw.tif "https://data.source.coop/ausantarctic/gebco/GEBCO_2026.tif"
else
    echo "Skipping download: gebco_2026_raw.tif already exists."
fi

# 2. Convert to an internally tiled GeoTIFF with DEFLATE compression for fast OpenSpace reads
if [ ! -f "gebco_wgs84.tif" ]; then
    echo "Creating tiled gebco_wgs84.tif..."
    gdal_translate -of GTiff \
        -a_srs EPSG:4326 \
        -co TILED=YES \
        -co BLOCKXSIZE=512 \
        -co BLOCKYSIZE=512 \
        -co COMPRESS=DEFLATE \
        -co PREDICTOR=2 \
        -co BIGTIFF=YES \
        gebco_2026_raw.tif gebco_wgs84.tif
    build_overviews "gebco_wgs84.tif" "DEFLATE"
fi

# 3. Create ocean-only DEM where land (>= 0 m) is NoData (-32768)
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

# 4. Generate RGBA hypsometric color-relief texture (land >= 0 m is Alpha = 0)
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

# 5. Generate Multidirectional Hillshade + Slope Edge-Accentuation (Ocean-Only RGBA)
# -s 111120 converts horizontal degrees to meters at the equator; -z 2.5 boosts subtle abyssal ridges
echo "Generating multidirectional hillshade and slope layers..."
gdaldem hillshade gebco_ocean_dem.tif bathy_hillshade_raw.tif \
    -multidirectional \
    -z 2.5 \
    -s 111120 \
    -compute_edges \
    -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES

# Compute terrain slope (in degrees) to darken steep canyon rims and seamount scarps
gdaldem slope gebco_ocean_dem.tif bathy_slope_raw.tif \
    -s 111120 \
    -compute_edges \
    -co TILED=YES -co COMPRESS=DEFLATE -co BIGTIFF=YES

# Combine hillshade (A) and slope (B) into an RGBA shading overlay:
# - RGB channels: hillshade darkened by steep slopes (for crisp canyon/ridge edges)
# - Alpha channel: 255 over ocean (where DEM < 0), 0 over land
echo "Compositing gebco_ocean_hillshade_rgba.tif..."
gdal_calc.py -A bathy_hillshade_raw.tif -B bathy_slope_raw.tif -C gebco_wgs84.tif \
    --outfile=bathy_shade_gray.tif \
    --calc="where(C < 0, clip(A * (1.0 - clip(B / 65.0, 0.0, 0.55)), 20, 255), 255)" \
    --type=Byte \
    --NoDataValue=255 \
    --overwrite \
    --co="TILED=YES" --co="COMPRESS=DEFLATE" --co="BIGTIFF=YES"

gdal_calc.py -A gebco_wgs84.tif \
    --outfile=bathy_ocean_alpha.tif \
    --calc="where(A < 0, 255, 0)" \
    --type=Byte \
    --overwrite \
    --co="TILED=YES" --co="COMPRESS=DEFLATE" --co="BIGTIFF=YES"

# Merge grayscale shading (R=G=B) + ocean alpha into final 4-band RGBA GeoTIFF
gdalbuildvrt -separate bathy_hillshade_rgba.vrt \
    bathy_shade_gray.tif bathy_shade_gray.tif bathy_shade_gray.tif bathy_ocean_alpha.tif

gdal_translate -of GTiff \
    -co TILED=YES \
    -co BLOCKXSIZE=512 \
    -co BLOCKYSIZE=512 \
    -co COMPRESS=DEFLATE \
    -co PREDICTOR=2 \
    -co BIGTIFF=YES \
    bathy_hillshade_rgba.vrt gebco_ocean_hillshade_rgba.tif

build_overviews "gebco_ocean_hillshade_rgba.tif" "DEFLATE"

# Clean up intermediate rasters to save disk space
rm -f bathy_hillshade_raw.tif bathy_slope_raw.tif bathy_shade_gray.tif bathy_ocean_alpha.tif bathy_hillshade_rgba.vrt

echo "Pipeline complete! Generated layers in $(pwd):"
ls -lh gebco_ocean_dem.tif gebco_ocean_color_rgba.tif gebco_ocean_hillshade_rgba.tif
