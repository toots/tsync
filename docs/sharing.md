# Share links and export

## Share links

```bash
tsync share photos/2024/report.pdf     # a file
tsync share photos/2024 --expires 30d  # a folder, downloadable as a zip
tsync share                            # the whole domain
```

The link is printed, and its expiry on the line after. A link is public: whoever has it can download until it expires, 7 days by default. `--expires` takes a number and `d`, `h`, `m` or `s`. A folder link opens a page to browse it, preview files, and download any of them or everything as a zip. A link to a picture, a sound, a video or a PDF opens a page that shows or plays it, with a download button; a link to any other file downloads it. A web shortcut (`.url`, `.webloc` or `.desktop`) opens the address it names, from a file link or inside a folder. Inside a folder, so does an HTML page that redirects to a full `http(s)://` address with `<meta http-equiv="refresh">`, which also opens from a local drive on any system; a link to that page alone downloads it. Only a browser gets that page, and so do the apps that turn a pasted link into a card (WhatsApp, Messages, Slack, Telegram, Discord and the like). `curl` or an image tag gets the file itself, and so does anyone adding `/download` to the link.

The card shows the link's title and a picture. For a picture, a video or a sound with cover art, the picture is taken from the file (for a video, a typical frame rather than its first), by whichever machine has FFmpeg: the one creating the link, just after it prints it, or else the tsync server the first time an app asks. Anything else, or a link no machine could make a picture for, shows the tsync logo. FFmpeg is optional and lives in a helper program of its own, `tsync-media`, so tsync itself never loads it: the Linux packages ship it as the `tsync-media` package, and from source, install the `tsync-ffmpeg` opam package, with the FFmpeg bindings pinned from git as `scripts/opam_deps.sh` does, which builds and installs the helper. `tsync build-info` prints `share previews: ffmpeg` when the helper is installed. `tsync share --preview <link>` makes the picture again.

```bash
tsync share --revoke <link or token>   # stop a link now
tsync share --clear-cache              # delete downloads the share server prepared
```

Clearing the cache leaves links working.

A link works as soon as it is made. When a tsync server hands out links of its bucket (see *Both* below) and the bucket is still behind, what you shared is uploaded ahead of everything else. Until it is there, a file's link shows a page saying it is being uploaded, and opens the file when it is ready; a folder's link shows the files already there, and offers the zip once they all are. Other programs get a "503, try again later" answer. A file this machine has not uploaded yet cannot be shared: `tsync share` says there is no such file.

Something has to answer those links. Two options:

**A tsync server.** Set `"shares": true` on its `http-proxy` frontend ([run tsync as a server](server.md)). It streams files and zips folders as they are requested. Clients of that server get their links from it with nothing to configure, and so does the server itself. Nothing runs in the cloud.

**A function next to the bucket,** for a bucket with no machine in front of it. Give the backend its address:

```json
{ "type": "s3", "name": "cloud", "role": "main", "bucket": "…",
  "accessKeyId": "…", "secretAccessKey": "…",
  "shareUrl": "https://share.example.org" }
```

The function, and everything it needs, comes from the [Terraform config](../terraform/README.md), for S3 and for GCS, and `tsync config --edit` fills `shareUrl` from it. With several backends, the first that can serve links does. A backfill never serves links: it may lag behind the main.

**Both.** A server whose domain also has a replica (not a backfill) with a `shareUrl` can send its clients' links there: set `"shares"` on its `http-proxy` frontend to that backend's name, e.g. `"shares": "cloud"`. The links then point at the function, and the files never cross the server's uplink. A link made before the file has reached the replica puts it first in line. The function must know about this: run Terraform before upgrading the server.

`tsync share` answers "Sharing is not available" when neither is set up.

### Your own logo

A link's card shows the tsync logo when it has no picture of its own. To show yours, give the server's `http-proxy` frontend an image, beside `shares`:

```json
{ "type": "http-proxy", "shares": true, "shareLogo": "/etc/tsync/logo.png", … }
```

It is a PNG of at most 300 KiB and at least 300 pixels wide and high; 800 x 420 fits a card best. Restart tsync after changing the file or the option. It applies to the links already made, though a chat app may keep showing a card it has seen.

When `shares` names a backend, the server copies the logo to its bucket for the function to show. With `"shares": true` nothing is copied, so a link that goes to a bucket's function, as one made on the server itself does when a backend has a `shareUrl`, keeps the tsync logo: name the backend in `shares` to have the logo there.

Servers that name the same bucket for a domain must set the same logo. Each makes the bucket match its own option when it starts, so one without `shareLogo` deletes the logo another one copied; the log says when that happens.

The function must be at least as recent as this option: run Terraform again after upgrading. A bucket with no tsync server in front keeps the tsync logo, and links handed out by another tsync server show the logo set on that server.

## Site shares

A folder that holds a website, such as an old family site of HTML pages with its pictures and sounds, can be shared so that its pages open in the browser, scripts and links included:

```bash
tsync share --site family/old-website
```

The folder needs an `index.html` or `index.htm`: the link opens it. On the first visit the server copies the folder, as it is then, to a folder of plain files that your own web server publishes on a host name of its own, and the link sends the visitor there. Changes made to the folder afterwards are not in the copy: share it again for a new link. A link-preview card still shows, as for any folder.

This needs a tsync server with `"shares": true`, and two options on its `http-proxy` frontend:

```json
{ "type": "http-proxy", "shares": true, "sites_root": "/srv/tsync-sites",
  "sites_url": "https://sites.example.org", … }
```

Serve `/srv/tsync-sites` at that address with any web server, with directory listings off and `index.html` then `index.htm` as index pages; nginx: `root /srv/tsync-sites; index index.html index.htm; autoindex off; add_header Cache-Control no-cache;`. The host name must serve nothing else: the shared pages run their own scripts there. A server without these options shows a site share as an ordinary folder.

Revoking the link removes the copy. Should the server be unreachable when you revoke, `tsync share --revoke` says so, and the copy goes within two days of the link's expiry.

## Get files out

```bash
tsync export /mnt/disk/everything            # the whole domain
tsync export video/take3.mov /mnt/disk       # one file
tsync export media:video/take3.mov /mnt/disk # the same, naming the domain
tsync export photos/2024 docs /mnt/disk      # several files and folders
```

The paths are inside the domain and the directory comes last. What you get is ordinary files and folders, symlinks included, with nothing of tsync in them. That is also the way out of tsync.

Export reads the stores directly. It needs no mount, does not touch the local cache, and so handles files far larger than the cache.

- **It resumes.** Run the same command again after an interruption and it fetches only what is missing. A complete file is not downloaded twice.
- **Each file is given its full size first,** so a disk that is too small says so before the download, not at the end.
- **Every chunk is checked** against its name as it arrives.
- **Unpublished changes are not in it.** A file this machine edited and has not uploaded yet is exported as the store has it, named in a warning, and the command exits 1. Let uploads finish first.

`-j N` sets how many files are read at once; lower it on a slow link. `--source NAME` reads from one backend only, for instance to check that a backup holds everything.
