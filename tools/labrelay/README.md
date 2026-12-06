<p align="center"><b>Queue and run GPU Docker jobs on a remote SSH host with rsynced workspaces and result pulls.</b></p>

## Quickstart

1. Edit `etc/config.sh` to set `REMOTE_SSH_TARGET` and `REMOTE_BASE`, and place your project source under `projects/<slug>/src/`.
2. Start the runner (or enable `systemd/labrelay.service`) and submit a job:

```sh
bin/relay-runner &
bin/relay-submit --project-slug demo --command-b64 "$(printf 'nvidia-smi' | base64)"
bin/relay-list
```

Outputs larger than `DEFAULT_RESULTS_MAX_MB` are skipped on auto-pull until fetched with `bin/relay-pull <job-id> --force`.
