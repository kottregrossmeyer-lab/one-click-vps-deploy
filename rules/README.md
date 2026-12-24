# Rule updates

The five existing UTC schedules refresh a rotating selection of binary files and one fifth of the Shadowrocket lists per run. Sources are [MetaCubeX](https://github.com/MetaCubeX/meta-rules-dat) and [DustinWin](https://github.com/DustinWin/ruleset_geodata). See their repositories for licensing and upstream maintenance.

Seed your own R2 bucket with reviewed files before enabling a schedule. Missing baselines, invalid headers, invalid domain data and large size changes stop publication for that file. The optional staging prefix contains checksum-verified copies of the same DustinWin release assets. Updaters can fall back to recent staged data when the upstream request fails. Existing active files remain available during failed downloads. A previous version is retained under `rollback/rules/`, outside the public rule prefix.

Check `/health` on the updater for counts. The distribution service exposes `rules/MANIFEST-cf.json` and `rules/shadowrocket/status-0.json` through `status-4.json` after the corresponding scheduled runs. Validate the restored files against the client configuration before rolling back. Keep the R2 subscription bucket separate from the distribution bucket.
