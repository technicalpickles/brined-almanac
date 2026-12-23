# Moving skift's definition into brinestead

Status: proposed 2026-12-23. Nothing has moved. Decided in [ADR 0005](adrs/0005-brinestead-composes-the-factory.md). Do it after stage 1 of [the rename](brinestead-rename.md), so the checkout on picklelab is `/opt/brinestead` from the start.

## Files

| picklehome `homelab/services/skift/` | Goes to |
|---|---|
| `compose.yaml`, `compose.picklelab.yaml` | brinestead `skift/` |
| `snapshot.sh`, `skift-snapshot.service`, `skift-snapshot.timer` | brinestead `skift/` |
| `rotate-postgres-password.sh`, `check-item.sh` | brinestead `skift/` |
| `README.md`, and `docs/runbooks/rotate-skift.md` | brinestead `docs/runbooks/` |
| `deploy.sh`, `skift.service` | stay in picklehome |

## Order

0. **picklehome:** teach `homelab/scripts/checkout-ref.sh` to take a commit. It takes only a branch: given a SHA in prod mode it fails with `origin/<sha> is not a commit` (tried 2026-12-23 against a scratch repository). A detached checkout of the fetched commit would do it, and must work going back to an older one too.
1. **brinestead:** add `skift/` with the files above, unchanged apart from paths. Point `renovate.json` at the image pins.
2. **picklehome:** add `BRINESTEAD_REF=<sha>` to the host identity files. `deploy.sh` calls `checkout_ref /opt/brinestead … "$BRINESTEAD_REF"` over HTTPS, since the repository is public.
3. **picklehome:** point `skift.service`'s compose files and the snapshot unit links at `/opt/brinestead/skift`. The env file stays where it is.
4. Deploy, then delete the moved files from picklehome.

Steps 2 to 4 are a picklelab deploy.

## Things that would break it

- The compose project must stay `skift`. It is set by `name:` in `compose.yaml`, so the directory name doesn't matter. Keep that line.
- The bind mounts under `/srv/data/skift/` must not change. `state/` holds the node key, and losing it enrols a second node.
- The snapshot timer is a symlink into the repository. A missed re-link stops backups with nothing failing.
- The rotation script and the `just` recipe that calls it end up in different repositories. The recipe has to find the script, or move with it.

## Done when

- `skift project list` works from the Mac, and `sync-check` passes in the almanac stack.
- `docker volume ls` and `/srv/data/skift` on picklelab show nothing new.
- A snapshot taken by the timer appears after the move.
- One snapshot has been restored into a throwaway database.
