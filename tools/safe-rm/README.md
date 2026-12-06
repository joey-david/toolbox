<p align="center"><strong>safe-rm</strong> — Drop-in macOS <code>rm</code> wrapper that moves files to <code>~/.Trash</code>.</p>

## Quickstart

Install it as `~/.local/bin/rm` ahead of `/bin` on `PATH`:

```sh
chmod +x safe-rm
cp safe-rm ~/.local/bin/rm
rm -rf ./old-folder
```

Name collisions in `~/.Trash` get a numeric suffix; call `/bin/rm` when you need permanent deletion.
