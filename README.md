# snac-docker

Production Docker Compose deployment built from the local [snac2 source](./snac2)
when present, or a shallow clone of
[upstream snac2](https://codeberg.org/grunfink/snac2.git) when that directory is absent,
with **Ubuntu host nginx** terminating TLS. No nginx container is needed.
The supplied [Dockerfile](./Dockerfile) runs snac as a non-root user, compiles
Linux Landlock support, and includes CA certificates and translations.
The build applies [a narrow resolver fix](./docker/snac-dns.patch) so Landlock
allows reading Alpine's `/etc/nsswitch.conf`, which its DNS resolver needs.
The binary, translations and manuals always come from the same selected source.
A present but incomplete local source directory fails the build rather than
silently falling back to upstream. Cloning requires internet access; to refresh
the upstream checkout instead of reusing Docker's build cache, run
`docker compose build --pull --no-cache snac`.
The build context includes the `docker/` and `snac2/` directories (excluding
snac's Git metadata and build outputs) but excludes other root-level paths,
including data and staging directories. Do not put private files in `docker/` or
`snac2/`; those directories must be readable by the user running the build.

## License

The deployment configuration, scripts and documentation in this repository are
licensed under the [MIT License](./LICENSE). Upstream snac retains its own
[MIT License and copyright notice](./snac2/LICENSE); other bundled dependencies
retain their respective licenses.

## First deployment

1. Install Docker Engine and the Compose plugin on the server. Point your domain's
   DNS to it. For a home server, forward TCP 80/443 to nginx and arrange a reachable
   public IP (CGNAT needs an alternative ingress). Only publish an AAAA record if
   IPv6 actually reaches nginx. Federation requires a publicly reachable HTTPS URL.
2. Edit the generated `.env` before starting (on a fresh clone, first copy
   [.env.example](./.env.example) to `.env`; the real `.env` is git-ignored):
   - `SNAC_BASE_URL`: permanent public URL, e.g. `https://social.example.com`
     or `https://social.example.com/fedi`. Do not change an existing instance's
     domain/prefix: posts and accounts use these identities.
   - `HOST_PORT`: localhost port used by nginx; `SNAC_PORT`: container port
     (1024-65535). These may differ.
   - `SNAC_UID` / `SNAC_GID`: numeric non-root host data owner; `TZ`: timezone.
   - `DATA_DIR`: persistent data parent. `IMPORT_DIR`, `UPLOAD_DIR`, `EMOJI_DIR`:
     read-only host staging folders. Relative paths are relative to this project.
3. Create the directories **with the values you selected**. Default example:

   ```sh
   mkdir -p data imports uploads emojis
   sudo -A chown 1000:1000 data
   chmod 770 data
   chmod 755 imports uploads emojis
   chmod 600 .env
   docker compose config --quiet
   docker compose up -d --build
   docker compose ps
   docker compose logs --tail=100 snac
   ```

   Staged files must be readable by the configured container UID/GID. Compose
   intentionally refuses missing bind directories rather than creating root-owned
   ones. No user is created automatically and no passwords are logged at startup.
   Data initializes once inside `DATA_DIR/snac`; subsequent starts preserve it.
4. Add your first user (the generated password is shown only in this terminal):

   ```sh
   docker compose exec snac snac adduser /data/snac admin
   ```

   Visit `SNAC_BASE_URL/admin` after configuring nginx, log in and change the
   password in user settings. Additional users use the same command with another
   username. To reset a password:

   ```sh
   docker compose exec snac snac resetpwd /data/snac admin
   ```

## Host nginx and TLS

Use [docker/nginx.conf](./docker/nginx.conf) as your host site configuration.
Replace the domain, certificate paths, and upstream port (`HOST_PORT`). Obtain a
valid certificate first (e.g. using Certbot and a temporary HTTP-only site), then
enable the TLS site, run `sudo -A nginx -t`, and reload nginx with
`sudo -A systemctl reload nginx`. Renew certificates automatically.

The example proxies the **entire dedicated domain**, including WebFinger,
NodeInfo, Mastodon API/OAuth, and optional URL prefixes. If sharing a domain with
another application, adapt the explicit locations in [snac.8](./snac2/doc/snac.8);
proxying only `/fedi` is insufficient. Do not strip the prefix in `proxy_pass`.
nginx forwards `Host` and overwrites `X-Forwarded-For` with the actual client IP,
which snac uses for login throttling. If another trusted proxy precedes nginx,
configure nginx's real-IP module for that proxy only.

`client_max_body_size` controls nginx's upload limit; adjust the example's 64 MiB
to your needs. This is a **host nginx setting**, not a Compose environment setting.
Port 8001 is bound only to `127.0.0.1`; do not expose it through your firewall or
router. Allow incoming 80/443 (and your administration access), and outbound DNS
and HTTPS for federation. Use current Docker Engine: do not rely on UFW alone to
protect Docker-published ports.

Check locally (append `/fedi/` if configured) and through TLS:

```sh
curl --fail http://127.0.0.1:8001/
curl --fail https://social.example.com/
```

## Storage, imports, media and emojis

Per [snac.5](./snac2/doc/snac.5) and [snac.8](./snac2/doc/snac.8), snac has
**no global configurable upload/import/emoji directory**:

| Content | Live container path |
| --- | --- |
| Server configuration and custom emoji mapping | `/data/snac/server.json`, `/data/snac/emojis.json` |
| User uploads, avatars, headers, and other served media | `/data/snac/user/USER/static/` |
| User CSV imports / exports | `/data/snac/user/USER/import/`, `/data/snac/user/USER/export/` |
| Objects, timelines, keys, queues, tokens | Other directories under `/data/snac/` |

All live data, including media, is covered by the single `DATA_DIR` bind mount.
Keep it on one hard-link-capable filesystem, such as ext4 or XFS. **Do not mount
object or user subdirectories separately**; snac links objects across those
directories. The staging mounts can be on different filesystems because files
are copied into live storage, not hard-linked from staging.

### CSV imports

Put Mastodon CSV exports (`following_accounts.csv`, `blocked_accounts.csv`,
`bookmarks.csv`, `lists.csv`) into `IMPORT_DIR` on the host. Rebuild the image
after adding or updating [the import utility](./docker/import-csv.sh), then run:

```sh
docker compose build snac
docker compose up -d snac
docker compose exec snac import-csv
```

The utility prompts for an existing username, a CSV path relative to `/imports`
(including staging subfolders), and the type: following, blocked accounts, lists,
or bookmarks. It copies only that file to the user's import directory under the
filename snac expects, runs `snac import_csv`, and removes the container copy on
completion, failure, or a catchable interruption. **The original staging file is
preserved**; `/imports` remains read-only. Blocked accounts become snac MUTEs.

Existing recognized CSVs in the user's import directory are temporarily moved
into the user's `.csv-import.lock` directory, so only the selected CSV is imported.
Cleanup restores those originals, including after failures or catchable
interruptions, and reports the number restored. Restoration never overwrites a
file that appeared in the meantime; on a conflict, the utility exits nonzero and
preserves the backup in the lock directory for manual recovery.
A per-user lock prevents concurrent utility runs. Do not run manual CSV imports
or modify import files during a utility run. If forcibly killed or the container
stops, inspect leftover files and restore backups from `.csv-import.lock` before
removing that directory and retrying.

The final condensed report shows logged actions, already-present accounts,
reported item errors, cleanup status, and elapsed time. Following counts are
queued requests, not confirmations from remote servers; list imports can also
queue follows. snac can return zero despite item failures, so the utility checks
its diagnostics and exits nonzero for reported errors, displaying the full
diagnostics on failure. This is not full CSV validation or a guarantee of remote
delivery. Missing unselected CSV files are expected and are not counted as errors.

Export with `docker compose exec snac snac export_csv /data/snac admin`.
CSV import is not a full account/follower migration; follow the migration steps
in [snac.8](./snac2/doc/snac.8) when moving an account.

With the image built, run the isolated CSV and emoji utility regression tests with
`python3 -B -m unittest discover -s tests -p 'test_import_*.py' -v`.
Set `SNAC_TEST_IMAGE` if using an image tag other than `snac-local:production`.

### Media uploads

Upload through the web UI or Mastodon API; snac stores the files in the user's
`static/` directory automatically. `UPLOAD_DIR` is for media submitted via CLI:

```sh
# Place photo.jpg in the host UPLOAD_DIR first.
docker compose exec snac mkdir -p /data/snac/user/admin/import
docker compose exec snac cp /uploads/photo.jpg /data/snac/user/admin/import/photo.jpg
docker compose exec snac snac note /data/snac admin "My photo" /data/snac/user/admin/import/photo.jpg
```

This posts publicly. Copying into the data tree first allows the CLI to read the
file under Landlock. The attachment is then copied into snac storage; staging is
not a separate media server. Do not enable `strip_exif` without adding the
documented ImageMagick/ffmpeg dependencies; this image does not include them.

### Custom image emojis

Place PNG, GIF, JPEG (`.jpg` / `.jpeg`) or WebP images directly in the host
`EMOJI_DIR` (mounted as `/emojis`). Rebuild after adding or updating
[the emoji import utility](./docker/import-emojis.sh), then run:

```sh
docker compose build snac
docker compose up -d snac
docker compose exec snac import-emojis
```

The utility prompts for an existing user to serve the images, imports all
supported files directly in `/emojis` (not subfolders), and derives shortcodes
from filenames: `wave.png` becomes `:wave:`. Names must use only letters, numbers
and underscores before the extension; invalid supported filenames abort the
batch. Extensions are normalized to lowercase. SVG and other unsupported
entries are ignored and counted; files are selected by extension, not decoded.

Images are copied into `/data/snac/user/USER/static/emoji/`, and shortcodes are
registered instance-wide in `/data/snac/emojis.json`, preserving existing
mappings and categories. URLs use the stored instance hostname and prefix.
Existing shortcodes (including categorized ones) or destination images are
skipped and reported, never replaced.

The condensed report shows imports, conflicts and unsupported entries. Originals
in `/emojis` are preserved. **Live images remain in storage** because posts need
their URLs; only temporary files are removed. Failed or interrupted batches
roll back new images until the mapping update is committed. This snac version
reads mappings on demand, so no restart is needed (clients may cache their
emoji picker). Do not delete image files referenced by existing posts.

An instance-wide `.emoji-import.lock` prevents concurrent utility runs. Do not
manually edit emoji mappings or destination files during a run. If forcibly
killed or the container stops, inspect the lock directory, staged images and
live mappings before manual recovery and removal of the lock.

### Custom CSS

[style.css](./style.css) is a Rose Pine theme that preserves snac's layout and
uses Dawn for the system light preference and classic Rose Pine for dark.
The palette comes from [Rose Pine](https://rosepinetheme.com/en/palette/).
Apply it instance-wide without rebuilding the image:

```sh
docker compose cp ./style.css snac:/data/snac/style.css
```

Or apply it only to an existing user (replace `admin`):

```sh
docker compose exec snac mkdir -p /data/snac/user/admin/static
docker compose cp ./style.css snac:/data/snac/user/admin/static/style.css
```

Ensure the configured container UID/GID can read the copied file. A user's
`static/style.css` replaces the instance-wide stylesheet, rather than being
added to it. Reload the page after applying; cached timelines may delay changes.

## Configuration and operations

### Import lookup failures

`snac webfinger` reporting `status: -6` means libcurl could not resolve a host.
If standalone container `curl` works but snac fails with `Linux sandbox enabled`,
older builds may be missing the resolver-file permission fixed by this image.
Rebuild and recreate the container, then retry the import:

```sh
docker compose build snac
docker compose up -d snac
docker compose exec snac snac import_csv /data/snac admin
```

Replace `admin` with the destination username. Keep Landlock enabled; the fix
grants read access to the resolver configuration rather than disabling sandboxing.

### Server settings

Edit `DATA_DIR/snac/server.json` while snac is stopped and restart it afterwards.
See [snac.8](./snac2/doc/snac.8) for administrator identity/title, retention,
thread counts, SMTP, moderation and other settings. The entrypoint manages only
the Docker listener (`address`, `port`, `fastcgi`) on each daemon start; other
settings are preserved. Email notifications require configured SMTP because
this image has no sendmail. SMTP credentials stored in the data tree are secrets.
Protect it and backups; do not commit them.

The root filesystem and staging mounts are read-only, capabilities are dropped,
and logs rotate at 3 x 10 MiB. Landlock availability depends on the host kernel
and Docker syscall policy; inspect startup logs rather than assuming it is active.
The healthcheck requests the actual instance page. An unhealthy status does not
automatically restart a running process; monitor health, disk space, backups and
certificate renewal. Keep a single daemon per data tree.

### Backup and restore

Stop snac for a consistent backup. With default paths:

```sh
docker compose stop snac
sudo -A tar -C data -cpf /safe/backup/snac.tar snac
docker compose start snac
```

Create `/safe/backup` separately and protect it. Back up `.env` and host nginx/TLS
configuration securely too. `tar` preserves hard links; `rsync` needs `-aH`.
Restore into an empty data parent while stopped, preserve ownership, and use the
original public URL. Do not restore over a live instance.

### Upgrade

Back up first, update the local source, and stop the daemon before changing layout:

```sh
docker compose stop snac
docker compose build --pull snac
docker compose run --rm --no-deps snac upgrade /data/snac
docker compose up -d snac
docker compose ps
docker compose logs --tail=100 snac
```

Maintenance commands bypass initialization/configuration. The entrypoint
normalizes this source version's inverted `upgrade` exit codes (1 means success,
0 means failure) to conventional Docker exit codes. Never run `upgrade`
while a daemon serves the same data tree. Keep the prior image and backup for
rollback. Changing `.env` ports or timezone requires `docker compose up -d`;
`docker compose restart` does not reload environment changes.
