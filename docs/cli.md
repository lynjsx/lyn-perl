# CLI Commands & Scaffolding (`lynp`)

The `lynp` executable ships with `lyn-perl` and runs on stock Perl 5.34+ with zero CPAN dependencies.

## Command Reference

| Command | Description |
| --- | --- |
| `lynp new <dir>` | Scaffold a ready-to-run zero-dep `.lynp` app (`lyn.json`, `app.psgi`, `ui/pages/`) |
| `lynp serve [dir] [--port 8083] [--host 127.0.0.1]` | Start the pure-Perl `DevServer` + Lyn Studio |
| `lynp serve [dir] --split=api` | Start a microservice role (`api`, `ui`, `worker`) setting `LYN_SPLIT_ROLE` |
| `lynp check [dir] [--format text\|json\|github]` | Compile and check every `.lynp` file (exit 1 on any error) |
| `lynp list [dir] [--json]` | List all discovered pages, JSON endpoints, and server RPCs |
| `lynp compile <file.lynp> [--js]` | Inspect generated Perl SSR code or browser JS island code |
| `lynp cache [dir]` | Pre-compile all `.lynp` files into `.lyn-cache/` |
| `lynp clear [dir]` | Remove `.lyn-cache/` |
| `lynp queue:work [dir] [--once]` | Process durable background jobs (`--once` drains queued jobs and exits) |
| `lynp schedule:run [dir]` | Execute all due cron tasks registered in `Lyn::Schedule` |
| `lynp lsp` | Start the built-in stdio LSP 3.17 language server |
| `lynp version` | Print `lyn-perl` and Perl version |

## CI / GitHub Actions Integration

```yaml
- name: Check Lyn Perl templates
  run: lynp check . --format github
```

## Production Deployment

```bash
lynp check .
lynp cache .
starman --listen :8083 --workers 4 app.psgi
```
