# Custom voice packs for gen2 Roborock vacuums

> **TL;DR:** The official voice packs are RSA-2048 signed by Xiaomi, so it's not possible to build a custom installable one. With that said, all the installer does is literally writing a squashfs image to the voice partition and mounting it, so as long as we have root access we can also do that manually and completely skip the signature check. Tested on an S5 Max and it should work on any gen2 robot with a similar layout.

So, after installing Valetudo on my Roborock S5 Max I wanted to create and use a custom voice pack, but that turned out to be a little harder than expected and an extremely undocumented process, so after managing to do it, I figured it would be nice to write this document to help other people (or future me, even) who might want to accomplish the same thing!


# Context

I initially tried to create my custom sound pack based on the [existing GLaDOS one](https://github.com/arner/roborock-glados/), but I quickly realized that doesn't work on the latest firmwares, since for whatever reason, the robot only allows voice packs signed by Xiaomi.

There are countless other repos documenting the process, but sadly they all rely on the same assumptions the GLaDOS one does and don't work here.

At that point it felt like game over, but then I started digging into the internals and realized we could probably bypass the install process completely (and the signature checks that come with it). 

In fact, [someone already did it back in 2023 with a bind mount](https://github.com/aredspy/Heavy-Roborock-Soundpack).
With that said, that solution feels like a dirty hack and it ruins Valetudo's assumptions about the system and its partitions, so it was not something I was happy with and I wanted to do things properly.

# Requirements

- A Roborock robot vacuum (tested on an S5 Max gen2, check the [Compatibility](#compatibility) section to see if this works on yours)
- [Valetudo](https://github.com/Hypfer/Valetudo) installed
- Root access via SSH (which you should have, as that's part of the valetudo installation)
- Audio for the events you want to override. The stock firmware catalog has 110 events, and the `voice_lines.tsv` file on the root of this repo lists them all with a short description of each. Not all of them are needed, as any event you don't override falls back to the factory English voice. The smallest pack I tested and can confirm it works is 91 events.
- A workstation on the same network with `ffmpeg` and `squashfs-tools` (`mksquashfs`/`unsquashfs`). There's a nix flake in the root of this repo with a devshell containing all these tools, so you can simply `nix develop` into it

# How loading voice packs actually work on gen2 

As it says in the Valetudo UI, its voice pack upload feature is severely underbaked, and it basically relies completely on Roborock's voice pack uploading mechanism, including its obscure error codes. When you use it, Valetudo simply calls the firmware RPC `dnld_install_sound {url, md5, sid}`

Once that's done, you're basically on Xiaomi's land and following the exact same flow you would go if you did it via the official app.

## dnld_install_sound overview:

1. The firmware (`AppProxy`) downloads from the URL, checks md5, **verifies the RSA-2048
   signature** (`rr_sec_verify_sig`), decrypts (AES-256-CBC, static key), and yields a
   squashfs image.
2. It `umount`s the voice partition, **`dd`s the squashfs image raw to `/dev/nandj`**,
   `sync`s, remounts it read-only at `/mnt/resources/audio_custom`, and checks that
   `sounds/sound.info` matches the requested sid.
3. At runtime the sound player (`librrsound`: stb_vorbis + ALSA) opens
   `sounds/<event>.ogg` **by path, at play time**, and plays it.

Since we have root access, we can actually bypass this function completely and simply reproduce these steps manually!

### Firmware error codes

When using the official RPC the way Valetudo does, the robot reports install state through `get_sound_progress`, with some undocumented error codes. These are the ones I could recover from the firmware:

| error | meaning |
|---|---|
| 2 | download failed |
| 3 | signature verification rejected the pack |
| 4 | decryption failed |
| 6 | region mismatch (cosmetic): the pack installs and plays anyway, the robot just notes the sid isn't valid for its region |
| 13 | disk full |

If you try to upload a pack through Valetudo, you'll most likely bump into some of these errors in the logs, with the most relevant one being `3` in case you're trying to use a custom pack, because well, that's the signature check and there's no way around it without Xiaomi's private key. Which is exactly why this guide exists.

# Encoding and partition details

- There's a file `voice_lines.tsv` on the root of this repo containing the list of the 110 stock voice events (plus 3 child-lock events some robots have), with a short description of what each event means.
- The voice partition (`/dev/nandj`) is a 3.5 MiB read-only squashfs filesystem. Since it's read-only we unfortunately can't just drop the files into it, which means we have to flash a completely new image.
- `df` might not show the partition's size accurately: it shows the squashfs *filesystem* size, not the partition's. The real partition is 3.5 MiB (3,670,016 bytes), and you can check it with `blockdev --getsize64 /dev/nandj` or the output of `dd`.
- Audio encoding: vorbis, 16 kHz, mono (used in the factory oggs; the player is stb_vorbis). My recommended bitrate is 32 kbps as that easily fits in the partition budget.
- As previously mentioned, missing events are fine: the robot falls back to the factory English voice (which lives on a separate partition, `audio_default`) for any event your pack doesn't include.

# Installing

WARNING: As we're writing partitions manually, there's an obvious risk associated with this whole process. Although I try to minimize the risks as much as possible, there's always a chance something might go wrong. Please double check your partition layout, every command you run, adapting them as necessary, **and only do this if you're familiar with linux systems and know what you're doing.** I do not take any responsibility for any damage you may cause to your device!

The idea is ending up with a squashfs root mirroring the layout `/mnt/resources/audio_custom` had before:

```
sounds/
  <event>.ogg        one vorbis file per robot event (start.ogg, charging.ogg, error1.ogg, ...)
  sound.info         the pack's sid as a decimal string + newline   (e.g. "1\n")
  sound.name         a label                                        (e.g. "myvoice\n")
  sound.ver          format version                                 (e.g. "2\n")
power_on.ogg         boot jingle      | copy these three verbatim
start_greeting.ogg   greeting         | from the robot's CURRENT
tmod/                                 | pack so they survive the
  tmod_start_upload_log.ogg           | flash (don't re-record them)
```

#### 0. Get your audio

Your voice lines are up to you, go wild! Just name the files `<event>.wav` (see `voice_lines.tsv` for the full event list) and put them in an `input/` directory.

I use `.wav` as an example, but any other format ffmpeg can read and transcode should work, so this is really up to you.

#### 1. Pull the special sounds off the robot

`power_on.ogg`, `start_greeting.ogg` and `tmod/` aren't voice lines; they're the boot jingle and greeting. Copy them exactly as they are from the robot's current pack, or you'll lose them. The robot has no `scp`, so we gotta pipe them over ssh with base64:

```shell
mkdir -p specials
ssh root@<host> 'base64 /mnt/resources/audio_custom/power_on.ogg' | base64 -d > specials/power_on.ogg
ssh root@<host> 'base64 /mnt/resources/audio_custom/start_greeting.ogg' | base64 -d > specials/start_greeting.ogg
ssh root@<host> 'base64 /mnt/resources/audio_custom/tmod/tmod_start_upload_log.ogg' | base64 -d > specials/tmod_start.ogg
```

#### 2. Build the ogg tree

The root of the repo contains a helper shell script `build-ogg-tree.sh` to build the tree from a list of `.wav` files on an `input` dir plus the specials you pulled in step 1, but you probably will need to adjust it to fit your setup. 

If instead you want to do the transcoding manually:

```shell
# per event:
ffmpeg -i <line> -c:a libvorbis -ar 16000 -ac 1 -b:a 32k output/tree/sounds/<event>.ogg
printf '1\n'       > output/tree/sounds/sound.info     # the pack's sid (note below)
printf 'myvoice\n' > output/tree/sounds/sound.name
printf '2\n'       > output/tree/sounds/sound.ver
# + copy power_on.ogg / start_greeting.ogg / tmod/ from the robot
```

Notes about the sid:
- `sound.info` holds the pack's ID. Valid sids include `1` (prc, for chinese robots), `2` (tw) and `3` (en, for tw/us/de/kr/ru/jp). You should use the one associated with your robot's region.
- Since we're doing a direct flash this is mostly a label (Valetudo reads `sound.info` live and maps 1/2/3 to language names), but a region-valid sid keeps everything happy, including the firmware's region check (error 6 above) if you ever go back to the RPC path.

#### 3. Build the squashfs

```shell
mksquashfs output/tree mypack.squashfs -b 131072 -comp gzip -noappend -all-root
```

Notes:
- `-b 131072 -comp gzip` matches the factory image (squashfs 4.0, gzip, 128 KiB
  blocks). `-all-root` -> everything root:root like the factory. `-noappend` -> fresh image.
- **Size gate:** the result must be <= the nandj partition (3.5 MiB). If somehow you're over budget you should probably re-encode the oggs at a lower bitrate

#### 4. Verify the image

```shell
unsquashfs -s mypack.squashfs          # must report SQUASHFS 4:0, gzip, block size 131072
unsquashfs -l mypack.squashfs          # must list every event ogg + sound.info/name/ver + specials
rm -rf /tmp/sqtest && unsquashfs -d /tmp/sqtest mypack.squashfs   # full extraction must succeed
ffprobe /tmp/sqtest/sounds/start.ogg # must be vorbis, 16000 Hz, 1 channel
md5sum mypack.squashfs                 # SAVE IT, you'll verify the transfer against this
```


#### 5. Backup the current voice partition

```shell
ssh root@<host> 'dd if=/dev/nandj of=/mnt/data/nandj_backup.img && md5sum /mnt/data/nandj_backup.img'
ssh root@<host> 'dd if=/dev/nandj' > nandj_factory.img    # optional offsite copy, there's no scp, btw
```

I suggest saving that md5 as it might be useful in case you need to recover the partition.

#### 6. Transfer the new image to the robot

```shell
cat mypack.squashfs | ssh root@<host> 'cat > /mnt/data/mypack.squashfs'
ssh root@<host> 'md5sum /mnt/data/mypack.squashfs'   # must be equal to the local md5
```


#### 7. Sanity check the boot-mount logic

```shell
ssh root@<host> 'grep -rs audio_custom /etc/fstab /etc /sbin 2>/dev/null'
```

We want to see a fstab line mounting `/dev/nandj` to `audio_custom`. If it's there, we know the flash survives reboots.

#### 8. Flashing the image

```shell
ssh root@<host>                               # ssh to the robot
$ umount /mnt/resources/audio_custom          # unmount the partition
$ dd if=/mnt/data/mypack.squashfs of=/dev/nandj # write the image to the /dev/nandj partition
$ sync                                        # synchronize all pending writes
$ mount /mnt/resources/audio_custom           # mount the partition again
```

Notes:
- Once again, the image being smaller than the partition is fine: squashfs reads its own declared size and ignores the trailing bytes.
- If plain `mount` fails, mount it explicitly: `mount -t squashfs -o ro /dev/nandj /mnt/resources/audio_custom`.

#### 9. Verify

```shell
ssh root@<host>
$ ls /mnt/resources/audio_custom/
$ cat /mnt/resources/audio_custom/sounds/sound.info
$ ls /mnt/resources/audio_custom/sounds/*.ogg | wc -l
```

Basically double checking the tree + the sid + the number of oggs.

At this point you should also do something that triggers a sound to make sure everything is working properly:
- Start cleaning 
- Remove it from the dock and ask it to go back home
- Remove the dustbin
- Ask for its location
- etc

Valetudo's UI should show the sid's language you picked (e.g. "prc").

#### Recovery in case something goes wrong

The voice partition shouldn't be boot-critical: the robot boots from `/dev/root`, and the factory voice pack lives on its own partition (`/dev/nandi`), so a broken flash here should at worst leave you with factory audio, not a bricked robot. (I haven't tested this by deliberately corrupting the partition, but that's what the two-partition layout is for.)

To restore the previous pack from the backup:

```shell
ssh root@<host>                                  # ssh to the robot
$ umount /mnt/resources/audio_custom             # unmount the partition
$ dd if=/mnt/data/nandj_backup.img of=/dev/nandj # write the backup image to the /dev/nandj partition
$ sync                                           # synchronize all pending writes
$ mount /mnt/resources/audio_custom              # mount the partition again
```

The prior pack should hopefully come back! If it doesn't, or something else goes wrong, you can probably still reinstall any official pack from the valetudo UI

# Troubleshooting

- **"Error installing voice pack" in Valetudo's UI, even after a successful flash**: this is a stale error from possible previously failed RPC attempts, and as long as everything is working properly it can be safely ignored.
- **Valetudo shows "Current language: ??":** you used a sid Valetudo's mapping doesn't know (it only knows 1, 2, 3 and 10000). With a direct flash Valetudo reads `sound.info` live, so a valid sid should display fine.
- **Child-lock events:** apparently some robots/packs have `child_lock_on/off/on_click` events and they're not part of the stock 110. If your robot has them, feel free to add them to the sound tree.
- **Going back to the RPC path:** if everything else goes wrong and/or you ever want to go back, you should still be able to upload official packs in valetudo's UI without any issues.

# Compatibility

- **Confirmed working on:** Roborock S5 Max (`roborock.vacuum.s5e`), firmware 1668, Valetudo 2026.12.0.
- The container format and the installer behavior (`dd` to the voice partition + mount) are gen2-Roborock-wide, so this should technically work on other gen2 models, but please verify on your robot before flashing anything. Find the voice partition (`mount | grep audio`), check its real size (`blockdev --getsize64`), and read the current image's squashfs parameters (`unsquashfs -s` on a `dd` pull of it) and match them. Don't assume `/dev/nandj`.

## This won't work for:
- **Gen1 roborocks:** they use a ccrypt-encrypted container instead of an RSA-signed squashfs. Tools like [JohannesDeml/voice-pack-manager-for-valetudo](https://github.com/JohannesDeml/voice-pack-manager-for-valetudo) or [askz/valetudo-voices](https://github.com/askz/valetudo-voices) target that gen1 format, so you should use them instead.
- **Dreame robots:** they use a completely different mechanism (a plain tar.gz into a writable directory).

# Bonus: the crypto, in case you're curious

The `.pkg` container is `AES-256-CBC(squashfs + pad)` followed by a 1028-byte trailer: a `01 06` magic, a u16 signature length (256), the RSA-2048 PKCS#1 v1.5 signature over SHA256(ciphertext), then 768 bytes of unsigned metadata (which contains some leaked x86-64 pointers from Xiaomi's build machine).

The AES key is static (same for every pack, every device) and lives in `AppProxy`'s .rodata, OR-folded from a 96-byte table:

- key (32 B): `0854cc8791881b3b884c145470eb7ac7b2130212ec9aae319b4e06c569b837a1`
- IV (16 B): `c4ffd888aa892e4f5bd8bc3aa22f6d03`

The RSA public key is on the root of the repository as well (`pubkey.pem`), in case it's useful in a quantum future. All official packs verify against it with `openssl dgst -sha256 -verify`.

# Credits

- [arner/roborock-glados](https://github.com/arner/roborock-glados/) - the original custom voice pack project (gen1) that started all this
- [aredspy/Heavy-Roborock-Soundpack](https://github.com/aredspy/Heavy-Roborock-Soundpack) - the 2023 bind-mount approach
- [Valetudo](https://valetudo.cloud/) - the firmware that makes any of this possible
- [marcelrv/XiaomiRobotVacuumProtocol](https://github.com/marcelrv/XiaomiRobotVacuumProtocol) - protocol documentation
- [robotinfo.dev](https://robotinfo.dev/) - lots of juicy information about these robots
- [kirara.ca](https://sif.kirara.ca/) - where the voice lines for my personal custom pack came from
