#ddev-generated
# Initialization hooks

Anything you drop in these directories runs inside the Floci container at the
matching point in its lifecycle. `.sh` and `.py` scripts are supported; make
them executable.

| Directory | Runs |
|---|---|
| `boot.d/` | before the emulator starts |
| `start.d/` | as the emulator starts |
| `ready.d/` | once the API is accepting requests — **use this one** |
| `stop.d/` | on shutdown |

`ready.d` is where resource creation belongs, because the AWS API is live by
then. Scripts run on every container start, so make them idempotent — with the
default `hybrid` storage mode the resources they create survive `ddev restart`.

The AWS CLI inside the container is pre-pointed at `http://localhost:4566`, so
`aws s3 mb s3://uploads` needs no `--endpoint-url`. That CLI only exists in the
`-compat` image, which this add-on uses by default; if you switch to
`floci/floci:latest`, restrict init scripts to plain shell.

See `ready.d/10-example.sh.disabled` for a starting point, and the upstream
[initialization hooks docs](https://floci.io/floci/configuration/initialization-hooks/).
