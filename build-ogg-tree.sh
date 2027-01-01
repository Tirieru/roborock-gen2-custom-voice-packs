#!/usr/bin/env bash
set -e
#
# Build the gen2 voice tree that the firmware expects in audio_custom:
#   output/tree/
#     sounds/*.ogg        vorbis 16 kHz mono ~32 kbps (from input/*.wav or *.ogg)
#     sounds/sound.info   pack sid ("1\n" = prc; pick one valid for your region)
#     sounds/sound.name   pack name ("myvoice\n")
#     sounds/sound.ver    format version ("2\n", like the factory packs)
#     power_on.ogg        boot jingle, copied verbatim from the robot
#     start_greeting.ogg  copied verbatim from the robot
#     tmod/tmod_start_upload_log.ogg  copied verbatim from the robot
#
# Input:
#   input/<event>.wav|ogg   your voice lines, one per robot event (see voice_lines.tsv)
#   specials/               power_on.ogg, start_greeting.ogg, tmod_start.ogg,
#                           pulled from the robot (README step 1; no scp, use base64)
#
# Requires: ffmpeg (nix develop for the devshell)

dir=output/tree
bitrate=32k

mkdir -p "$dir/sounds" "$dir/tmod"

# specials copied from the robot (see README step 1)
cp specials/power_on.ogg       "$dir/power_on.ogg"
cp specials/start_greeting.ogg "$dir/start_greeting.ogg"
cp specials/tmod_start.ogg     "$dir/tmod/tmod_start_upload_log.ogg"

# pack metadata. sound.info = the pack's sid: use one valid for your robot's
# region so everything stays happy (1 = prc, 2 = tw, 3 = en). With a direct
# flash this is mostly a label; valetudo reads sound.info live and maps
# 1/2/3 to language names.
printf '1\n'       > "$dir/sounds/sound.info"
printf 'myvoice\n' > "$dir/sounds/sound.name"
printf '2\n'       > "$dir/sounds/sound.ver"

# voice lines: resample to 16k mono, encode vorbis
n=0
for f in input/*.wav input/*.ogg; do
  [ -e "$f" ] || continue
  b=$(basename "$f")
  b=${b%.*}
  ffmpeg -v error -y -i "$f" -ar 16000 -ac 1 -c:a libvorbis -b:a "$bitrate" "$dir/sounds/$b.ogg"
  n=$((n+1))
done

total=$(du -sb "$dir" | cut -f1)
echo "tree: $n voice lines + 3 specials + 3 metadata = $((n+6)) files, $total bytes ($((total/1024)) KiB)"
