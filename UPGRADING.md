# Upgrading

Steps for moving an existing environment to a newer Fess release, newest first. A fresh install needs
none of this; see [README.md](README.md).

## Upgrading from Fess 15.10 to 15.11

The `main` branch of this repository now follows the in-development build of Fess 15.11.
**To stay on Fess 15.10, use the `15.10.x` branch** (`git fetch && git checkout 15.10.x`).
A snapshot build is not a release: back up the data before you move an existing environment to it.

Fess 15.11 replaces `content_chunker.search.enabled` and `rank.fusion.engine.enabled` with one
setting, `rank.fusion.mode`, and ignores the two old ones. This environment sets the new one through
`RANK_FUSION_MODE` (default `hybrid`), which replaces `SEMANTIC_SEARCH` and `RANK_FUSION_ENGINE`.
This setting change needs no reindex.

- **Change the `admin` password.** Fess 15.11 lets an account that still has the shipped password only
change it. For an existing stack, sign in, set a new password and put it in
  `FESS_ADMIN_PASSWORD` in `.env` for `bin/configure.sh`.
- This `compose.yaml` needs Fess 15.11: an older image ignores `rank.fusion.mode` and searches by
  keyword only. A `.env` you copied from `.env.example` keeps `FESS_IMAGE=ghcr.io/codelibs/fess:15.10.0-noble`
  through `git pull`, so set it to `ghcr.io/codelibs/fess:snapshot-noble` or remove the line, and
  remove any `FESS_THEMES_REF=15.10.x` line.
- Replace the old variables in `.env`; `compose.yaml` no longer reads them:

  | 15.10 `.env` | 15.11 `.env` |
  |---|---|
  | neither set | nothing to set (`hybrid`) |
  | `SEMANTIC_SEARCH=false` | `RANK_FUSION_MODE=keyword` |
  | `RANK_FUSION_ENGINE=false` | `RANK_FUSION_MODE=legacy` to keep the same ranking, or `hybrid` (`legacy` is deprecated) |

- If you added `content_chunker.search.min_score` or other `content_chunker.*` lines to
  `data/fess/opt/fess/system.properties`, only `content_chunker.search.enabled` needs to be removed.

Then follow [Stop, update, reset](README.md#stop-update-reset).
