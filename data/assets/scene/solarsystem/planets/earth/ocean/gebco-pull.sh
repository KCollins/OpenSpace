#!/usr/bin/env bash
set -e

mkdir -p data && cd data

# 1. Download the full-resolution GEBCO_2026 global GeoTIFF (15 arc-second, EPSG:4326)
curl -L -o gebco_2026_raw.tif "https://data.source.coop/ausantarctic/gebco/GEBCO_2026.tif"

# 2. Convert to an internally tiled GeoTIFF with ZSTD/DEFLATE compression for fast OpenSpace reads
# (Optional: add -outsize 43200 21600 -r bilinear if you want to halve the file size for lower VRAM)
gdal_translate -of GTiff \
  -a_srs EPSG:4326 \
  -co TILED=YES \
  -co BLOCKXSIZE=512 \
  -co BLOCKYSIZE=512 \
  -co COMPRESS=DEFLATE \
  -co PREDICTOR=2 \
  -co BIGTIFF=YES \
  gebco_2026_raw.tif gebco_wgs84.tif

# 3. Build internal overview pyramids so OpenSpace renders smoothly from orbit down to the seafloor
gdaladdo -r average --config COMPRESS_OVERVIEW DEFLATE gebco_wgs84.tif 2 4 8 16 32 64 128

# 4. Create a bathymetric color palette and generate the color layer
cat << 'EOF' > bathy_colors.txt
-11000 5 10 30
-6000  10 30 75
-3000  20 65 130
-1000  35 115 175
-200   70 165 210
0      135 205 225
1      60 95 65
2000   120 120 110
8850   245 245 245
EOF

gdaldem color-relief gebco_wgs84.tif bathy_colors.txt gebco_color.tif -co TILED=YES -co COMPRESS=JPEG -co BIGTIFF=YES
gdaladdo -r average --config COMPRESS_OVERVIEW JPEG gebco_color.tif 2 4 8 16 32 64 128

# Verify spatial bounds (-180 to 180, -90 to 90) and band data types
gdalinfo gebco_wgs84.tif | grep -E "Size is|Upper Left|Lower Right|Type="
