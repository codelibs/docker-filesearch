# Upgrading

Steps for moving an existing environment to a newer Fess release, newest first. A fresh install needs
none of this; see [README.md](README.md).

## Upgrading from Fess 15.10 to 15.11

Fess 15.11 replaces `content_chunker.search.enabled` and `rank.fusion.engine.enabled` with one
setting, `rank.fusion.mode`, and ignores the two old ones. This environment sets the new one through
`RANK_FUSION_MODE` (default `hybrid`), which replaces `SEMANTIC_SEARCH` and `RANK_FUSION_ENGINE`.
This setting change needs no reindex.

- This `compose.yaml` needs Fess 15.11: an older image ignores `rank.fusion.mode` and searches by
  keyword only. A `.env` you copied from `.env.example` keeps `FESS_IMAGE=ghcr.io/codelibs/fess:15.10.0-noble`
  through `git pull`, so set it to your 15.11 image or remove the line.
- Replace the old variables in `.env`; `compose.yaml` no longer reads them:

  | 15.10 `.env` | 15.11 `.env` |
  |---|---|
  | neither set | nothing to set (`hybrid`) |
  | `SEMANTIC_SEARCH=false` | `RANK_FUSION_MODE=keyword` |
  | `RANK_FUSION_ENGINE=false` | `RANK_FUSION_MODE=legacy` to keep the same ranking, or `hybrid` (`legacy` is deprecated) |

- If you added `content_chunker.search.min_score` or other `content_chunker.*` lines to
  `data/fess/opt/fess/system.properties`, only `content_chunker.search.enabled` needs to be removed.
