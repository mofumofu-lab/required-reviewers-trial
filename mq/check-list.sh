#!/bin/sh
# merge queue の試験用。list.txt に重複した行が無いことを確かめる。重複があれば終了コード1にする。
set -eu
dups=$(sort "$1" | uniq -d)
if [ -n "$dups" ]; then
  echo "重複した行がある: $dups"
  exit 1
fi
echo "重複した行は無い($(wc -l < "$1") 行)"
