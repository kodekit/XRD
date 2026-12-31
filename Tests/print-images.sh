#!/bin/bash
# Prints the pictures of a folder as JPEG text into the log, for places that cannot download artifacts.
for f in $(find "$1" -name '*.png' -o -name '*.ppm'); do
  n=$(basename "$f"); j=/tmp/print.jpg
  if [ "$(uname)" = Darwin ]; then
    [[ $f = *.ppm ]] && { python3 "$(dirname "$0")/ppm2png.py" "$f" /tmp/print.png; f=/tmp/print.png; }
    sips -s format jpeg -s formatOptions 82 "$f" --out $j >/dev/null 2>&1
  else convert "$f" -quality 82 $j; fi
  echo "IMAGE $n"; base64 < $j | fold -w 4000; echo; echo "END $n"
done
