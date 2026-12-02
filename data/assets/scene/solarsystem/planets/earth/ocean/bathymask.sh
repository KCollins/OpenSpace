#!/usr/bin/env bash
set -e

cd data

# 1. Create an ocean-only DEM where land (>= 0 m) is set to NoData (-32768)
# This prevents double-counting elevation on continents
gdal_calc.py -A gebco_wgs84.tif \
  --outfile=gebco_ocean_dem.tif \
  --calc="where(A < 0, A, -32768)" \
  --NoDataValue=-32768 \
  --type=Int16 \
  --co="TILED=YES" --co="BLOCKXSIZE=512" --co="BLOCKYSIZE=512" \
  --co="COMPRESS=DEFLATE" --co="PREDICTOR=2" --co="BIGTIFF=YES"

gdaladdo -r average --config COMPRESS_OVERVIEW DEFLATE gebco_ocean_dem.tif 2 4 8 16 32 64 128

# 2. Generate an RGBA color-relief texture where land (>= 0 m) is fully transparent (Alpha = 0)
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
  -co TILED=YES -co COMPRESS=DEFLATE -co PREDICTOR=2 -co BIGTIFF=YES

gdaladdo -r average --config COMPRESS_OVERVIEW DEFLATE gebco_ocean_color_rgba.tif 2 4 8 16 32 64 128
