<p align="center"><strong>cfl</strong> — Keep a MacBook awake with the lid closed and the built-in display dimmed.</p>

## Quickstart

Check display detection, then source `cfl.sh` and run `cfl`:

```sh
python3 cfl.py --check
export CFL_SCRIPT="$PWD/cfl.py"
source cfl.sh
cfl
```

Extra arguments pass straight to `caffeinate` (default `-t 260000`), and `pmset disablesleep` is restored on exit.
