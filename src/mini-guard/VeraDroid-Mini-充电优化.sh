#!/bin/sh
# Name: 充电优化
# DontUseFBInk
# Kindle bookshelf entry for VeraDroid Mini charging-time speed-profile AOT optimization.

VD=${VD:-/mnt/base-us/veradroid-mini}
export VD
exec sh "$VD/bin/vd-charge-opt.sh" >/dev/null 2>&1 </dev/null
