<p align="center"><b>Build a private podcast RSS feed from a local folder of audiobooks.</b></p>

## Quickstart

```sh
FEED_BASE_URL=https://example.com/audiobooks AUDIOBOOKS=~/audiobooks python3 build_feed.py --now
```

To rebuild on folder changes and hourly, install `systemd/audiobook-feed.{service,path,timer}` into `~/.config/systemd/user/` and enable the `.path` and `.timer` units.

Writes `public/feed.xml` and a placeholder `public/cover.png`; serve `public/` alongside your audio directory at `/files/`.
